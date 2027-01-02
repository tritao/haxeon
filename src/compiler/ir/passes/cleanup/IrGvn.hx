package compiler.ir.passes.cleanup;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.core.RuntimeNativeFlags;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrEffectQueries;
import compiler.ir.analysis.IrEffectQueries.IrHeldEffect;
import compiler.ir.analysis.IrFunctionEffects;
import compiler.ir.analysis.IrFunctionEffects.IrCalleeEffects;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * Sound intra-procedural Dominator-Tree Global Value Numbering (GVN).
 *
 * Walks the dominator tree in DFS preorder with a scoped expression hash table (undo-on-exit)
 * and eliminates dominated redundant computations:
 * 1. Pure non-trapping arithmetic, bitwise, shift, non-branch-fused comparison, numeric conversion,
 *    `Upcast`, `ClassId`, `ExactTypeTest`, `EnumIndex`, non-value `SafeCast`/`ExactCast` (dominated
 *    by an identical cast), and reference-type `ToDyn` instructions (normalizing operand order for
 *    commutative ops).
 * 2. Redundant `ArraySize` loads (across the dominator tree when no instruction in the function can
 *    resize any array; otherwise block-locally between array-length barriers).
 * 3. Redundant `FieldGet` loads on plain objects (including value objects, across the dominator tree
 *    when no instruction in the function can write that field or perform a value-copy store;
 *    otherwise block-locally between field-write and value-copy barriers).
 * 4. A call of one or two scalars that gives one, of a function of the program that computes it from them alone
 *    (`IrFunctionEffects.PURE`), dominated by the same call. Only a call that has returned already answers for another.
 *
 * Soundness invariants:
 * - Functions with exception handlers (`graph.hasTry`) are skipped completely.
 * - `Const*`, trapping arithmetic (`Div`/`Mod`/`UnsignedDiv`/`UnsignedMod`, `FloatToInt`),
 *   `ToVirtual`, boxing `ToDyn` (scalars/value objects), value-object casts, allocations and calls
 *   not known pure are never deduplicated.
 * - Comparisons that directly feed their block's `Branch` terminator are preserved so `HlLower`
 *   keeps fused compare+branch instructions.
 * - Replacement values always have the exact same `IrTypeId` as the eliminated instruction's output.
 * - Read-only `analyze` runs first so functions with zero eliminations never thaw `IrBody`.
 */
@:allow(compiler.ir.passes.cleanup.IrBodyGvn)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrGvn extends IrFunctionPass {
	public static inline final STAGE = "gvn";

	static inline final OBJECT_IS_VALUE = 0;

	@:processWide("per-thread IrBodyGvn scratch for parallel IR stages")
	static final threadWorker = new std.thread.ThreadLocal<Null<IrBodyGvn>>();

	static function worker():IrBodyGvn {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrBodyGvn();
			threadWorker.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached GVN scratch buffers. */
	public static function releaseThreadScratch():Void
		threadWorker.value = null;

	/** Cheap O(1) pre-filter: a body needs at least 2 instructions + 1 terminator to have any duplicate. */
	public static inline function mayHaveCandidates(fn:IrFunction):Bool
		return fn.encodedBody().rowLimit() >= 3;

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var objects = context.scalarObjects;
		if (objects == null)
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var stats = HostEnv.variable("HAXEON_IR_GVN_STATS");
		var statsEnabled = stats != null && !stats.isEmpty() && stats != "0";
		return new IrGvn(objects, context.passScratch, context.stageMemos, context.stageMemos == null, statsEnabled,
			program);
	}

	/** Runs GVN on `body` in place. Returns the number of eliminated instructions. */
	public static function runBody(body:IrBody, ?objects:IrObjectTable, ?scratch:IrPassScratch):Int {
		if (body.rowLimit() < 3)
			return 0;
		var localScratch = scratch != null ? scratch : IrPassScratch.worker();
		var engine = worker();
		var count = engine.analyze(body, localScratch.bodyGraph, objects, false);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return 0;
		}
		engine.apply(body);
		engine.releaseLargeBuffers();
		return count;
	}

	/** Rewrites `fn` if any redundant instructions can be eliminated; returns `fn` unchanged otherwise. */
	public static function rewriteBody(fn:IrFunction, scratch:IrPassScratch, ?objects:IrObjectTable,
			?callees:IrCalleeEffects):IrFunction {
		var body = fn.encodedBody();
		if (body.rowLimit() < 3)
			return fn;
		var engine = worker();
		var count = engine.analyze(body, scratch.bodyGraph, objects, false, callees);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return fn;
		}
		var edit = IrBodyEdit.open(body, scratch.bodyBuilder);
		var edited = edit.acquire(scratch.bodyBuilder);
		if (edited != body && body.edited)
			engine.analyze(edited, scratch.bodyGraph, objects, false, callees);
		engine.apply(edited);
		engine.releaseLargeBuffers();
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	final objects:Null<IrObjectTable>;
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final parallelTransform:Bool;
	final statsEnabled:Bool;
	final program:Null<IrProgram>;

	var eliminatedPure = 0;
	var eliminatedArraySize = 0;
	var eliminatedFieldGet = 0;
	var eliminatedFunctions = 0;

	public function new(objects:Null<IrObjectTable>, scratch:IrPassScratch, ?memos:IrStageMemos,
			parallelTransform:Bool = false, statsEnabled:Bool = false, ?program:IrProgram) {
		this.objects = objects;
		this.scratch = scratch;
		this.memos = memos;
		this.parallelTransform = parallelTransform;
		this.statsEnabled = statsEnabled;
		this.program = program;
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

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var p = program;
		return p != null && stage.sameObjects(p.objects);
	}

	override public function fact(kind:Int, key:String):Int {
		var table = objects;
		if (table == null)
			return 0;
		return switch kind {
			case OBJECT_IS_VALUE:
				var obj = table.get(key);
				obj == null ? 0 : (obj.isValue ? 1 : 2);
			default:
				0;
		};
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var body = fn.encodedBody();
		if (body.rowLimit() < 3)
			return fn;
		var localScratch = parallel() ? IrPassScratch.worker() : scratch;
		var engine = worker();
		if (memos != null && objects != null && mayReadObjectFacts(body))
			recordObjectFacts(body, reader, OBJECT_IS_VALUE);
		var count = engine.analyze(body, localScratch.bodyGraph, objects, false);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return fn;
		}
		var edit = IrBodyEdit.open(body, localScratch.bodyBuilder);
		var edited = edit.acquire(localScratch.bodyBuilder);
		if (edited != body && body.edited)
			engine.analyze(edited, localScratch.bodyGraph, objects, false);
		engine.apply(edited);
		engine.releaseLargeBuffers();
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		if (statsEnabled) {
			eliminatedPure += engine.lastPure;
			eliminatedArraySize += engine.lastArraySize;
			eliminatedFieldGet += engine.lastFieldGet;
			eliminatedFunctions++;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	static function mayReadObjectFacts(body:IrBody):Bool
		return body.mayContain(IrOpcode.FieldGet) || body.mayContain(IrOpcode.FieldSet)
			|| body.mayContain(IrOpcode.GlobalGet) || body.mayContain(IrOpcode.EnumField)
			|| body.mayContain(IrOpcode.SafeCast) || body.mayContain(IrOpcode.ExactCast)
			|| body.mayContain(IrOpcode.ToDyn) || body.mayContain(IrOpcode.ArraySet);

	static function recordObjectFacts(body:IrBody, reader:IrFactReader, objectIsValueKind:Int):Void {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.FieldGet:
						switch body.valueType(body.operand(row, 0)) {
							case Obj(nameSym): var name = nameSym.name();
								reader.read(objectIsValueKind, name);
							default:
						}
						var out = body.output(row);
						if (out.exists()) {
							switch body.valueType(out) {
								case Obj(nameSym): var name = nameSym.name();
									reader.read(objectIsValueKind, name);
								default:
							}
						}
					case IrOpcode.FieldSet:
						switch body.valueType(body.operand(row, 0)) {
							case Obj(nameSym): var name = nameSym.name();
								reader.read(objectIsValueKind, name);
							default:
						}
						switch body.valueType(body.operand(row, 1)) {
							case Obj(nameSym): var name = nameSym.name();
								reader.read(objectIsValueKind, name);
							default:
						}
					case IrOpcode.ArraySet:
						switch body.valueType(body.operand(row, 2)) {
							case Obj(nameSym): var name = nameSym.name();
								reader.read(objectIsValueKind, name);
							default:
						}
					case IrOpcode.GlobalGet, IrOpcode.EnumField, IrOpcode.SafeCast, IrOpcode.ExactCast:
						var out = body.output(row);
						if (out.exists()) {
							switch body.valueType(out) {
								case Obj(nameSym): var name = nameSym.name();
									reader.read(objectIsValueKind, name);
								default:
							}
						}
					case IrOpcode.ToDyn:
						switch body.valueType(body.operand(row, 0)) {
							case Obj(nameSym): var name = nameSym.name();
								reader.read(objectIsValueKind, name);
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("GVN asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (statsEnabled) {
			var total = eliminatedPure + eliminatedArraySize + eliminatedFieldGet;
			ErrorStream.write('IR_GVN total=$total pure=$eliminatedPure array_size=$eliminatedArraySize field_get=$eliminatedFieldGet functions=$eliminatedFunctions\n');
		}
		return functions;
	}
}

/**
 * Per-thread reusable Dominator-Tree GVN analysis & rewrite engine.
 *
 * Uses a flat chained hash table whose entries form the DFS undo stack directly, giving O(1)
 * lookup, insert, and scope-exit rollback with zero per-instruction allocations and zero
 * bucket-clearing overhead between functions.
 */
@:allow(compiler.ir.passes.cleanup.IrGvn)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrBodyGvn {
	static inline final INITIAL_BUCKETS = 64;
	static inline final MAX_RETAINED_LEN = 512;
	static inline final BIT_ARRAY_SIZE = 1 << 23;
	static inline final BIT_FIELD_GET = 1 << 24;
	static inline final BIT_ENUM_FIELD = 1 << 25;
	static inline final BIT_GLOBAL_GET = 1 << 26;
	static inline final BIT_PURE_CALL = 1 << 27;
	static inline final BIT_SAFE_CAST = 1 << 28;
	static inline final BIT_TO_DYN = 1 << 29;
	static inline final BIT_BYTES_HELD = 1 << 30;

	static final OPCODE_BIT:Array<Int> = buildOpcodeBits();

	static function buildOpcodeBits():Array<Int> {
		var bits = [for (_ in 0...IrOpcode.COUNT) 0];
		bits[IrOpcode.Add] = 1 << 0;
		bits[IrOpcode.Sub] = 1 << 1;
		bits[IrOpcode.Mul] = 1 << 2;
		bits[IrOpcode.BitAnd] = 1 << 3;
		bits[IrOpcode.BitXor] = 1 << 4;
		bits[IrOpcode.BitOr] = 1 << 5;
		bits[IrOpcode.ShiftLeft] = 1 << 6;
		bits[IrOpcode.ShiftRight] = 1 << 7;
		bits[IrOpcode.UnsignedShiftRight] = 1 << 8;
		bits[IrOpcode.Less] = 1 << 9;
		bits[IrOpcode.LessEqual] = 1 << 10;
		bits[IrOpcode.UnsignedLess] = 1 << 11;
		bits[IrOpcode.UnsignedLessEqual] = 1 << 12;
		bits[IrOpcode.Equal] = 1 << 13;
		bits[IrOpcode.IntToFloat] = 1 << 14;
		bits[IrOpcode.IntToInt64] = 1 << 15;
		bits[IrOpcode.Int64ToInt] = 1 << 16;
		bits[IrOpcode.Int64ToFloat] = 1 << 17;
		bits[IrOpcode.UnsignedToFloat] = 1 << 18;
		bits[IrOpcode.FloatToFloat] = 1 << 19;
		bits[IrOpcode.Upcast] = 1 << 20;
		bits[IrOpcode.ClassId] = 1 << 21;
		bits[IrOpcode.ExactTypeTest] = 1 << 21;
		bits[IrOpcode.FloatUnary] = 1 << 21;
		bits[IrOpcode.RefEqual] = 1 << 21;
		bits[IrOpcode.BitCast] = 1 << 21;
		bits[IrOpcode.StringLength] = 1 << 21;
		bits[IrOpcode.StringByteAt] = 1 << 21;
		bits[IrOpcode.Select] = 1 << 21;
		bits[IrOpcode.EnumIndex] = 1 << 22;
		bits[IrOpcode.ArraySize] = BIT_ARRAY_SIZE;
		bits[IrOpcode.FieldGet] = BIT_FIELD_GET;
		bits[IrOpcode.EnumField] = BIT_ENUM_FIELD;
		bits[IrOpcode.GlobalGet] = BIT_GLOBAL_GET;
		bits[IrOpcode.SafeCast] = BIT_SAFE_CAST;
		bits[IrOpcode.ExactCast] = BIT_SAFE_CAST;
		bits[IrOpcode.ToDyn] = BIT_TO_DYN;
		return bits;
	}

	final checkFieldSymbol:Int;

	// Scoped hash table (entries act as the undo stack).
	var buckets:Array<Int>;
	var bucketMask:Int;
	var entryCount = 0;
	var entryOp:Array<Int> = [];
	var entryType:Array<Int> = [];
	var entryAux:Array<Int> = [];
	var entryA:Array<Int> = [];
	var entryB:Array<Int> = [];
	var entryVal:Array<Int> = [];
	var entryBucket:Array<Int> = [];
	var entryPrev:Array<Int> = [];

	// Canonical value map (valueId -> canonical dominating valueId, or -1 for self).
	var canon:Array<Int> = [];

	// Dominator-tree adjacency & explicit DFS stack.
	var domFirstChild:Array<Int> = [];
	var domNextSibling:Array<Int> = [];
	var dfsNextChild:Array<Int> = [];
	var dfsUndoMark:Array<Int> = [];

	// Function-wide memory effect summary.
	var funcWrittenFields:Array<Int> = [];
	var funcWrittenGlobals:Array<Int> = [];

	// Block-local redundant load tables (used only when function-wide invariance does not hold).
	var localArrIds:Array<Int> = [];
	var localArrVals:Array<Int> = [];
	var localFieldObjs:Array<Int> = [];
	var localFieldSyms:Array<Int> = [];
	var localFieldVals:Array<Int> = [];
	var localGlobalSyms:Array<Int> = [];
	var localGlobalVals:Array<Int> = [];

	/** What the functions the analyzed body calls do; null where only the calls known by name are. */
	var callees:Null<IrCalleeEffects> = null;

	/** The callees the body gives scalars and takes one from, while it is scanned for a call made twice. */
	final scalarCallees = new IrValueMarks();

	// `__bytes_held` answers of the block that nothing since may have changed.
	var localHeldBytes:Array<Int> = [];
	var localHeldEnds:Array<Int> = [];
	var localHeldVals:Array<Int> = [];

	// Recorded eliminations for `apply`.
	var elimBlock:Array<Int> = [];
	var elimRow:Array<Int> = [];
	var elimOut:Array<Int> = [];
	var elimRep:Array<Int> = [];

	public var lastPure = 0;
	public var lastArraySize = 0;
	public var lastFieldGet = 0;

	public function new() {
		checkFieldSymbol = IrSymbol.of(IrSymbol.CHECK_FIELD).id;
		buckets = [];
		IrPassScratch.filledInts(buckets, INITIAL_BUCKETS, -1);
		bucketMask = INITIAL_BUCKETS - 1;
	}

	public function releaseLargeBuffers():Void {
		callees = null;
		if (buckets.length > MAX_RETAINED_LEN) {
			buckets = [];
			IrPassScratch.filledInts(buckets, INITIAL_BUCKETS, -1);
			bucketMask = INITIAL_BUCKETS - 1;
		}
		if (entryOp.length > MAX_RETAINED_LEN) {
			entryOp = [];
			entryType = [];
			entryAux = [];
			entryA = [];
			entryB = [];
			entryVal = [];
			entryBucket = [];
			entryPrev = [];
		}
		if (canon.length > MAX_RETAINED_LEN)
			canon = [];
		if (domFirstChild.length > MAX_RETAINED_LEN) {
			domFirstChild = [];
			domNextSibling = [];
		}
		if (dfsNextChild.length > MAX_RETAINED_LEN) {
			dfsNextChild = [];
			dfsUndoMark = [];
		}
		if (elimRow.length > MAX_RETAINED_LEN) {
			elimBlock = [];
			elimRow = [];
			elimOut = [];
			elimRep = [];
		}
	}

	/**
	 * Read-only analysis of `body`. Populates `elim*` arrays and returns the number of
	 * eliminable instructions. When `graphReady` is true, `graph` is already reset for `body`.
	 */
	public function analyze(body:IrBody, graph:IrBodyGraph, objects:Null<IrObjectTable>, graphReady:Bool = false,
			?callees:IrCalleeEffects):Int {
		this.callees = callees;
		lastPure = 0;
		lastArraySize = 0;
		lastFieldGet = 0;
		elimBlock.truncate(0);
		elimRow.truncate(0);
		elimOut.truncate(0);
		elimRep.truncate(0);

		if (body.rowLimit() < 3)
			return 0;

		var blockCount = body.blockCount();
		if (blockCount == 0)
			return 0;

		// Fast pre-scan: skip functions with try/catch or with no GVN-eligible duplicate or foldable conversion.
		var seenOnce = 0;
		var seenTwice = 0;
		var hasFoldableConv = false;
		scalarCallees.clear();
		for (block in 0...blockCount) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op:Int = body.opcode(row);
				if (op == IrOpcode.BeginTry)
					return 0;
				var bit = OPCODE_BIT[op];
				if (bit == 0 && op == IrOpcode.Call && isCsePureCall(body, row))
					bit = BIT_PURE_CALL;
				else if (op == IrOpcode.Call && IrEffectQueries.isBytesHeld(body, row))
					bit = BIT_BYTES_HELD;
				else if (op == IrOpcode.Call && callees != null && takesScalars(body, row)) {
					// A callee is asked about only once it is called twice.
					if (!scalarCallees.add(body.aux(row)) && isPureCallee(body, row))
						seenTwice |= BIT_PURE_CALL;
				}
				if (bit != 0) {
					seenTwice |= seenOnce & bit;
					seenOnce |= bit;
					if (!hasFoldableConv && isFoldableConversionRow(body, row, op, objects))
						hasFoldableConv = true;
				}
				row = body.nextRow(row);
			}
		}
		if (seenTwice == 0 && !hasFoldableConv)
			return 0;

		// Single-block fast path: no CFG or dominator tree needed.
		if (blockCount == 1) {
			IrPassScratch.filledInts(canon, body.valueLimit(), -1);
			processBlock(body, 0, objects, seenTwice, false, true, false);
			undoTo(0);
			return elimRow.length;
		}

		if (!graphReady)
			graph.reset(body);
		if (graph.hasTry)
			return 0;

		var order = graph.order;
		if (order.length == 0)
			return 0;

		var entryId = order[0];
		// Ensure immediate dominators are computed.
		graph.immediateDominator(entryId);

		// Summarize function-wide array-length, field-write, and global-write effects (only if duplicate loads exist).
		var mayDupArraySize = (seenTwice & BIT_ARRAY_SIZE) != 0;
		var mayDupFieldGet = (seenTwice & BIT_FIELD_GET) != 0;
		var mayDupGlobalGet = (seenTwice & BIT_GLOBAL_GET) != 0;
		var funcArraysStable = mayDupArraySize;
		var funcHasUnknownFieldWrite = !(mayDupFieldGet || mayDupGlobalGet);
		funcWrittenFields.truncate(0);
		funcWrittenGlobals.truncate(0);

		if (mayDupArraySize || mayDupFieldGet || mayDupGlobalGet) {
			for (id in order) {
				var bIdx = graph.indexOf(id);
				var row = body.firstRow(bIdx);
				while (row >= 0) {
					if (funcArraysStable && !IrEffectQueries.keepsArrayLengths(body, row, true, true, callees))
						funcArraysStable = false;
					if (!funcHasUnknownFieldWrite
						&& recordFieldEffect(body, row, objects, funcWrittenFields, funcWrittenGlobals, callees))
						funcHasUnknownFieldWrite = true;
					if (!funcArraysStable && funcHasUnknownFieldWrite)
						break;
					row = body.nextRow(row);
				}
				if (!funcArraysStable && funcHasUnknownFieldWrite)
					break;
			}
		}

		// Build dominator tree children linked lists (in RPO child order).
		var maxBlockId = 0;
		for (id in order)
			if (id >= maxBlockId)
				maxBlockId = id + 1;
		IrPassScratch.filledInts(domFirstChild, maxBlockId, -1);
		IrPassScratch.filledInts(domNextSibling, maxBlockId, -1);

		var i = order.length - 1;
		while (i >= 1) {
			var id = order[i];
			var idom = graph.immediateDominator(id);
			if (idom >= 0 && idom != id) {
				domNextSibling[id] = domFirstChild[idom];
				domFirstChild[idom] = id;
			}
			i--;
		}

		IrPassScratch.filledInts(canon, body.valueLimit(), -1);

		// Explicit DFS preorder traversal of the dominator tree.
		dfsNextChild.truncate(0);
		dfsUndoMark.truncate(0);

		var rootUndo = entryCount;
		processBlock(body, graph.indexOf(entryId), objects, seenTwice, funcArraysStable, funcHasUnknownFieldWrite,
			true);
		dfsNextChild.push(domFirstChild[entryId]);
		dfsUndoMark.push(rootUndo);

		while (dfsNextChild.length > 0) {
			var top = dfsNextChild.length - 1;
			var child = dfsNextChild[top];
			if (child >= 0) {
				dfsNextChild[top] = domNextSibling[child];
				var childUndo = entryCount;
				processBlock(body, graph.indexOf(child), objects, seenTwice, funcArraysStable,
					funcHasUnknownFieldWrite, true);
				dfsNextChild.push(domFirstChild[child]);
				dfsUndoMark.push(childUndo);
			} else {
				var mark = dfsUndoMark[top];
				dfsNextChild.pop();
				dfsUndoMark.pop();
				undoTo(mark);
			}
		}

		return elimRow.length;
	}

	/** Applies all recorded eliminations to `edited` (which shares row/value indices with the analyzed body). */
	public function apply(edited:IrBody):Void {
		for (i in 0...elimRow.length) {
			edited.alias(IrValueId.of(elimOut[i]), IrValueId.of(elimRep[i]));
			edited.removeRow(elimBlock[i], elimRow[i]);
		}
		edited.sweepAliases();
	}

	function processBlock(body:IrBody, blockIdx:Int, objects:Null<IrObjectTable>, seenTwice:Int,
			funcArraysStable:Bool, funcHasUnknownFieldWrite:Bool, hasFuncSummary:Bool):Void {
		localArrIds.truncate(0);
		localArrVals.truncate(0);
		localFieldObjs.truncate(0);
		localFieldSyms.truncate(0);
		localFieldVals.truncate(0);
		localGlobalSyms.truncate(0);
		localGlobalVals.truncate(0);
		clearLocalHeld();

		var term = body.terminatorRow(blockIdx);
		var branchCond = (term >= 0 && body.opcode(term) == IrOpcode.Branch) ? (body.operand(term, 0):Int) : -1;

		var row = body.firstRow(blockIdx);
		while (row >= 0 && row != term) {
			var op = body.opcode(row);
			if (op == IrOpcode.ConstInt) {
				var out = body.output(row);
				if (out.exists()) {
					var outId:Int = out, outTypeId = body.valueTypeId(out), value = body.aux(row);
					var prev = lookup(IrOpcode.ConstInt, outTypeId, value, -1, -1);
					if (prev >= 0)
						canon[outId] = prev;
					else
						insert(IrOpcode.ConstInt, outTypeId, value, -1, -1, outId);
				}
				row = body.nextRow(row);
				continue;
			}
			var bit = OPCODE_BIT[op];
			if (bit == 0 && op == IrOpcode.Call && (isCsePureCall(body, row)
				|| (seenTwice & BIT_PURE_CALL != 0 && takesScalars(body, row) && isPureCallee(body, row))))
				bit = BIT_PURE_CALL;
			else if (op == IrOpcode.Call && IrEffectQueries.isBytesHeld(body, row))
				bit = BIT_BYTES_HELD;
			if (localHeldVals.length > 0 && IrEffectQueries.heldEffect(body, row, objects,
				callees) != IrHeldEffect.Keeps)
				clearLocalHeld();
			var out = body.output(row);
			var outId:Int = out;

			// Fold single-occurrence identity and round-trip conversions before duplicate-only GVN dispatch.
			if (out.exists() && foldConversion(body, blockIdx, row, op, out, outId, objects)) {
				row = body.nextRow(row);
				continue;
			}

			if ((seenTwice & bit) != 0 && out.exists()) {
				if (bit == BIT_ARRAY_SIZE) {
					var arrRaw = body.operand(row, 0);
					if (plainArray(body.valueType(arrRaw))) {
						var arr = resolveCanon(arrRaw);
						var outTypeId = body.valueTypeId(out);
						if (funcArraysStable) {
							var prev = lookup(IrOpcode.ArraySize, outTypeId, 0, arr, -1);
							if (prev >= 0) {
								recordElimination(blockIdx, row, outId, prev);
								lastArraySize++;
							} else {
								insert(IrOpcode.ArraySize, outTypeId, 0, arr, -1, outId);
							}
						} else {
							var prev = lookupLocalArraySize(arr);
							if (prev >= 0 && body.valueTypeId(IrValueId.of(prev)) == outTypeId) {
								recordElimination(blockIdx, row, outId, prev);
								lastArraySize++;
							} else {
								localArrIds.push(arr);
								localArrVals.push(outId);
							}
						}
					}
				} else if (bit == BIT_FIELD_GET) {
					var objRaw = body.operand(row, 0);
					var fieldSym = body.aux(row);
					if (fieldSym != checkFieldSymbol && plainObject(body.valueType(objRaw))) {
						var obj = resolveCanon(objRaw);
						var outTypeId = body.valueTypeId(out);
						if (hasFuncSummary && !funcHasUnknownFieldWrite && !isFuncFieldWritten(fieldSym)) {
							var prev = lookup(IrOpcode.FieldGet, outTypeId, fieldSym, obj, -1);
							if (prev >= 0) {
								recordElimination(blockIdx, row, outId, prev);
								lastFieldGet++;
							} else {
								insert(IrOpcode.FieldGet, outTypeId, fieldSym, obj, -1, outId);
							}
						} else {
							var prev = lookupLocalFieldGet(obj, fieldSym);
							if (prev >= 0 && body.valueTypeId(IrValueId.of(prev)) == outTypeId) {
								recordElimination(blockIdx, row, outId, prev);
								lastFieldGet++;
							} else {
								localFieldObjs.push(obj);
								localFieldSyms.push(fieldSym);
								localFieldVals.push(outId);
							}
						}
					} else if (!plainObject(body.valueType(objRaw))) {
						clearLocalFields();
						clearLocalGlobals();
					}
				} else if (bit == BIT_GLOBAL_GET) {
					var globalSym = body.aux(row);
					if (!isExcludedObject(body, out, objects)) {
						var outTypeId = body.valueTypeId(out);
						if (hasFuncSummary && !funcHasUnknownFieldWrite && !isFuncGlobalWritten(globalSym)) {
							var prev = lookup(IrOpcode.GlobalGet, outTypeId, globalSym, -1, -1);
							if (prev >= 0) {
								recordElimination(blockIdx, row, outId, prev);
								lastFieldGet++;
							} else {
								insert(IrOpcode.GlobalGet, outTypeId, globalSym, -1, -1, outId);
							}
						} else {
							var prev = lookupLocalGlobalGet(globalSym);
							if (prev >= 0 && body.valueTypeId(IrValueId.of(prev)) == outTypeId) {
								recordElimination(blockIdx, row, outId, prev);
								lastFieldGet++;
							} else {
								localGlobalSyms.push(globalSym);
								localGlobalVals.push(outId);
							}
						}
					}
				} else if (bit == BIT_ENUM_FIELD) {
					if (!isExcludedObject(body, out, objects)) {
						var a = resolveCanon(body.operand(row, 0));
						var ctor = body.auxInt(row, 0);
						var fieldIdx = body.auxInt(row, 1);
						var outTypeId = body.valueTypeId(out);
						var prev = lookup(IrOpcode.EnumField, outTypeId, fieldIdx, a, ctor);
						if (prev >= 0) {
							recordElimination(blockIdx, row, outId, prev);
							lastPure++;
						} else {
							insert(IrOpcode.EnumField, outTypeId, fieldIdx, a, ctor, outId);
						}
					}
				} else if (bit == BIT_PURE_CALL) {
					var a = resolveCanon(body.operand(row, 0));
					var b = body.operandCount(row) > 1 ? resolveCanon(body.operand(row, 1)) : -1;
					if (b >= 0 && body.symbol(row).hasFlag(IrSymbol.FLAG_STRING_EQUAL) && a > b) {
						var tmp = a;
						a = b;
						b = tmp;
					}
					var symId = body.aux(row);
					var outTypeId = body.valueTypeId(out);
					var prev = lookup(IrOpcode.Call, outTypeId, symId, a, b);
					if (prev >= 0) {
						recordElimination(blockIdx, row, outId, prev);
						lastPure++;
					} else {
						insert(IrOpcode.Call, outTypeId, symId, a, b, outId);
					}
				} else if (bit == BIT_BYTES_HELD) {
					// Asked again with nothing between that gives memory back or collects: the same answer, and as good a pointer.
					var bytes = resolveCanon(body.operand(row, 0)), end = resolveCanon(body.operand(row, 1));
					var prev = lookupLocalHeld(bytes, end);
					if (prev >= 0) {
						recordElimination(blockIdx, row, outId, prev);
						lastPure++;
					} else {
						localHeldBytes.push(bytes);
						localHeldEnds.push(end);
						localHeldVals.push(outId);
					}
				} else if (bit == BIT_SAFE_CAST) {
					if (!isExcludedObject(body, out, objects)) {
						var a = resolveCanon(body.operand(row, 0));
						var outTypeId = body.valueTypeId(out);
						var prev = lookup(IrOpcode.SafeCast, outTypeId, 0, a, -1);
						if (prev >= 0) {
							recordElimination(blockIdx, row, outId, prev);
							lastPure++;
						} else {
							insert(IrOpcode.SafeCast, outTypeId, 0, a, -1, outId);
						}
					}
				} else if (bit == BIT_TO_DYN) {
					var src = body.operand(row, 0);
					if (isReferenceForToDyn(body, src, objects)) {
						var a = resolveCanon(src);
						var outTypeId = body.valueTypeId(out);
						var prev = lookup(IrOpcode.ToDyn, outTypeId, 0, a, -1);
						if (prev >= 0) {
							recordElimination(blockIdx, row, outId, prev);
							lastPure++;
						} else {
							insert(IrOpcode.ToDyn, outTypeId, 0, a, -1, outId);
						}
					}
				} else {
					var pureSafe = if (op == IrOpcode.Equal)
						IrEffectQueries.isPureEqual(body, row);
					else if (IrEffectQueries.isScalarBinary(op))
						IrEffectQueries.isScalar(body.valueType(body.operand(row, 0)))
							&& IrEffectQueries.isScalar(body.valueType(body.operand(row, 1)));
					else
						true;
					if (!pureSafe) {
						updateLocalBarriers(body, row, objects, funcArraysStable);
					} else if (op == IrOpcode.Select) {
						var c = resolveCanon(body.operand(row, 0));
						var a = resolveCanon(body.operand(row, 1));
						var b = resolveCanon(body.operand(row, 2));
						var condDef = body.definingRow(IrValueId.of(c));
						if (a == b) {
							recordElimination(blockIdx, row, outId, a);
							lastPure++;
						} else if (condDef >= 0 && body.opcode(condDef) == IrOpcode.ConstBool) {
							recordElimination(blockIdx, row, outId, body.aux(condDef) != 0 ? a : b);
							lastPure++;
						} else {
							var outTypeId = body.valueTypeId(out);
							var prev = lookup(op, outTypeId, c, a, b);
							if (prev >= 0) {
								recordElimination(blockIdx, row, outId, prev);
								lastPure++;
							} else {
								insert(op, outTypeId, c, a, b, outId);
							}
						}
					} else if (op == IrOpcode.FloatUnary) {
						var a = resolveCanon(body.operand(row, 0));
						var aux = body.aux(row);
						var outTypeId = body.valueTypeId(out);
						var prev = lookup(op, outTypeId, aux, a, -1);
						if (prev >= 0) {
							recordElimination(blockIdx, row, outId, prev);
							lastPure++;
						} else {
							insert(op, outTypeId, aux, a, -1, outId);
						}
					} else if (op == IrOpcode.BitCast) {
						var a = resolveCanon(body.operand(row, 0));
						var outTypeId = body.valueTypeId(out);
						var defRow = body.definingRow(IrValueId.of(a));
						if (defRow >= 0 && body.opcode(defRow) == IrOpcode.BitCast
							&& body.valueTypeId(body.operand(defRow, 0)) == outTypeId) {
							recordElimination(blockIdx, row, outId, resolveCanon(body.operand(defRow, 0)));
							lastPure++;
						} else {
							var prev = lookup(op, outTypeId, 0, a, -1);
							if (prev >= 0) {
								recordElimination(blockIdx, row, outId, prev);
								lastPure++;
							} else {
								insert(op, outTypeId, 0, a, -1, outId);
							}
						}
					} else if (outId != branchCond || !IrEffectQueries.isComparison(op)) {
						// Pure non-trapping op: preserve branch-fused comparisons so HlLower keeps fused compare+branch.
						var a = resolveCanon(body.operand(row, 0));
						var b = body.operandCount(row) > 1 ? resolveCanon(body.operand(row, 1)) : -1;
						if (b >= 0 && isCommutative(op) && a > b) {
							var tmp = a;
							a = b;
							b = tmp;
						}
						var outTypeId = body.valueTypeId(out);
						var prev = lookup(op, outTypeId, 0, a, b);
						if (prev >= 0) {
							recordElimination(blockIdx, row, outId, prev);
							lastPure++;
						} else {
							insert(op, outTypeId, 0, a, b, outId);
						}
					}
				}
			} else if (bit == 0 || op == IrOpcode.Equal || op == IrOpcode.FieldGet
				|| IrEffectQueries.isScalarBinary(op)) {
				updateLocalBarriers(body, row, objects, funcArraysStable);
			}

			row = body.nextRow(row);
		}
	}

	function updateLocalBarriers(body:IrBody, row:Int, objects:Null<IrObjectTable>, funcArraysStable:Bool):Void {
		if (!funcArraysStable && localArrIds.length > 0
			&& !IrEffectQueries.keepsArrayLengths(body, row, true, true, callees)) {
			localArrIds.truncate(0);
			localArrVals.truncate(0);
		}
		if (localFieldObjs.length > 0)
			updateLocalFieldBarrier(body, row, objects);
		if (localGlobalSyms.length > 0)
			updateLocalGlobalBarrier(body, row, objects);
	}

	inline function resolveCanon(v:IrValueId):Int {
		var id:Int = v;
		var c = canon[id];
		return c >= 0 ? c : id;
	}

	inline function recordElimination(blockIdx:Int, row:Int, outId:Int, repId:Int):Void {
		canon[outId] = repId;
		elimBlock.push(blockIdx);
		elimRow.push(row);
		elimOut.push(outId);
		elimRep.push(repId);
	}

	inline function lookupLocalArraySize(arr:Int):Int {
		var found = -1;
		for (i in 0...localArrIds.length) {
			if (localArrIds[i] == arr) {
				found = localArrVals[i];
				break;
			}
		}
		return found;
	}

	inline function lookupLocalFieldGet(obj:Int, fieldSym:Int):Int {
		var found = -1;
		for (i in 0...localFieldObjs.length) {
			if (localFieldObjs[i] == obj && localFieldSyms[i] == fieldSym) {
				found = localFieldVals[i];
				break;
			}
		}
		return found;
	}

	inline function lookupLocalGlobalGet(globalSym:Int):Int {
		var found = -1;
		for (i in 0...localGlobalSyms.length) {
			if (localGlobalSyms[i] == globalSym) {
				found = localGlobalVals[i];
				break;
			}
		}
		return found;
	}

	function lookupLocalHeld(bytes:Int, end:Int):Int {
		for (i in 0...localHeldVals.length)
			if (localHeldBytes[i] == bytes && localHeldEnds[i] == end)
				return localHeldVals[i];
		return -1;
	}

	inline function clearLocalHeld():Void {
		localHeldBytes.truncate(0);
		localHeldEnds.truncate(0);
		localHeldVals.truncate(0);
	}

	inline function clearLocalFields():Void {
		localFieldObjs.truncate(0);
		localFieldSyms.truncate(0);
		localFieldVals.truncate(0);
	}

	inline function clearLocalGlobals():Void {
		localGlobalSyms.truncate(0);
		localGlobalVals.truncate(0);
	}

	function dropLocalField(fieldSym:Int):Void {
		var kept = 0;
		for (i in 0...localFieldSyms.length) {
			if (localFieldSyms[i] != fieldSym) {
				localFieldObjs[kept] = localFieldObjs[i];
				localFieldSyms[kept] = localFieldSyms[i];
				localFieldVals[kept] = localFieldVals[i];
				kept++;
			}
		}
		localFieldObjs.resize(kept);
		localFieldSyms.resize(kept);
		localFieldVals.resize(kept);
	}

	function dropLocalGlobal(globalSym:Int):Void {
		var kept = 0;
		for (i in 0...localGlobalSyms.length) {
			if (localGlobalSyms[i] != globalSym) {
				localGlobalSyms[kept] = localGlobalSyms[i];
				localGlobalVals[kept] = localGlobalVals[i];
				kept++;
			}
		}
		localGlobalSyms.resize(kept);
		localGlobalVals.resize(kept);
	}

	function updateLocalFieldBarrier(body:IrBody, row:Int, objects:Null<IrObjectTable>):Void {
		switch body.opcode(row) {
			case IrOpcode.FieldSet:
				var obj = body.operand(row, 0);
				var val = body.operand(row, 1);
				if (!plainObject(body.valueType(obj)) || isExcludedObject(body, val, objects))
					clearLocalFields();
				else
					dropLocalField(body.aux(row));
			case IrOpcode.FieldGet:
				if (!plainObject(body.valueType(body.operand(row, 0))))
					clearLocalFields();
			case IrOpcode.ArraySet:
				var arr = body.operand(row, 0);
				var val = body.operand(row, 2);
				if (!plainArray(body.valueType(arr)) || isExcludedObject(body, val, objects))
					clearLocalFields();
			case IrOpcode.ArrayGet:
				if (!plainArray(body.valueType(body.operand(row, 0))))
					clearLocalFields();
			default:
				if (mayWriteUnknownField(body, row, callees))
					clearLocalFields();
		}
	}

	function updateLocalGlobalBarrier(body:IrBody, row:Int, objects:Null<IrObjectTable>):Void {
		switch body.opcode(row) {
			case IrOpcode.GlobalSet:
				dropLocalGlobal(body.aux(row));
			case IrOpcode.FieldSet:
				var obj = body.operand(row, 0);
				var val = body.operand(row, 1);
				if (!plainObject(body.valueType(obj)) || isExcludedObject(body, obj, objects)
					|| isExcludedObject(body, val, objects))
					clearLocalGlobals();
			case IrOpcode.FieldGet:
				if (!plainObject(body.valueType(body.operand(row, 0))))
					clearLocalGlobals();
			case IrOpcode.ArraySet:
				var arr = body.operand(row, 0);
				var val = body.operand(row, 2);
				if (!plainArray(body.valueType(arr)) || isExcludedObject(body, val, objects))
					clearLocalGlobals();
			case IrOpcode.ArrayGet:
				if (!plainArray(body.valueType(body.operand(row, 0))))
					clearLocalGlobals();
			default:
				if (mayWriteUnknownField(body, row, callees))
					clearLocalGlobals();
		}
	}

	function isFuncFieldWritten(fieldSym:Int):Bool {
		for (sym in funcWrittenFields)
			if (sym == fieldSym)
				return true;
		return false;
	}

	function isFuncGlobalWritten(globalSym:Int):Bool {
		for (sym in funcWrittenGlobals)
			if (sym == globalSym)
				return true;
		return false;
	}

	// ---- Scoped hash table ----

	static inline function hashKey(op:Int, typeId:Int, aux:Int, a:Int, b:Int):Int {
		var h = op * 0x45d9f3b;
		h = (h ^ a) * 0x27d4eb2d;
		h = (h ^ b) * 0x165667b1;
		h = (h ^ aux) * 0x343fd;
		h = h ^ typeId;
		return h ^ (h >>> 16);
	}

	function lookup(op:Int, typeId:Int, aux:Int, a:Int, b:Int):Int {
		var cur = buckets[hashKey(op, typeId, aux, a, b) & bucketMask];
		while (cur >= 0) {
			if (entryOp[cur] == op && entryA[cur] == a && entryB[cur] == b && entryAux[cur] == aux
				&& entryType[cur] == typeId)
				return entryVal[cur];
			cur = entryPrev[cur];
		}
		return -1;
	}

	function insert(op:Int, typeId:Int, aux:Int, a:Int, b:Int, val:Int):Void {
		if (entryCount >= buckets.length)
			growBuckets();
		var idx = entryCount;
		var h = hashKey(op, typeId, aux, a, b) & bucketMask;
		if (idx < entryOp.length) {
			entryOp[idx] = op;
			entryType[idx] = typeId;
			entryAux[idx] = aux;
			entryA[idx] = a;
			entryB[idx] = b;
			entryVal[idx] = val;
			entryBucket[idx] = h;
			entryPrev[idx] = buckets[h];
		} else {
			entryOp.push(op);
			entryType.push(typeId);
			entryAux.push(aux);
			entryA.push(a);
			entryB.push(b);
			entryVal.push(val);
			entryBucket.push(h);
			entryPrev.push(buckets[h]);
		}
		buckets[h] = idx;
		entryCount = idx + 1;
	}

	function growBuckets():Void {
		var newSize = buckets.length << 1;
		IrPassScratch.filledInts(buckets, newSize, -1);
		bucketMask = newSize - 1;
		for (i in 0...entryCount) {
			var h = hashKey(entryOp[i], entryType[i], entryAux[i], entryA[i], entryB[i]) & bucketMask;
			entryBucket[i] = h;
			entryPrev[i] = buckets[h];
			buckets[h] = i;
		}
	}

	inline function undoTo(mark:Int):Void {
		while (entryCount > mark) {
			entryCount--;
			buckets[entryBucket[entryCount]] = entryPrev[entryCount];
		}
	}

	// ---- Opcode & effect classification ----

	static inline function isCommutative(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.Add, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr, IrOpcode.Equal,
				IrOpcode.RefEqual:
				true;
			default:
				false;
		};

	static inline function plainObject(type:IrType):Bool
		return switch type {
			case Obj(_): true;
			default: false;
		};

	static inline function plainArray(type:IrType):Bool
		return switch type {
			case Array(_): true;
			default: false;
		};

	static inline function isExcludedObject(body:IrBody, value:IrValueId, objects:Null<IrObjectTable>):Bool
		return switch body.valueType(value) {
			case Obj(_):
				if (objects == null)
					false;
				else {
					var descriptor = objects.getById(body.valueSymbolId(value));
					descriptor == null || descriptor.isValue;
				}
			default: false;
		};

	static inline function isReferenceForToDyn(body:IrBody, value:IrValueId, objects:Null<IrObjectTable>):Bool
		return switch body.valueType(value) {
			case Obj(_): !isExcludedObject(body, value, objects);
			case Array(_), Function(_, _), Virtual(_), Bytes, Enum(_), Dyn, SharedRef, Structure(_): true;
			default: false;
		};

	/**
	 * Types where `ToDyn(SafeCast(orig))` can safely reuse `orig` without disrupting backend
	 * `isArrayRecast` (`Array`) or interface-wrapper (`Virtual`/`Structure`) lowering patterns.
	 */
	static inline function isPlainRefForToDynOfCast(body:IrBody, value:IrValueId,
			objects:Null<IrObjectTable>):Bool
		return switch body.valueType(value) {
			case Obj(_): !isExcludedObject(body, value, objects);
			case Bytes, Enum(_): true;
			default: false;
		};
	/** Types for which `SafeCast(ToDyn(x)) -> T` with exact same type `T` is a guaranteed identity across all backends. */
	static inline function isRoundTripSafeForSafeCast(body:IrBody, value:IrValueId,
			objects:Null<IrObjectTable>):Bool
		return switch body.valueType(value) {
			case Obj(_): !isExcludedObject(body, value, objects);
			case I32, I64, F64, F32, Bool, Bytes, Array(_), Enum(_), Virtual(_), Structure(_), Function(_, _): true;
			default: false;
		};

	static function isFoldableConversionRow(body:IrBody, row:Int, op:IrOpcode, objects:Null<IrObjectTable>):Bool {
		var out = body.output(row);
		if (!out.exists() || body.operandCount(row) != 1)
			return false;
		var outTypeId = body.valueTypeId(out);
		var src = body.operand(row, 0);
		return switch op {
			case IrOpcode.SafeCast:
				if (isExcludedObject(body, out, objects))
					false;
				else if (body.valueTypeId(src) == outTypeId)
					true;
				else {
					var def = body.definingRow(src);
					if (def < 0)
						false;
					else switch body.opcode(def) {
						case IrOpcode.ToDyn:
							var orig = body.operand(def, 0);
							body.valueTypeId(orig) == outTypeId && isRoundTripSafeForSafeCast(body, orig, objects);
						case IrOpcode.Upcast, IrOpcode.ExactCast:
							body.valueTypeId(body.operand(def, 0)) == outTypeId;
						default: false;
					}
				}
			case IrOpcode.ToDyn:
				if (body.valueTypeId(src) == outTypeId)
					true;
				else {
					var def = body.definingRow(src);
					if (def < 0)
						false;
					else switch body.opcode(def) {
						case IrOpcode.ToDyn:
							body.valueTypeId(body.operand(def, 0)) == outTypeId;
						case IrOpcode.SafeCast:
							isPlainRefForToDynOfCast(body, src, objects)
								&& body.valueTypeId(body.operand(def, 0)) == outTypeId;
						default: false;
					}
				}
			case IrOpcode.Int64ToInt:
				var def = body.definingRow(src);
				def >= 0 && body.opcode(def) == IrOpcode.IntToInt64
					&& body.valueTypeId(body.operand(def, 0)) == outTypeId;
			case IrOpcode.FloatToFloat:
				body.valueTypeId(src) == outTypeId;
			default:
				false;
		};
	}

	function foldConversion(body:IrBody, blockIdx:Int, row:Int, op:IrOpcode, out:IrValueId, outId:Int,
			objects:Null<IrObjectTable>):Bool {
		switch op {
			case IrOpcode.SafeCast:
				if (isExcludedObject(body, out, objects))
					return false;
				var outTypeId = body.valueTypeId(out);
				var src = body.operand(row, 0);
				var a = resolveCanon(src);
				if (body.valueTypeId(IrValueId.of(a)) == outTypeId) {
					recordElimination(blockIdx, row, outId, a);
					lastPure++;
					return true;
				}
				var def = body.definingRow(IrValueId.of(a));
				if (def >= 0) {
					switch body.opcode(def) {
						case IrOpcode.ToDyn:
							var orig = body.operand(def, 0);
							if (body.valueTypeId(orig) == outTypeId
								&& isRoundTripSafeForSafeCast(body, orig, objects)) {
								recordElimination(blockIdx, row, outId, resolveCanon(orig));
								lastPure++;
								return true;
							}
						case IrOpcode.Upcast, IrOpcode.ExactCast:
							var orig = body.operand(def, 0);
							if (body.valueTypeId(orig) == outTypeId) {
								recordElimination(blockIdx, row, outId, resolveCanon(orig));
								lastPure++;
								return true;
							}
						default:
					}
				}
				return false;
			case IrOpcode.ToDyn:
				var outTypeId = body.valueTypeId(out);
				var src = body.operand(row, 0);
				var a = resolveCanon(src);
				if (body.valueTypeId(IrValueId.of(a)) == outTypeId) {
					recordElimination(blockIdx, row, outId, a);
					lastPure++;
					return true;
				}
				var def = body.definingRow(IrValueId.of(a));
				if (def >= 0) {
					switch body.opcode(def) {
						case IrOpcode.ToDyn:
							var orig = body.operand(def, 0);
							if (body.valueTypeId(orig) == outTypeId) {
								recordElimination(blockIdx, row, outId, resolveCanon(orig));
								lastPure++;
								return true;
							}
						case IrOpcode.SafeCast:
							// Leaves `SafeCast` intact so any dynamic type check still executes, while reusing its
							// already-dynamic input directly instead of re-wrapping the cast reference.
							var orig = body.operand(def, 0);
							if (isPlainRefForToDynOfCast(body, IrValueId.of(a), objects)
								&& body.valueTypeId(orig) == outTypeId) {
								recordElimination(blockIdx, row, outId, resolveCanon(orig));
								lastPure++;
								return true;
							}
						default:
					}
				}
				return false;
			case IrOpcode.Int64ToInt:
				var outTypeId = body.valueTypeId(out);
				var a = resolveCanon(body.operand(row, 0));
				var def = body.definingRow(IrValueId.of(a));
				if (def >= 0 && body.opcode(def) == IrOpcode.IntToInt64) {
					var orig = body.operand(def, 0);
					if (body.valueTypeId(orig) == outTypeId) {
						recordElimination(blockIdx, row, outId, resolveCanon(orig));
						lastPure++;
						return true;
					}
				}
				return false;
			case IrOpcode.FloatToFloat:
				var outTypeId = body.valueTypeId(out);
				var a = resolveCanon(body.operand(row, 0));
				if (body.valueTypeId(IrValueId.of(a)) == outTypeId) {
					recordElimination(blockIdx, row, outId, a);
					lastPure++;
					return true;
				}
				return false;
			default:
				return false;
		}
	}

	/** Pure deterministic runtime calls whose dominated duplicates can be eliminated by GVN. */
	static function isCsePureCall(body:IrBody, row:Int):Bool {
		var n = body.operandCount(row);
		if (n < 1 || n > 2)
			return false;
		var sym = body.symbol(row);
		if (sym.hasFlag(IrSymbol.FLAG_STRING_EQUAL))
			return true;
		if (sym.hasNativeFlag(RuntimeNativeFlags.BYTES_LENGTH) && n == 1)
			return true;
		return IrEffectQueries.isPureScalarMathSymbol(body, row, sym);
	}

	/** Whether the call `row` is of one or two scalars and gives one: what `IrGvn` keys a call by. */
	static function takesScalars(body:IrBody, row:Int):Bool {
		var count = body.operandCount(row), result = body.output(row);
		if (count < 1 || count > 2 || !result.exists() || !IrEffectQueries.isScalar(body.valueType(result)))
			return false;
		for (index in 0...count)
			if (!IrEffectQueries.isScalar(body.valueType(body.operand(row, index))))
				return false;
		return true;
	}

	/**
	 * Whether the function the call `row` calls computes its result from its arguments alone, so that a call of it that a same one
	 * dominates, which returned, gives what that one gave.
	 */
	function isPureCallee(body:IrBody, row:Int):Bool {
		var known = callees;
		return known != null && known.of(body, row) == IrFunctionEffects.PURE;
	}

	static function mayWriteUnknownField(body:IrBody, row:Int, callees:Null<IrCalleeEffects>):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet,
				IrOpcode.ToDyn, IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Upcast,
				IrOpcode.SafeCast, IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.NullCheck,
				IrOpcode.Select, IrOpcode.FloatUnary, IrOpcode.RefEqual, IrOpcode.BitCast, IrOpcode.StringLength,
				IrOpcode.StringByteAt, IrOpcode.GlobalGet,
				IrOpcode.GlobalSet,
				IrOpcode.TypeDescriptor,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.NewArray,
				IrOpcode.ValueInit,
				IrOpcode.StructureGet, IrOpcode.ArraySize, IrOpcode.MakeEnum, IrOpcode.EnumIndex, IrOpcode.EnumField,
				IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch, IrOpcode.Unreachable, IrOpcode.Return,
				IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch:
				false;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual, IrOpcode.UnsignedDiv,
				IrOpcode.UnsignedMod:
				!(IrEffectQueries.isScalar(body.valueType(body.operand(row, 0)))
					&& IrEffectQueries.isScalar(body.valueType(body.operand(row, 1))));
			case IrOpcode.Equal:
				!IrEffectQueries.isPureEqual(body, row);
			case IrOpcode.Call:
				var sym = body.symbol(row);
				!(sym.hasFlag(IrSymbol.FLAG_STRING_EQUAL)
					|| sym.hasNativeFlag(RuntimeNativeFlags.READS_VALUE_ARRAY
					| RuntimeNativeFlags.LENGTH_PRESERVING
					| RuntimeNativeFlags.MAP_NATIVE
					| RuntimeNativeFlags.FIELD_PRESERVING_ARRAY)
					|| IrEffectQueries.isPureScalarMathSymbol(body, row, sym)
					|| (callees != null && !callees.mayWrite(body, row)));
			default:
				true;
		};

	/**
	 * Records field and global writes of `row`: adds `FieldSet` symbol to `written`, `GlobalSet` symbol
	 * to `writtenGlobals`, or returns `true` for any instruction that could write an arbitrary object
	 * field or global.
	 */
	static function recordFieldEffect(body:IrBody, row:Int, objects:Null<IrObjectTable>, written:Array<Int>,
			writtenGlobals:Array<Int>, callees:Null<IrCalleeEffects>):Bool {
		switch body.opcode(row) {
			case IrOpcode.FieldSet:
				var obj = body.operand(row, 0);
				var val = body.operand(row, 1);
				if (!plainObject(body.valueType(obj)) || isExcludedObject(body, val, objects))
					return true;
				var sym = body.aux(row);
				for (existing in written)
					if (existing == sym)
						return false;
				written.push(sym);
				return false;
			case IrOpcode.GlobalSet:
				var sym = body.aux(row);
				for (existing in writtenGlobals)
					if (existing == sym)
						return false;
				writtenGlobals.push(sym);
				return false;
			case IrOpcode.FieldGet:
				return !plainObject(body.valueType(body.operand(row, 0)));
			case IrOpcode.ArraySet:
				var arr = body.operand(row, 0);
				var val = body.operand(row, 2);
				return !plainArray(body.valueType(arr)) || isExcludedObject(body, val, objects);
			case IrOpcode.ArrayGet:
				return !plainArray(body.valueType(body.operand(row, 0)));
			default:
				return mayWriteUnknownField(body, row, callees);
		}
	}
}
