package compiler.ir.passes.cleanup;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.loops.IrLicm;
import compiler.ir.passes.scalars.IrEscapeSroa;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Fused post-inliner per-function IR optimization stage combining:
 * 1. `IrEscapeSroa` (intra-procedural escape analysis + SRoA),
 * 2. `IrBoundsCheckElimination` (sound array bounds-check elimination),
 * 3. `IrLicm` (sound loop-invariant code motion), and
 * 4. `IrGvn` (sound dominator-tree global value numbering).
 *
 * Running all four under a single `IrFunctionStages.programStage` boundary means `IrStageMemos`
 * freezes and retains at most one output `IrBody` per function (instead of four), and a function
 * is thawed lazily at most once—only when the first pass that actually needs to mutate it runs.
 * Subsequent passes mutate that same thawed `IrBody` in place.
 */
@:nullSafety(Strict)
class IrPostInlineCleanup extends IrFunctionPass {
	public static inline final STAGE = "post-inline-cleanup";

	static inline final FACT_OBJECT_LAYOUT = 0;
	static inline final FACT_OBJECT_IS_VALUE = 1;
	static inline final FACT_METHOD_RECEIVER = 2;

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var objects = context.scalarObjects;
		if (objects == null)
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var preserveBindings = context.developmentMetadata || context.livePatching;
		var allArrayTypes = context.profile.kind == Wasm;
		var sroaStats = envFlagEnabled("HAXEON_IR_ESCAPE_SROA_STATS");
		var bceStats = envFlagEnabled("HAXEON_IR_BCE_STATS");
		var licmStats = envFlagEnabled("HAXEON_IR_LICM_STATS");
		var gvnStats = envFlagEnabled("HAXEON_IR_GVN_STATS");
		return new IrPostInlineCleanup(objects, context.passScratch, context.stageMemos, true,
			preserveBindings, allArrayTypes, sroaStats, bceStats, licmStats, gvnStats, program);
	}

	static inline function envFlagEnabled(name:String):Bool {
		var value = Sys.getEnv(name);
		return value != null && value.length > 0 && value != "0";
	}

	final objects:IrObjectTable;
	final layoutSignatures:Map<String, String> = [];
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final parallelTransform:Bool;
	final preserveBindings:Bool;
	final allArrayTypes:Bool;
	final sroaStatsEnabled:Bool;
	final bceStatsEnabled:Bool;
	final licmStatsEnabled:Bool;
	final gvnStatsEnabled:Bool;
	final program:Null<IrProgram>;

	var soleBodies:Null<haxe.ds.ObjectMap<IrBody, Bool>> = null;
	var eliminatedObjects = 0;
	var eliminatedEnums = 0;
	var eliminatedArrays = 0;
	var eliminatedSroaFunctions = 0;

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
			sroaStatsEnabled:Bool = false, bceStatsEnabled:Bool = false, licmStatsEnabled:Bool = false,
			gvnStatsEnabled:Bool = false, ?program:IrProgram) {
		this.objects = objects;
		this.scratch = scratch;
		this.memos = memos;
		this.parallelTransform = parallelTransform;
		this.preserveBindings = preserveBindings;
		this.allArrayTypes = allArrayTypes;
		this.sroaStatsEnabled = sroaStatsEnabled;
		this.bceStatsEnabled = bceStatsEnabled;
		this.licmStatsEnabled = licmStatsEnabled;
		this.gvnStatsEnabled = gvnStatsEnabled;
		this.program = program;
	}

	override public function parallel():Bool
		return parallelTransform && !sroaStatsEnabled && !bceStatsEnabled && !licmStatsEnabled && !gvnStatsEnabled;

	override public function parallelMemoized():Bool
		return parallel();

	override public function readsFactValues():Bool
		return false;

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return memos == null;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		if (memos == null)
			soleBodies = IrFunction.soleBodies(functions);
	}

	inline function acquireEditable(body:IrBody, s:IrPassScratch):IrBody {
		var sole = soleBodies;
		if (sole != null && sole.get(body) == true) {
			var claimed = body.claim();
			if (claimed != null)
				return claimed;
		}
		return body.forEditing(s.bodyBuilder);
	}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var p = program;
		return p != null && stage.sameObjects(p.objects);
	}

	override public function fact(kind:Int, key:String):Int {
		return switch kind {
			case FACT_OBJECT_LAYOUT:
				var stageMemos = memos;
				if (stageMemos == null)
					0;
				else
					stageMemos.stageFacts.intern(IrEscapeSroa.objectLayoutSignatureCached(key, objects,
						layoutSignatures, 0));
			case FACT_OBJECT_IS_VALUE:
				IrLicm.evalObjectIsValue(objects, key);
			case FACT_METHOD_RECEIVER:
				IrLicm.evalMethodReceiver(objects, key);
			default:
				0;
		};
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var maySroa = IrEscapeSroa.mayHaveCandidates(fn);
		var mayBce = IrBoundsCheckElimination.mayHaveCandidates(fn);
		var mayLicm = fn.mayContain(IrOpcode.Jump);
		var mayGvn = IrGvn.mayHaveCandidates(fn);
		if (!maySroa && !mayBce && !mayLicm && !mayGvn)
			return fn;

		var currentBody = fn.encodedBody();
		var edited:Null<IrBody> = null;
		var mutated = false;
		var localScratch:Null<IrPassScratch> = null;

		// 1. Escape analysis + SRoA.
		if (maySroa) {
			if (memos != null && (fn.mayContain(IrOpcode.NewObject) || IrEscapeSroa.mayHaveArrayCandidate(fn)))
				IrEscapeSroa.recordObjectFacts(currentBody, reader, FACT_OBJECT_LAYOUT);
			var sroa = IrEscapeSroa.worker();
			if (sroa.hasEliminableCandidate(currentBody, objects, preserveBindings)) {
				var s = parallel() ? IrPassScratch.worker() : scratch;
				localScratch = s;
				var thawed = acquireEditable(currentBody, s);
				var before = thawed.edits;
				var eliminated = sroa.runOn(thawed, objects, preserveBindings);
				if (eliminated > 0 && thawed.edits != before) {
					edited = thawed;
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

		// 2. Bounds-check elimination (runs on the same thawed body if SRoA already edited it).
		if (currentBody.mayContain(IrOpcode.ArrayGet) || currentBody.mayContain(IrOpcode.ArraySet)) {
			var bce = IrBoundsCheckElimination.worker();
			var count = bce.analyze(currentBody, allArrayTypes);
			if (count > 0) {
				if (edited == null) {
					var s:IrPassScratch = localScratch != null
						? localScratch : (parallel() ? IrPassScratch.worker() : scratch);
					localScratch = s;
					var thawed = acquireEditable(currentBody, s);
					if (thawed != currentBody && currentBody.edited)
						bce.analyze(thawed, allArrayTypes);
					var before = thawed.edits;
					bce.applyMarks(thawed);
					if (thawed.edits != before) {
						edited = thawed;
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
					var before = edited.edits;
					bce.applyMarks(edited);
					if (edited.edits != before) {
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

		// 3. Loop-invariant code motion (sees BCE's UNCHECKED_AUX marks on the same thawed body).
		var graphReady = false;
		var recordedFieldFacts = false;
		if (currentBody.blockCount() > 1 && currentBody.mayContain(IrOpcode.Jump)) {
			if (memos != null && currentBody.mayContain(IrOpcode.FieldGet)) {
				IrLicm.recordObjectFacts(currentBody, reader, FACT_OBJECT_IS_VALUE, FACT_METHOD_RECEIVER);
				recordedFieldFacts = true;
			}
			var s:IrPassScratch = localScratch != null ? localScratch : (parallel() ? IrPassScratch.worker() : scratch);
			localScratch = s;
			var licm = IrLicm.worker();
			var count = licm.analyze(currentBody, s.bodyGraph, objects);
			graphReady = true;
			if (count > 0) {
				if (edited == null) {
					var thawed = acquireEditable(currentBody, s);
					if (thawed != currentBody && currentBody.edited)
						licm.analyze(thawed, s.bodyGraph, objects);
					var before = thawed.edits;
					licm.applyMoves(thawed, s.bodyGraph);
					if (thawed.edits != before) {
						edited = thawed;
						currentBody = thawed;
						mutated = true;
						if (licmStatsEnabled) {
							hoistedPure += licm.lastPure;
							hoistedArraySize += licm.lastArraySize;
							hoistedFieldGet += licm.lastFieldGet;
							hoistedFunctions++;
						}
					}
				} else {
					var before = edited.edits;
					licm.applyMoves(edited, s.bodyGraph);
					if (edited.edits != before) {
						mutated = true;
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

		// 4. Dominator-tree GVN (reuses the same thawed body and IrBodyGraph when available).
		if (currentBody.rowLimit() >= 3) {
			if (!recordedFieldFacts && memos != null && currentBody.mayContain(IrOpcode.FieldGet))
				IrGvn.recordObjectFacts(currentBody, reader, FACT_OBJECT_IS_VALUE);
			var s:IrPassScratch = localScratch != null
				? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
			localScratch = s;
			var gvn = IrGvn.worker();
			var count = gvn.analyze(currentBody, s.bodyGraph, objects, graphReady);
			if (count > 0) {
				if (edited == null) {
					var thawed = acquireEditable(currentBody, s);
					if (thawed != currentBody && currentBody.edited)
						gvn.analyze(thawed, s.bodyGraph, objects, false);
					var before = thawed.edits;
					gvn.apply(thawed);
					if (thawed.edits != before) {
						edited = thawed;
						currentBody = thawed;
						mutated = true;
						if (gvnStatsEnabled) {
							gvnPure += gvn.lastPure;
							gvnArraySize += gvn.lastArraySize;
							gvnFieldGet += gvn.lastFieldGet;
							gvnFunctions++;
						}
					}
				} else {
					var before = edited.edits;
					gvn.apply(edited);
					if (edited.edits != before) {
						mutated = true;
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

		// 5. Dead pure value sweep on already-mutated bodies (cleans up pure rows exposed by SRoA/LICM/GVN).
		if (mutated && edited != null) {
			var s:IrPassScratch = localScratch != null
				? localScratch : (parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch);
			localScratch = s;
			IrDeadPureValues.runBody(edited, s);
		}

		if (localScratch != null)
			localScratch.releaseLargeBuffers();
		if (!mutated || edited == null)
			return fn;
		if (memos == null)
			edited.freeze(false);
		return IrFunction.ofOwnedBody(edited);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("Post-inline cleanup asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (sroaStatsEnabled) {
			var total = eliminatedObjects + eliminatedEnums + eliminatedArrays;
			Sys.stderr()
				.writeString('IR_ESCAPE_SROA objects=$eliminatedObjects enums=$eliminatedEnums arrays=$eliminatedArrays total=$total functions=$eliminatedSroaFunctions\n');
		}
		if (bceStatsEnabled) {
			var total = eliminatedLoop + eliminatedGuard + eliminatedConst + eliminatedRedundant;
			Sys.stderr()
				.writeString('IR_BCE total=$total loop=$eliminatedLoop guard=$eliminatedGuard const=$eliminatedConst redundant=$eliminatedRedundant functions=$eliminatedBceFunctions\n');
		}
		if (licmStatsEnabled) {
			var total = hoistedPure + hoistedArraySize + hoistedFieldGet;
			Sys.stderr()
				.writeString('IR_LICM total=$total pure=$hoistedPure array_size=$hoistedArraySize field_get=$hoistedFieldGet functions=$hoistedFunctions\n');
		}
		if (gvnStatsEnabled) {
			var total = gvnPure + gvnArraySize + gvnFieldGet;
			Sys.stderr()
				.writeString('IR_GVN total=$total pure=$gvnPure array_size=$gvnArraySize field_get=$gvnFieldGet functions=$gvnFunctions\n');
		}
		return functions;
	}
}
