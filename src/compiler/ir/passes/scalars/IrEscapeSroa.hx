package compiler.ir.passes.scalars;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFieldStorage;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.TypeKey;
import compiler.ir.analysis.IrExactValues;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Intra-procedural escape analysis and scalar replacement of aggregates (SRoA) for heap allocations (`NewObject`,
 * `MakeEnum`, and fixed-size `__array_alloc_*`). Runs after `IrInliner` so freshly allocated objects, enums, and
 * fixed-size arrays whose constructors, helpers, or pattern matches were inlined are promoted to SSA scalars and their
 * heap allocations eliminated.
 *
 * Escape analysis runs in O(instructions) linear time per function using value-indexed tables, avoiding body copies
 * when there are no candidates for scalar replacement or conditional allocation.
 * In release builds without handlers, an otherwise escaping object may be allocated in a single-entry branch
 * arm. Its initializer expressions stay in place. At an immediate join, merge the original scalar values with
 * field loads after publication so mutations remain visible. Repeating this step sinks the object through
 * nested branches. Each step moves an allocation without eliminating it.
 *
 * Soundness rules:
 * - An allocation escapes if it is referenced by a debug binding (when `preserveBindings` is true, i.e. development or
 *   live-patching builds; in release builds, bindings to eliminated allocations are pruned cleanly), terminator
 *   (`Return`, `Throw`, `Rethrow`, `Branch`, `Switch`), `Phi` (except a null-check-only `Phi` whose inputs are all
 *   provably non-null fresh allocations or `ConstNull` and whose only uses are `Equal(..., ConstNull)`), call (except
 *   an unused `$receiver:check` on a non-null `NewObject` or fresh array, or single-block fixed-count `__array_push_*`
 *   on a fixed-size array), store into another object, array, global, closure, enum, cast (except transparent `Upcast`
 *   and same-class `ExactCast` on `NewObject`), reference identity comparison (`Equal` against anything other than
 *   `ConstNull`), or any unrecognized opcode.
 * - Fresh `NewObject`, `MakeEnum`, and `__array_alloc_*` allocations are provably non-null, so `Equal(alloc, ConstNull)`
 *   and `Equal(ConstNull, alloc)` are non-escaping and folded to `ConstBool(false)`.
 * - For `NewObject`, all uses (including through transparent `Upcast` and same-class `ExactCast` aliases) must be
 *   `FieldGet` or `FieldSet` (as receiver, never as stored value) of known fields (including inherited fields) with
 *   scalar or nullable/reference storage, plus optional `$receiver:check` and `Equal(..., ConstNull)`. In functions
 *   with exception handlers, multi-block objects must finish initialization in their own block before any trap entry;
 *   otherwise full SSA construction (iterated dominance frontier phis + dominator-tree renaming) handles multi-block
 *   regions.
 * - For `MakeEnum`, enum payloads are immutable after construction, so all non-escaping `EnumIndex`, matching
 *   `EnumField`, and `Equal(..., ConstNull)` uses are forwarded directly across any CFG without phis. A `MakeEnum`
 *   that flows into `Phi`s is replaced once its whole phi web is: connected phis (loops included) whose inputs are all
 *   such allocations or each other and whose uses only read the tag or payload or compare with `ConstNull` split into
 *   scalar tag and payload phis (`findEnumPhiWebs`).
 * - For fixed-size `__array_alloc_*` with constant nonnegative length, all uses must be `ArraySize`, `ArrayGet`,
 *   or `ArraySet` (as receiver, never stored into itself or another container) at in-bounds constant integer indices
 *   `0 <= idx < len` (plus optional unused `$receiver:check` and `Equal(..., ConstNull)`). In a single block, fixed
 *   counts of `__array_push_*` are tracked in order. Only distinct read indices need SSA slots (at most eight). Single-block
 *   and multi-block SSA (without handlers) are supported, with narrow integer and `F32` store normalization matching
 *   array element storage.
 * - A `NewObject` that flows into `Phi`s is replaced once its web is (`findObjectPhiWebs`): phis that are a non-null
 *   object of exactly one class (`IrExactValues`, loops included), whose other inputs are allocations used only in their
 *   own block, and which are read only for fields, by unused `$receiver:check`s or by compares with `ConstNull`. Nothing
 *   writes through the web, so a phi per read field of the allocations' final fields stands for it.
 * - Runs to a fixpoint per function so eliminating an outer aggregate or null-check `Phi` unlocks nested non-escaping
 *   allocations.
 */
@:allow(compiler.ir.passes.scalars.IrBodyEscapeSroa)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrEscapeSroa extends IrFunctionPass {
	public static inline final STAGE = "escape-sroa";

	/** Dense array budget, also used by the inliner before the read indices are known. */
	public static inline final MAX_ARRAY_LEN = 8;

	static inline final OBJECT_LAYOUT = 0;

	@:processWide("per-thread IrBodyEscapeSroa scratch for parallel IR stages")
	static final threadWorker = new sys.thread.Tls<IrBodyEscapeSroa>();

	static function worker():IrBodyEscapeSroa {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrBodyEscapeSroa();
			threadWorker.value = current;
		}
		return current;
	}

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var objects = context.scalarObjects;
		if (objects == null)
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var stats = Sys.getEnv("HAXEON_IR_ESCAPE_SROA_STATS");
		var statsEnabled = stats != null && stats.length > 0 && stats != "0";
		var preserveBindings = context.developmentMetadata || context.livePatching;
		return new IrEscapeSroa(objects, context.passScratch, context.stageMemos, context.stageMemos == null,
			statsEnabled, preserveBindings);
	}

	/**
	 * Runs escape analysis + SRoA on `body` in place. Returns the total number of eliminated allocations
	 * (`NewObject` + `MakeEnum` + fixed-size `__array_alloc_*`). Sinking changes `body.edits` without increasing this count.
	 */
	public static function runBody(body:IrBody, objects:IrObjectTable, scratch:IrPassScratch,
			preserveBindings:Bool = true):Int {
		var engine = worker();
		return engine.runOn(body, objects, preserveBindings);
	}

	static inline function mayHaveCandidates(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.NewObject) || fn.mayContain(IrOpcode.MakeEnum) || mayHaveArrayCandidate(fn);

	/**
	 * Whether the rewrite of `fn` may read the object table (`recordObjectFacts`): object layouts, array element objects,
	 * and the object payloads of enum phi webs.
	 */
	static inline function readsObjectLayouts(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.NewObject) || mayHaveArrayCandidate(fn) || mayHaveEnumWeb(fn);

	static inline function mayHaveEnumWeb(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.MakeEnum) && fn.mayContain(IrOpcode.Phi) && fn.mayContain(IrOpcode.EnumField);

	static inline function mayHaveArrayCandidate(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.Call) && fn.mayContain(IrOpcode.ConstInt)
			&& (fn.mayContain(IrOpcode.ArrayGet) || fn.mayContain(IrOpcode.ArraySet)
			|| fn.mayContain(IrOpcode.ArraySize));

	/**
	 * Returns `fn` unchanged without copying its body when no allocation can be eliminated or moved.
	 */
	public static function rewriteBody(fn:IrFunction, objects:IrObjectTable, scratch:IrPassScratch,
			preserveBindings:Bool = true):IrFunction {
		if (!mayHaveCandidates(fn))
			return fn;
		var body = fn.encodedBody();
		var engine = worker();
		if (!engine.hasEliminableCandidate(body, objects, preserveBindings))
			return fn;
		var edited = body.forEditing(scratch.bodyBuilder), before = edited.edits;
		engine.runOn(edited, objects, preserveBindings);
		if (edited.edits == before)
			return fn;
		return IrFunction.ofOwnedBody(edited, fn);
	}

	final objects:IrObjectTable;
	final layoutSignatures:Map<String, String> = [];
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final parallelTransform:Bool;
	final statsEnabled:Bool;
	final preserveBindings:Bool;
	var eliminatedObjects = 0;
	var eliminatedEnums = 0;
	var eliminatedArrays = 0;
	var eliminatedFunctions = 0;

	public function new(objects:IrObjectTable, scratch:IrPassScratch, memos:Null<IrStageMemos> = null,
			parallelTransform:Bool = false, statsEnabled:Bool = false, preserveBindings:Bool = true) {
		this.objects = objects;
		this.scratch = scratch;
		this.memos = memos;
		this.parallelTransform = parallelTransform;
		this.statsEnabled = statsEnabled;
		this.preserveBindings = preserveBindings;
	}

	override public function parallel():Bool
		return parallelTransform && !statsEnabled;

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function fact(kind:Int, key:String):Int {
		var stageMemos = memos;
		if (stageMemos == null)
			return 0;
		return stageMemos.stageFacts.intern(objectLayoutSignatureCached(key, objects, layoutSignatures, 0));
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (!mayHaveCandidates(fn))
			return fn;
		var body = fn.encodedBody();
		if (memos != null && readsObjectLayouts(fn))
			recordObjectFacts(body, reader);
		var engine = worker();
		if (!engine.hasEliminableCandidate(body, objects, preserveBindings))
			return fn;
		var localScratch = parallel() ? IrPassScratch.worker() : scratch;
		var edited = body.forEditing(localScratch.bodyBuilder), before = edited.edits;
		engine.runOn(edited, objects, preserveBindings);
		if (edited.edits == before)
			return fn;
		if (statsEnabled) {
			eliminatedObjects += engine.lastEliminatedObjects;
			eliminatedEnums += engine.lastEliminatedEnums;
			eliminatedArrays += engine.lastEliminatedArrays;
			eliminatedFunctions++;
		}
		return IrFunction.ofOwnedBody(edited, fn);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("Escape SRoA asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (statsEnabled) {
			var total = eliminatedObjects + eliminatedEnums + eliminatedArrays;
			Sys.stderr()
				.writeString('IR_ESCAPE_SROA objects=$eliminatedObjects enums=$eliminatedEnums arrays=$eliminatedArrays total=$total functions=$eliminatedFunctions\n');
		}
		return functions;
	}

	static function recordObjectFacts(body:IrBody, reader:IrFactReader, factKind:Int = OBJECT_LAYOUT):Void {
		var seen:Map<String, Bool> = [];
		var enumWebs = body.mayContain(IrOpcode.MakeEnum) && body.mayContain(IrOpcode.Phi);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.NewObject) {
					var name = objectTypeName(body.valueType(body.output(row)));
					if (name != null && !seen.exists(name)) {
						seen.set(name, true);
						reader.read(factKind, name);
					}
				} else if (opcode == IrOpcode.Call && body.output(row).exists() && body.operandCount(row) >= 1
					&& IrReceiverCheck.allocatesArray(body.symbol(row).name)) {
					switch body.valueType(body.output(row)) {
						case Array(Obj(nameSym)) if (!seen.exists(nameSym.name())): var name = nameSym.name();
							seen.set(name, true);
							reader.read(factKind, name);
						default:
					}
				} else if (opcode == IrOpcode.EnumField && enumWebs) {
					// An enum web's payload slot of an object type needs its zero value (`supportedFieldType`).
					switch body.valueType(body.output(row)) {
						case Obj(nameSym) if (!seen.exists(nameSym.name())): var name = nameSym.name();
							seen.set(name, true);
							reader.read(factKind, name);
						default:
					}
				}
				row = body.nextRow(row);
			}
		}
	}

	static function objectLayoutSignatureCached(name:String, objects:IrObjectTable, cache:Map<String, String>,
			depth:Int):String {
		if (depth >= 64)
			return "";
		var cached = cache.get(name);
		if (cached != null)
			return cached;
		var current = objects.get(name);
		if (current == null)
			return "";
		var buf = new StringBuf();
		buf.add(current.name);
		buf.add(current.isValue ? ":V" : ":R");
		for (field in current.fields) {
			buf.add(";");
			buf.add(field.name);
			buf.add("=");
			buf.add(TypeKey.of(field.type).toString());
			var native = IrFieldStorage.scalar(field.type, field.nativeLayout);
			if (native != null) {
				buf.add(":");
				buf.add(native.size);
				buf.add(native.signed ? "s" : "u");
			}
			var held = IrTypeTools.valueType(field.type);
			switch held {
				case Obj(nestedNameSym): var nestedName = nestedNameSym.name();
					var nested = objects.get(nestedName);
					buf.add(nested == null || nested.isValue ? ":val" : ":ref");
				default:
			}
		}
		var baseName = current.base;
		if (baseName != null) {
			var base = objects.get(baseName);
			if (base == null) {
				buf.add(";missing:");
				buf.add(baseName);
			} else if (depth + 1 < 64) {
				var baseSig = objectLayoutSignatureCached(baseName, objects, cache, depth + 1);
				if (baseSig.length > 0) {
					buf.add(";");
					buf.add(baseSig);
				}
			}
		}
		var result = buf.toString();
		cache.set(name, result);
		return result;
	}

	static function objectLayoutSignature(name:String, objects:IrObjectTable):String {
		var parts:Array<String> = [];
		var current = objects.get(name), depth = 0;
		while (current != null && depth < 64) {
			parts.push(current.name + ":" + (current.isValue ? "V" : "R"));
			for (field in current.fields) {
				var native = IrFieldStorage.scalar(field.type, field.nativeLayout);
				var nativeTag = native == null ? "" : (":" + native.size + (native.signed ? "s" : "u"));
				var held = IrTypeTools.valueType(field.type);
				var valueTag = switch held {
					case Obj(nestedNameSym): var nestedName = nestedNameSym.name();
						var nested = objects.get(nestedName);
						nested == null || nested.isValue ? ":val" : ":ref";
					default: "";
				};
				parts.push(field.name + "=" + TypeKey.of(field.type).toString() + nativeTag + valueTag);
			}
			var baseName = current.base;
			if (baseName == null)
				break;
			var base = objects.get(baseName);
			if (base == null) {
				parts.push("missing:" + baseName);
				break;
			}
			current = base;
			depth++;
		}
		return parts.join(";");
	}

	static inline function objectTypeName(type:IrType):Null<String>
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: null;
		};
}

/**
 * Per-body escape analysis and scalar replacement engine, reused across functions per thread.
 * Escape classification is O(instructions) per round via value-indexed tables.
 */
@:allow(compiler.ir.passes.scalars.IrEscapeSroa)
@:allow(compiler.ir.passes.scalars.IrFreshArgumentClones)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrBodyEscapeSroa {
	static inline final KIND_OBJECT = 0;
	static inline final KIND_ENUM = 1;
	static inline final KIND_ARRAY = 2;

	static inline final STATE_ESCAPED = -1;
	static inline final STATE_SINGLE = 1;
	static inline final STATE_MULTI = 2;

	var body:Null<IrBody> = null;
	var objects:Null<IrObjectTable> = null;
	var preserveBindings = true;
	final graph = new IrBodyGraph();
	var graphReady = false;
	var hasHandlers = false;

	/** Counts from the most recent `runOn` call. */
	var lastEliminatedObjects = 0;

	var lastEliminatedEnums = 0;
	var lastEliminatedArrays = 0;

	/** Candidate allocations discovered in the current round. */
	final candValues:Array<Int> = [];

	final candBlocks:Array<Int> = [];
	final candRows:Array<Int> = [];
	final candKinds:Array<Int> = [];
	final candStates:Array<Int> = [];
	final candUses:Array<Int> = [];
	var maySink = false;
	var sinkBudget = 0;
	final candSeenDef:Array<Bool> = [];
	final candHasReceiverCheck:Array<Bool> = [];
	final candHasCastAlias:Array<Bool> = [];
	final candHasArrayPush:Array<Bool> = [];
	final candEnumTags:Array<Int> = [];
	final candArrayLens:Array<Int> = [];
	final candFinalArrayLens:Array<Int> = [];
	final candTypes:Array<String> = [];

	/** O(1) lookup from value id -> candidate index in the current round (guarded by `candStamp`). */
	final candValueStamps:Array<Int> = [];

	final candIndexByValue:Array<Int> = [];
	var candStamp = 1;

	/** Per-thread cache from call symbol id -> 0 (unknown), 1 (other), 2 (`__array_alloc_*`), 3 (`__array_push_*`). */
	final callAllocCache:Array<Int> = [];

	/** Scratch for local `Phi` scalarization (null-check-only and read-only object phis). */
	final nullPhiRows:Array<Int> = [];

	final nullPhiBlocks:Array<Int> = [];
	final nullPhiValues:Array<Int> = [];
	final nullPhiValid:Array<Bool> = [];
	final nullPhiHasNull:Array<Bool> = [];
	final nullPhiHasFieldGet:Array<Bool> = [];
	final nullPhiHasCheck:Array<Bool> = [];
	final nullPhiHasEqualNull:Array<Bool> = [];
	final nullPhiObjType:Array<String> = [];

	/**
	 * Object phi webs (`findObjectPhiWebs`): the body's non-null phis of exactly one class (`IrExactValues`), the web each
	 * belongs to, and per web its class and whether it is folded.
	 */
	final objPhiRows:Array<Int> = [];

	final objPhiBlocks:Array<Int> = [];
	final objPhiValues:Array<Int> = [];
	final objPhiWebs:Array<Int> = [];

	/** A member's index among the members of its web while the web is folded. */
	final objPhiSlots:Array<Int> = [];

	final objWebTypes:Array<String> = [];
	final objWebValid:Array<Bool> = [];

	/**
	 * The facts the webs were found with, held until they are folded, and by the phi slot of each phi they met
	 * (`IrExactValues.phiSlot`): the member it is, and, for a web's root, the web.
	 */
	var objExact:Null<IrExactValues> = null;

	final objMemberOfSlot:Array<Int> = [];
	final objWebOfSlot:Array<Int> = [];

	/** Whether an object candidate of the current round is an input of a phi (`analyzeAllCandidates`). */
	var objectFeedsPhi = false;

	/** While a web is folded: the field phis (`slot * fields + field`) and each input allocation's final fields. */
	final objFieldPhis:Array<Int> = [];

	final objLeafDone:Array<Bool> = [];
	final objLeafValues:Array<Int> = [];

	/** Value ids used anywhere in the body (computed lazily only if a surviving candidate has `$receiver:check`). */
	final usedValues = new IrValueMarks();

	var usedValuesReady = false;

	/** Flattened fields (including inherited) of the current `NewObject` candidate. */
	final fields:Array<IrObjectField> = [];

	final fieldSymbols:Array<Int> = [];
	final fieldRead:Array<Bool> = [];

	// Keep allocation arithmetic within signed byte sizes even for eight-byte elements and growth headroom.
	static inline final MAX_SAFE_LENGTH = 0x07ffffff;

	// Rebuilt by verification immediately before each rewrite. Slot numbers are independent of array length.
	final readIndices:Array<Int> = [];

	static function trackRead(readIndices:Array<Int>, index:Int):Bool {
		if (readIndices.indexOf(index) >= 0)
			return true;
		if (readIndices.length >= IrEscapeSroa.MAX_ARRAY_LEN)
			return false;
		readIndices.push(index);
		return true;
	}

	final currentVal:Array<Int> = [];
	final zeros:Array<Int> = [];

	/** Multi-block SSA tables (populated lazily when a `NewObject` spans multiple blocks). */
	final frontierHead:Array<Int> = [];

	final frontierTail:Array<Int> = [];
	final frontierNext:Array<Int> = [];
	final frontierTargets:Array<Int> = [];
	final childStart:Array<Int> = [];
	final childCount:Array<Int> = [];
	final childList:Array<Int> = [];
	final writerFields:Array<Int> = [];
	final writerBlocks:Array<Int> = [];
	final phiBlocks:Array<Int> = [];
	final phiFields:Array<Int> = [];
	final phiValues:Array<Int> = [];
	final phiInputs:Array<Int> = [];
	final phisAt:Array<Null<Map<String, Int>>> = [];
	final state:Array<Int> = [];
	final defined:Array<Int> = [];
	final placed:Array<Int> = [];
	var stamp = 0;
	final work:Array<Int> = [];
	final workParents:Array<Int> = [];

	/** Anchor for zero-default constants emitted where the allocation was. */
	var zeroBlock = -1;

	var zeroAnchor = -1;

	/** Temporary list of (block, row) pairs for enum uses during `replaceEnum`. */
	final enumUseBlocks:Array<Int> = [];

	final enumUseRows:Array<Int> = [];

	/** Per-candidate: an enum whose only uses besides direct reads are `Phi` inputs (`findEnumPhiWebs`). */
	final candPhiBound:Array<Bool> = [];

	/** Enum phi webs (`findEnumPhiWebs`): the body's `Phi` rows, a union-find over them, and per-web facts by root. */
	final webPhiRows:Array<Int> = [];

	final webPhiBlocks:Array<Int> = [];
	final webPhiValues:Array<Int> = [];
	final webParent:Array<Int> = [];
	final webInvalid:Array<Bool> = [];
	final webOpen:Array<Bool> = [];
	final webHasCand:Array<Bool> = [];
	final webNeedsTag:Array<Bool> = [];
	final webNeedsFalse:Array<Bool> = [];

	/** Value id -> index in `webPhiRows` (guarded by `webValueStamps == candStamp`). */
	final webValueStamps:Array<Int> = [];

	final webPhiOfValue:Array<Int> = [];

	/** Candidate index -> first web phi it flows into, or -1. */
	final candWebPhi:Array<Int> = [];

	/** Payload slots read through web phis: (root, constructor, field) with the type it is read as. */
	final slotRoots:Array<Int> = [];

	final slotTags:Array<Int> = [];
	final slotFields:Array<Int> = [];
	final slotTypeIds:Array<Int> = [];
	final slotTypes:Array<IrType> = [];

	/** Scalar phi values of the web being folded: `webSlotValues[member * slotsPerPhi + slot]`. */
	final webSlotValues:Array<Int> = [];

	final webMembers:Array<Int> = [];

	/** Web phi -> its index in `webMembers` while its web is folded. */
	final webMemberOf:Array<Int> = [];

	final webSlots:Array<Int> = [];
	final webInputs:Array<Int> = [];

	/** Entry-block constants shared by the webs folded in one round: tags, zero values by type id, and `false`. */
	final webTagKeys:Array<Int> = [];

	final webTagValues:Array<Int> = [];
	final webZeroTypeIds:Array<Int> = [];
	final webZeroValues:Array<Int> = [];
	var webFalse = -1;
	var analyzedBody:Null<IrBody> = null;
	var analyzedSurvivors = -1;

	public function new() {}

	inline function requireBody():IrBody {
		var current = body;
		if (current == null)
			throw new InternalError("Escape SRoA has no body to run on");
		return current;
	}

	function requireObjects():IrObjectTable {
		var current = objects;
		if (current == null)
			throw new InternalError("Escape SRoA has no object table");
		return current;
	}

	inline function lookupCandidate(value:Int):Int
		return value < candValueStamps.length && candValueStamps[value] == candStamp ? candIndexByValue[value] : -1;

	function resetCandidateMap(valueLimit:Int):Void {
		candStamp++;
		if (candStamp == 0x3FFFFFFF) {
			for (index in 0...candValueStamps.length)
				candValueStamps[index] = 0;
			candStamp = 1;
		}
		if (candValueStamps.length < valueLimit) {
			var from = candValueStamps.length;
			candValueStamps.resize(valueLimit);
			candIndexByValue.resize(valueLimit);
			for (index in from...valueLimit)
				candValueStamps[index] = 0;
		}
	}

	/**
	 * Check the frozen body for scalar replacement or conditional allocation before copying it for editing.
	 */
	function hasEliminableCandidate(targetBody:IrBody, targetObjects:IrObjectTable, preserveBindings:Bool = true):Bool {
		this.body = targetBody;
		this.objects = targetObjects;
		this.preserveBindings = preserveBindings;
		analyzedBody = null;
		analyzedSurvivors = -1;
		graphReady = false;
		usedValuesReady = false;
		var found = false;
		var survivors = analyzeAllCandidates();
		if (survivors > 0) {
			for (index in 0...candValues.length) {
				var st = candStates[index];
				if (st == STATE_ESCAPED)
					continue;
				var kind = candKinds[index];
				if (kind == KIND_ENUM) {
					if (candPhiBound[index])
						continue;
					found = true;
					break;
				}
				var value = IrValueId.of(candValues[index]);
				if (kind == KIND_OBJECT) {
					if (verifySurvivingObject(index, value, candBlocks[index], st)) {
						found = true;
						break;
					}
				} else if (verifySurvivingArray(index, value, candBlocks[index], st)) {
					found = true;
					break;
				}
			}
		}
		if (!found && candValues.length > 0
			&& (findObjectPhiWebs() > 0 || findNullCheckPhis() > 0 || findEnumPhiWebs() > 0))
			found = true;
		if (!found)
			found = conditionalAllocation(false);
		if (found) {
			analyzedBody = targetBody;
			analyzedSurvivors = survivors;
		} else {
			cleanup();
		}
		return found;
	}

	/**
	 * Runs escape analysis + SRoA to a fixpoint on `targetBody` in place.
	 * Returns total number of eliminated allocations.
	 */
	function runOn(targetBody:IrBody, targetObjects:IrObjectTable, preserveBindings:Bool = true):Int {
		var reuseRound0 = analyzedSurvivors >= 0 && analyzedBody != null
			&& (targetBody == analyzedBody || !analyzedBody.edited);
		var savedSurvivors = analyzedSurvivors;
		analyzedBody = null;
		analyzedSurvivors = -1;
		this.body = targetBody;
		this.objects = targetObjects;
		this.preserveBindings = preserveBindings;
		if (!reuseRound0)
			graphReady = false;
		lastEliminatedObjects = 0;
		lastEliminatedEnums = 0;
		lastEliminatedArrays = 0;

		var maxRounds = 32;
		for (round in 0...maxRounds) {
			var survivors:Int;
			if (round == 0 && reuseRound0) {
				survivors = savedSurvivors;
			} else {
				usedValuesReady = false;
				survivors = analyzeAllCandidates();
			}
			if (candValues.length == 0)
				break;
			var roundChanged = false;
			if (survivors > 0) {
				for (index in 0...candValues.length) {
					var st = candStates[index];
					if (st == STATE_ESCAPED)
						continue;
					var value = IrValueId.of(candValues[index]),
						home = candBlocks[index],
						allocation = targetBody.definingRow(value);
					if (allocation < 0)
						continue;
					var kind = candKinds[index];
					if (kind == KIND_ENUM) {
						if (candPhiBound[index])
							continue;
						replaceEnum(value, home, allocation);
						pruneBindingsFor(value, -1);
						lastEliminatedEnums++;
						roundChanged = true;
					} else if (kind == KIND_OBJECT) {
						if (verifySurvivingObject(index, value, home, st)) {
							if (st == STATE_SINGLE) {
								replaceObjectSingleBlock(index, value, home, allocation);
								pruneBindingsFor(value, candHasCastAlias[index] ? index : -1);
								lastEliminatedObjects++;
								roundChanged = true;
							} else if (replaceObjectMultiBlock(index, value, home, allocation)) {
								pruneBindingsFor(value, candHasCastAlias[index] ? index : -1);
								lastEliminatedObjects++;
								roundChanged = true;
							}
						}
					} else if (verifySurvivingArray(index, value, home, st)) {
						if (st == STATE_SINGLE) {
							replaceArraySingleBlock(value, home, allocation, candArrayLens[index]);
							pruneBindingsFor(value, -1);
							lastEliminatedArrays++;
							roundChanged = true;
						} else if (replaceArrayMultiBlock(value, home, allocation, candArrayLens[index],
							candFinalArrayLens[index])) {
							pruneBindingsFor(value, -1);
							lastEliminatedArrays++;
							roundChanged = true;
						}
					}
				}
			}
			if (!roundChanged && foldObjectPhiWebs() > 0)
				roundChanged = true;
			if (!roundChanged && foldNullCheckPhis() > 0)
				roundChanged = true;
			if (!roundChanged && foldEnumPhiWebs() > 0)
				roundChanged = true;
			if (!roundChanged && conditionalAllocation(true))
				roundChanged = true;
			if (!roundChanged)
				break;
			targetBody.sweepAliases();
		}

		cleanup();
		return lastEliminatedObjects + lastEliminatedEnums + lastEliminatedArrays;
	}

	function pruneBindingsFor(eliminated:IrValueId, castCandIdx:Int):Void {
		if (preserveBindings)
			return;
		var body = requireBody();
		var index = body.bindingCount();
		while (index > 0) {
			index--;
			var resolved = body.resolve(body.bindingValue(index));
			if (resolved == eliminated || (castCandIdx >= 0 && lookupCandidate(resolved) == castCandIdx))
				body.removeBinding(index);
		}
	}

	function cleanup():Void {
		for (index in 0...phisAt.length)
			phisAt[index] = null;
		this.body = null;
		this.objects = null;
		graph.releaseBody();
		fields.truncate(0);
		graphReady = false;
		usedValuesReady = false;
		candValues.truncate(0);
		candBlocks.truncate(0);
		candRows.truncate(0);
		candKinds.truncate(0);
		candStates.truncate(0);
		candSeenDef.truncate(0);
		candHasReceiverCheck.truncate(0);
		candHasCastAlias.truncate(0);
		candHasArrayPush.truncate(0);
		candEnumTags.truncate(0);
		candArrayLens.truncate(0);
		candFinalArrayLens.truncate(0);
		candTypes.truncate(0);
		candPhiBound.truncate(0);
		candWebPhi.truncate(0);
		webPhiRows.truncate(0);
		webPhiBlocks.truncate(0);
		webPhiValues.truncate(0);
		nullPhiRows.truncate(0);
		nullPhiBlocks.truncate(0);
		nullPhiValues.truncate(0);
		nullPhiValid.truncate(0);
		nullPhiHasNull.truncate(0);
		nullPhiHasFieldGet.truncate(0);
		nullPhiHasCheck.truncate(0);
		nullPhiHasEqualNull.truncate(0);
		nullPhiObjType.truncate(0);
		clearObjectPhiWebs();
		fields.truncate(0);
		fieldSymbols.truncate(0);
	}

	/**
	 * Single linear O(instructions) escape analysis for all `NewObject`, `MakeEnum`, and fixed-size `__array_alloc_*`
	 * allocations in `body`.
	 * Returns the number of candidates that survived the linear escape check (not yet verified for object fields/dom).
	 */
	function analyzeAllCandidates():Int {
		var body = requireBody(), objects = requireObjects();
		candValues.truncate(0);
		candBlocks.truncate(0);
		candRows.truncate(0);
		candKinds.truncate(0);
		candStates.truncate(0);
		candSeenDef.truncate(0);
		candHasReceiverCheck.truncate(0);
		candHasCastAlias.truncate(0);
		candHasArrayPush.truncate(0);
		candEnumTags.truncate(0);
		candArrayLens.truncate(0);
		candFinalArrayLens.truncate(0);
		candTypes.truncate(0);
		candPhiBound.truncate(0);
		hasHandlers = false;
		objectFeedsPhi = false;
		resetCandidateMap(body.valueLimit());

		// Pass 1: discover all candidate allocations and handler opcodes in one linear scan.
		var scanArrays = body.mayContain(IrOpcode.Call) && body.mayContain(IrOpcode.ConstInt)
			&& (body.mayContain(IrOpcode.ArrayGet) || body.mayContain(IrOpcode.ArraySet)
			|| body.mayContain(IrOpcode.ArraySize));
		var hasObjectCand = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.NewObject:
						var object = body.output(row);
						switch body.valueType(object) {
							case Obj(typeNameSym): var typeName = typeNameSym.name();
								var descriptor = objects.getById(body.valueSymbolId(object));
								if (descriptor != null && !descriptor.isValue) {
									var idx = candValues.length;
									candValues.push(object);
									candBlocks.push(block);
									candRows.push(row);
									candKinds.push(KIND_OBJECT);
									candStates.push(STATE_SINGLE);
									candSeenDef.push(false);
									candHasReceiverCheck.push(false);
									candHasCastAlias.push(false);
									candHasArrayPush.push(false);
									candEnumTags.push(-1);
									candArrayLens.push(-1);
									candFinalArrayLens.push(-1);
									candTypes.push(typeName);
									candPhiBound.push(false);
									candValueStamps[object] = candStamp;
									candIndexByValue[object] = idx;
									hasObjectCand = true;
								}
							default:
						}
					case IrOpcode.MakeEnum:
						var enumVal = body.output(row);
						var idx = candValues.length;
						candValues.push(enumVal);
						candBlocks.push(block);
						candRows.push(row);
						candKinds.push(KIND_ENUM);
						candStates.push(STATE_SINGLE);
						candSeenDef.push(false);
						candHasReceiverCheck.push(false);
						candHasCastAlias.push(false);
						candHasArrayPush.push(false);
						candEnumTags.push(body.auxInt(row, 1));
						candArrayLens.push(-1);
						candFinalArrayLens.push(-1);
						candTypes.push("");
						candPhiBound.push(false);
						candValueStamps[enumVal] = candStamp;
						candIndexByValue[enumVal] = idx;
					case IrOpcode.Call if (scanArrays && body.output(row).exists() && body.operandCount(row) >= 1
						&& isArrayAllocSymbol(body.aux(row))):
						var arrVal = body.output(row);
						switch body.valueType(arrVal) {
							case Array(element) if (supportedFieldType(element, objects)):
								var len = constIntValue(body, body.resolve(body.operand(row, 0)));
								if (len >= 0 && len <= MAX_SAFE_LENGTH) {
									var idx = candValues.length;
									candValues.push(arrVal);
									candBlocks.push(block);
									candRows.push(row);
									candKinds.push(KIND_ARRAY);
									candStates.push(STATE_SINGLE);
									candSeenDef.push(false);
									candHasReceiverCheck.push(false);
									candHasCastAlias.push(false);
									candHasArrayPush.push(false);
									candEnumTags.push(-1);
									candArrayLens.push(len);
									candFinalArrayLens.push(len);
									candTypes.push("");
									candPhiBound.push(false);
									candValueStamps[arrVal] = candStamp;
									candIndexByValue[arrVal] = idx;
								}
							default:
						}
					case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch:
						hasHandlers = true;
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (candValues.length == 0)
			return 0;

		// Pass 1b (only when objects and casts coexist): register transparent Upcast / same-class ExactCast aliases.
		if (hasObjectCand && (body.mayContain(IrOpcode.Upcast) || body.mayContain(IrOpcode.ExactCast)))
			registerCastAliases(body);

		// Any value referenced by a debug binding escapes when debug bindings are preserved.
		if (preserveBindings) {
			for (index in 0...body.bindingCount()) {
				var idx = lookupCandidate(body.resolve(body.bindingValue(index)));
				if (idx >= 0)
					candStates[idx] = STATE_ESCAPED;
			}
		}

		maySink = !preserveBindings && !hasHandlers && hasObjectCand && body.mayContain(IrOpcode.Branch);
		if (maySink)
			IrPassScratch.filledInts(candUses, candValues.length, 0);

		// Pass 2: classify every operand use of every candidate in one linear scan.
		var receiverCheck = IrReceiverCheck.symbol();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (opIdx in 0...count) {
					var op = body.resolve(body.operand(row, opIdx));
					var idx = lookupCandidate(op);
					if (idx < 0)
						continue;
					if (maySink)
						candUses[idx]++;
					if (opcode == IrOpcode.Phi && candKinds[idx] == KIND_OBJECT)
						objectFeedsPhi = true;
					if (candStates[idx] == STATE_ESCAPED)
						continue;
					// A `Phi` reads its inputs at the ends of its predecessors, so a loop header's phi may name an enum
					// defined later in its own block: `findEnumPhiWebs` decides whether the phi can be scalarized.
					if (opcode == IrOpcode.Phi && candKinds[idx] == KIND_ENUM) {
						candPhiBound[idx] = true;
						continue;
					}
					if (block == candBlocks[idx] && !candSeenDef[idx]) {
						candStates[idx] = STATE_ESCAPED;
						continue;
					}
					if (opcode.isTerminator() || opcode == IrOpcode.Phi) {
						candStates[idx] = STATE_ESCAPED;
						continue;
					}
					var kind = candKinds[idx];
					if (kind == KIND_OBJECT) {
						if (block != candBlocks[idx]) {
							// An exception can bypass a later write. Only forward a single
							// initialization state to dominated blocks, including catches.
							if (hasHandlers && opcode == IrOpcode.FieldSet) {
								candStates[idx] = STATE_ESCAPED;
								continue;
							}
							candStates[idx] = STATE_MULTI;
						}
						switch opcode {
							case IrOpcode.FieldGet:
								if (opIdx != 0)
									candStates[idx] = STATE_ESCAPED;
							case IrOpcode.FieldSet:
								// Must be operand 0 (receiver) and not stored into itself (even via cast alias).
								if (opIdx != 0
									|| (count >= 2 && lookupCandidate(body.resolve(body.operand(row, 1))) == idx))
									candStates[idx] = STATE_ESCAPED;
							case IrOpcode.Call if (body.aux(row) == receiverCheck && count == 1 && opIdx == 0):
								candHasReceiverCheck[idx] = true;
							case IrOpcode.Equal if (isNullComparison(body, row, opIdx)):
							case IrOpcode.Upcast, IrOpcode.ExactCast if (count == 1 && opIdx == 0
								&& body.output(row).exists() && lookupCandidate(body.output(row)) == idx):
							default:
								candStates[idx] = STATE_ESCAPED;
						}
					} else if (kind == KIND_ENUM) {
						switch opcode {
							case IrOpcode.EnumIndex:
								if (count != 1 || opIdx != 0)
									candStates[idx] = STATE_ESCAPED;
							case IrOpcode.EnumField:
								if (count != 1 || opIdx != 0 || body.auxInt(row, 0) != candEnumTags[idx]) {
									candStates[idx] = STATE_ESCAPED;
								} else {
									var allocRow = candRows[idx], fieldIdx = body.auxInt(row, 1);
									if (fieldIdx < 0 || fieldIdx >= body.operandCount(allocRow)) {
										candStates[idx] = STATE_ESCAPED;
									} else {
										var payloadVal = body.resolve(body.operand(allocRow, fieldIdx));
										if (body.valueTypeId(body.output(row)) != body.valueTypeId(payloadVal))
											candStates[idx] = STATE_ESCAPED;
									}
								}
							case IrOpcode.Equal if (isNullComparison(body, row, opIdx)):
							default:
								candStates[idx] = STATE_ESCAPED;
						}
					} else {
						if (block != candBlocks[idx]) {
							if (hasHandlers) {
								candStates[idx] = STATE_ESCAPED;
								continue;
							}
							candStates[idx] = STATE_MULTI;
						}
						switch opcode {
							case IrOpcode.ArraySize:
								if (count != 1 || opIdx != 0)
									candStates[idx] = STATE_ESCAPED;
							case IrOpcode.ArrayGet:
								if (opIdx != 0 || count < 2
									|| (candHasArrayPush[idx]
									? constIntValue(body, body.resolve(body.operand(row, 1))) < 0
									: !inBoundsConstIndex(body, row, candArrayLens[idx])))
									candStates[idx] = STATE_ESCAPED;
							case IrOpcode.ArraySet:
								if (opIdx != 0 || count < 3
									|| body.resolve(body.operand(row, 2)) == op
									|| (candHasArrayPush[idx]
									? constIntValue(body, body.resolve(body.operand(row, 1))) < 0
									: !inBoundsConstIndex(body, row, candArrayLens[idx])))
									candStates[idx] = STATE_ESCAPED;
							case IrOpcode.Call if (body.aux(row) == receiverCheck && count == 1 && opIdx == 0):
								candHasReceiverCheck[idx] = true;
							case IrOpcode.Call if (block == candBlocks[idx] && count == 2 && opIdx == 0
								&& isArrayPushSymbol(body.aux(row))
								&& body.resolve(body.operand(row, 1)) != op):
								candHasArrayPush[idx] = true;
							case IrOpcode.Equal if (isNullComparison(body, row, opIdx)):
							default:
								candStates[idx] = STATE_ESCAPED;
						}
					}
				}
				var out = body.output(row);
				if (out.exists()) {
					var defIdx = lookupCandidate(out);
					if (defIdx >= 0 && candRows[defIdx] == row)
						candSeenDef[defIdx] = true;
				}
				row = body.nextRow(row);
			}
		}

		var survivors = 0;
		for (index in 0...candStates.length)
			if (candStates[index] != STATE_ESCAPED && !candPhiBound[index])
				survivors++;
		return survivors;
	}

	function registerCastAliases(body:IrBody):Void {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if ((op == IrOpcode.Upcast || op == IrOpcode.ExactCast) && body.operandCount(row) == 1) {
					var out = body.output(row);
					if (out.exists() && lookupCandidate(out) < 0) {
						var rootIdx = resolveCastChainRoot(body, row);
						if (rootIdx >= 0) {
							candValueStamps[out] = candStamp;
							candIndexByValue[out] = rootIdx;
							candHasCastAlias[rootIdx] = true;
						}
					}
				}
				row = body.nextRow(row);
			}
		}
	}

	function resolveCastChainRoot(body:IrBody, startRow:Int):Int {
		var curRow = startRow, depth = 0;
		var exactChecked = true;
		while (depth < 16) {
			var op = body.opcode(curRow);
			if (op != IrOpcode.Upcast && op != IrOpcode.ExactCast)
				return -1;
			if (body.operandCount(curRow) != 1)
				return -1;
			var src = body.resolve(body.operand(curRow, 0));
			var idx = lookupCandidate(src);
			if (idx >= 0) {
				if (candKinds[idx] != KIND_OBJECT)
					return -1;
				if (!exactChecked)
					return -1;
				if (op == IrOpcode.ExactCast) {
					var outType = IrEscapeSroa.objectTypeName(body.valueType(body.output(curRow)));
					if (outType != candTypes[idx])
						return -1;
				}
				// Re-verify any ExactCast steps along the chain match `candTypes[idx]`.
				var verifyRow = startRow;
				while (verifyRow != curRow) {
					if (body.opcode(verifyRow) == IrOpcode.ExactCast) {
						var stepType = IrEscapeSroa.objectTypeName(body.valueType(body.output(verifyRow)));
						if (stepType != candTypes[idx])
							return -1;
					}
					verifyRow = body.definingRow(body.resolve(body.operand(verifyRow, 0)));
				}
				return idx;
			}
			var def = body.definingRow(src);
			if (def < 0)
				return -1;
			curRow = def;
			depth++;
		}
		return -1;
	}

	/**
	 * Finds `Phi` rows whose inputs are all `ConstNull` or provably non-null candidate allocations (with at least one
	 * candidate allocation) and whose uses are only `Equal(..., ConstNull)` (any kind) or read-only `FieldGet` /
	 * `$receiver:check` on same-class single-block `NewObject`s (with dominating null-guard if `ConstNull` is present).
	 */
	function findNullCheckPhis():Int {
		var body = requireBody();
		nullPhiRows.truncate(0);
		nullPhiBlocks.truncate(0);
		nullPhiValues.truncate(0);
		nullPhiValid.truncate(0);
		nullPhiHasNull.truncate(0);
		nullPhiHasFieldGet.truncate(0);
		nullPhiHasCheck.truncate(0);
		nullPhiHasEqualNull.truncate(0);
		nullPhiObjType.truncate(0);
		if (!body.mayContain(IrOpcode.Phi))
			return 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var out = body.output(row), count = body.operandCount(row);
				if (out.exists() && count > 0) {
					var allKnown = true,
						hasCand = false,
						hasNull = false,
						objType:Null<String> = null,
						sameObj = true;
					for (i in 0...count) {
						var inp = body.resolve(body.operand(row, i));
						if (isNullConst(body, inp)) {
							hasNull = true;
							continue;
						}
						var c = lookupCandidate(inp);
						if (c >= 0) {
							hasCand = true;
							if (candKinds[c] != KIND_OBJECT) {
								sameObj = false;
							} else if (objType == null) {
								objType = candTypes[c];
							} else if (objType != candTypes[c]) {
								sameObj = false;
							}
							continue;
						}
						allKnown = false;
						break;
					}
					if (allKnown && hasCand) {
						nullPhiRows.push(row);
						nullPhiBlocks.push(block);
						nullPhiValues.push(out);
						nullPhiValid.push(true);
						nullPhiHasNull.push(hasNull);
						nullPhiHasFieldGet.push(false);
						nullPhiHasCheck.push(false);
						nullPhiHasEqualNull.push(false);
						nullPhiObjType.push(sameObj && objType != null ? objType : "");
					}
				}
				row = body.nextRow(row);
			}
		}
		if (nullPhiRows.length == 0)
			return 0;
		if (preserveBindings) {
			for (index in 0...body.bindingCount()) {
				var val = body.resolve(body.bindingValue(index));
				for (p in 0...nullPhiValues.length)
					if (nullPhiValues[p] == val)
						nullPhiValid[p] = false;
			}
		}
		var receiverCheck = IrReceiverCheck.symbol();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (opIdx in 0...count) {
					var op = body.resolve(body.operand(row, opIdx));
					for (p in 0...nullPhiValues.length) {
						if (!nullPhiValid[p] || nullPhiValues[p] != op)
							continue;
						if (opcode == IrOpcode.Equal && isNullComparison(body, row, opIdx)) {
							nullPhiHasEqualNull[p] = true;
						} else if (opcode == IrOpcode.FieldGet && opIdx == 0 && nullPhiObjType[p].length > 0) {
							nullPhiHasFieldGet[p] = true;
						} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck && count == 1
							&& opIdx == 0 && nullPhiObjType[p].length > 0) {
							nullPhiHasCheck[p] = true;
						} else {
							nullPhiValid[p] = false;
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		var valid = 0;
		for (p in 0...nullPhiValid.length) {
			if (!nullPhiValid[p])
				continue;
			if ((nullPhiHasFieldGet[p] || nullPhiHasCheck[p]) && !verifyObjectPhi(p)) {
				nullPhiValid[p] = false;
				continue;
			}
			valid++;
		}
		return valid;
	}

	/**
	 * Verifies that a read-only local `NewObject` `Phi` is 100% sound to scalarize: supported fields, unused
	 * `$receiver:check`, single-block-only non-escaping `NewObject` inputs, and dominating non-null guard when
	 * `ConstNull` is one of the inputs.
	 */
	function verifyObjectPhi(p:Int):Bool {
		var body = requireBody(),
			phiRow = nullPhiRows[p],
			phiVal = IrValueId.of(nullPhiValues[p]),
			receiverCheck = IrReceiverCheck.symbol();
		if (!collectFields(nullPhiObjType[p]))
			return false;
		if (nullPhiHasCheck[p] && !usedValuesReady) {
			markUsedValues();
			usedValuesReady = true;
		}
		// Verify all non-null inputs are single-block-only outside `phiRow`.
		var count = body.operandCount(phiRow);
		for (i in 0...count) {
			var inp = body.resolve(body.operand(phiRow, i));
			if (isNullConst(body, inp))
				continue;
			var c = lookupCandidate(inp);
			if (c < 0 || candKinds[c] != KIND_OBJECT)
				return false;
			if (!isSingleBlockExceptPhi(c, phiRow))
				return false;
		}
		// Find dominating non-null guard block if `ConstNull` is an input.
		var nonNullBlockId = -1;
		if (nullPhiHasNull[p]) {
			nonNullBlockId = findDominatingNonNullBlock(phiVal);
			if (nonNullBlockId < 0)
				return false;
		}
		var graph:Null<IrBodyGraph> = nonNullBlockId >= 0 ? prepareGraph() : null;
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.FieldGet && body.resolve(body.operand(row, 0)) == phiVal) {
					if (fieldIndex(body.aux(row)) < 0)
						return false;
					if (nonNullBlockId >= 0
						&& (graph == null || !graph.contains(id) || !graph.isReachable(id)
						|| !dominates(nonNullBlockId, id)))
						return false;
				} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck && body.operandCount(row) == 1
					&& body.resolve(body.operand(row, 0)) == phiVal) {
					var out = body.output(row);
					if (out.exists() && usedValues.has(out))
						return false;
					if (nonNullBlockId >= 0
						&& (graph == null || !graph.contains(id) || !graph.isReachable(id)
						|| !dominates(nonNullBlockId, id)))
						return false;
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/**
	 * Returns true iff object candidate `c` (and any of its cast aliases) has all its uses in `candBlocks[c]`
	 * (non-escaping field/check/null-cmp/cast uses after its def) except for `allowedPhiRow` and the phis of the object web
	 * `allowedWeb` (`findObjectPhiWebs`), when not -1.
	 */
	function isSingleBlockExceptPhi(c:Int, allowedPhiRow:Int, allowedWeb:Int = -1):Bool {
		var body = requireBody(), home = candBlocks[c], receiverCheck = IrReceiverCheck.symbol();
		if (preserveBindings) {
			for (index in 0...body.bindingCount())
				if (lookupCandidate(body.resolve(body.bindingValue(index))) == c)
					return false;
		}
		for (block in 0...body.blockCount()) {
			var seenDef = false;
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (opIdx in 0...count) {
					var op = body.resolve(body.operand(row, opIdx));
					if (lookupCandidate(op) != c)
						continue;
					if (row == allowedPhiRow)
						continue;
					if (allowedWeb >= 0 && opcode == IrOpcode.Phi && objWebOf(body.output(row)) == allowedWeb)
						continue;
					if (block != home || !seenDef)
						return false;
					switch opcode {
						case IrOpcode.FieldGet if (opIdx == 0 && fieldIndex(body.aux(row)) >= 0):
						case IrOpcode.FieldSet if (opIdx == 0 && fieldIndex(body.aux(row)) >= 0
							&& !(count >= 2 && lookupCandidate(body.resolve(body.operand(row, 1))) == c)):
						case IrOpcode.Call if (body.aux(row) == receiverCheck && count == 1 && opIdx == 0):
							if (!usedValuesReady) {
								markUsedValues();
								usedValuesReady = true;
							}
							var out = body.output(row);
							if (out.exists() && usedValues.has(out))
								return false;
						case IrOpcode.Equal if (isNullComparison(body, row, opIdx)):
						case IrOpcode.Upcast, IrOpcode.ExactCast if (count == 1 && opIdx == 0
							&& body.output(row).exists() && lookupCandidate(body.output(row)) == c):
						default:
							return false;
					}
				}
				if (block == home && row == candRows[c])
					seenDef = true;
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/**
	 * Finds a single-predecessor block ID where `phiVal` is provably non-null via a `Branch` on `Equal(phiVal, ConstNull)`
	 * (or its negation via `BitXor(..., true)` / `Equal(..., false)`). Returns -1 if none exists.
	 */
	function findDominatingNonNullBlock(phiVal:IrValueId):Int {
		var body = requireBody(), graph = prepareGraph();
		for (block in 0...body.blockCount()) {
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Branch || body.operandCount(term) < 1)
				continue;
			var cond = body.resolve(body.operand(term, 0));
			var cdef = body.definingRow(cond);
			if (cdef < 0)
				continue;
			var target = -1;
			var cop = body.opcode(cdef);
			if (cop == IrOpcode.Equal && body.operandCount(cdef) == 2) {
				var o0 = body.resolve(body.operand(cdef, 0)), o1 = body.resolve(body.operand(cdef, 1));
				if ((o0 == phiVal && isNullConst(body, o1)) || (o1 == phiVal && isNullConst(body, o0))) {
					// Branch(phi == null, trueTarget, falseTarget): falseTarget is non-null!
					target = body.auxInt(term, 1);
				} else {
					// Check Equal(eqVal, ConstBool(false)) -> trueTarget is non-null.
					var inner = isBoolConst(body, o0, 0) ? o1 : (isBoolConst(body, o1, 0) ? o0 : IrValueId.of(-1));
					if (inner.exists() && isEqualToNullOf(body, inner, phiVal))
						target = body.auxInt(term, 0);
				}
			} else if (cop == IrOpcode.BitXor && body.operandCount(cdef) == 2) {
				var o0 = body.resolve(body.operand(cdef, 0)), o1 = body.resolve(body.operand(cdef, 1));
				var inner = isBoolConst(body, o0, 1) ? o1 : (isBoolConst(body, o1, 1) ? o0 : IrValueId.of(-1));
				if (inner.exists() && isEqualToNullOf(body, inner, phiVal))
					target = body.auxInt(term, 0);
			}
			if (target >= 0 && graph.contains(target) && graph.isReachable(target)
				&& graph.predecessorCount(target) == 1)
				return target;
		}
		return -1;
	}

	static inline function isBoolConst(body:IrBody, value:IrValueId, expected:Int):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstBool && body.aux(def) == expected;
	}

	static inline function isEqualToNullOf(body:IrBody, eqVal:IrValueId, target:IrValueId):Bool {
		var def = body.definingRow(eqVal);
		if (def < 0 || body.opcode(def) != IrOpcode.Equal || body.operandCount(def) != 2)
			return false;
		var o0 = body.resolve(body.operand(def, 0)), o1 = body.resolve(body.operand(def, 1));
		return (o0 == target && isNullConst(body, o1)) || (o1 == target && isNullConst(body, o0));
	}

	/**
	 * Replaces every qualifying local `Phi` with scalar `Phi`s (`Bool` `isNull` and/or read object fields), freeing
	 * its input allocations for SRoA on the next fixpoint round.
	 */
	function foldNullCheckPhis():Int {
		if (findNullCheckPhis() == 0)
			return 0;
		var body = requireBody(), receiverCheck = IrReceiverCheck.symbol();
		var trueVal = -1, falseVal = -1, entryAfter = -1;
		var entryRow = body.firstRow(0);
		while (entryRow >= 0 && body.opcode(entryRow) == IrOpcode.Phi) {
			entryAfter = entryRow;
			entryRow = body.nextRow(entryRow);
		}
		var folded = 0;
		for (p in 0...nullPhiRows.length) {
			if (!nullPhiValid[p])
				continue;
			var phiBlock = nullPhiBlocks[p],
				phiRow = nullPhiRows[p],
				phiVal = IrValueId.of(nullPhiValues[p]),
				count = body.operandCount(phiRow),
				provenance = body.position(phiRow),
				phiName = body.valueName(phiVal);
			if (nullPhiHasFieldGet[p]) {
				if (!collectFields(nullPhiObjType[p]))
					continue;
				var fieldCount = fields.length;
				IrPassScratch.filledBools(fieldRead, fieldCount, false);
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						if (body.opcode(row) == IrOpcode.FieldGet && body.resolve(body.operand(row, 0)) == phiVal) {
							var f = fieldIndex(body.aux(row));
							if (f >= 0)
								fieldRead[f] = true;
						}
						row = body.nextRow(row);
					}
				}
				// Compute final field values for each incoming operand of `phiRow`.
				var inputFieldVals:Array<Int> = [];
				inputFieldVals.resize(count * fieldCount);
				for (i in 0...inputFieldVals.length)
					inputFieldVals[i] = -1;
				for (i in 0...count) {
					var inp = body.resolve(body.operand(phiRow, i));
					if (isNullConst(body, inp))
						continue;
					var c = lookupCandidate(inp), home = candBlocks[c];
					var row = body.nextRow(candRows[c]);
					while (row >= 0) {
						if (body.opcode(row) == IrOpcode.FieldSet
							&& isObjectAlias(c, body.resolve(body.operand(row, 0)))) {
							var f = requiredField(body.aux(row));
							if (fieldRead[f]) {
								var val = normalizeStore(home, row, body.resolve(body.operand(row, 1)), fields[f]);
								inputFieldVals[i * fieldCount + f] = val;
							}
						}
						row = body.nextRow(row);
					}
				}
				IrPassScratch.filledInts(zeros, fieldCount, -1);
				zeroBlock = 0;
				zeroAnchor = entryAfter;
				var fieldPhiIds:Array<Int> = [];
				fieldPhiIds.resize(fieldCount);
				for (f in 0...fieldCount) {
					fieldPhiIds[f] = -1;
					if (!fieldRead[f])
						continue;
					var field = fields[f];
					// Ensure default zero constant exists in entry block before building Phi row.
					for (i in 0...count)
						if (inputFieldVals[i * fieldCount + f] < 0)
							inputFieldVals[i * fieldCount + f] = zeroFor(f, field, phiName, provenance);
					var fPhi = body.newValue(phiName + "." + field.name,
						body.typeId(IrTypeTools.valueType(field.type)));
					body.beginRow();
					for (i in 0...count)
						body.pushOperand(IrValueId.of(inputFieldVals[i * fieldCount + f]));
					var start = 0;
					for (i in 0...count) {
						var at = body.pushInt(body.auxInt(phiRow, i));
						if (i == 0)
							start = at;
					}
					var fPhiRow = body.endRow(IrOpcode.Phi, fPhi, start, provenance);
					body.linkBefore(phiBlock, phiRow, fPhiRow);
					fieldPhiIds[f] = fPhi;
				}
				entryAfter = zeroAnchor;
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						var next = body.nextRow(row);
						if (body.opcode(row) == IrOpcode.FieldGet && body.resolve(body.operand(row, 0)) == phiVal) {
							var f = requiredField(body.aux(row));
							body.alias(body.output(row), IrValueId.of(fieldPhiIds[f]));
							body.removeRow(block, row);
						}
						row = next;
					}
				}
			}
			if (nullPhiHasCheck[p]) {
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						var next = body.nextRow(row);
						if (body.opcode(row) == IrOpcode.Call && body.aux(row) == receiverCheck
							&& body.operandCount(row) == 1 && body.resolve(body.operand(row, 0)) == phiVal)
							body.removeRow(block, row);
						row = next;
					}
				}
			}
			if (nullPhiHasEqualNull[p]) {
				var needsTrue = false, needsFalse = false;
				for (i in 0...count)
					if (isNullConst(body, body.resolve(body.operand(phiRow, i))))
						needsTrue = true;
					else
						needsFalse = true;
				if (needsTrue && trueVal < 0) {
					trueVal = body.newValue("$sroa.null", body.typeId(Bool));
					body.beginRow();
					var r = body.endRow(IrOpcode.ConstBool, IrValueId.of(trueVal), 1, provenance);
					body.linkAfter(0, entryAfter, r);
					entryAfter = r;
				}
				if (needsFalse && falseVal < 0) {
					falseVal = body.newValue("$sroa.nonnull", body.typeId(Bool));
					body.beginRow();
					var r = body.endRow(IrOpcode.ConstBool, IrValueId.of(falseVal), 0, provenance);
					body.linkAfter(0, entryAfter, r);
					entryAfter = r;
				}
				var boolPhi = body.newValue(phiName + ".isNull", body.typeId(Bool));
				body.beginRow();
				for (i in 0...count) {
					var inp = body.resolve(body.operand(phiRow, i));
					body.pushOperand(IrValueId.of(isNullConst(body, inp) ? trueVal : falseVal));
				}
				var start = 0;
				for (i in 0...count) {
					var at = body.pushInt(body.auxInt(phiRow, i));
					if (i == 0)
						start = at;
				}
				var newPhiRow = body.endRow(IrOpcode.Phi, boolPhi, start, provenance);
				body.linkBefore(phiBlock, phiRow, newPhiRow);
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						var next = body.nextRow(row);
						if (body.opcode(row) == IrOpcode.Equal && body.operandCount(row) == 2) {
							var o0 = body.resolve(body.operand(row, 0)), o1 = body.resolve(body.operand(row, 1));
							if ((o0 == phiVal && isNullConst(body, o1)) || (o1 == phiVal && isNullConst(body, o0))) {
								body.alias(body.output(row), boolPhi);
								body.removeRow(block, row);
							}
						}
						row = next;
					}
				}
			}
			body.removeRow(phiBlock, phiRow);
			pruneBindingsFor(phiVal, -1);
			folded++;
		}
		return folded;
	}

	/**
	 * Finds object phi webs to fold: exact phis that read each other (`IrExactValues.webRoot`), each a non-null object of
	 * one class C, whose every other input is a `NewObject` of C (or a cast alias of one) used only in its own block (and by
	 * phis of the web), and which are read only for fields of C, by an unused `$receiver:check` or by a compare with null.
	 * Nothing writes a field through the web, so each allocation's fields are final when it leaves its block, and a phi of
	 * each read field (`foldObjectPhiWebs`) gives what the web reads; a loop's phis merging the allocation made before it with
	 * the one made in its body are such a web. How many webs fold.
	 */
	function findObjectPhiWebs():Int {
		var body = requireBody();
		clearObjectPhiWebs();
		if (!objectFeedsPhi)
			return 0;
		var exact = IrExactValues.worker().reset(body);
		objExact = exact;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var out = body.output(row);
				// A member reads allocations and members only, so it is an object of their class, not a view of one.
				if (out.exists() && body.valueType(out).match(Obj(_)) && exact.isNonNull(out)) {
					objPhiRows.push(row);
					objPhiBlocks.push(block);
					objPhiValues.push(out);
				}
				row = body.nextRow(row);
			}
		}
		if (objPhiRows.length == 0)
			return 0;
		// Every exact phi has been solved, so the webs are whole.
		IrPassScratch.filledInts(objMemberOfSlot, exact.slotCount(), -1);
		IrPassScratch.filledInts(objWebOfSlot, exact.slotCount(), -1);
		for (member in 0...objPhiRows.length) {
			var value = IrValueId.of(objPhiValues[member]), root = exact.webRoot(value);
			objMemberOfSlot[exact.phiSlot(value)] = member;
			if (objWebOfSlot[root] < 0) {
				objWebOfSlot[root] = objWebTypes.length;
				objWebTypes.push(SymbolTable.nameOf(exact.exactClass(value)));
				objWebValid.push(true);
			}
			objPhiWebs.push(objWebOfSlot[root]);
		}
		var valid = 0;
		for (web in 0...objWebTypes.length) {
			if (!collectFields(objWebTypes[web]) || !verifyObjectPhiWeb(web))
				objWebValid[web] = false;
			else
				valid++;
		}
		return valid;
	}

	function clearObjectPhiWebs():Void {
		var exact = objExact;
		if (exact != null)
			exact.release();
		objExact = null;
		objPhiRows.truncate(0);
		objPhiBlocks.truncate(0);
		objPhiValues.truncate(0);
		objPhiWebs.truncate(0);
		objWebTypes.truncate(0);
		objWebValid.truncate(0);
	}

	/** The member index of the phi `value` in a web (`findObjectPhiWebs`), or -1. */
	function objMemberOf(value:Int):Int {
		var exact = objExact;
		if (exact == null)
			return -1;
		var slot = exact.phiSlot(IrValueId.of(value));
		return slot >= 0 && slot < objMemberOfSlot.length ? objMemberOfSlot[slot] : -1;
	}

	/** The object web the phi `value` is a member of (`findObjectPhiWebs`), or -1. */
	inline function objWebOf(value:Int):Int {
		var member = objMemberOf(value);
		return member >= 0 ? objPhiWebs[member] : -1;
	}

	/** Whether web `web` folds (`findObjectPhiWebs`), with `fields` collected for its class. */
	function verifyObjectPhiWeb(web:Int):Bool {
		var body = requireBody(), type = objWebTypes[web], receiverCheck = IrReceiverCheck.symbol();
		if (preserveBindings)
			for (index in 0...body.bindingCount())
				if (objWebOf(body.resolve(body.bindingValue(index))) == web)
					return false;
		for (member in 0...objPhiRows.length) {
			if (objPhiWebs[member] != web)
				continue;
			var row = objPhiRows[member];
			for (index in 0...body.operandCount(row)) {
				var input = body.resolve(body.operand(row, index));
				if (objWebOf(input) == web)
					continue;
				var c = lookupCandidate(input);
				if (c < 0 || candKinds[c] != KIND_OBJECT || candTypes[c] != type || !isSingleBlockExceptPhi(c, -1, web))
					return false;
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (opIdx in 0...count) {
					if (objWebOf(body.resolve(body.operand(row, opIdx))) != web)
						continue;
					switch opcode {
						case IrOpcode.Phi if (objWebOf(body.output(row)) == web):
						case IrOpcode.FieldGet if (opIdx == 0 && fieldIndex(body.aux(row)) >= 0):
						case IrOpcode.Call if (body.aux(row) == receiverCheck && count == 1):
							if (!usedValuesReady) {
								markUsedValues();
								usedValuesReady = true;
							}
							var out = body.output(row);
							if (out.exists() && usedValues.has(out))
								return false;
						case IrOpcode.Equal if (isNullComparison(body, row, opIdx)):
						default:
							return false;
					}
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/**
	 * Replaces every web `findObjectPhiWebs` accepts by a phi per read field next to each of its phis, reading the field phis
	 * of the web's phis and the final fields of its allocations, and drops the web, leaving the allocations to the next round.
	 */
	function foldObjectPhiWebs():Int {
		if (findObjectPhiWebs() == 0)
			return 0;
		var body = requireBody(), entryAfter = -1;
		var entryRow = body.firstRow(0);
		while (entryRow >= 0 && body.opcode(entryRow) == IrOpcode.Phi) {
			entryAfter = entryRow;
			entryRow = body.nextRow(entryRow);
		}
		zeroBlock = 0;
		zeroAnchor = entryAfter;
		webFalse = -1;
		var folded = 0;
		for (web in 0...objWebTypes.length)
			if (objWebValid[web]) {
				foldObjectPhiWeb(web);
				folded++;
			}
		clearObjectPhiWebs();
		return folded;
	}

	function foldObjectPhiWeb(web:Int):Void {
		var body = requireBody(), receiverCheck = IrReceiverCheck.symbol();
		collectFields(objWebTypes[web]);
		var fieldCount = fields.length, slots = 0;
		IrPassScratch.filledBools(fieldRead, fieldCount, false);
		IrPassScratch.filledInts(zeros, fieldCount, -1);
		IrPassScratch.filledInts(objPhiSlots, objPhiRows.length, -1);
		for (member in 0...objPhiRows.length)
			if (objPhiWebs[member] == web)
				objPhiSlots[member] = slots++;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.FieldGet && objWebOf(body.resolve(body.operand(row, 0))) == web)
					fieldRead[requiredField(body.aux(row))] = true;
				row = body.nextRow(row);
			}
		}
		// The final fields of every input allocation, and the field phi values, before any phi row is begun.
		IrPassScratch.filledBools(objLeafDone, candValues.length, false);
		IrPassScratch.filledInts(objLeafValues, candValues.length * fieldCount, -1);
		IrPassScratch.filledInts(objFieldPhis, slots * fieldCount, -1);
		for (member in 0...objPhiRows.length) {
			if (objPhiWebs[member] != web)
				continue;
			var row = objPhiRows[member], name = body.valueName(IrValueId.of(objPhiValues[member]));
			for (index in 0...body.operandCount(row)) {
				var input = body.resolve(body.operand(row, index));
				if (objWebOf(input) != web)
					finalFields(lookupCandidate(input), fieldCount);
			}
			for (field in 0...fieldCount)
				if (fieldRead[field])
					objFieldPhis[objPhiSlots[member] * fieldCount + field] =
						body.newValue(name + "." + fields[field].name,
						body.typeId(IrTypeTools.valueType(fields[field].type)));
		}
		for (member in 0...objPhiRows.length) {
			if (objPhiWebs[member] != web)
				continue;
			var row = objPhiRows[member], count = body.operandCount(row), slot = objPhiSlots[member];
			for (field in 0...fieldCount) {
				if (!fieldRead[field])
					continue;
				body.beginRow();
				for (index in 0...count) {
					var input = body.resolve(body.operand(row, index)), other = objWebOf(input);
					body.pushOperand(IrValueId.of(other == web
						? objFieldPhis[objPhiSlots[objMemberOf(input)] * fieldCount + field]
						: objLeafValues[lookupCandidate(input) * fieldCount + field]));
				}
				var start = 0;
				for (index in 0...count) {
					var at = body.pushInt(body.auxInt(row, index));
					if (index == 0)
						start = at;
				}
				body.linkBefore(objPhiBlocks[member], row,
					body.endRow(IrOpcode.Phi, IrValueId.of(objFieldPhis[slot * fieldCount + field]), start,
					body.position(row)));
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if (opcode == IrOpcode.FieldGet) {
					var object = body.resolve(body.operand(row, 0));
					if (objWebOf(object) == web) {
						var field = requiredField(body.aux(row));
						body.alias(body.output(row),
							IrValueId.of(objFieldPhis[objPhiSlots[objMemberOf(object)] * fieldCount + field]));
						body.removeRow(block, row);
					}
				} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck && body.operandCount(row) == 1
					&& objWebOf(body.resolve(body.operand(row, 0))) == web) {
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
					&& (objWebOf(body.resolve(body.operand(row, 0))) == web
					|| objWebOf(body.resolve(body.operand(row, 1))) == web)) {
					// A compare of a non-null web with null (the only compare `verifyObjectPhiWeb` lets through).
					body.alias(body.output(row), webFalseValue(body.position(row)));
					body.removeRow(block, row);
				}
				row = next;
			}
		}
		for (member in 0...objPhiRows.length)
			if (objPhiWebs[member] == web) {
				body.removeRow(objPhiBlocks[member], objPhiRows[member]);
				pruneBindingsFor(IrValueId.of(objPhiValues[member]), -1);
			}
	}

	/**
	 * The fields of allocation candidate `c` that its web reads, as they are when it leaves its block: the last store to each
	 * there, else the field's zero (`objLeafValues`).
	 */
	function finalFields(c:Int, fieldCount:Int):Void {
		if (objLeafDone[c])
			return;
		objLeafDone[c] = true;
		var body = requireBody(), home = candBlocks[c], base = c * fieldCount, row = body.nextRow(candRows[c]);
		while (row >= 0) {
			if (body.opcode(row) == IrOpcode.FieldSet && isObjectAlias(c, body.resolve(body.operand(row, 0)))) {
				var field = requiredField(body.aux(row));
				if (fieldRead[field])
					objLeafValues[base + field] = normalizeStore(home, row, body.resolve(body.operand(row, 1)),
						fields[field]);
			}
			row = body.nextRow(row);
		}
		var name = body.valueName(IrValueId.of(candValues[c])), provenance = body.position(candRows[c]);
		for (field in 0...fieldCount)
			if (fieldRead[field] && objLeafValues[base + field] < 0)
				objLeafValues[base + field] = zeroFor(field, fields[field], name, provenance);
	}

	inline function webPhiOf(value:IrValueId):Int
		return (value:Int) < webValueStamps.length && webValueStamps[value] == candStamp ? webPhiOfValue[value] : -1;

	function webRoot(phi:Int):Int {
		var root = phi;
		while (webParent[root] != root)
			root = webParent[root];
		while (webParent[phi] != root) {
			var next = webParent[phi];
			webParent[phi] = root;
			phi = next;
		}
		return root;
	}

	inline function webUnion(a:Int, b:Int):Void {
		var rootA = webRoot(a), rootB = webRoot(b);
		if (rootA != rootB)
			webParent[rootB] = rootA;
	}

	inline function invalidateWeb(phi:Int):Void
		webInvalid[webRoot(phi)] = true;

	/**
	 * Finds enum phi webs: connected `Phi`s (linked through each other and through shared inputs) whose every input is
	 * a non-escaping `MakeEnum` candidate or another phi of the web, and whose every use reads the enum (`EnumIndex`,
	 * `EnumField`), compares it with `ConstNull`, or is another phi of the web. Enum payloads are immutable, so each phi
	 * splits into one scalar phi per slot read (the tag and every `(constructor, field)` pair), fed by the constructor's
	 * operands. Returns the number of webs that hold at least one allocation.
	 *
	 * Soundness:
	 * - Every input is a fresh `MakeEnum` or a web phi, so no web value is null (`Equal(phi, ConstNull)` is false) and none
	 *   is shared with code outside the web; a `ConstNull` or any other input leaves the whole web as it is, since reading
	 *   the tag of null throws.
	 * - `EnumField(phi, constructor, field)` reads its payload only where the enum has that constructor (generated code
	 *   guards it with the enum's index); a phi input of another constructor supplies that slot's zero value, which no such
	 *   guarded read observes.
	 * - A slot's operands dominate their `MakeEnum`, which dominates the end of the predecessor it flows from, so the
	 *   scalar phi's inputs are available on every edge, exceptional edges included; zero and tag constants go in the
	 *   entry block.
	 * - With `preserveBindings`, a web whose phi a debug binding names is left whole.
	 */
	function findEnumPhiWebs():Int {
		var body = requireBody();
		webPhiRows.truncate(0);
		webPhiBlocks.truncate(0);
		webPhiValues.truncate(0);
		if (!body.mayContain(IrOpcode.Phi))
			return 0;
		var bound = false;
		for (index in 0...candValues.length)
			if (candPhiBound[index] && candStates[index] != STATE_ESCAPED)
				bound = true;
		if (!bound)
			return 0;
		var valueLimit = body.valueLimit();
		if (webValueStamps.length < valueLimit) {
			var from = webValueStamps.length;
			webValueStamps.resize(valueLimit);
			webPhiOfValue.resize(valueLimit);
			for (index in from...valueLimit)
				webValueStamps[index] = 0;
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var out = body.output(row);
				if (out.exists() && body.operandCount(row) > 0 && isEnumType(body.valueType(out))) {
					webValueStamps[out] = candStamp;
					webPhiOfValue[out] = webPhiRows.length;
					webPhiRows.push(row);
					webPhiBlocks.push(block);
					webPhiValues.push(out);
				}
				row = body.nextRow(row);
			}
		}
		var phiCount = webPhiRows.length;
		if (phiCount == 0)
			return 0;
		webParent.resize(phiCount);
		for (phi in 0...phiCount)
			webParent[phi] = phi;
		IrPassScratch.filledBools(webInvalid, phiCount, false);
		IrPassScratch.filledBools(webHasCand, phiCount, false);
		IrPassScratch.filledBools(webNeedsTag, phiCount, false);
		IrPassScratch.filledBools(webNeedsFalse, phiCount, false);
		IrPassScratch.filledInts(candWebPhi, candValues.length, -1);
		var open = IrPassScratch.filledBools(webOpen, phiCount, false);
		// Link each phi to the phis and candidates it reads; any other input opens it.
		for (phi in 0...phiCount) {
			var row = webPhiRows[phi], typeId = body.valueTypeId(IrValueId.of(webPhiValues[phi]));
			for (index in 0...body.operandCount(row)) {
				var input = body.resolve(body.operand(row, index));
				var other = webPhiOf(input);
				if (other >= 0) {
					webUnion(phi, other);
					continue;
				}
				var cand = lookupCandidate(input);
				if (cand >= 0 && candKinds[cand] == KIND_ENUM && candStates[cand] != STATE_ESCAPED
					&& candValues[cand] == input && body.valueTypeId(input) == typeId) {
					webHasCand[phi] = true;
					if (candWebPhi[cand] < 0)
						candWebPhi[cand] = phi;
					else
						webUnion(phi, candWebPhi[cand]);
					continue;
				}
				open[phi] = true;
			}
		}
		for (phi in 0...phiCount) {
			var root = webRoot(phi);
			if (open[phi])
				webInvalid[root] = true;
			if (webHasCand[phi])
				webHasCand[root] = true;
		}
		// A phi-bound candidate that no web phi links (it flows into a phi of another type) keeps its allocation.
		for (cand in 0...candValues.length)
			if (candPhiBound[cand] && candWebPhi[cand] < 0)
				candStates[cand] = STATE_ESCAPED;
		if (preserveBindings) {
			for (index in 0...body.bindingCount()) {
				var phi = webPhiOf(body.resolve(body.bindingValue(index)));
				if (phi >= 0)
					invalidateWeb(phi);
			}
		}
		slotRoots.truncate(0);
		slotTags.truncate(0);
		slotFields.truncate(0);
		slotTypeIds.truncate(0);
		slotTypes.truncate(0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (opIdx in 0...count) {
					var phi = webPhiOf(body.resolve(body.operand(row, opIdx)));
					if (phi < 0)
						continue;
					var root = webRoot(phi);
					if (webInvalid[root])
						continue;
					switch opcode {
						case IrOpcode.Phi if (webPhiOf(body.output(row)) >= 0):
						// A web phi reading another is linked into its web (`webUnion` above).
						case IrOpcode.EnumIndex if (count == 1):
							webNeedsTag[root] = true;
						case IrOpcode.EnumField if (count == 1):
							if (!addPayloadSlot(root, body.auxInt(row, 0), body.auxInt(row, 1), body.output(row)))
								webInvalid[root] = true;
						case IrOpcode.Equal if (isNullComparison(body, row, opIdx)):
							webNeedsFalse[root] = true;
						default:
							webInvalid[root] = true;
					}
				}
				row = body.nextRow(row);
			}
		}
		// Every constructor that feeds a slot must carry the field it is read as.
		for (cand in 0...candValues.length) {
			var phi = candWebPhi[cand];
			if (phi < 0)
				continue;
			var root = webRoot(phi);
			if (webInvalid[root])
				continue;
			var allocation = candRows[cand], tag = candEnumTags[cand];
			for (slot in 0...slotRoots.length) {
				if (slotRoots[slot] != root || slotTags[slot] != tag)
					continue;
				var field = slotFields[slot];
				if (field < 0 || field >= body.operandCount(allocation)
					|| body.valueTypeId(body.resolve(body.operand(allocation, field))) != slotTypeIds[slot]) {
					webInvalid[root] = true;
					break;
				}
			}
		}
		var webs = 0;
		for (phi in 0...phiCount) {
			if (webRoot(phi) != phi || !webHasCand[phi])
				continue;
			if (webInvalid[phi]) {
				for (cand in 0...candValues.length)
					if (candWebPhi[cand] >= 0 && webRoot(candWebPhi[cand]) == phi)
						candStates[cand] = STATE_ESCAPED;
				continue;
			}
			webs++;
		}
		return webs;
	}

	static inline function isEnumType(type:IrType):Bool
		return switch type {
			case Enum(_), EnumTag(_): true;
			default: false;
		};

	/**
	 * Records the payload slot `(tag, field)` read through web `root`; false when two reads disagree on its type or the
	 * type has no constant zero value (`supportedFieldType`) for the inputs of other constructors.
	 */
	function addPayloadSlot(root:Int, tag:Int, field:Int, reading:IrValueId):Bool {
		var body = requireBody(), typeId = body.valueTypeId(reading);
		for (slot in 0...slotRoots.length)
			if (slotRoots[slot] == root && slotTags[slot] == tag && slotFields[slot] == field)
				return slotTypeIds[slot] == typeId;
		var type = body.valueType(reading);
		if (!supportedFieldType(type, requireObjects()))
			return false;
		slotRoots.push(root);
		slotTags.push(tag);
		slotFields.push(field);
		slotTypeIds.push(typeId);
		slotTypes.push(type);
		return true;
	}

	/**
	 * Replaces every web `findEnumPhiWebs` accepts with scalar phis (tag and payload slots) and rewrites its reads,
	 * leaving its `MakeEnum` inputs to the next fixpoint round.
	 */
	function foldEnumPhiWebs():Int {
		if (findEnumPhiWebs() == 0)
			return 0;
		var body = requireBody(), entryAfter = -1;
		var entryRow = body.firstRow(0);
		while (entryRow >= 0 && body.opcode(entryRow) == IrOpcode.Phi) {
			entryAfter = entryRow;
			entryRow = body.nextRow(entryRow);
		}
		zeroBlock = 0;
		zeroAnchor = entryAfter;
		webTagKeys.truncate(0);
		webTagValues.truncate(0);
		webZeroTypeIds.truncate(0);
		webZeroValues.truncate(0);
		webFalse = -1;
		IrPassScratch.filledInts(webMemberOf, webPhiRows.length, -1);
		var folded = 0;
		for (root in 0...webPhiRows.length) {
			if (webRoot(root) != root || !webHasCand[root] || webInvalid[root])
				continue;
			foldEnumPhiWeb(root);
			folded++;
		}
		return folded;
	}

	function foldEnumPhiWeb(root:Int):Void {
		var body = requireBody();
		webMembers.truncate(0);
		for (phi in 0...webPhiRows.length)
			if (webRoot(phi) == root) {
				webMemberOf[phi] = webMembers.length;
				webMembers.push(phi);
			}
		webSlots.truncate(0);
		for (slot in 0...slotRoots.length)
			if (slotRoots[slot] == root)
				webSlots.push(slot);
		var needsTag = webNeedsTag[root],
			tagSlots = needsTag ? 1 : 0,
			slotsPerPhi = tagSlots + webSlots.length,
			provenance = body.position(webPhiRows[root]);
		// Allocate every scalar phi value first: web phis may read each other around loops.
		webSlotValues.resize(webMembers.length * slotsPerPhi);
		for (member in 0...webMembers.length) {
			var phiVal = IrValueId.of(webPhiValues[webMembers[member]]), name = body.valueName(phiVal);
			if (needsTag)
				webSlotValues[member * slotsPerPhi] = body.newValue(name + ".tag", body.typeId(I32));
			for (index in 0...webSlots.length) {
				var slot = webSlots[index];
				webSlotValues[member * slotsPerPhi + tagSlots + index] = body.newValue(name + "." + slotTags[slot] + "."
					+ slotFields[slot], slotTypeIds[slot]);
			}
		}
		for (member in 0...webMembers.length) {
			var phi = webMembers[member], phiRow = webPhiRows[phi], count = body.operandCount(phiRow);
			for (slotIndex in 0...slotsPerPhi) {
				// Constants are rows of their own, so the inputs are settled before the phi row is begun.
				webInputs.truncate(0);
				for (input in 0...count) {
					var value = body.resolve(body.operand(phiRow, input)), other = webPhiOf(value);
					if (other >= 0) {
						webInputs.push(webSlotValues[webMemberOf[other] * slotsPerPhi + slotIndex]);
						continue;
					}
					var cand = lookupCandidate(value), tag = candEnumTags[cand];
					if (slotIndex < tagSlots) {
						webInputs.push(webTag(tag, provenance));
						continue;
					}
					var slot = webSlots[slotIndex - tagSlots];
					webInputs.push(slotTags[slot] == tag ? body.resolve(body.operand(candRows[cand],
						slotFields[slot])) : webZero(slotTypeIds[slot], slotTypes[slot], provenance));
				}
				body.beginRow();
				for (value in webInputs)
					body.pushOperand(IrValueId.of(value));
				var start = 0;
				for (input in 0...count) {
					var at = body.pushInt(body.auxInt(phiRow, input));
					if (input == 0)
						start = at;
				}
				var scalar = IrValueId.of(webSlotValues[member * slotsPerPhi + slotIndex]);
				body.linkBefore(webPhiBlocks[phi], phiRow, body.endRow(IrOpcode.Phi, scalar, start, provenance));
			}
		}
		var falseVal = webNeedsFalse[root] ? webFalseValue(provenance) : IrValueId.of(-1);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if (opcode == IrOpcode.EnumIndex || opcode == IrOpcode.EnumField || opcode == IrOpcode.Equal) {
					var replacement = IrValueId.of(-1);
					for (opIdx in 0...body.operandCount(row)) {
						var phi = webPhiOf(body.resolve(body.operand(row, opIdx)));
						if (phi < 0 || webRoot(phi) != root)
							continue;
						var member = webMemberOf[phi];
						replacement = if (opcode == IrOpcode.EnumIndex) {
							IrValueId.of(webSlotValues[member * slotsPerPhi]);
						} else if (opcode == IrOpcode.EnumField) {
							IrValueId.of(webSlotValues[member * slotsPerPhi + tagSlots
								+ webSlotIndex(body.auxInt(row, 0), body.auxInt(row, 1))]);
						} else {
							falseVal;
						}
						break;
					}
					if (replacement.exists()) {
						body.alias(body.output(row), replacement);
						body.removeRow(block, row);
					}
				}
				row = next;
			}
		}
		for (phi in webMembers) {
			body.removeRow(webPhiBlocks[phi], webPhiRows[phi]);
			pruneBindingsFor(IrValueId.of(webPhiValues[phi]), -1);
		}
	}

	function webSlotIndex(tag:Int, field:Int):Int {
		for (index in 0...webSlots.length) {
			var slot = webSlots[index];
			if (slotTags[slot] == tag && slotFields[slot] == field)
				return index;
		}
		throw new InternalError('Escape SRoA read payload $tag.$field, which its enum web does not carry');
	}

	function webTag(tag:Int, provenance:IrPosition):IrValueId {
		for (index in 0...webTagKeys.length)
			if (webTagKeys[index] == tag)
				return IrValueId.of(webTagValues[index]);
		var body = requireBody(), value = body.newValue("$sroa.tag", body.typeId(I32));
		body.beginRow();
		linkEntryConstant(body.endRow(IrOpcode.ConstInt, value, tag, provenance));
		webTagKeys.push(tag);
		webTagValues.push(value);
		return value;
	}

	function webZero(typeId:Int, type:IrType, provenance:IrPosition):IrValueId {
		for (index in 0...webZeroTypeIds.length)
			if (webZeroTypeIds[index] == typeId)
				return IrValueId.of(webZeroValues[index]);
		var body = requireBody(), value = body.newValue("$sroa.zero", typeId);
		linkEntryConstant(zeroRow(body, value, IrTypeTools.valueType(type), provenance));
		webZeroTypeIds.push(typeId);
		webZeroValues.push(value);
		return value;
	}

	function webFalseValue(provenance:IrPosition):IrValueId {
		if (webFalse >= 0)
			return IrValueId.of(webFalse);
		var body = requireBody(), value = body.newValue("$sroa.nonnull", body.typeId(Bool));
		body.beginRow();
		linkEntryConstant(body.endRow(IrOpcode.ConstBool, value, 0, provenance));
		webFalse = value;
		return value;
	}

	/** Links a constant row after the entry block's phis and the constants placed there before it. */
	function linkEntryConstant(row:Int):Void {
		requireBody().linkAfter(zeroBlock, zeroAnchor, row);
		zeroAnchor = row;
	}

	inline function arrayCallKind(symId:Int):Int {
		var cached = symId >= 0 && symId < callAllocCache.length ? callAllocCache[symId] : 0;
		return cached != 0 ? cached : classifyArrayCallSymbol(symId);
	}

	inline function isArrayAllocSymbol(symId:Int):Bool
		return arrayCallKind(symId) == 2;

	inline function isArrayPushSymbol(symId:Int):Bool
		return arrayCallKind(symId) == 3;

	function classifyArrayCallSymbol(symId:Int):Int {
		if (symId < 0)
			return 1;
		if (symId >= callAllocCache.length) {
			var from = callAllocCache.length;
			callAllocCache.resize(symId + 1);
			for (i in from...callAllocCache.length)
				callAllocCache[i] = 0;
		}
		var name = IrSymbol.at(symId).name;
		var kind = if (IrReceiverCheck.allocatesArray(name)) 2 else if (StringTools.startsWith(name,
			"__array_push_")) 3 else 1;
		callAllocCache[symId] = kind;
		return kind;
	}

	static inline function isNullConst(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstNull;
	}

	static inline function isNullComparison(body:IrBody, row:Int, opIdx:Int):Bool {
		if (body.operandCount(row) != 2)
			return false;
		var other = body.resolve(body.operand(row, opIdx == 0 ? 1 : 0));
		return isNullConst(body, other);
	}

	inline function isObjectAlias(candIdx:Int, value:IrValueId):Bool
		return lookupCandidate(value) == candIdx;

	static inline function constIntValue(body:IrBody, value:IrValueId):Int {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstInt ? body.aux(def) : -1;
	}

	static inline function inBoundsConstIndex(body:IrBody, row:Int, len:Int):Bool {
		var def = body.definingRow(body.resolve(body.operand(row, 1)));
		if (def < 0 || body.opcode(def) != IrOpcode.ConstInt)
			return false;
		var elemIdx = body.aux(def);
		return elemIdx >= 0 && elemIdx < len;
	}

	/**
	 * Verifies array-specific invariants for a fixed-size `__array_alloc_*` candidate that survived the linear escape
	 * pass: unused `$receiver:check` output and dominance for multi-block uses.
	 */
	function verifySurvivingArray(candIdx:Int, array:IrValueId, home:Int, mode:Int):Bool {
		var body = requireBody(), receiverCheck = IrReceiverCheck.symbol();
		var element = switch body.valueType(array) {
			case Array(e): e;
			default: return false;
		};
		if (candHasReceiverCheck[candIdx] && !usedValuesReady) {
			markUsedValues();
			usedValuesReady = true;
		}
		readIndices.truncate(0);
		var finalLen = candArrayLens[candIdx];
		if (candHasArrayPush[candIdx]) {
			var heldTypeId = body.typeId(IrTypeTools.valueType(element));
			var curLen = candArrayLens[candIdx];
			var row = body.nextRow(candRows[candIdx]);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.Call && isArrayPushSymbol(body.aux(row)) && body.operandCount(row) == 2
					&& body.resolve(body.operand(row, 0)) == array) {
					if (curLen >= MAX_SAFE_LENGTH)
						return false;
					if (body.valueTypeId(body.resolve(body.operand(row, 1))) != heldTypeId)
						return false;
					curLen++;
				} else if ((opcode == IrOpcode.ArrayGet || opcode == IrOpcode.ArraySet)
					&& body.resolve(body.operand(row, 0)) == array) {
					if (!inBoundsConstIndex(body, row, curLen))
						return false;
					if (opcode == IrOpcode.ArrayGet
						&& !trackRead(readIndices, constIntValue(body, body.resolve(body.operand(row, 1)))))
						return false;
				} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck && body.operandCount(row) == 1
					&& body.resolve(body.operand(row, 0)) == array) {
					var out = body.output(row);
					if (out.exists() && usedValues.has(out))
						return false;
				}
				row = body.nextRow(row);
			}
			finalLen = curLen;
			candFinalArrayLens[candIdx] = finalLen;
			if (mode == STATE_SINGLE)
				return true;
		} else {
			candFinalArrayLens[candIdx] = finalLen;
		}
		var graph:Null<IrBodyGraph> = null, homeId = body.blockId(home);
		if (mode == STATE_MULTI) {
			graph = prepareGraph();
			if (!graph.contains(homeId) || !graph.isReachable(homeId))
				return false;
		}
		var startBlock = mode == STATE_SINGLE ? home : 0;
		var endBlock = mode == STATE_SINGLE ? home + 1 : body.blockCount();
		for (block in startBlock...endBlock) {
			if (candHasArrayPush[candIdx] && block == home)
				continue;
			var id = body.blockId(block), blockChecked = block == home;
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if ((opcode == IrOpcode.ArraySize || opcode == IrOpcode.ArrayGet || opcode == IrOpcode.ArraySet)
					&& body.resolve(body.operand(row, 0)) == array) {
					if (candHasArrayPush[candIdx] && (opcode == IrOpcode.ArrayGet || opcode == IrOpcode.ArraySet)
						&& !inBoundsConstIndex(body, row, finalLen))
						return false;
					if (opcode == IrOpcode.ArrayGet
						&& !trackRead(readIndices, constIntValue(body, body.resolve(body.operand(row, 1)))))
						return false;
					if (!blockChecked) {
						if (graph == null || !graph.contains(id) || !graph.isReachable(id)
							|| !dominates(homeId, id))
							return false;
						blockChecked = true;
					}
				} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck && body.operandCount(row) == 1
					&& body.resolve(body.operand(row, 0)) == array) {
					var out = body.output(row);
					if (out.exists() && usedValues.has(out))
						return false;
					if (!blockChecked) {
						if (graph == null || !graph.contains(id) || !graph.isReachable(id)
							|| !dominates(homeId, id))
							return false;
						blockChecked = true;
					}
				} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
					&& (body.resolve(body.operand(row, 0)) == array || body.resolve(body.operand(row, 1)) == array)) {
					if (!blockChecked) {
						if (graph == null || !graph.contains(id) || !graph.isReachable(id)
							|| !dominates(homeId, id))
							return false;
						blockChecked = true;
					}
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/**
	 * Verifies object-specific invariants for a `NewObject` candidate that survived the linear escape pass:
	 * known/supported fields (including inherited), unused `$receiver:check` output, and dominance for multi-block.
	 */
	function verifySurvivingObject(candIdx:Int, object:IrValueId, home:Int, mode:Int):Bool {
		if (!collectFields(candTypes[candIdx]))
			return false;
		var body = requireBody(), receiverCheck = IrReceiverCheck.symbol();
		if (candHasReceiverCheck[candIdx] && !usedValuesReady) {
			markUsedValues();
			usedValuesReady = true;
		}
		var graph:Null<IrBodyGraph> = null, homeId = body.blockId(home);
		if (mode == STATE_MULTI) {
			graph = prepareGraph();
			if (!graph.contains(homeId) || !graph.isReachable(homeId))
				return false;
		}
		var startBlock = mode == STATE_SINGLE ? home : 0;
		var endBlock = mode == STATE_SINGLE ? home + 1 : body.blockCount();
		for (block in startBlock...endBlock) {
			var id = body.blockId(block), blockChecked = block == home;
			var seenTry = false;
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.BeginTry)
					seenTry = true;
				if (opcode == IrOpcode.FieldGet || opcode == IrOpcode.FieldSet) {
					if (isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
						if (mode == STATE_MULTI && seenTry && opcode == IrOpcode.FieldSet)
							return false;
						if (fieldIndex(body.aux(row)) < 0)
							return false;
						if (!blockChecked) {
							if (graph == null || !graph.contains(id) || !graph.isReachable(id)
								|| !dominates(homeId, id))
								return false;
							blockChecked = true;
						}
					}
				} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck && body.operandCount(row) == 1
					&& isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
					var out = body.output(row);
					if (out.exists() && usedValues.has(out))
						return false;
					if (!blockChecked) {
						if (graph == null || !graph.contains(id) || !graph.isReachable(id)
							|| !dominates(homeId, id))
							return false;
						blockChecked = true;
					}
				} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
					&& (isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))
					|| isObjectAlias(candIdx, body.resolve(body.operand(row, 1))))) {
					if (!blockChecked) {
						if (graph == null || !graph.contains(id) || !graph.isReachable(id)
							|| !dominates(homeId, id))
							return false;
						blockChecked = true;
					}
				} else if ((opcode == IrOpcode.Upcast || opcode == IrOpcode.ExactCast) && body.operandCount(row) == 1
					&& isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
					if (!blockChecked) {
						if (graph == null || !graph.contains(id) || !graph.isReachable(id)
							|| !dominates(homeId, id))
							return false;
						blockChecked = true;
					}
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	function markUsedValues():Void {
		var body = requireBody();
		usedValues.clear();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (index in 0...body.operandCount(row))
					usedValues.add(body.resolve(body.operand(row, index)));
				row = body.nextRow(row);
			}
		}
		if (preserveBindings) {
			for (index in 0...body.bindingCount())
				usedValues.add(body.resolve(body.bindingValue(index)));
		}
	}

	/**
	 * Collects all fields of `descriptor` and its superclass chain into `this.fields` / `this.fieldSymbols`.
	 * Returns false if the hierarchy is incomplete or any field has unsupported default storage (e.g., an inline
	 * value-class field whose zero value is not a constant, or a raw pointer).
	 */
	function collectFields(typeName:String):Bool {
		var objects = requireObjects();
		fields.truncate(0);
		fieldSymbols.truncate(0);
		var current = objects.get(typeName), depth = 0;
		if (current == null || current.isValue)
			return false;
		while (current != null) {
			if (depth >= 64)
				return false;
			for (field in current.fields) {
				var sym = IrSymbol.of(field.name).id;
				if (fieldIndex(sym) >= 0)
					continue;
				if (!supportedFieldType(field.type, objects))
					return false;
				fields.push(field);
				fieldSymbols.push(sym);
			}
			var baseName = current.base;
			if (baseName == null)
				break;
			var base = objects.get(baseName);
			if (base == null)
				return false;
			current = base;
			depth++;
		}
		return true;
	}

	/** Whether an object of class `name` is one this pass takes apart: what `collectFields` accepts. */
	static function replaceableClass(name:String, objects:IrObjectTable):Bool {
		var current = objects.get(name), depth = 0;
		if (current == null || current.isValue)
			return false;
		while (current != null) {
			if (depth++ >= 64)
				return false;
			for (field in current.fields)
				if (!supportedFieldType(field.type, objects))
					return false;
			var baseName = current.base;
			if (baseName == null)
				return true;
			current = objects.get(baseName);
		}
		return false;
	}

	static function supportedFieldType(declared:IrType, objects:IrObjectTable):Bool {
		var held = IrTypeTools.valueType(declared);
		return switch held {
			case I32, I64, F32, F64, Bool, Dyn, Bytes, ManagedBytes, TypeRef, Array(_), Iterator(_), Virtual(_),
				Enum(_), EnumTag(_), Nullable(_), Function(_, _):
				true;
			case Obj(nameSym): var name = nameSym.name();
				var nested = objects.get(name);
				nested != null && !nested.isValue;
			default:
				false;
		};
	}

	function fieldIndex(symbol:Int):Int {
		for (index in 0...fieldSymbols.length)
			if (fieldSymbols[index] == symbol)
				return index;
		return -1;
	}

	/**
	 * A fresh, initialized object published on just one edge of a branch. Account for
	 * every operand, including phis and terminators, before moving its definition.
	 * A single-entry arm executes at most once per visit to the allocating block.
	 */
	function conditionalAllocation(apply:Bool):Bool {
		if (!maySink)
			return false;
		var body = requireBody();
		// Bound repeated walks of overlapping dominator subtrees and the extra inputs of wide joins.
		sinkBudget = 4 * (body.valueLimit() + body.blockCount());
		for (c in 0...candValues.length) {
			if (candKinds[c] != KIND_OBJECT || candStates[c] != STATE_ESCAPED || candHasCastAlias[c])
				continue;
			var home = candBlocks[c], branch = body.terminatorRow(home);
			if (branch < 0 || body.opcode(branch) != IrOpcode.Branch)
				continue;
			var object = IrValueId.of(candValues[c]), allocation = candRows[c];
			var localUses = initializerUses(c, object, allocation, branch);
			if (localUses < 0)
				continue;
			var graph = prepareGraph(), homeId = body.blockId(home);
			if (!graph.isReachable(homeId) || graph.successorCount(homeId) != 2)
				continue;
			for (edge in 0...2) {
				var arm = graph.successor(homeId, edge), other = graph.successor(homeId, 1 - edge);
				if (arm == other || arm == homeId || other == homeId || graph.indexOf(arm) == 0
					|| graph.predecessorCount(arm) != 1)
					continue;
				var uses = publishingArmUses(arm, object, candUses[c] - localUses);
				if (uses == 0)
					continue;
				var remaining = candUses[c] - localUses - uses;
				var bypass = graph.indexOf(other), exit = -1;
				if (remaining > 0) {
					// Only forward reads at the start of the other successor. At a join
					// the publication may have mutated the object, so read it again on
					// that edge, after all calls and before the unconditional jump.
					if (bypass == 0)
						continue;
					var inputs = graph.predecessorCount(other);
					if (inputs > 1) {
						if (inputs > 2) {
							// Several guards can jump straight to the same join. Moving past them
							// is safe only if the deeper arm still accounts for every arm use.
							arm = guardedArm(arm, other, inputs - 2);
							if (arm < 0 || publishingArmUses(arm, object, uses) != uses)
								continue;
						}
						// The guards account for all but one edge. The publishing region
						// must end in an unconditional jump so its reload runs only there.
						for (i in 0...inputs) {
							var from = graph.predecessor(other, i), block = graph.indexOf(from);
							if (body.opcode(body.terminatorRow(block)) == IrOpcode.Jump && dominates(arm, from)) {
								exit = block;
								break;
							}
						}
						if (exit < 0)
							continue;
					}
					var row = afterPhis(bypass);
					while (row >= 0 && body.opcode(row) == IrOpcode.FieldGet
						&& body.resolve(body.operand(row, 0)) == object) {
						var field = fieldIndex(body.aux(row));
						if (field < 0 || currentVal[field] < 0
							|| body.valueTypeId(body.output(row)) != body.valueTypeId(IrValueId.of(currentVal[field])))
							break;
						// Each forwarded field needs one extra phi input per additional guard.
						if (inputs > 2) {
							sinkBudget -= inputs - 2;
							if (sinkBudget < 0)
								break;
						}
						remaining--;
						row = body.nextRow(row);
					}
				}
				if (remaining != 0)
					continue;
				if (apply) {
					var target = graph.indexOf(arm);
					sinkObject(home, allocation, target, afterPhis(target), bypass, exit);
					pruneBindingsFor(object, -1);
				}
				return true;
			}
		}
		return false;
	}

	/**
	 * Check reads against the stores reaching them. A specialized call stays in place and takes scalar values.
	 * Any remaining object operand of the call fails the total use count, even for a partially specialized call.
	 */
	function initializerUses(c:Int, object:IrValueId, allocation:Int, branch:Int):Int {
		var body = requireBody(), row = body.nextRow(allocation), uses = 0;
		while (row != branch) {
			var op = body.opcode(row);
			if ((op == IrOpcode.FieldSet || op == IrOpcode.FieldGet) && body.resolve(body.operand(row, 0)) == object)
				uses++;
			else if (!scalarComputation(op)
				&& !(op == IrOpcode.Call && IrFreshArgumentClones.originalName(body.symbol(row).name) != null))
				return -1;
			row = body.nextRow(row);
		}
		if (uses == 0 || uses >= candUses[c] || !collectFields(candTypes[c]))
			return -1;
		IrPassScratch.filledInts(currentVal, fields.length, -1);
		row = body.nextRow(allocation);
		while (row != branch) {
			var op = body.opcode(row);
			if (op == IrOpcode.FieldSet || op == IrOpcode.FieldGet) {
				var field = fieldIndex(body.aux(row));
				if (field < 0 || fields[field].nativeLayout != null)
					return -1;
				switch fields[field].type {
					case I32, I64, F64, Bool:
					default: return -1;
				}
				if (op == IrOpcode.FieldGet) {
					if (currentVal[field] < 0
						|| body.valueTypeId(body.output(row)) != body.valueTypeId(IrValueId.of(currentVal[field])))
						return -1;
				} else
					currentVal[field] = body.resolve(body.operand(row, 1));
			}
			row = body.nextRow(row);
		}
		return uses;
	}

	function afterPhis(block:Int):Int {
		var body = requireBody(), row = body.firstRow(block);
		while (row >= 0 && body.opcode(row) == IrOpcode.Phi)
			row = body.nextRow(row);
		return row;
	}

	/** Follow single-entry branches whose other edge skips publication and goes directly to the join. */
	function guardedArm(arm:Int, join:Int, guards:Int):Int {
		var body = requireBody();
		for (_ in 0...guards) {
			if (--sinkBudget < 0 || body.opcode(body.terminatorRow(graph.indexOf(arm))) != IrOpcode.Branch
				|| graph.successorCount(arm) != 2)
				return -1;
			var left = graph.successor(arm, 0), right = graph.successor(arm, 1);
			if (left != join && right != join)
				return -1;
			arm = left == join ? right : left;
			if (arm == join || graph.indexOf(arm) == 0 || graph.predecessorCount(arm) != 1)
				return -1;
		}
		return arm;
	}

	/** Count uses dominated by the proposed new definition. Phi operands belong to incoming edges. */
	function publishingArmUses(arm:Int, object:IrValueId, limit:Int):Int {
		var body = requireBody(), uses = 0, published = false;
		work.truncate(0);
		work.push(arm);
		while (work.length > 0 && uses < limit) {
			var id = work.pop();
			if (id == null)
				break;
			var row = afterPhis(graph.indexOf(id));
			while (row >= 0) {
				if (--sinkBudget < 0)
					return 0;
				for (i in 0...body.operandCount(row))
					if (body.resolve(body.operand(row, i)) == object) {
						uses++;
						switch body.opcode(row) {
							case IrOpcode.Call, IrOpcode.GlobalSet, IrOpcode.Return, IrOpcode.ArraySet:
								published = true;
							case IrOpcode.FieldSet if (i == 1):
								published = true;
							default:
						}
					}
				row = body.nextRow(row);
			}
			for (i in 0...childCount[id])
				work.push(childList[childStart[id] + i]);
		}
		return published ? uses : 0;
	}

	static function scalarComputation(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstBool, IrOpcode.ConstFloat, IrOpcode.Add,
				IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitOr, IrOpcode.BitXor, IrOpcode.ShiftLeft,
				IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less, IrOpcode.LessEqual,
				IrOpcode.Equal: true;
			default: false;
		};

	function sinkObject(home:Int, allocation:Int, target:Int, first:Int, bypass:Int, exit:Int):Void {
		var body = requireBody(), object = body.output(allocation);
		// Replay stores in order. A clone's arguments see the values at its call,
		// even if a later store changes the same field before the branch.
		var row = allocation;
		while (row >= 0) {
			var next = body.nextRow(row);
			if (body.opcode(row) == IrOpcode.FieldGet) {
				body.alias(body.output(row), IrValueId.of(currentVal[requiredField(body.aux(row))]));
				body.removeRow(home, row);
			} else if (row == allocation || body.opcode(row) == IrOpcode.FieldSet) {
				if (row != allocation)
					currentVal[requiredField(body.aux(row))] = body.resolve(body.operand(row, 1));
				body.removeRow(home, row);
				body.linkBefore(target, first, row);
			}
			row = next;
		}
		row = afterPhis(bypass);
		while (row >= 0 && body.opcode(row) == IrOpcode.FieldGet && body.resolve(body.operand(row, 0)) == object) {
			var next = body.nextRow(row), output = body.output(row), symbol = body.aux(row), where = body.position(row);
			var local = IrValueId.of(currentVal[requiredField(symbol)]);
			body.removeRow(bypass, row);
			if (exit >= 0) {
				var loaded = body.newValue(body.valueName(output), body.valueTypeId(output));
				body.beginRow();
				body.pushOperand(object);
				body.linkBefore(exit, body.terminatorRow(exit),
					body.endRow(IrOpcode.FieldGet, loaded, symbol, where));
				body.beginRow();
				var join = body.blockId(bypass), start = -1;
				for (i in 0...graph.predecessorCount(join)) {
					var from = graph.predecessor(join, i);
					body.pushOperand(from == body.blockId(exit) ? loaded : local);
					var at = body.pushInt(from);
					if (i == 0)
						start = at;
				}
				body.linkAfter(bypass, -1, body.endRow(IrOpcode.Phi, output, start, where));
			} else
				body.alias(output, local);
			row = next;
		}
	}

	/** Single-block fast path for `NewObject` SRoA: no CFG graph or phis needed. */
	function replaceObjectSingleBlock(candIdx:Int, object:IrValueId, home:Int, allocation:Int):Void {
		var body = requireBody(), fieldCount = fields.length, receiverCheck = IrReceiverCheck.symbol();
		IrPassScratch.filledBools(fieldRead, fieldCount, false);
		var scan = body.nextRow(allocation);
		while (scan >= 0) {
			if (body.opcode(scan) == IrOpcode.FieldGet && isObjectAlias(candIdx, body.resolve(body.operand(scan, 0)))) {
				var field = fieldIndex(body.aux(scan));
				if (field >= 0)
					fieldRead[field] = true;
			}
			scan = body.nextRow(scan);
		}
		IrPassScratch.filledInts(currentVal, fieldCount, -1);
		IrPassScratch.filledInts(zeros, fieldCount, -1);
		zeroBlock = home;
		zeroAnchor = body.previousRow(allocation);
		var objectName = body.valueName(object), provenance = body.position(allocation), falseVal = -1;
		var row = body.nextRow(allocation);
		body.removeRow(home, allocation);
		while (row >= 0) {
			var next = body.nextRow(row), opcode = body.opcode(row);
			if (opcode == IrOpcode.FieldSet && isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
				var field = requiredField(body.aux(row));
				var value = body.resolve(body.operand(row, 1));
				if (fieldRead[field])
					value = normalizeStore(home, row, value, fields[field]);
				currentVal[field] = value;
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.FieldGet && isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
				var field = requiredField(body.aux(row));
				var known = currentVal[field];
				body.alias(body.output(row),
					IrValueId.of(known >= 0 ? known : zeroFor(field, fields[field], objectName, provenance)));
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck
				&& body.operandCount(row) == 1 && isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
				&& (isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))
				|| isObjectAlias(candIdx, body.resolve(body.operand(row, 1))))) {
				if (falseVal < 0)
					falseVal = emitFalse(objectName, provenance);
				body.alias(body.output(row), IrValueId.of(falseVal));
				body.removeRow(home, row);
			} else if ((opcode == IrOpcode.Upcast || opcode == IrOpcode.ExactCast) && body.operandCount(row) == 1
				&& isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
				body.removeRow(home, row);
			}
			row = next;
		}
	}

	/** Multi-block SSA construction for `NewObject` SRoA (dominance-frontier phis + dominator-tree renaming). */
	function replaceObjectMultiBlock(candIdx:Int, object:IrValueId, home:Int, allocation:Int):Bool {
		var body = requireBody(),
			graph = prepareGraph(),
			homeId = body.blockId(home),
			fieldCount = fields.length,
			receiverCheck = IrReceiverCheck.symbol();
		IrPassScratch.filledBools(fieldRead, fieldCount, false);
		writerFields.truncate(0);
		writerBlocks.truncate(0);
		var reads:Map<String, Bool> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), id = body.blockId(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if ((opcode == IrOpcode.FieldSet || opcode == IrOpcode.FieldGet)
					&& isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
					var field = requiredField(body.aux(row));
					if (opcode == IrOpcode.FieldSet) {
						var known = false;
						for (index in 0...writerFields.length)
							if (writerFields[index] == field && writerBlocks[index] == id) {
								known = true;
								break;
							}
						if (!known) {
							writerFields.push(field);
							writerBlocks.push(id);
						}
					} else {
						reads.set(fields[field].name, true);
						fieldRead[field] = true;
					}
				}
				row = body.nextRow(row);
			}
		}
		phiBlocks.truncate(0);
		phiFields.truncate(0);
		phiValues.truncate(0);
		phiInputs.truncate(0);
		for (name in reads.keys()) {
			var field = fieldByName(name);
			stamp++;
			var definedStamp = stamp;
			stamp++;
			var placedStamp = stamp;
			work.truncate(0);
			work.push(homeId);
			defined[homeId] = definedStamp;
			for (index in 0...writerFields.length) {
				var writer = writerBlocks[index];
				if (writerFields[index] == field && defined[writer] != definedStamp) {
					defined[writer] = definedStamp;
					work.push(writer);
				}
			}
			while (work.length > 0) {
				var current = work.pop();
				if (current == null)
					break;
				if (!graph.isReachable(current))
					continue;
				var entry = frontierHead[current];
				while (entry >= 0) {
					var target = frontierTargets[entry];
					entry = frontierNext[entry];
					if (placed[target] == placedStamp || target == homeId || !dominates(homeId, target))
						continue;
					placed[target] = placedStamp;
					var phis = phisAt[target];
					if (phis == null) {
						phis = [];
						phisAt[target] = phis;
					}
					phis.set(name, phiBlocks.length);
					phiBlocks.push(target);
					phiFields.push(field);
					if (defined[target] != definedStamp) {
						defined[target] = definedStamp;
						work.push(target);
					}
				}
			}
		}
		var objectName = body.valueName(object), provenance = body.position(allocation), falseVal = -1;
		for (index in 0...phiBlocks.length) {
			var field = fields[phiFields[index]];
			phiValues.push(body.newValue(objectName + "." + field.name,
				body.typeId(IrTypeTools.valueType(field.type))));
		}
		IrPassScratch.filledInts(zeros, fieldCount, -1);
		IrPassScratch.filledInts(state, body.blockCount() * fieldCount, -1);
		zeroBlock = home;
		zeroAnchor = body.previousRow(allocation);
		work.truncate(0);
		workParents.truncate(0);
		work.push(homeId);
		workParents.push(-1);
		while (work.length > 0) {
			var id = work.pop(), parent = workParents.pop();
			if (id == null || parent == null)
				break;
			if (!graph.contains(id))
				throw new InternalError("Escape SRoA walked to an unknown block");
			var block = graph.indexOf(id), base = block * fieldCount;
			for (field in 0...fieldCount)
				state[base + field] = parent < 0 ? -1 : state[parent * fieldCount + field];
			var phis = phisAt[id];
			if (phis != null)
				for (_ => phi in phis)
					state[base + phiFields[phi]] = phiValues[phi];
			var row = body.firstRow(block);
			if (id == homeId) {
				row = body.nextRow(allocation);
				body.removeRow(block, allocation);
			}
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if ((opcode == IrOpcode.FieldSet || opcode == IrOpcode.FieldGet)
					&& isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
					var field = requiredField(body.aux(row));
					if (opcode == IrOpcode.FieldSet) {
						var value = body.resolve(body.operand(row, 1));
						if (fieldRead[field])
							value = normalizeStore(block, row, value, fields[field]);
						state[base + field] = value;
					} else {
						var known = state[base + field];
						body.alias(body.output(row),
							IrValueId.of(known >= 0 ? known : zeroFor(field, fields[field], objectName, provenance)));
					}
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck
					&& body.operandCount(row) == 1 && isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
					&& (isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))
					|| isObjectAlias(candIdx, body.resolve(body.operand(row, 1))))) {
					if (falseVal < 0)
						falseVal = emitFalse(objectName, provenance);
					body.alias(body.output(row), IrValueId.of(falseVal));
					body.removeRow(block, row);
				} else if ((opcode == IrOpcode.Upcast || opcode == IrOpcode.ExactCast) && body.operandCount(row) == 1
					&& isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
					body.removeRow(block, row);
				}
				row = next;
			}
			for (edge in 0...graph.successorCount(id)) {
				var successor = graph.successor(id, edge), successorPhis = phisAt[successor];
				if (successorPhis != null)
					for (_ => phi in successorPhis) {
						var field = phiFields[phi], known = state[base + field];
						phiInputs.push(phi);
						phiInputs.push(id);
						phiInputs.push(known >= 0 ? known : zeroFor(field, fields[field], objectName, provenance));
					}
			}
			var index = childCount[id];
			while (index > 0) {
				work.push(childList[childStart[id] + --index]);
				workParents.push(block);
			}
		}
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), phis = phisAt[id];
			if (phis == null)
				continue;
			var after = -1;
			for (_ => phi in phis) {
				body.beginRow();
				var inputCount = Std.int(phiInputs.length / 3);
				for (input in 0...inputCount)
					if (phiInputs[input * 3] == phi)
						body.pushOperand(IrValueId.of(phiInputs[input * 3 + 2]));
				var start = 0, first = true;
				for (input in 0...inputCount)
					if (phiInputs[input * 3] == phi) {
						var at = body.pushInt(phiInputs[input * 3 + 1]);
						if (first)
							start = at;
						first = false;
					}
				var row = body.endRow(IrOpcode.Phi, IrValueId.of(phiValues[phi]), start, provenance);
				body.linkAfter(block, after, row);
				after = row;
			}
			phisAt[id] = null;
		}
		return true;
	}

	/** Single-block fast path for fixed-size `__array_alloc_*` SRoA (with optional fixed-count pushes). */
	function replaceArraySingleBlock(array:IrValueId, home:Int, allocation:Int, initLen:Int):Void {
		var body = requireBody(), receiverCheck = IrReceiverCheck.symbol();
		var element = switch body.valueType(array) {
			case Array(e): e;
			default: throw new InternalError("Escape SRoA expected Array type for array candidate");
		};
		IrPassScratch.filledInts(currentVal, readIndices.length, -1);
		IrPassScratch.filledInts(zeros, readIndices.length, -1);
		zeroBlock = home;
		zeroAnchor = body.previousRow(allocation);
		var arrayName = body.valueName(array),
			provenance = body.position(allocation),
			curLen = initLen,
			sizeVal = -1,
			sizeValLen = -1,
			falseVal = -1;
		var row = body.nextRow(allocation);
		body.removeRow(home, allocation);
		while (row >= 0) {
			var next = body.nextRow(row), opcode = body.opcode(row);
			if (opcode == IrOpcode.ArraySet && body.resolve(body.operand(row, 0)) == array) {
				var slot = readIndices.indexOf(constIntValue(body, body.resolve(body.operand(row, 1))));
				var value = body.resolve(body.operand(row, 2));
				if (slot >= 0)
					currentVal[slot] = normalizeStoreType(home, row, value, element, null);
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.ArrayGet && body.resolve(body.operand(row, 0)) == array) {
				var slot = readIndices.indexOf(constIntValue(body, body.resolve(body.operand(row, 1))));
				var known = currentVal[slot];
				body.alias(body.output(row),
					IrValueId.of(known >= 0 ? known : zeroForElement(slot, element, arrayName, provenance)));
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.ArraySize && body.resolve(body.operand(row, 0)) == array) {
				if (sizeVal < 0 || sizeValLen != curLen) {
					sizeVal = emitArrayLength(curLen, arrayName, provenance);
					sizeValLen = curLen;
				}
				body.alias(body.output(row), IrValueId.of(sizeVal));
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.Call && isArrayPushSymbol(body.aux(row))
				&& body.operandCount(row) == 2 && body.resolve(body.operand(row, 0)) == array) {
				var slot = readIndices.indexOf(curLen);
				curLen++;
				var value = body.resolve(body.operand(row, 1));
				if (slot >= 0)
					currentVal[slot] = normalizeStoreType(home, row, value, element, null);
				var out = body.output(row);
				if (out.exists()) {
					if (sizeVal < 0 || sizeValLen != curLen) {
						sizeVal = emitArrayLength(curLen, arrayName, provenance);
						sizeValLen = curLen;
					}
					body.alias(out, IrValueId.of(sizeVal));
				}
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck
				&& body.operandCount(row) == 1 && body.resolve(body.operand(row, 0)) == array) {
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
				&& (body.resolve(body.operand(row, 0)) == array || body.resolve(body.operand(row, 1)) == array)) {
				if (falseVal < 0)
					falseVal = emitFalse(arrayName, provenance);
				body.alias(body.output(row), IrValueId.of(falseVal));
				body.removeRow(home, row);
			}
			row = next;
		}
	}

	/** Multi-block SSA construction for fixed-size `__array_alloc_*` SRoA (with optional home-block pushes). */
	function replaceArrayMultiBlock(array:IrValueId, home:Int, allocation:Int, initLen:Int, finalLen:Int):Bool {
		var body = requireBody(),
			graph = prepareGraph(),
			homeId = body.blockId(home),
			receiverCheck = IrReceiverCheck.symbol();
		var element = switch body.valueType(array) {
			case Array(e): e;
			default: return false;
		};
		var len = readIndices.length;
		writerFields.truncate(0);
		writerBlocks.truncate(0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), id = body.blockId(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.ArraySet
					&& body.resolve(body.operand(row, 0)) == array) {
					var slot = readIndices.indexOf(constIntValue(body, body.resolve(body.operand(row, 1))));
					if (slot >= 0) {
						var known = false;
						for (index in 0...writerFields.length)
							if (writerFields[index] == slot && writerBlocks[index] == id) {
								known = true;
								break;
							}
						if (!known) {
							writerFields.push(slot);
							writerBlocks.push(id);
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		phiBlocks.truncate(0);
		phiFields.truncate(0);
		phiValues.truncate(0);
		phiInputs.truncate(0);
		for (slot in 0...len) {
			var slotKey = Std.string(slot);
			stamp++;
			var definedStamp = stamp;
			stamp++;
			var placedStamp = stamp;
			work.truncate(0);
			work.push(homeId);
			defined[homeId] = definedStamp;
			for (index in 0...writerFields.length) {
				var writer = writerBlocks[index];
				if (writerFields[index] == slot && defined[writer] != definedStamp) {
					defined[writer] = definedStamp;
					work.push(writer);
				}
			}
			while (work.length > 0) {
				var current = work.pop();
				if (current == null)
					break;
				if (!graph.isReachable(current))
					continue;
				var entry = frontierHead[current];
				while (entry >= 0) {
					var target = frontierTargets[entry];
					entry = frontierNext[entry];
					if (placed[target] == placedStamp || target == homeId || !dominates(homeId, target))
						continue;
					placed[target] = placedStamp;
					var phis = phisAt[target];
					if (phis == null) {
						phis = [];
						phisAt[target] = phis;
					}
					phis.set(slotKey, phiBlocks.length);
					phiBlocks.push(target);
					phiFields.push(slot);
					if (defined[target] != definedStamp) {
						defined[target] = definedStamp;
						work.push(target);
					}
				}
			}
		}
		var arrayName = body.valueName(array),
			provenance = body.position(allocation),
			heldTypeId = body.typeId(IrTypeTools.valueType(element)),
			sizeVal = -1,
			sizeValLen = -1,
			falseVal = -1;
		for (index in 0...phiBlocks.length)
			phiValues.push(body.newValue(arrayName + "." + phiFields[index], heldTypeId));
		IrPassScratch.filledInts(zeros, len, -1);
		IrPassScratch.filledInts(state, body.blockCount() * len, -1);
		zeroBlock = home;
		zeroAnchor = body.previousRow(allocation);
		work.truncate(0);
		workParents.truncate(0);
		work.push(homeId);
		workParents.push(-1);
		while (work.length > 0) {
			var id = work.pop(), parent = workParents.pop();
			if (id == null || parent == null)
				break;
			if (!graph.contains(id))
				throw new InternalError("Escape SRoA walked to an unknown block");
			var block = graph.indexOf(id), base = block * len;
			for (slot in 0...len)
				state[base + slot] = parent < 0 ? -1 : state[parent * len + slot];
			var phis = phisAt[id];
			if (phis != null)
				for (_ => phi in phis)
					state[base + phiFields[phi]] = phiValues[phi];
			var row = body.firstRow(block), curLen = finalLen;
			if (id == homeId) {
				curLen = initLen;
				row = body.nextRow(allocation);
				body.removeRow(block, allocation);
			}
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if ((opcode == IrOpcode.ArraySet || opcode == IrOpcode.ArrayGet)
					&& body.resolve(body.operand(row, 0)) == array) {
					var slot = readIndices.indexOf(constIntValue(body, body.resolve(body.operand(row, 1))));
					if (opcode == IrOpcode.ArraySet) {
						var value = body.resolve(body.operand(row, 2));
						if (slot >= 0)
							state[base + slot] = normalizeStoreType(block, row, value, element, null);
					} else {
						var known = state[base + slot];
						body.alias(body.output(row),
							IrValueId.of(known >= 0 ? known : zeroForElement(slot, element, arrayName, provenance)));
					}
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.ArraySize && body.resolve(body.operand(row, 0)) == array) {
					if (sizeVal < 0 || sizeValLen != curLen) {
						sizeVal = emitArrayLength(curLen, arrayName, provenance);
						sizeValLen = curLen;
					}
					body.alias(body.output(row), IrValueId.of(sizeVal));
					body.removeRow(block, row);
				} else if (id == homeId && opcode == IrOpcode.Call && isArrayPushSymbol(body.aux(row))
					&& body.operandCount(row) == 2 && body.resolve(body.operand(row, 0)) == array) {
					var slot = readIndices.indexOf(curLen);
					curLen++;
					var value = body.resolve(body.operand(row, 1));
					if (slot >= 0)
						state[base + slot] = normalizeStoreType(block, row, value, element, null);
					var out = body.output(row);
					if (out.exists()) {
						if (sizeVal < 0 || sizeValLen != curLen) {
							sizeVal = emitArrayLength(curLen, arrayName, provenance);
							sizeValLen = curLen;
						}
						body.alias(out, IrValueId.of(sizeVal));
					}
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck
					&& body.operandCount(row) == 1 && body.resolve(body.operand(row, 0)) == array) {
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
					&& (body.resolve(body.operand(row, 0)) == array || body.resolve(body.operand(row, 1)) == array)) {
					if (falseVal < 0)
						falseVal = emitFalse(arrayName, provenance);
					body.alias(body.output(row), IrValueId.of(falseVal));
					body.removeRow(block, row);
				}
				row = next;
			}
			for (edge in 0...graph.successorCount(id)) {
				var successor = graph.successor(id, edge), successorPhis = phisAt[successor];
				if (successorPhis != null)
					for (_ => phi in successorPhis) {
						var slot = phiFields[phi], known = state[base + slot];
						phiInputs.push(phi);
						phiInputs.push(id);
						phiInputs.push(known >= 0 ? known : zeroForElement(slot, element, arrayName, provenance));
					}
			}
			var index = childCount[id];
			while (index > 0) {
				work.push(childList[childStart[id] + --index]);
				workParents.push(block);
			}
		}
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), phis = phisAt[id];
			if (phis == null)
				continue;
			var after = -1;
			for (_ => phi in phis) {
				body.beginRow();
				var inputCount = Std.int(phiInputs.length / 3);
				for (input in 0...inputCount)
					if (phiInputs[input * 3] == phi)
						body.pushOperand(IrValueId.of(phiInputs[input * 3 + 2]));
				var start = 0, first = true;
				for (input in 0...inputCount)
					if (phiInputs[input * 3] == phi) {
						var at = body.pushInt(phiInputs[input * 3 + 1]);
						if (first)
							start = at;
						first = false;
					}
				var row = body.endRow(IrOpcode.Phi, IrValueId.of(phiValues[phi]), start, provenance);
				body.linkAfter(block, after, row);
				after = row;
			}
			phisAt[id] = null;
		}
		return true;
	}

	function emitArrayLength(len:Int, arrayName:String, provenance:IrPosition):Int {
		var body = requireBody();
		var value = body.newValue(arrayName + ".length", body.typeId(I32));
		body.beginRow();
		var row = body.endRow(IrOpcode.ConstInt, value, len, provenance);
		body.linkAfter(zeroBlock, zeroAnchor, row);
		zeroAnchor = row;
		return value;
	}

	function emitFalse(name:String, provenance:IrPosition):Int {
		var body = requireBody();
		var value = body.newValue(name + ".isNull", body.typeId(Bool));
		body.beginRow();
		var row = body.endRow(IrOpcode.ConstBool, value, 0, provenance);
		body.linkAfter(zeroBlock, zeroAnchor, row);
		zeroAnchor = row;
		return value;
	}

	function zeroForElement(slot:Int, declared:IrType, arrayName:String, provenance:IrPosition):Int {
		var body = requireBody();
		var known = zeros[slot];
		if (known >= 0)
			return known;
		var held = IrTypeTools.valueType(declared),
			value = body.newValue(arrayName + "." + slot, body.typeId(held));
		zeros[slot] = value;
		var row = zeroRow(body, value, held, provenance);
		body.linkAfter(zeroBlock, zeroAnchor, row);
		zeroAnchor = row;
		return value;
	}

	/** Replaces a non-escaping `MakeEnum` and all its `EnumIndex`/`EnumField`/`Equal(..., ConstNull)` uses across any CFG. */
	function replaceEnum(enumVal:IrValueId, home:Int, allocation:Int):Void {
		var body = requireBody(),
			tag = body.auxInt(allocation, 1),
			provenance = body.position(allocation);
		enumUseBlocks.truncate(0);
		enumUseRows.truncate(0);
		var needsTag = false, needsFalse = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if ((opcode == IrOpcode.EnumIndex || opcode == IrOpcode.EnumField)
					&& body.resolve(body.operand(row, 0)) == enumVal) {
					enumUseBlocks.push(block);
					enumUseRows.push(row);
					if (opcode == IrOpcode.EnumIndex)
						needsTag = true;
				} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
					&& (body.resolve(body.operand(row, 0)) == enumVal
					|| body.resolve(body.operand(row, 1)) == enumVal)) {
					enumUseBlocks.push(block);
					enumUseRows.push(row);
					needsFalse = true;
				}
				row = body.nextRow(row);
			}
		}
		var tagValue = IrValueId.of(-1), falseValue = IrValueId.of(-1);
		if (needsTag) {
			tagValue = body.newValue(body.valueName(enumVal) + ".tag", body.typeId(I32));
			body.beginRow();
			var tagRow = body.endRow(IrOpcode.ConstInt, tagValue, tag, provenance);
			body.linkBefore(home, allocation, tagRow);
		}
		if (needsFalse) {
			falseValue = body.newValue(body.valueName(enumVal) + ".isNull", body.typeId(Bool));
			body.beginRow();
			var falseRow = body.endRow(IrOpcode.ConstBool, falseValue, 0, provenance);
			body.linkBefore(home, allocation, falseRow);
		}
		for (index in 0...enumUseRows.length) {
			var block = enumUseBlocks[index], row = enumUseRows[index];
			var opcode = body.opcode(row);
			if (opcode == IrOpcode.EnumIndex) {
				body.alias(body.output(row), tagValue);
			} else if (opcode == IrOpcode.EnumField) {
				var fieldIdx = body.auxInt(row, 1);
				body.alias(body.output(row), body.resolve(body.operand(allocation, fieldIdx)));
			} else {
				body.alias(body.output(row), falseValue);
			}
			body.removeRow(block, row);
		}
		body.removeRow(home, allocation);
	}

	function prepareGraph():IrBodyGraph {
		var graph = this.graph;
		if (graphReady)
			return graph;
		graphReady = true;
		var body = requireBody();
		graph.reset(body);
		var size = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= size)
				size = body.blockId(block) + 1;
		IrPassScratch.filledInts(frontierHead, size, -1);
		IrPassScratch.filledInts(frontierTail, size, -1);
		frontierNext.truncate(0);
		frontierTargets.truncate(0);
		var order = graph.order;
		for (id in order) {
			if (graph.predecessorCount(id) < 2)
				continue;
			for (index in 0...graph.predecessorCount(id)) {
				var runner = graph.predecessor(id, index), guard = 0;
				while (graph.isReachable(runner) && runner != graph.immediateDominator(id) && guard <= order.length) {
					addFrontier(runner, id);
					var parent = graph.immediateDominator(runner);
					if (parent < 0 || parent == runner)
						break;
					runner = parent;
					guard++;
				}
			}
		}
		IrPassScratch.filledInts(childStart, size, 0);
		IrPassScratch.filledInts(childCount, size, 0);
		for (id in order) {
			var parent = graph.immediateDominator(id);
			if (parent >= 0 && parent != id)
				childCount[parent]++;
		}
		var offset = 0;
		for (id in 0...size) {
			childStart[id] = offset;
			offset += childCount[id];
			childCount[id] = 0;
		}
		childList.resize(offset);
		for (id in order) {
			var parent = graph.immediateDominator(id);
			if (parent >= 0 && parent != id)
				childList[childStart[parent] + childCount[parent]++] = id;
		}
		while (phisAt.length < size)
			phisAt.push(null);
		while (defined.length < size) {
			defined.push(0);
			placed.push(0);
		}
		return graph;
	}

	function addFrontier(block:Int, target:Int):Void {
		var entry = frontierHead[block];
		while (entry >= 0) {
			if (frontierTargets[entry] == target)
				return;
			entry = frontierNext[entry];
		}
		var added = frontierTargets.length;
		frontierTargets.push(target);
		frontierNext.push(-1);
		if (frontierTail[block] >= 0)
			frontierNext[frontierTail[block]] = added;
		else
			frontierHead[block] = added;
		frontierTail[block] = added;
	}

	function dominates(ancestor:Int, block:Int):Bool {
		var current = block, guard = 0, limit = graph.order.length;
		while (guard <= limit) {
			if (current == ancestor)
				return true;
			var parent = graph.immediateDominator(current);
			if (parent < 0 || parent == current)
				return false;
			current = parent;
			guard++;
		}
		return false;
	}

	function requiredField(symbol:Int):Int {
		var field = fieldIndex(symbol);
		if (field < 0)
			throw new InternalError('Escape SRoA met field "${IrSymbol.at(symbol).name}", which its object does not have');
		return field;
	}

	function fieldByName(name:String):Int {
		for (index in 0...fields.length)
			if (fields[index].name == name)
				return index;
		throw new InternalError('Escape SRoA read field "$name", which its object does not have');
	}

	function zeroFor(field:Int, declared:IrObjectField, objectName:String, provenance:IrPosition):Int {
		var body = requireBody();
		var known = zeros[field];
		if (known >= 0)
			return known;
		var held = IrTypeTools.valueType(declared.type),
			value = body.newValue(objectName + "." + declared.name, body.typeId(held));
		zeros[field] = value;
		var row = zeroRow(body, value, held, provenance);
		body.linkAfter(zeroBlock, zeroAnchor, row);
		zeroAnchor = row;
		return value;
	}

	static function zeroRow(body:IrBody, output:IrValueId, type:IrType, provenance:IrPosition):Int {
		body.beginRow();
		return switch type {
			case F32, F64: body.endRow(IrOpcode.ConstFloat, output, body.addFloat(0.0), provenance);
			case Bool: body.endRow(IrOpcode.ConstBool, output, 0, provenance);
			case I32, I64: body.endRow(IrOpcode.ConstInt, output, 0, provenance);
			default: body.endRow(IrOpcode.ConstNull, output, 0, provenance);
		};
	}

	function normalizeStore(block:Int, row:Int, value:IrValueId, field:IrObjectField):IrValueId
		return normalizeStoreType(block, row, value, field.type, field.nativeLayout);

	function normalizeStoreType(block:Int, row:Int, value:IrValueId, declared:IrType,
			nativeLayout:Null<IrObjectFieldNativeLayout>):IrValueId
		return IrStoreNormalization.normalize(requireBody(), block, row, value, declared, nativeLayout);
}
