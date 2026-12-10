package compiler.ir.passes.scalars;

import compiler.core.InternalError;
import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFieldStorage;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrValueId;
import compiler.ir.model.TypeKey;
import compiler.ir.names.IrReceiverCheck;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Intra-procedural escape analysis and scalar replacement of aggregates (SRoA) for heap allocations (`NewObject`,
 * `MakeEnum`, and fixed-size `__array_alloc_*`). Runs after `IrInliner` so freshly allocated objects, enums, and small
 * fixed-size arrays whose constructors, helpers, or pattern matches were inlined are promoted to SSA scalars and their
 * heap allocations eliminated.
 *
 * Escape analysis runs in O(instructions) linear time per function using value-indexed tables, avoiding body copies
 * completely when every allocation in a function escapes.
 *
 * Soundness rules:
 * - An allocation escapes if it is referenced by a debug binding (when `preserveBindings` is true, i.e. development or
 *   live-patching builds; in release builds, bindings to eliminated allocations are pruned cleanly), terminator
 *   (`Return`, `Throw`, `Rethrow`, `Branch`, `Switch`), `Phi`, call (except an unused `$receiver:check` on a non-null
 *   `NewObject` or fresh array), store into another object, array, global, closure, enum, cast, reference identity
 *   comparison (`Equal`), or any unrecognized opcode.
 * - For `NewObject`, all uses must be `FieldGet` or `FieldSet` (as receiver, never as stored value) of known fields
 *   (including inherited fields) with scalar or nullable/reference storage. In functions with exception handlers
 *   (`BeginTry`/`EndTry`/`Catch`), only single-block `NewObject` allocations are replaced; otherwise full SSA
 *   construction (iterated dominance frontier phis + dominator-tree renaming) handles multi-block regions.
 * - For `MakeEnum`, enum payloads are immutable after construction, so all non-escaping `EnumIndex` and matching
 *   `EnumField` uses are forwarded directly across any CFG without phis.
 * - For fixed-size `__array_alloc_*` with constant length `0 <= len <= 8`, all uses must be `ArraySize`, `ArrayGet`,
 *   or `ArraySet` (as receiver, never stored into itself or another container) at in-bounds constant integer indices
 *   `0 <= idx < len` (plus optional unused `$receiver:check`). Single-block and multi-block SSA (without handlers) are
 *   supported, with narrow integer and `F32` store normalization matching array element storage.
 * - Runs to a fixpoint per function so eliminating an outer aggregate unlocks nested non-escaping allocations.
 */
@:nullSafety(Strict)
class IrEscapeSroa extends IrFunctionPass {
	public static inline final STAGE = "escape-sroa";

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
	 * (`NewObject` + `MakeEnum` + fixed-size `__array_alloc_*`).
	 */
	public static function runBody(body:IrBody, objects:IrObjectTable, scratch:IrPassScratch,
			preserveBindings:Bool = true):Int {
		var engine = worker();
		return engine.runOn(body, objects, preserveBindings);
	}

	static inline function mayHaveCandidates(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.NewObject) || fn.mayContain(IrOpcode.MakeEnum) || mayHaveArrayCandidate(fn);

	static inline function mayHaveArrayCandidate(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.Call) && fn.mayContain(IrOpcode.ConstInt)
			&& (fn.mayContain(IrOpcode.ArrayGet) || fn.mayContain(IrOpcode.ArraySet)
			|| fn.mayContain(IrOpcode.ArraySize));

	/**
	 * Rewrites `fn` if it contains any non-escaping `NewObject`, `MakeEnum`, or fixed-size array allocation; returns
	 * `fn` unchanged (without copying its body) when nothing can be eliminated.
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
		var eliminated = engine.runOn(edited, objects, preserveBindings);
		if (eliminated == 0 || edited.edits == before)
			return fn;
		return IrFunction.ofOwnedBody(edited);
	}

	final objects:IrObjectTable;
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
		return stageMemos.stageFacts.intern(objectLayoutSignature(key, objects));
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (!mayHaveCandidates(fn))
			return fn;
		var body = fn.encodedBody();
		if (memos != null && (fn.mayContain(IrOpcode.NewObject) || mayHaveArrayCandidate(fn)))
			recordObjectFacts(body, reader);
		var engine = worker();
		if (!engine.hasEliminableCandidate(body, objects, preserveBindings))
			return fn;
		var localScratch = parallel() ? IrPassScratch.worker() : scratch;
		var edited = body.forEditing(localScratch.bodyBuilder), before = edited.edits;
		var eliminated = engine.runOn(edited, objects, preserveBindings);
		if (eliminated == 0 || edited.edits == before)
			return fn;
		if (statsEnabled) {
			eliminatedObjects += engine.lastEliminatedObjects;
			eliminatedEnums += engine.lastEliminatedEnums;
			eliminatedArrays += engine.lastEliminatedArrays;
			eliminatedFunctions++;
		}
		return IrFunction.ofOwnedBody(edited);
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

	static function recordObjectFacts(body:IrBody, reader:IrFactReader):Void {
		var seen:Map<String, Bool> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.NewObject) {
					var name = objectTypeName(body.valueType(body.output(row)));
					if (name != null && !seen.exists(name)) {
						seen.set(name, true);
						reader.read(OBJECT_LAYOUT, name);
					}
				} else if (opcode == IrOpcode.Call && body.output(row).exists() && body.operandCount(row) >= 1
					&& IrReceiverCheck.allocatesArray(body.symbol(row).name)) {
					switch body.valueType(body.output(row)) {
						case Array(Obj(name)) if (!seen.exists(name)):
							seen.set(name, true);
							reader.read(OBJECT_LAYOUT, name);
						default:
					}
				}
				row = body.nextRow(row);
			}
		}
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
					case Obj(nestedName):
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
			case Obj(name): name;
			default: null;
		};
}

/**
 * Per-body escape analysis and scalar replacement engine, reused across functions per thread.
 * Escape classification is O(instructions) per round via value-indexed tables.
 */
@:allow(compiler.ir.passes.scalars.IrEscapeSroa)
@:nullSafety(Strict)
class IrBodyEscapeSroa {
	static inline final KIND_OBJECT = 0;
	static inline final KIND_ENUM = 1;
	static inline final KIND_ARRAY = 2;

	static inline final MAX_ARRAY_LEN = 8;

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
	final candSeenDef:Array<Bool> = [];
	final candHasReceiverCheck:Array<Bool> = [];
	final candEnumTags:Array<Int> = [];
	final candArrayLens:Array<Int> = [];
	final candTypes:Array<String> = [];

	/** O(1) lookup from value id -> candidate index in the current round (guarded by `candStamp`). */
	final candValueStamps:Array<Int> = [];

	final candIndexByValue:Array<Int> = [];
	var candStamp = 1;

	/** Per-thread cache from call symbol id -> 0 (unknown), 1 (not array alloc), 2 (array alloc). */
	final callAllocCache:Array<Int> = [];

	/** Value ids used anywhere in the body (computed lazily only if a surviving candidate has `$receiver:check`). */
	final usedValues = new IrValueMarks();

	var usedValuesReady = false;

	/** Flattened fields (including inherited) of the current `NewObject` candidate. */
	final fields:Array<IrObjectField> = [];

	final fieldSymbols:Array<Int> = [];
	final fieldRead:Array<Bool> = [];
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

	public function new() {}

	inline function requireBody():IrBody {
		var current = body;
		if (current == null)
			throw new InternalError("Escape SRoA has no body to run on");
		return current;
	}

	inline function requireObjects():IrObjectTable {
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
	 * Read-only O(instructions) pre-check on an immutable/frozen `IrBody`: returns true if at least one `NewObject`,
	 * `MakeEnum`, or fixed-size `__array_alloc_*` candidate is provably non-escaping and eligible for SRoA, avoiding
	 * `forEditing` copies on functions where everything escapes.
	 */
	function hasEliminableCandidate(targetBody:IrBody, targetObjects:IrObjectTable, preserveBindings:Bool = true):Bool {
		this.body = targetBody;
		this.objects = targetObjects;
		this.preserveBindings = preserveBindings;
		graphReady = false;
		usedValuesReady = false;
		var found = false;
		if (analyzeAllCandidates() > 0) {
			for (index in 0...candValues.length) {
				var st = candStates[index];
				if (st == STATE_ESCAPED)
					continue;
				var kind = candKinds[index];
				if (kind == KIND_ENUM) {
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
		cleanup();
		return found;
	}

	/**
	 * Runs escape analysis + SRoA to a fixpoint on `targetBody` in place.
	 * Returns total number of eliminated allocations.
	 */
	function runOn(targetBody:IrBody, targetObjects:IrObjectTable, preserveBindings:Bool = true):Int {
		this.body = targetBody;
		this.objects = targetObjects;
		this.preserveBindings = preserveBindings;
		graphReady = false;
		lastEliminatedObjects = 0;
		lastEliminatedEnums = 0;
		lastEliminatedArrays = 0;

		var maxRounds = 32;
		for (_ in 0...maxRounds) {
			usedValuesReady = false;
			if (analyzeAllCandidates() == 0)
				break;
			var roundEliminated = 0;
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
					replaceEnum(value, home, allocation);
					pruneBindingsFor(value);
					lastEliminatedEnums++;
					roundEliminated++;
				} else if (kind == KIND_OBJECT) {
					if (verifySurvivingObject(index, value, home, st)) {
						if (st == STATE_SINGLE) {
							replaceObjectSingleBlock(value, home, allocation);
							pruneBindingsFor(value);
							lastEliminatedObjects++;
							roundEliminated++;
						} else if (replaceObjectMultiBlock(value, home, allocation)) {
							pruneBindingsFor(value);
							lastEliminatedObjects++;
							roundEliminated++;
						}
					}
				} else if (verifySurvivingArray(index, value, home, st)) {
					if (st == STATE_SINGLE) {
						replaceArraySingleBlock(value, home, allocation, candArrayLens[index]);
						pruneBindingsFor(value);
						lastEliminatedArrays++;
						roundEliminated++;
					} else if (replaceArrayMultiBlock(value, home, allocation, candArrayLens[index])) {
						pruneBindingsFor(value);
						lastEliminatedArrays++;
						roundEliminated++;
					}
				}
			}
			if (roundEliminated == 0)
				break;
			targetBody.sweepAliases();
		}

		cleanup();
		return lastEliminatedObjects + lastEliminatedEnums + lastEliminatedArrays;
	}

	function pruneBindingsFor(eliminated:IrValueId):Void {
		if (preserveBindings)
			return;
		var body = requireBody();
		var index = body.bindingCount();
		while (index > 0) {
			index--;
			if (body.resolve(body.bindingValue(index)) == eliminated)
				body.removeBinding(index);
		}
	}

	function cleanup():Void {
		for (index in 0...phisAt.length)
			phisAt[index] = null;
		this.body = null;
		this.objects = null;
		graphReady = false;
		usedValuesReady = false;
		candValues.truncate(0);
		candBlocks.truncate(0);
		candRows.truncate(0);
		candKinds.truncate(0);
		candStates.truncate(0);
		candSeenDef.truncate(0);
		candHasReceiverCheck.truncate(0);
		candEnumTags.truncate(0);
		candArrayLens.truncate(0);
		candTypes.truncate(0);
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
		candEnumTags.truncate(0);
		candArrayLens.truncate(0);
		candTypes.truncate(0);
		hasHandlers = false;
		resetCandidateMap(body.valueLimit());

		// Pass 1: discover all candidate allocations and handler opcodes in one linear scan.
		var scanArrays = body.mayContain(IrOpcode.Call) && body.mayContain(IrOpcode.ConstInt)
			&& (body.mayContain(IrOpcode.ArrayGet) || body.mayContain(IrOpcode.ArraySet)
			|| body.mayContain(IrOpcode.ArraySize));
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.NewObject:
						var object = body.output(row);
						switch body.valueType(object) {
							case Obj(typeName):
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
									candEnumTags.push(-1);
									candArrayLens.push(-1);
									candTypes.push(typeName);
									candValueStamps[object] = candStamp;
									candIndexByValue[object] = idx;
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
						candEnumTags.push(body.auxInt(row, 1));
						candArrayLens.push(-1);
						candTypes.push("");
						candValueStamps[enumVal] = candStamp;
						candIndexByValue[enumVal] = idx;
					case IrOpcode.Call if (scanArrays && body.output(row).exists() && body.operandCount(row) >= 1
						&& isArrayAllocSymbol(body.aux(row))):
						var arrVal = body.output(row);
						switch body.valueType(arrVal) {
							case Array(element) if (supportedFieldType(element, objects)):
								var len = constIntValue(body, body.resolve(body.operand(row, 0)));
								if (len >= 0 && len <= MAX_ARRAY_LEN) {
									var idx = candValues.length;
									candValues.push(arrVal);
									candBlocks.push(block);
									candRows.push(row);
									candKinds.push(KIND_ARRAY);
									candStates.push(STATE_SINGLE);
									candSeenDef.push(false);
									candHasReceiverCheck.push(false);
									candEnumTags.push(-1);
									candArrayLens.push(len);
									candTypes.push("");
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

		// Any value referenced by a debug binding escapes when debug bindings are preserved.
		if (preserveBindings) {
			for (index in 0...body.bindingCount()) {
				var idx = lookupCandidate(body.resolve(body.bindingValue(index)));
				if (idx >= 0)
					candStates[idx] = STATE_ESCAPED;
			}
		}

		// Pass 2: classify every operand use of every candidate in one linear scan.
		var receiverCheck = IrReceiverCheck.symbol();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (opIdx in 0...count) {
					var op = body.resolve(body.operand(row, opIdx));
					var idx = lookupCandidate(op);
					if (idx < 0 || candStates[idx] == STATE_ESCAPED)
						continue;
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
							if (hasHandlers) {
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
								// Must be operand 0 (receiver) and not stored into itself.
								if (opIdx != 0 || (count >= 2 && body.resolve(body.operand(row, 1)) == op))
									candStates[idx] = STATE_ESCAPED;
							case IrOpcode.Call if (body.aux(row) == receiverCheck && count == 1 && opIdx == 0):
								candHasReceiverCheck[idx] = true;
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
									|| !inBoundsConstIndex(body, row, candArrayLens[idx]))
									candStates[idx] = STATE_ESCAPED;
							case IrOpcode.ArraySet:
								if (opIdx != 0 || count < 3
									|| body.resolve(body.operand(row, 2)) == op
									|| !inBoundsConstIndex(body, row, candArrayLens[idx]))
									candStates[idx] = STATE_ESCAPED;
							case IrOpcode.Call if (body.aux(row) == receiverCheck && count == 1 && opIdx == 0):
								candHasReceiverCheck[idx] = true;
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
			if (candStates[index] != STATE_ESCAPED)
				survivors++;
		return survivors;
	}

	inline function isArrayAllocSymbol(symId:Int):Bool {
		if (symId >= 0 && symId < callAllocCache.length) {
			var cached = callAllocCache[symId];
			if (cached != 0)
				return cached == 2;
		}
		return classifyArrayAllocSymbol(symId);
	}

	function classifyArrayAllocSymbol(symId:Int):Bool {
		if (symId < 0)
			return false;
		if (symId >= callAllocCache.length) {
			var from = callAllocCache.length;
			callAllocCache.resize(symId + 1);
			for (i in from...callAllocCache.length)
				callAllocCache[i] = 0;
		}
		var yes = IrReceiverCheck.allocatesArray(IrSymbol.at(symId).name);
		callAllocCache[symId] = yes ? 2 : 1;
		return yes;
	}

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
		switch body.valueType(array) {
			case Array(_):
			default: return false;
		}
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
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if ((opcode == IrOpcode.ArraySize || opcode == IrOpcode.ArrayGet || opcode == IrOpcode.ArraySet)
					&& body.resolve(body.operand(row, 0)) == array) {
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
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.FieldGet || opcode == IrOpcode.FieldSet) {
					if (body.resolve(body.operand(row, 0)) == object) {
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
					&& body.resolve(body.operand(row, 0)) == object) {
					var out = body.output(row);
					if (out.exists() && usedValues.has(out))
						return false;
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

	static function supportedFieldType(declared:IrType, objects:IrObjectTable):Bool {
		var held = IrTypeTools.valueType(declared);
		return switch held {
			case I32, I64, F32, F64, Bool, Dyn, Bytes, ManagedBytes, TypeRef, Array(_), Iterator(_), Virtual(_),
				Enum(_), EnumTag(_), Nullable(_), Function(_, _):
				true;
			case Obj(name):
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

	/** Single-block fast path for `NewObject` SRoA: no CFG graph or phis needed. */
	function replaceObjectSingleBlock(object:IrValueId, home:Int, allocation:Int):Void {
		var body = requireBody(), fieldCount = fields.length, receiverCheck = IrReceiverCheck.symbol();
		IrPassScratch.filledBools(fieldRead, fieldCount, false);
		var scan = body.nextRow(allocation);
		while (scan >= 0) {
			if (body.opcode(scan) == IrOpcode.FieldGet && body.resolve(body.operand(scan, 0)) == object) {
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
		var objectName = body.valueName(object), provenance = body.position(allocation);
		var row = body.nextRow(allocation);
		body.removeRow(home, allocation);
		while (row >= 0) {
			var next = body.nextRow(row), opcode = body.opcode(row);
			if (opcode == IrOpcode.FieldSet && body.resolve(body.operand(row, 0)) == object) {
				var field = requiredField(body.aux(row));
				var value = body.resolve(body.operand(row, 1));
				if (fieldRead[field])
					value = normalizeStore(home, row, value, fields[field]);
				currentVal[field] = value;
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.FieldGet && body.resolve(body.operand(row, 0)) == object) {
				var field = requiredField(body.aux(row));
				var known = currentVal[field];
				body.alias(body.output(row),
					IrValueId.of(known >= 0 ? known : zeroFor(field, fields[field], objectName, provenance)));
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck
				&& body.operandCount(row) == 1 && body.resolve(body.operand(row, 0)) == object) {
				body.removeRow(home, row);
			}
			row = next;
		}
	}

	/** Multi-block SSA construction for `NewObject` SRoA (dominance-frontier phis + dominator-tree renaming). */
	function replaceObjectMultiBlock(object:IrValueId, home:Int, allocation:Int):Bool {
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
					&& body.resolve(body.operand(row, 0)) == object) {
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
		var objectName = body.valueName(object), provenance = body.position(allocation);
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
					&& body.resolve(body.operand(row, 0)) == object) {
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
					&& body.operandCount(row) == 1 && body.resolve(body.operand(row, 0)) == object) {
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

	/** Single-block fast path for fixed-size `__array_alloc_*` SRoA: no CFG graph or phis needed. */
	function replaceArraySingleBlock(array:IrValueId, home:Int, allocation:Int, len:Int):Void {
		var body = requireBody(), receiverCheck = IrReceiverCheck.symbol();
		var element = switch body.valueType(array) {
			case Array(e): e;
			default: throw new InternalError("Escape SRoA expected Array type for array candidate");
		};
		IrPassScratch.filledBools(fieldRead, len, false);
		var scan = body.nextRow(allocation);
		while (scan >= 0) {
			if (body.opcode(scan) == IrOpcode.ArrayGet && body.resolve(body.operand(scan, 0)) == array) {
				var slot = constIntValue(body, body.resolve(body.operand(scan, 1)));
				if (slot >= 0 && slot < len)
					fieldRead[slot] = true;
			}
			scan = body.nextRow(scan);
		}
		IrPassScratch.filledInts(currentVal, len, -1);
		IrPassScratch.filledInts(zeros, len, -1);
		zeroBlock = home;
		zeroAnchor = body.previousRow(allocation);
		var arrayName = body.valueName(array), provenance = body.position(allocation), sizeVal = -1;
		var row = body.nextRow(allocation);
		body.removeRow(home, allocation);
		while (row >= 0) {
			var next = body.nextRow(row), opcode = body.opcode(row);
			if (opcode == IrOpcode.ArraySet && body.resolve(body.operand(row, 0)) == array) {
				var slot = constIntValue(body, body.resolve(body.operand(row, 1)));
				var value = body.resolve(body.operand(row, 2));
				if (fieldRead[slot])
					value = normalizeStoreType(home, row, value, element, null);
				currentVal[slot] = value;
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.ArrayGet && body.resolve(body.operand(row, 0)) == array) {
				var slot = constIntValue(body, body.resolve(body.operand(row, 1)));
				var known = currentVal[slot];
				body.alias(body.output(row),
					IrValueId.of(known >= 0 ? known : zeroForElement(slot, element, arrayName, provenance)));
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.ArraySize && body.resolve(body.operand(row, 0)) == array) {
				if (sizeVal < 0)
					sizeVal = emitArrayLength(len, arrayName, provenance);
				body.alias(body.output(row), IrValueId.of(sizeVal));
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck
				&& body.operandCount(row) == 1 && body.resolve(body.operand(row, 0)) == array) {
				body.removeRow(home, row);
			}
			row = next;
		}
	}

	/** Multi-block SSA construction for fixed-size `__array_alloc_*` SRoA (dominance-frontier phis + renaming). */
	function replaceArrayMultiBlock(array:IrValueId, home:Int, allocation:Int, len:Int):Bool {
		var body = requireBody(),
			graph = prepareGraph(),
			homeId = body.blockId(home),
			receiverCheck = IrReceiverCheck.symbol();
		var element = switch body.valueType(array) {
			case Array(e): e;
			default: return false;
		};
		IrPassScratch.filledBools(fieldRead, len, false);
		writerFields.truncate(0);
		writerBlocks.truncate(0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), id = body.blockId(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if ((opcode == IrOpcode.ArraySet || opcode == IrOpcode.ArrayGet)
					&& body.resolve(body.operand(row, 0)) == array) {
					var slot = constIntValue(body, body.resolve(body.operand(row, 1)));
					if (opcode == IrOpcode.ArraySet) {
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
					} else {
						fieldRead[slot] = true;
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
			if (!fieldRead[slot])
				continue;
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
			sizeVal = -1;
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
			var row = body.firstRow(block);
			if (id == homeId) {
				row = body.nextRow(allocation);
				body.removeRow(block, allocation);
			}
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if ((opcode == IrOpcode.ArraySet || opcode == IrOpcode.ArrayGet)
					&& body.resolve(body.operand(row, 0)) == array) {
					var slot = constIntValue(body, body.resolve(body.operand(row, 1)));
					if (opcode == IrOpcode.ArraySet) {
						var value = body.resolve(body.operand(row, 2));
						if (fieldRead[slot])
							value = normalizeStoreType(block, row, value, element, null);
						state[base + slot] = value;
					} else {
						var known = state[base + slot];
						body.alias(body.output(row),
							IrValueId.of(known >= 0 ? known : zeroForElement(slot, element, arrayName, provenance)));
					}
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.ArraySize && body.resolve(body.operand(row, 0)) == array) {
					if (sizeVal < 0)
						sizeVal = emitArrayLength(len, arrayName, provenance);
					body.alias(body.output(row), IrValueId.of(sizeVal));
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.Call && body.aux(row) == receiverCheck
					&& body.operandCount(row) == 1 && body.resolve(body.operand(row, 0)) == array) {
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

	/** Replaces a non-escaping `MakeEnum` and all its `EnumIndex`/`EnumField` uses across any CFG. */
	function replaceEnum(enumVal:IrValueId, home:Int, allocation:Int):Void {
		var body = requireBody(),
			tag = body.auxInt(allocation, 1),
			provenance = body.position(allocation);
		enumUseBlocks.truncate(0);
		enumUseRows.truncate(0);
		var needsTag = false;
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
				}
				row = body.nextRow(row);
			}
		}
		var tagValue = IrValueId.of(-1);
		if (needsTag) {
			tagValue = body.newValue(body.valueName(enumVal) + ".tag", body.typeId(I32));
			body.beginRow();
			var tagRow = body.endRow(IrOpcode.ConstInt, tagValue, tag, provenance);
			body.linkBefore(home, allocation, tagRow);
		}
		for (index in 0...enumUseRows.length) {
			var block = enumUseBlocks[index], row = enumUseRows[index];
			if (body.opcode(row) == IrOpcode.EnumIndex) {
				body.alias(body.output(row), tagValue);
			} else {
				var fieldIdx = body.auxInt(row, 1);
				body.alias(body.output(row), body.resolve(body.operand(allocation, fieldIdx)));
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
			nativeLayout:Null<IrObjectFieldNativeLayout>):IrValueId {
		var body = requireBody();
		var provenance = body.position(row),
			native = IrFieldStorage.scalar(declared, nativeLayout),
			width = native == null ? 0 : native.size,
			type = body.valueType(value),
			bits = switch type {
				case I32: 32;
				case I64: 64;
				default: 0;
			};
		if (native != null && bits > 0 && width > 0 && width * 8 < bits) {
			var typeId = body.valueTypeId(value),
				shift = body.newValue("$sroa-shift", body.typeId(I32)),
				shifted = body.newValue("$sroa-truncate", typeId),
				result = body.newValue("$sroa-extend", typeId);
			body.beginRow();
			body.linkBefore(block, row, body.endRow(IrOpcode.ConstInt, shift, bits - width * 8, provenance));
			body.beginRow();
			body.pushOperand(value);
			body.pushOperand(shift);
			body.linkBefore(block, row, body.endRow(IrOpcode.ShiftLeft, shifted, 0, provenance));
			body.beginRow();
			body.pushOperand(shifted);
			body.pushOperand(shift);
			body.linkBefore(block, row,
				body.endRow(native.signed ? IrOpcode.ShiftRight : IrOpcode.UnsignedShiftRight, result, 0, provenance));
			return result;
		}
		switch type {
			case F32:
				var wide = body.newValue("$sroa-f64", body.typeId(F64)),
					result = body.newValue("$sroa-f32", body.typeId(F32));
				body.beginRow();
				body.pushOperand(value);
				body.linkBefore(block, row, body.endRow(IrOpcode.FloatToFloat, wide, 0, provenance));
				body.beginRow();
				body.pushOperand(wide);
				body.linkBefore(block, row, body.endRow(IrOpcode.FloatToFloat, result, 0, provenance));
				return result;
			default:
				return value;
		}
	}
}
