package compiler.ir.passes.cleanup;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.analysis.IrExactValues;
import compiler.ir.analysis.IrFunctionEffects;
import compiler.ir.analysis.IrFunctionEffects.IrCalleeEffects;
import compiler.ir.passes.IrLicm;
import compiler.ir.passes.IrLoopFieldCarry;
import compiler.ir.passes.IrLoopScalarPromotion;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.arrays.IrLoopBoundsVersioning;
import compiler.ir.passes.objects.IrAllocationSinking;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.ir.passes.objects.IrStructureDemotion;
import compiler.ir.passes.scalars.IrEscapeSroa;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionPass.IrStageRun;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.pipeline.TargetProfile.TargetKind;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Fused post-inliner per-function IR optimization stage combining:
 * 0. exact-receiver structure accesses folded to field accesses (`IrStructureAccess.foldExactAccesses`),
 * 1. `IrEscapeSroa` (intra-procedural escape analysis + SRoA),
 * 2. `IrBoundsCheckElimination` (sound array bounds-check elimination),
 * 3. `IrLicm` (sound loop-invariant code motion), then `IrLoopFieldCarry` (fields a loop reads back),
 * 4. `IrGvn` (sound dominator-tree global value numbering),
 * 5. `IrProvenTraps` (checks written as branches that cannot fail, or that a loop asks again each time), and
 * 6. `IrAllocationSinking` (on Wasm, allocations moved past the calls between them and their first use).
 *
 * Running them all under a single `IrFunctionStages.programStage` boundary means `IrStageMemos`
 * freezes and retains at most one output `IrBody` per function (instead of four), and a function
 * is thawed lazily at most once—only when the first pass that actually needs to mutate it runs.
 * Subsequent passes mutate that same thawed `IrBody` in place.
 */
class IrPostInlineCleanup extends IrFunctionPass {
	public static inline final STAGE = "post-inline-cleanup";

	/**
	 * The stage of a build that is not a release: the same on the `@:noGc` functions alone, which are audited next (`IrNoGcAudit`),
	 * so that both kinds of build find the same allocations left in one. A stage of its own, whose memos a release's never answer for.
	 */
	public static inline final NO_GC_STAGE = "no-gc-cleanup";

	static inline final FACT_OBJECT_LAYOUT = 0;
	static inline final FACT_OBJECT_IS_VALUE = 1;
	static inline final FACT_METHOD_RECEIVER = 2;

	/** How a shape's record stores a field, keyed `shape\u0001field` (`structureFieldCode`). */
	static inline final FACT_STRUCTURE_FIELD = 3;

	/** What a call of the function the key names may do (`IrFunctionEffects`), its callees' effects included. */
	static inline final FACT_CALLEE_EFFECTS = 4;

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return make(program, context, false);

	/** `NO_GC_STAGE`'s factory. The variable of an allocation it removes is lost to a debugger, as in a release. */
	public static function noGcStage(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return make(program, context, true);

	static function make(program:IrProgram, context:IrPipelineContext, noGcOnly:Bool):IrFunctionPass {
		var objects = context.scalarObjects;
		if (objects == null)
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var preserveBindings = !noGcOnly && (context.developmentMetadata || context.livePatching);
		var allArrayTypes = true;
		var sroaStats = envFlagEnabled("HAXEON_IR_ESCAPE_SROA_STATS");
		var sccpStats = envFlagEnabled("HAXEON_IR_SCCP_STATS");
		var bceStats = envFlagEnabled("HAXEON_IR_BCE_STATS");
		var licmStats = envFlagEnabled("HAXEON_IR_LICM_STATS");
		var gvnStats = envFlagEnabled("HAXEON_IR_GVN_STATS");
		return new IrPostInlineCleanup(objects, context.passScratch, context.stageMemos, true,
			preserveBindings, allArrayTypes, sroaStats, sccpStats, bceStats, licmStats, gvnStats, program, noGcOnly,
			!noGcOnly && !context.livePatching, context.profile.kind == TargetKind.Wasm,
			context.capabilities.floatLoadHoistBudget);
	}

	static inline function envFlagEnabled(name:String):Bool {
		var value = HostEnv.variable(name);
		return value != null && !value.isEmpty() && value != "0";
	}

	final objects:IrObjectTable;
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final parallelTransform:Bool;
	final preserveBindings:Bool;
	final allArrayTypes:Bool;
	final sroaStatsEnabled:Bool;
	final sccpStatsEnabled:Bool;
	final bceStatsEnabled:Bool;
	final licmStatsEnabled:Bool;
	final gvnStatsEnabled:Bool;
	final program:Null<IrProgram>;
	final noGcOnly:Bool;

	/**
	 * Whether calls are judged by what the program's functions do. Not in a live build: a patch may replace a callee while a loop of
	 * its caller that was compiled for the old one still runs.
	 */
	final knowsCallees:Bool;

	/**
	 * Whether allocations sink (`IrAllocationSinking`): for Wasm, where an object live across a call costs wasm32 a root and its
	 * stores a barrier. Not for HashLink, whose programs run slower with an object allocated after those it holds.
	 */
	final sinksAllocations:Bool;
	final floatLoadBudget:Int;

	/** What each function of the program may do, from `prepare`; null when `knowsCallees` is false. */
	var effects:Null<Map<Int, Int>> = null;

	var soleBodies:Null<runtime.ObjectMap<IrBody, Bool>> = null;
	var eliminatedObjects = 0;
	var eliminatedEnums = 0;
	var eliminatedArrays = 0;
	var eliminatedSroaFunctions = 0;

	var sccpFoldedValues = 0;
	var sccpFoldedBranches = 0;
	var sccpRemovedBlocks = 0;
	var sccpFunctions = 0;

	var eliminatedLoop = 0;
	var eliminatedGuard = 0;
	var eliminatedConst = 0;
	var eliminatedRedundant = 0;
	var eliminatedBceFunctions = 0;

	var hoistedPure = 0;
	var hoistedArraySize = 0;
	var hoistedFieldGet = 0;
	var hoistedFunctions = 0;

	var gvnPure = 0;
	var gvnArraySize = 0;
	var gvnFieldGet = 0;
	var gvnFunctions = 0;

	public function new(objects:IrObjectTable, scratch:IrPassScratch, memos:Null<IrStageMemos> = null,
			parallelTransform:Bool = false, preserveBindings:Bool = true, allArrayTypes:Bool = true,
			sroaStatsEnabled:Bool = false, sccpStatsEnabled:Bool = false, bceStatsEnabled:Bool = false,
			licmStatsEnabled:Bool = false, gvnStatsEnabled:Bool = false, ?program:IrProgram,
			noGcOnly:Bool = false, knowsCallees:Bool = false,
			sinksAllocations:Bool = false, floatLoadBudget:Int = IrLicm.DEFAULT_FLOAT_LOAD_BUDGET) {
		this.objects = objects;
		this.scratch = scratch;
		this.memos = memos;
		this.parallelTransform = parallelTransform;
		this.preserveBindings = preserveBindings;
		this.allArrayTypes = allArrayTypes;
		this.sroaStatsEnabled = sroaStatsEnabled;
		this.sccpStatsEnabled = sccpStatsEnabled;
		this.bceStatsEnabled = bceStatsEnabled;
		this.licmStatsEnabled = licmStatsEnabled;
		this.gvnStatsEnabled = gvnStatsEnabled;
		this.program = program;
		this.noGcOnly = noGcOnly;
		this.sinksAllocations = sinksAllocations;
		this.knowsCallees = knowsCallees && program != null;
		this.floatLoadBudget = floatLoadBudget;
	}

	override public function parallel():Bool
		return parallelTransform && !sroaStatsEnabled && !sccpStatsEnabled && !bceStatsEnabled && !licmStatsEnabled
			&& !gvnStatsEnabled;

	override public function parallelMemoized():Bool
		return parallel();

	override public function readsFactValues():Bool
		return false;

	override public function hasSummary():Bool
		return noGcOnly;

	override public function skipsEmptySummary():Bool
		return noGcOnly;

	override public function hasPrepare():Bool
		return memos == null || knowsCallees;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return noGcOnly && fn.isNoGc() ? 1 : 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		if (memos == null) {
			soleBodies = IrFunction.soleBodies(functions);
			if (knowsCallees)
				effects = IrFunctionEffects.solve(functions);
		} else
			prepareEffects(functions, null);
	}

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:IrStageRun):Void
		prepareEffects(functions, run);

	function prepareEffects(functions:Array<IrFunction>, run:Null<IrStageRun>):Void {
		var session = memos, whole = program;
		if (knowsCallees && session != null && whole != null)
			effects = IrFunctionEffects.solveInSession(session, whole, functions, run);
	}

	/** What the calls of the function `reader` reads for do, each one asked about a fact of it in a session. */
	function calleesOf(reader:IrFactReader):Null<IrCalleeEffects> {
		var known = effects;
		return known == null ? null : new IrCalleeEffects(known, memos == null ? null : reader, FACT_CALLEE_EFFECTS);
	}

	/**
	 * Returns an editable `IrBody` for `body`, claiming `body` in place when it is solely owned by this
	 * function in a non-memoized run, or thawing a copy otherwise. Callers inside `transform` must store
	 * the returned body in `editable` so `releaseUnpublished` guarantees re-freezing/packing (or recycling
	 * a thawed copy) if `transform` exits without publishing a mutation.
	 */
	@:allow(IrThreadScratchAndClaimMain)
	inline function acquireEditable(body:IrBody, s:IrPassScratch):IrBody {
		var sole = soleBodies;
		return IrBodyEdit.acquireBody(body, s.bodyBuilder, sole != null && sole.get(body) == true);
	}

	/**
	 * Restores an acquired editable body when `transform` exits without publishing a mutation:
	 * - A frozen sole-owner body claimed in place (`acquired == original`) is re-frozen and packed to
	 *   exact size (`exact = true`) so it is never left unfrozen or expanded in the live heap.
	 * - A thawed copy (`acquired != original`) is recycled so `original`'s lender count is decremented
	 *   and any owned edit slab is returned to the thread's spare pool.
	 */
	@:allow(IrThreadScratchAndClaimMain)
	static inline function releaseUnpublished(original:IrBody, originalFrozen:Bool, acquired:Null<IrBody>):Void
		IrBodyEdit.discardBody(original, originalFrozen, acquired);

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var p = program, known = effects;
		// Each call also notes what the next run compares with, so both are always made.
		var sameEffects = known == null || stage.sameExtra(known),
			sameObjects = p != null && stage.sameObjects(p.objects);
		return sameEffects && sameObjects;
	}

	/**
	 * Every fact but a callee's effects is read off the objects it names: an object's layout, whether it is a value, its methods, a
	 * field's storage.
	 */
	override public function factObjects():Null<IrObjectTable>
		return memos == null ? null : objects;

	override public function readsObjectsAlone(kind:Int):Bool
		return kind != FACT_CALLEE_EFFECTS;

	override public function fact(kind:Int, key:String):Int {
		return switch kind {
			case FACT_OBJECT_LAYOUT:
				var stageMemos = memos;
				// No signature is kept from one fact to the next: a fact names every object it was worked out from by looking it up.
				if (stageMemos == null)
					0;
				else
					stageMemos.stageFacts.intern(IrEscapeSroa.objectLayoutSignatureCached(key, objects, [], 0));
			case FACT_OBJECT_IS_VALUE:
				IrLicm.evalObjectIsValue(objects, key);
			case FACT_METHOD_RECEIVER:
				IrLicm.evalMethodReceiver(objects, key);
			case FACT_STRUCTURE_FIELD:
				var parts = key.splitOnce("\u0001") ?? {before: "", after: key};
				structureFieldCode(parts.before, parts.after);
			case FACT_CALLEE_EFFECTS:
				var known = effects;
				known == null ? IrFunctionEffects.UNKNOWN : IrCalleeEffects.bitsOf(known, IrSymbol.known(key));
			default:
				0;
		};
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (noGcOnly && summary == 0)
			return fn;
		var maySroa = IrEscapeSroa.mayHaveCandidates(fn);
		var maySccp = IrSccp.mayHaveCandidates(fn);
		var mayBce = IrBoundsCheckElimination.mayHaveCandidates(fn);
		var mayLicm = fn.mayContain(IrOpcode.Jump);
		var mayGvn = IrGvn.mayHaveCandidates(fn);
		var mayFold = fn.mayContain(IrOpcode.StructureGet) || fn.mayContain(IrOpcode.StructureSet);
		var maySelect = fn.mayContain(IrOpcode.Branch) && fn.mayContain(IrOpcode.Phi);
		var mayTailRec = !noGcOnly && !preserveBindings && IrTailRecursion.mayHaveCandidates(fn);
		if (!maySroa && !maySccp && !mayBce && !mayLicm && !mayGvn && !mayFold && !maySelect && !mayTailRec)
			return fn;

		final originalBody = fn.encodedBody();
		final originalFrozen = originalBody.frozen;
		var currentBody = originalBody;
		var editable:Null<IrBody> = null;
		var mutated = false;
		var localScratch:Null<IrPassScratch> = null;
		var callees = calleesOf(reader);

		// 0. Structure accesses on a record made here, which inlining a helper taking a structure exposes, read or write the field
		// in place, so SRoA below sees the record's fields accessed directly.
		if (mayFold && hasFoldableStructureAccess(currentBody, reader)) {
			var s = parallel() ? IrPassScratch.worker() : scratch;
			localScratch = s;
			var thawed = editable ?? (editable = acquireEditable(currentBody, s));
			IrStructureAccess.foldExactAccesses(thawed, (body, row) -> foldsStructureAccess(body, row, reader));
			currentBody = thawed;
			mutated = true;
			maySroa = true;
		}

		// 1. Escape analysis + SRoA.
		if (maySroa) {
			if (memos != null && IrEscapeSroa.readsObjectLayouts(fn))
				IrEscapeSroa.recordObjectFacts(currentBody, reader, FACT_OBJECT_LAYOUT);
			var sroa = IrEscapeSroa.worker();
			if (sroa.hasEliminableCandidate(currentBody, objects, preserveBindings)) {
				var s:IrPassScratch = localScratch != null
					? localScratch : (parallel() ? IrPassScratch.worker() : scratch);
				localScratch = s;
				var thawed = editable ?? (editable = acquireEditable(currentBody, s));
				var before = thawed.edits;
				sroa.runOn(thawed, objects, preserveBindings);
				// A phi web folded for a later round counts even when no allocation went with it: the body changed.
				if (thawed.edits != before) {
					currentBody = thawed;
					mutated = true;
					if (sroaStatsEnabled) {
						eliminatedObjects += sroa.lastEliminatedObjects;
						eliminatedEnums += sroa.lastEliminatedEnums;
						eliminatedArrays += sroa.lastEliminatedArrays;
						eliminatedSroaFunctions++;
					}
				}
			}
		}

		// 1.5. Sparse Conditional Constant Propagation (folds constants & dead branches exposed by inlining/SRoA).
		if (IrSccp.mayHaveBodyCandidates(currentBody)) {
			var sccp = IrSccp.worker();
			var count = sccp.analyze(currentBody);
			if (count > 0) {
				var s:IrPassScratch = localScratch != null
					? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
				localScratch = s;
				var thawed = editable ?? (editable = acquireEditable(currentBody, s));
				if (thawed != currentBody && currentBody.edited)
					sccp.analyze(thawed);
				var before = thawed.edits;
				sccp.apply(thawed, s);
				if (sccp.lastFoldedBranches > 0 || sccp.lastRemovedBlocks > 0) {
					IrJumpThreading.runBody(thawed, s);
					IrReceiverCheckElision.runBody(thawed, s);
				}
				if (thawed.edits != before) {
					currentBody = thawed;
					mutated = true;
					if (sccpStatsEnabled) {
						sccpFoldedValues += sccp.lastFoldedValues;
						sccpFoldedBranches += sccp.lastFoldedBranches;
						sccpRemovedBlocks += sccp.lastRemovedBlocks;
						sccpFunctions++;
					}
				}
			}
			sccp.releaseLargeBuffers();
		}

		// 1.6. Tail-recursion-to-loop elimination (direct + associative I32/I64 Add/Mul accumulator).
		// Runs read-only analysis first so non-tail-recursive functions are never thawed or claimed.
		if (mayTailRec) {
			var tailPlan = IrTailRecursion.analyze(currentBody, fn.name);
			if (tailPlan != null) {
				var s:IrPassScratch = localScratch != null
					? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
				localScratch = s;
				var thawed = editable ?? (editable = acquireEditable(currentBody, s));
				if (thawed != currentBody && currentBody.edited)
					tailPlan = IrTailRecursion.analyze(thawed, fn.name);
				if (tailPlan != null) {
					IrTailRecursion.apply(thawed, tailPlan);
					currentBody = thawed;
					mutated = true;
				}
			}
		}

		// Steps 2 to 4.5 mark, alias, remove and move rows but no block, terminator or try region, so one graph of the body, with its
		// dominators and loops, serves them all. What the steps above left in it is of the body before their edits.
		var flowScratch:IrPassScratch = localScratch != null
			? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
		localScratch = flowScratch;
		var flow = flowScratch.bodyGraph;
		flow.releaseBody();

		// 2. Bounds-check elimination (runs on the same thawed body if SRoA already edited it).
		if (currentBody.mayContain(IrOpcode.ArrayGet) || currentBody.mayContain(IrOpcode.ArraySet)) {
			var bce = IrBoundsCheckElimination.worker();
			var count = bce.analyze(currentBody, allArrayTypes, flow, callees);
			if (count > 0) {
				var active = mutated ? editable : null;
				if (active == null) {
					var s:IrPassScratch = localScratch != null
						? localScratch : (parallel() ? IrPassScratch.worker() : scratch);
					localScratch = s;
					var thawed = editable ?? (editable = acquireEditable(currentBody, s));
					if (thawed != currentBody && currentBody.edited)
						bce.analyze(thawed, allArrayTypes, flow, callees);
					var before = thawed.edits;
					bce.applyMarks(thawed);
					if (thawed.edits != before) {
						currentBody = thawed;
						mutated = true;
						if (bceStatsEnabled) {
							eliminatedLoop += bce.lastLoop;
							eliminatedGuard += bce.lastGuard;
							eliminatedConst += bce.lastConst;
							eliminatedRedundant += bce.lastRedundant;
							eliminatedBceFunctions++;
						}
					}
				} else {
					var before = active.edits;
					bce.applyMarks(active);
					if (active.edits != before) {
						mutated = true;
						if (bceStatsEnabled) {
							eliminatedLoop += bce.lastLoop;
							eliminatedGuard += bce.lastGuard;
							eliminatedConst += bce.lastConst;
							eliminatedRedundant += bce.lastRedundant;
							eliminatedBceFunctions++;
						}
					}
				}
			}
		}

		// 3. Dominator-tree GVN before LICM so duplicate loop loads/lengths collapse before LICM counts
		//    register pressure and hoists invariant expressions (eliminating duplicate-hoist budget waste).
		var gvnChanged = false;
		if (currentBody.rowLimit() >= 3) {
			if (memos != null && IrGvn.mayReadObjectFacts(currentBody))
				IrGvn.recordObjectFacts(currentBody, reader, FACT_OBJECT_IS_VALUE);
			var s:IrPassScratch = localScratch != null
				? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
			localScratch = s;
			var gvn = IrGvn.worker();
			var count = gvn.analyze(currentBody, flow, objects, flow.holds(currentBody), callees);
			if (count > 0) {
				var active = mutated ? editable : null;
				if (active == null) {
					var thawed = editable ?? (editable = acquireEditable(currentBody, s));
					if (thawed != currentBody && currentBody.edited)
						gvn.analyze(thawed, flow, objects, false, callees);
					var before = thawed.edits;
					gvn.apply(thawed);
					if (thawed.edits != before) {
						currentBody = thawed;
						mutated = true;
						gvnChanged = true;
						if (gvnStatsEnabled) {
							gvnPure += gvn.lastPure;
							gvnArraySize += gvn.lastArraySize;
							gvnFieldGet += gvn.lastFieldGet;
							gvnFunctions++;
						}
					}
				} else {
					var before = active.edits;
					gvn.apply(active);
					if (active.edits != before) {
						mutated = true;
						gvnChanged = true;
						if (gvnStatsEnabled) {
							gvnPure += gvn.lastPure;
							gvnArraySize += gvn.lastArraySize;
							gvnFieldGet += gvn.lastFieldGet;
							gvnFunctions++;
						}
					}
				}
			}
			gvn.releaseLargeBuffers();
		}

		// 4. Loop-invariant code motion (sees BCE's UNCHECKED_AUX marks and GVN's unified values).
		var licmChanged = false;
		if (currentBody.blockCount() > 1 && currentBody.mayContain(IrOpcode.Jump)) {
			if (memos != null
				&& (currentBody.mayContain(IrOpcode.FieldGet) || currentBody.mayContain(IrOpcode.FieldSet)
				|| currentBody.mayContain(IrOpcode.ArraySet))) {
				IrLicm.recordObjectFacts(currentBody, reader, FACT_OBJECT_IS_VALUE, FACT_METHOD_RECEIVER);
			}
			var s:IrPassScratch = localScratch != null ? localScratch : (parallel() ? IrPassScratch.worker() : scratch);
			localScratch = s;
			var licm = IrLicm.worker();
			var count = licm.analyze(currentBody, flow, objects, callees, flow.holds(currentBody), floatLoadBudget);
			if (count > 0) {
				var active = mutated ? editable : null;
				if (active == null) {
					var thawed = editable ?? (editable = acquireEditable(currentBody, s));
					if (thawed != currentBody && currentBody.edited)
						licm.analyze(thawed, flow, objects, callees, false, floatLoadBudget);
					var before = thawed.edits;
					licm.applyMoves(thawed, flow);
					if (thawed.edits != before) {
						currentBody = thawed;
						mutated = true;
						licmChanged = true;
						if (licmStatsEnabled) {
							hoistedPure += licm.lastPure;
							hoistedArraySize += licm.lastArraySize;
							hoistedFieldGet += licm.lastFieldGet;
							hoistedFunctions++;
						}
					}
				} else {
					var before = active.edits;
					licm.applyMoves(active, flow);
					if (active.edits != before) {
						mutated = true;
						licmChanged = true;
						if (licmStatsEnabled) {
							hoistedPure += licm.lastPure;
							hoistedArraySize += licm.lastArraySize;
							hoistedFieldGet += licm.lastFieldGet;
							hoistedFunctions++;
						}
					}
				}
			}
			licm.releaseLargeBuffers();
		}

		// 4.25. Post-LICM GVN on functions where LICM hoisted instructions: co-located hoisted ops in
		//       preheaders now dominate each other and collapse to a single value (reusing LICM's IrBodyGraph).
		var postLicmBody = licmChanged && mutated ? editable : null;
		if (postLicmBody != null && postLicmBody.rowLimit() >= 3) {
			if (memos != null && IrGvn.mayReadObjectFacts(postLicmBody))
				IrGvn.recordObjectFacts(postLicmBody, reader, FACT_OBJECT_IS_VALUE);
			var s:IrPassScratch = localScratch != null
				? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
			localScratch = s;
			var gvn2 = IrGvn.worker();
			var count2 = gvn2.analyze(postLicmBody, flow, objects, true, callees);
			if (count2 > 0) {
				var before = postLicmBody.edits;
				gvn2.apply(postLicmBody);
				if (postLicmBody.edits != before) {
					if (gvnStatsEnabled) {
						gvnPure += gvn2.lastPure;
						gvnArraySize += gvn2.lastArraySize;
						gvnFieldGet += gvn2.lastFieldGet;
						if (!gvnChanged)
							gvnFunctions++;
					}
					gvnChanged = true;
				}
			}
			gvn2.releaseLargeBuffers();
		}

		// 4.3. A field a loop both reads and writes stays in an SSA value around it (after post-LICM GVN unified hoisted
		//      receivers such as closure capture cells; no block changes, so the shared graph holds).
		if (IrLoopFieldCarry.mayHaveCandidates(currentBody)) {
			var s:IrPassScratch = localScratch != null
				? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
			localScratch = s;
			var target = currentBody;
			var changed = IrLoopFieldCarry.run(target, flow, objects,
				() -> editable ?? (editable = acquireEditable(target, s)), callees);
			if (changed != null) {
				editable = changed;
				currentBody = changed;
				mutated = true;
			}
		}

		// 4.5. Second-chance BCE on already-mutated bodies when LICM/GVN unified array/length values.
		var bce2Body = (licmChanged || gvnChanged) && mutated ? editable : null;
		if (bce2Body != null && (bce2Body.mayContain(IrOpcode.ArrayGet) || bce2Body.mayContain(IrOpcode.ArraySet))) {
			var bce2 = IrBoundsCheckElimination.worker();
			var count2 = bce2.analyze(bce2Body, allArrayTypes, flow, callees);
			if (count2 > 0) {
				var before = bce2Body.edits;
				bce2.applyMarks(bce2Body);
				if (bce2Body.edits != before && bceStatsEnabled) {
					eliminatedLoop += bce2.lastLoop;
					eliminatedGuard += bce2.lastGuard;
					eliminatedConst += bce2.lastConst;
					eliminatedRedundant += bce2.lastRedundant;
				}
			}
		}

		// 4.6. Counted-loop bounds versioning: clone small stable counted loops with loop-invariant bounds
		//      behind a null-safe preheader guard chain, then re-run BCE to prove and mark the fast copy.
		if (!noGcOnly && currentBody.blockCount() > 1 && currentBody.mayContain(IrOpcode.Jump)
			&& (currentBody.mayContain(IrOpcode.ArrayGet) || currentBody.mayContain(IrOpcode.ArraySet))) {
			var s = flowScratch, target = currentBody;
			var versioned = IrLoopBoundsVersioning.worker().run(target, flow, allArrayTypes, callees,
				() -> editable ?? (editable = acquireEditable(target, s)));
			if (versioned != null) {
				editable = versioned;
				currentBody = versioned;
				mutated = true;
				var bce3 = IrBoundsCheckElimination.worker();
				var count3 = bce3.analyze(versioned, allArrayTypes, flow, callees);
				if (count3 > 0) {
					var before = versioned.edits;
					bce3.applyMarks(versioned);
					if (versioned.edits != before && bceStatsEnabled) {
						eliminatedLoop += bce3.lastLoop;
						eliminatedGuard += bce3.lastGuard;
						eliminatedConst += bce3.lastConst;
						eliminatedRedundant += bce3.lastRedundant;
					}
				}
			}
		}

		// 4.75. The checks library code writes as branches: folded where they cannot fail, and the null tests LICM made invariant moved
		//       before their loop. It changes blocks, so the shared graph ends here.
		if (IrProvenTraps.mayHaveCandidates(currentBody)) {
			var s = flowScratch, target = currentBody;
			var changed = IrProvenTraps.worker().run(target, flow, s,
				() -> editable ?? (editable = acquireEditable(target, s)));
			if (changed != null) {
				editable = changed;
				currentBody = changed;
				mutated = true;
			}
		}

		// 4.8. Loop scalar promotion: sink non-aliasing scalar field/capture-cell stores out of trap-free loops to their exits.
		if (IrLoopScalarPromotion.mayHaveCandidates(currentBody)) {
			var s = flowScratch, target = currentBody;
			var changed = IrLoopScalarPromotion.run(target, flow, objects,
				() -> editable ?? (editable = acquireEditable(target, s)));
			if (changed != null) {
				editable = changed;
				currentBody = changed;
				mutated = true;
			}
		}

		// 4.9. On Wasm, an allocation moves past the calls between it and its first use, so the object is not live across them.
		if (sinksAllocations && IrAllocationSinking.mayHaveCandidates(currentBody)) {
			var s = flowScratch, target = currentBody;
			var changed = IrAllocationSinking.run(target, () -> editable ?? (editable = acquireEditable(target, s)));
			if (changed != null) {
				editable = changed;
				currentBody = changed;
				mutated = true;
			}
		}

		// 4.95. Post-GVN/LICM strength reduction (folds even_i32 * 0.5 -> >> 1 and I32 identities
		//       newly exposed after GVN deduplicates expressions such as `i + j` in `eval_A`).
		var srBody = mutated ? editable : null;
		if (srBody != null && IrStrengthReduction.mayHaveBodyCandidates(srBody)) {
			if (IrStrengthReduction.runBody(srBody))
				mutated = true;
		}

		// 5. Dead pure value sweep on already-mutated bodies (cleans up pure rows exposed by SRoA/LICM/GVN).
		var deadBody = mutated ? editable : null;
		if (deadBody != null) {
			var s:IrPassScratch = localScratch != null
				? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
			localScratch = s;
			IrDeadPureValues.runBody(deadBody, s);
		}

		// 6. Post-cleanup jump threading: collapses empty jump blocks surviving inlining or exposed by
		//    SRoA/SCCP/LICM/GVN/DeadPureValues (with read-only pre-check to avoid thawing clean bodies).
		if (currentBody.blockCount() >= 3 && currentBody.mayContain(IrOpcode.Jump)) {
			var s:IrPassScratch = localScratch != null
				? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
			localScratch = s;
			var active = mutated ? editable : null;
			if (active != null) {
				var before = active.edits;
				IrJumpThreading.runBody(active, s);
				if (active.edits != before)
					mutated = true;
			} else if (IrJumpThreading.hasCandidate(currentBody, s)) {
				var thawed = editable ?? (editable = acquireEditable(currentBody, s));
				var before = thawed.edits;
				IrJumpThreading.runBody(thawed, s);
				if (thawed.edits != before) {
					currentBody = thawed;
					mutated = true;
				}
			}
		}

		// 6.5. Fold empty full/half diamonds into branchless IrOpcode.Select.
		if (currentBody.blockCount() >= 3 && currentBody.mayContain(IrOpcode.Branch)
			&& currentBody.mayContain(IrOpcode.Phi)) {
			var s:IrPassScratch = localScratch != null
				? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
			localScratch = s;
			var active = mutated ? editable : null;
			if (active != null) {
				if (IrSelectFolding.runBody(active, s) > 0) {
					IrJumpThreading.runBody(active, s);
					mutated = true;
				}
			} else if (IrSelectFolding.hasCandidate(currentBody)) {
				var thawed = editable ?? (editable = acquireEditable(currentBody, s));
				if (IrSelectFolding.runBody(thawed, s) > 0) {
					IrJumpThreading.runBody(thawed, s);
					currentBody = thawed;
					mutated = true;
				}
			}
		}

		if (localScratch != null)
			localScratch.releaseLargeBuffers();
		var published = mutated ? editable : null;
		if (published == null) {
			IrBodyEdit.discardBody(originalBody, originalFrozen, editable);
			return fn;
		}
		var outBody = memos == null
			? IrBodyEdit.publishBody(originalBody, originalFrozen, published, false) : published;
		return IrFunction.ofOwnedBody(outBody, fn);
	}

	/**
	 * Whether the structure access at `row` of `body` folds to a field access when its object is exactly a record
	 * (`IrStructureAccess.isExact`): when the record stores the field as one slot of the access's own type
	 * (`structureFieldCode`). The storage is read as the stage's fact, which a parallel worker only records, and computed here.
	 */
	function foldsStructureAccess(body:IrBody, row:Int, reader:IrFactReader):Bool {
		var shape = IrStructureDemotion.shape(body, row), field = IrStructureAccess.fieldName(body, row);
		reader.read(FACT_STRUCTURE_FIELD, shape + "\u0001" + field);
		var type = body.opcode(row) == IrOpcode.StructureSet
			? body.valueTypeId(body.operand(row, 1)) : body.valueTypeId(body.output(row));
		return structureFieldCode(shape, field) == type + 1;
	}

	/** Whether an access of `body` folds (`foldsStructureAccess`) on a record a row of `body` makes. */
	function hasFoldableStructureAccess(body:IrBody, reader:IrFactReader):Bool {
		var exact = IrExactValues.worker().reset(body), found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && !found) {
				found = IrStructureDemotion.isAccess(body.opcode(row))
					&& IrStructureAccess.isExact(exact, body.operand(row, 0), IrStructureDemotion.shape(body, row))
					&& foldsStructureAccess(body, row, reader);
				row = body.nextRow(row);
			}
		}
		exact.release();
		return found;
	}

	/**
	 * How the record of `shape` stores `field`: one more than the id of the type it declares the field as when it stores it as one
	 * slot of that type (`IrStructureAccess.plainFieldType`), else 0. An access folds only when its own type is that one.
	 */
	function structureFieldCode(shape:String, field:String):Int {
		var type = IrStructureAccess.plainFieldType(objects, shape, field);
		return type == null ? 0 : IrTypeIds.id(type) + 1;
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("Post-inline cleanup asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (sroaStatsEnabled) {
			var total = eliminatedObjects + eliminatedEnums + eliminatedArrays;
			ErrorStream.write('IR_ESCAPE_SROA objects=$eliminatedObjects enums=$eliminatedEnums arrays=$eliminatedArrays total=$total functions=$eliminatedSroaFunctions\n');
		}
		if (sccpStatsEnabled) {
			ErrorStream.write('IR_SCCP values=$sccpFoldedValues branches=$sccpFoldedBranches blocks=$sccpRemovedBlocks functions=$sccpFunctions\n');
		}
		if (bceStatsEnabled) {
			var total = eliminatedLoop + eliminatedGuard + eliminatedConst + eliminatedRedundant;
			ErrorStream.write('IR_BCE total=$total loop=$eliminatedLoop guard=$eliminatedGuard const=$eliminatedConst redundant=$eliminatedRedundant functions=$eliminatedBceFunctions\n');
		}
		if (licmStatsEnabled) {
			var total = hoistedPure + hoistedArraySize + hoistedFieldGet;
			ErrorStream.write('IR_LICM total=$total pure=$hoistedPure array_size=$hoistedArraySize field_get=$hoistedFieldGet functions=$hoistedFunctions\n');
		}
		if (gvnStatsEnabled) {
			var total = gvnPure + gvnArraySize + gvnFieldGet;
			ErrorStream.write('IR_GVN total=$total pure=$gvnPure array_size=$gvnArraySize field_get=$gvnFieldGet functions=$gvnFunctions\n');
		}
		return functions;
	}
}
