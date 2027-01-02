package compiler.ir.passes.scalars;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFieldStorage;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.TypeKey;
import compiler.ir.analysis.IrDominanceTree;
import compiler.ir.analysis.IrExactValues;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import std.text.StringBuilder;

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
	static final threadWorker = new std.thread.ThreadLocal<Null<IrBodyEscapeSroa>>();

	static function worker():IrBodyEscapeSroa {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrBodyEscapeSroa();
			threadWorker.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached SRoA scratch buffers. */
	public static function releaseThreadScratch():Void
		threadWorker.value = null;

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var objects = context.scalarObjects;
		if (objects == null)
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var stats = HostEnv.variable("HAXEON_IR_ESCAPE_SROA_STATS");
		var statsEnabled = stats != null && !stats.isEmpty() && stats != "0";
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
		return fn.mayContain(IrOpcode.NewArray) && fn.mayContain(IrOpcode.ConstInt)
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
		var edit = IrBodyEdit.open(body, scratch.bodyBuilder);
		engine.runOn(edit.acquire(scratch.bodyBuilder), objects, preserveBindings);
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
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
		var edit = IrBodyEdit.open(body, localScratch.bodyBuilder);
		engine.runOn(edit.acquire(localScratch.bodyBuilder), objects, preserveBindings);
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		if (statsEnabled) {
			eliminatedObjects += engine.lastEliminatedObjects;
			eliminatedEnums += engine.lastEliminatedEnums;
			eliminatedArrays += engine.lastEliminatedArrays;
			eliminatedFunctions++;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("Escape SRoA asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (statsEnabled) {
			var total = eliminatedObjects + eliminatedEnums + eliminatedArrays;
			ErrorStream.write('IR_ESCAPE_SROA objects=$eliminatedObjects enums=$eliminatedEnums arrays=$eliminatedArrays total=$total functions=$eliminatedFunctions\n');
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
				} else if (opcode == IrOpcode.NewArray && body.output(row).exists()) {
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
		var buf = new StringBuilder();
		buf.append(current.name);
		buf.append(current.isValue ? ":V" : ":R");
		for (field in current.fields) {
			buf.append(";");
			buf.append(field.name);
			buf.append("=");
			buf.append(TypeKey.of(field.type).toString());
			var native = IrFieldStorage.scalar(field.type, field.nativeLayout);
			if (native != null) {
				buf.append(":");
				buf.append('${native.size}');
				buf.append(native.signed ? "s" : "u");
			}
			var held = IrTypeTools.valueType(field.type);
			switch held {
				case Obj(nestedNameSym): var nestedName = nestedNameSym.name();
					var nested = objects.get(nestedName);
					buf.append(nested == null || nested.isValue ? ":val" : ":ref");
				default:
			}
		}
		var baseName = current.base;
		if (baseName != null) {
			var base = objects.get(baseName);
			if (base == null) {
				buf.append(";missing:");
				buf.append(baseName);
			} else if (depth + 1 < 64) {
				var baseSig = objectLayoutSignatureCached(baseName, objects, cache, depth + 1);
				if (!baseSig.isEmpty()) {
					buf.append(";");
					buf.append(baseSig);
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
@:allow(compiler.ir.passes.scalars.IrEscapeSroaPhiWebs)
@:allow(compiler.ir.passes.scalars.IrEscapeSroaRewrite)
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

	/** Per-thread cache from call symbol id -> 0 (unknown), 1 (other), 3 (`__array_push_*`). */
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
	final domTree = new IrDominanceTree();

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
			&& (IrEscapeSroaPhiWebs.findObjectPhiWebs(this) > 0 || IrEscapeSroaPhiWebs.findNullCheckPhis(this) > 0
			|| IrEscapeSroaPhiWebs.findEnumPhiWebs(this) > 0))
			found = true;
		if (!found)
			found = IrEscapeSroaRewrite.conditionalAllocation(this, false);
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
						IrEscapeSroaRewrite.replaceEnum(this, value, home, allocation);
						pruneBindingsFor(value, -1);
						lastEliminatedEnums++;
						roundChanged = true;
					} else if (kind == KIND_OBJECT) {
						if (verifySurvivingObject(index, value, home, st)) {
							if (st == STATE_SINGLE) {
								IrEscapeSroaRewrite.replaceObjectSingleBlock(this, index, value, home, allocation);
								pruneBindingsFor(value, candHasCastAlias[index] ? index : -1);
								lastEliminatedObjects++;
								roundChanged = true;
							} else if (IrEscapeSroaRewrite.replaceObjectMultiBlock(this, index, value, home,
								allocation)) {
								pruneBindingsFor(value, candHasCastAlias[index] ? index : -1);
								lastEliminatedObjects++;
								roundChanged = true;
							}
						}
					} else if (verifySurvivingArray(index, value, home, st)) {
						if (st == STATE_SINGLE) {
							IrEscapeSroaRewrite.replaceArraySingleBlock(this, value, home, allocation,
								candArrayLens[index]);
							pruneBindingsFor(value, -1);
							lastEliminatedArrays++;
							roundChanged = true;
						} else if (IrEscapeSroaRewrite.replaceArrayMultiBlock(this, value, home, allocation,
							candArrayLens[index],
							candFinalArrayLens[index])) {
							pruneBindingsFor(value, -1);
							lastEliminatedArrays++;
							roundChanged = true;
						}
					}
				}
			}
			if (!roundChanged && IrEscapeSroaPhiWebs.foldObjectPhiWebs(this) > 0)
				roundChanged = true;
			if (!roundChanged && IrEscapeSroaPhiWebs.foldNullCheckPhis(this) > 0)
				roundChanged = true;
			if (!roundChanged && IrEscapeSroaPhiWebs.foldEnumPhiWebs(this) > 0)
				roundChanged = true;
			if (!roundChanged && IrEscapeSroaRewrite.conditionalAllocation(this, true))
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
		IrEscapeSroaPhiWebs.clearObjectPhiWebs(this);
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
		var scanArrays = body.mayContain(IrOpcode.NewArray)
			&& body.mayContain(IrOpcode.ConstInt)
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
					case IrOpcode.NewArray if (scanArrays && body.output(row).exists()):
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
							case IrOpcode.NullCheck if (count == 1 && opIdx == 0):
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
							case IrOpcode.NullCheck if (count == 1 && opIdx == 0):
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

	/** Links a constant row after the entry block's phis and the constants placed there before it. */
	function linkEntryConstant(row:Int):Void {
		requireBody().linkAfter(zeroBlock, zeroAnchor, row);
		zeroAnchor = row;
	}

	inline function arrayCallKind(symId:Int):Int {
		var cached = symId >= 0 && symId < callAllocCache.length ? callAllocCache[symId] : 0;
		return cached != 0 ? cached : classifyArrayCallSymbol(symId);
	}

	inline function isArrayPushSymbol(symId:Int):Bool
		return arrayCallKind(symId) == 3;

	function classifyArrayCallSymbol(symId:Int):Int {
		if (symId < 0)
			return 1;
		if (symId >= callAllocCache.length) {
			var from = callAllocCache.length;
			callAllocCache.resize(symId + 1 + (symId >> 2));
			for (i in from...callAllocCache.length)
				callAllocCache[i] = 0;
		}
		var name = IrSymbol.at(symId).name;
		var kind = name.startsWith("__array_push_") ? 3 : 1;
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
		var body = requireBody();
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
				} else if (opcode == IrOpcode.NullCheck && body.operandCount(row) == 1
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
				} else if (opcode == IrOpcode.NullCheck && body.operandCount(row) == 1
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
		var body = requireBody();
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
				} else if (opcode == IrOpcode.NullCheck && body.operandCount(row) == 1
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
				Enum(_), EnumTag(_), Nullable(_), Function(_, _), Abstract(_):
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

	function prepareGraph():IrBodyGraph {
		var graph = this.graph;
		if (graphReady)
			return graph;
		graphReady = true;
		var size = domTree.reset(requireBody(), graph);
		while (phisAt.length < size)
			phisAt.push(null);
		while (defined.length < size) {
			defined.push(0);
			placed.push(0);
		}
		return graph;
	}

	inline function dominates(ancestor:Int, block:Int):Bool
		return IrDominanceTree.dominates(graph, ancestor, block);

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
		var row = IrStoreNormalization.zeroRow(body, value, held, provenance);
		body.linkAfter(zeroBlock, zeroAnchor, row);
		zeroAnchor = row;
		return value;
	}

	function normalizeStore(block:Int, row:Int, value:IrValueId, field:IrObjectField):IrValueId
		return normalizeStoreType(block, row, value, field.type, field.nativeLayout);

	function normalizeStoreType(block:Int, row:Int, value:IrValueId, declared:IrType,
			nativeLayout:Null<IrObjectFieldNativeLayout>):IrValueId
		return IrStoreNormalization.normalize(requireBody(), block, row, value, declared, nativeLayout);
}
