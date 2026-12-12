package compiler.ir.passes.cleanup;

import compiler.core.InternalError;
import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrValueId;
import compiler.ir.names.IrReceiverCheck;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.scalars.IrScalarWordBits;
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
 *    `Upcast`, `ClassId`, and `EnumIndex` instructions (normalizing operand order for commutative ops).
 * 2. Redundant `ArraySize` loads (across the dominator tree when no instruction in the function can
 *    resize any array; otherwise block-locally between array-length barriers).
 * 3. Redundant `FieldGet` loads on non-value objects (across the dominator tree when no instruction
 *    in the function can write that field; otherwise block-locally between field-write barriers).
 *
 * Soundness invariants:
 * - Functions with exception handlers (`graph.hasTry`) are skipped completely.
 * - `Const*`, trapping ops (`Div`/`Mod`/`UnsignedDiv`/`UnsignedMod`, `FloatToInt`, `SafeCast`,
 *   `ExactCast`, `ToDyn`, `ToVirtual`), and calls/allocations are never deduplicated.
 * - Comparisons that directly feed their block's `Branch` terminator are preserved so `HlLower`
 *   keeps fused compare+branch instructions.
 * - Replacement values always have the exact same `IrTypeId` as the eliminated instruction's output.
 * - Read-only `analyze` runs first so functions with zero eliminations never thaw `IrBody`.
 */
@:allow(compiler.ir.passes.cleanup.IrBodyGvn)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
@:nullSafety(Strict)
class IrGvn extends IrFunctionPass {
	public static inline final STAGE = "gvn";

	static inline final OBJECT_IS_VALUE = 0;

	@:processWide("per-thread IrBodyGvn scratch for parallel IR stages")
	static final threadWorker = new sys.thread.Tls<IrBodyGvn>();

	static function worker():IrBodyGvn {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrBodyGvn();
			threadWorker.value = current;
		}
		return current;
	}

	/** Cheap O(1) pre-filter: a body needs at least 2 instructions + 1 terminator to have any duplicate. */
	public static inline function mayHaveCandidates(fn:IrFunction):Bool
		return fn.encodedBody().rowLimit() >= 3;

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var objects = context.scalarObjects;
		if (objects == null)
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var stats = Sys.getEnv("HAXEON_IR_GVN_STATS");
		var statsEnabled = stats != null && stats.length > 0 && stats != "0";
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
	public static function rewriteBody(fn:IrFunction, scratch:IrPassScratch, ?objects:IrObjectTable):IrFunction {
		var body = fn.encodedBody();
		if (body.rowLimit() < 3)
			return fn;
		var engine = worker();
		var count = engine.analyze(body, scratch.bodyGraph, objects, false);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return fn;
		}
		var edited = body.forEditing(scratch.bodyBuilder), before = edited.edits;
		if (edited != body && body.edited)
			engine.analyze(edited, scratch.bodyGraph, objects, false);
		engine.apply(edited);
		engine.releaseLargeBuffers();
		if (edited.edits == before)
			return fn;
		return IrFunction.ofOwnedBody(edited);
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

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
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
		if (memos != null && objects != null && body.mayContain(IrOpcode.FieldGet))
			recordObjectFacts(body, reader, OBJECT_IS_VALUE);
		var count = engine.analyze(body, localScratch.bodyGraph, objects, false);
		if (count == 0) {
			engine.releaseLargeBuffers();
			return fn;
		}
		var edited = body.forEditing(localScratch.bodyBuilder), before = edited.edits;
		if (edited != body && body.edited)
			engine.analyze(edited, localScratch.bodyGraph, objects, false);
		engine.apply(edited);
		engine.releaseLargeBuffers();
		if (edited.edits == before)
			return fn;
		if (statsEnabled) {
			eliminatedPure += engine.lastPure;
			eliminatedArraySize += engine.lastArraySize;
			eliminatedFieldGet += engine.lastFieldGet;
			eliminatedFunctions++;
		}
		return IrFunction.ofOwnedBody(edited);
	}

	static function recordObjectFacts(body:IrBody, reader:IrFactReader, objectIsValueKind:Int):Void {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.FieldGet) {
					switch body.valueType(body.operand(row, 0)) {
						case Obj(name): reader.read(objectIsValueKind, name);
						default:
					}
					var out = body.output(row);
					if (out.exists()) {
						switch body.valueType(out) {
							case Obj(name): reader.read(objectIsValueKind, name);
							default:
						}
					}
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
			Sys.stderr()
				.writeString('IR_GVN total=$total pure=$eliminatedPure array_size=$eliminatedArraySize field_get=$eliminatedFieldGet functions=$eliminatedFunctions\n');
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
@:nullSafety(Strict)
class IrBodyGvn {
	static inline final INITIAL_BUCKETS = 64;
	static inline final MAX_RETAINED_LEN = 512;
	static inline final BIT_ARRAY_SIZE = 1 << 23;
	static inline final BIT_FIELD_GET = 1 << 24;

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
		bits[IrOpcode.EnumIndex] = 1 << 22;
		bits[IrOpcode.ArraySize] = BIT_ARRAY_SIZE;
		bits[IrOpcode.FieldGet] = BIT_FIELD_GET;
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

	// Block-local redundant load tables (used only when function-wide invariance does not hold).
	var localArrIds:Array<Int> = [];
	var localArrVals:Array<Int> = [];
	var localFieldObjs:Array<Int> = [];
	var localFieldSyms:Array<Int> = [];
	var localFieldVals:Array<Int> = [];

	// Recorded eliminations for `apply`.
	var elimBlock:Array<Int> = [];
	var elimRow:Array<Int> = [];
	var elimOut:Array<Int> = [];
	var elimRep:Array<Int> = [];

	public var lastPure = 0;
	public var lastArraySize = 0;
	public var lastFieldGet = 0;

	public function new() {
		checkFieldSymbol = IrSymbol.of(IrReceiverCheck.CHECK_FIELD).id;
		buckets = [];
		IrPassScratch.filledInts(buckets, INITIAL_BUCKETS, -1);
		bucketMask = INITIAL_BUCKETS - 1;
	}

	public function releaseLargeBuffers():Void {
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
	public function analyze(body:IrBody, graph:IrBodyGraph, objects:Null<IrObjectTable>,
			graphReady:Bool = false):Int {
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

		// Fast pre-scan: skip functions with try/catch or with no GVN-eligible opcode appearing >= 2 times.
		var seenOnce = 0;
		var seenTwice = 0;
		for (block in 0...blockCount) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op:Int = body.opcode(row);
				if (op == IrOpcode.BeginTry)
					return 0;
				var bit = OPCODE_BIT[op];
				if (bit != 0) {
					seenTwice |= seenOnce & bit;
					seenOnce |= bit;
				}
				row = body.nextRow(row);
			}
		}
		if (seenTwice == 0)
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

		// Summarize function-wide array-length and field-write effects (only if duplicate loads exist).
		var mayDupArraySize = (seenTwice & BIT_ARRAY_SIZE) != 0;
		var mayDupFieldGet = (seenTwice & BIT_FIELD_GET) != 0;
		var funcArraysStable = mayDupArraySize;
		var funcHasUnknownFieldWrite = !mayDupFieldGet;
		funcWrittenFields.truncate(0);

		if (mayDupArraySize || mayDupFieldGet) {
			for (id in order) {
				var bIdx = graph.indexOf(id);
				var row = body.firstRow(bIdx);
				while (row >= 0) {
					if (funcArraysStable && !keepsArrayLengths(body, row))
						funcArraysStable = false;
					if (!funcHasUnknownFieldWrite && recordFieldEffect(body, row, objects, funcWrittenFields))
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

		var term = body.terminatorRow(blockIdx);
		var branchCond = (term >= 0 && body.opcode(term) == IrOpcode.Branch) ? (body.operand(term, 0):Int) : -1;

		var row = body.firstRow(blockIdx);
		while (row >= 0 && row != term) {
			var op = body.opcode(row);
			var bit = OPCODE_BIT[op];
			var out = body.output(row);
			var outId:Int = out;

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
					if (fieldSym != checkFieldSymbol && plainObject(body.valueType(objRaw))
						&& !isExcludedObject(body, objRaw, objects) && !isExcludedObject(body, out, objects)) {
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
					}
				} else {
					// Pure non-trapping op: preserve branch-fused comparisons so HlLower keeps fused compare+branch.
					if (outId != branchCond || !isComparison(op)) {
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
			} else if (bit == 0) {
				// Update block-local memory barriers for non-pure instructions.
				if (!funcArraysStable && localArrIds.length > 0 && !keepsArrayLengths(body, row)) {
					localArrIds.truncate(0);
					localArrVals.truncate(0);
				}
				if (localFieldObjs.length > 0)
					updateLocalFieldBarrier(body, row, objects);
			}

			row = body.nextRow(row);
		}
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

	inline function clearLocalFields():Void {
		localFieldObjs.truncate(0);
		localFieldSyms.truncate(0);
		localFieldVals.truncate(0);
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

	function updateLocalFieldBarrier(body:IrBody, row:Int, objects:Null<IrObjectTable>):Void {
		switch body.opcode(row) {
			case IrOpcode.FieldSet:
				var obj = body.operand(row, 0);
				var val = body.operand(row, 1);
				if (!plainObject(body.valueType(obj)) || isExcludedObject(body, obj, objects)
					|| isExcludedObject(body, val, objects))
					clearLocalFields();
				else
					dropLocalField(body.aux(row));
			case IrOpcode.ArraySet:
				var arr = body.operand(row, 0);
				var val = body.operand(row, 2);
				if (!plainArray(body.valueType(arr)) || isExcludedObject(body, val, objects))
					clearLocalFields();
			case IrOpcode.ArrayGet:
				if (!plainArray(body.valueType(body.operand(row, 0))))
					clearLocalFields();
			default:
				if (mayWriteUnknownField(body, row))
					clearLocalFields();
		}
	}

	function isFuncFieldWritten(fieldSym:Int):Bool {
		for (sym in funcWrittenFields)
			if (sym == fieldSym)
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
			case IrOpcode.Add, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr, IrOpcode.Equal:
				true;
			default:
				false;
		};

	static inline function isComparison(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual, IrOpcode.Equal:
				true;
			default:
				false;
		};

	static inline function isScalar(type:IrType):Bool
		return switch type {
			case F64, F32, I32, I64, Bool, EnumTag(_): true;
			default: false;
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

	static function isPureScalarMathCall(body:IrBody, row:Int, name:String):Bool {
		switch name {
			case "__math_sqrt", "__math_abs", "__math_floor", "__math_ceil", "__math_min", "__math_max",
				"__math_is_finite", "__math_is_nan":
				var out = body.output(row);
				if (out.exists() && !isScalar(body.valueType(out)))
					return false;
				for (i in 0...body.operandCount(row))
					if (!isScalar(body.valueType(body.operand(row, i))))
						return false;
				return true;
			default:
				return false;
		}
	}

	static function readsValueArray(name:String):Bool
		return StringTools.startsWith(name, "__value_array_read_") || name == "__value_array_validate"
			|| name == "__value_array_check_index" || name == "__value_array_is_initialized"
			|| IrScalarWordBits.matches(name);

	/**
	 * Returns true ONLY if `row` cannot run arbitrary user code and cannot resize any array.
	 * Only BCE-proven in-bounds `ArraySet` (`aux == UNCHECKED_AUX`) is length-preserving.
	 */
	static function keepsArrayLengths(body:IrBody, row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet,
				IrOpcode.ToDyn, IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Upcast,
				IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.GlobalGet,
				IrOpcode.TypeDescriptor, IrOpcode.GlobalSet,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.ValueInit,
				IrOpcode.FieldGet, IrOpcode.ArrayGet, IrOpcode.ArraySize, IrOpcode.MakeEnum, IrOpcode.EnumIndex,
				IrOpcode.EnumField, IrOpcode.EnumDynamicBox, IrOpcode.EnumDynamicView, IrOpcode.EnumTagBox,
				IrOpcode.EnumTagUnbox, IrOpcode.InlineEnumBox, IrOpcode.InlineEnumUnbox, IrOpcode.BeginTry,
				IrOpcode.EndTry, IrOpcode.Catch, IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw,
				IrOpcode.Rethrow, IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch:
				true;
			case IrOpcode.ArraySet:
				body.aux(row) == IrBoundsCheckElimination.UNCHECKED_AUX;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.Equal, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				isScalar(body.valueType(body.operand(row, 0))) && isScalar(body.valueType(body.operand(row, 1)));
			case IrOpcode.FieldSet:
				plainObject(body.valueType(body.operand(row, 0)));
			case IrOpcode.Call:
				var sym = body.symbol(row);
				sym.hasFlag(IrSymbol.FLAG_RECEIVER_CHECK | IrSymbol.FLAG_REFERENCE_IDENTITY)
					|| isPureScalarMathCall(body, row, sym.name) || readsValueArray(sym.name);
			default:
				false;
		};

	static function mayWriteUnknownField(body:IrBody, row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet,
				IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Upcast,
				IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.GlobalGet, IrOpcode.GlobalSet,
				IrOpcode.TypeDescriptor,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.ValueInit,
				IrOpcode.StructureGet, IrOpcode.ArraySize, IrOpcode.MakeEnum, IrOpcode.EnumIndex, IrOpcode.EnumField,
				IrOpcode.EnumDynamicBox, IrOpcode.EnumDynamicView, IrOpcode.EnumTagBox, IrOpcode.EnumTagUnbox,
				IrOpcode.InlineEnumBox, IrOpcode.InlineEnumUnbox, IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul,
				IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr, IrOpcode.ShiftLeft,
				IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.Equal,
				IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual, IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod,
				IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch, IrOpcode.Unreachable, IrOpcode.Return,
				IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch:
				false;
			case IrOpcode.Call:
				var sym = body.symbol(row);
				!(sym.hasFlag(IrSymbol.FLAG_RECEIVER_CHECK | IrSymbol.FLAG_REFERENCE_IDENTITY)
					|| isPureScalarMathCall(body, row, sym.name) || readsValueArray(sym.name));
			default:
				true;
		};

	/**
	 * Records field writes of `row`: adds `FieldSet` symbol to `written`, or returns `true`
	 * for any instruction that could write an arbitrary object field.
	 */
	static function recordFieldEffect(body:IrBody, row:Int, objects:Null<IrObjectTable>, written:Array<Int>):Bool {
		switch body.opcode(row) {
			case IrOpcode.FieldSet:
				var obj = body.operand(row, 0);
				var val = body.operand(row, 1);
				if (!plainObject(body.valueType(obj)) || isExcludedObject(body, obj, objects)
					|| isExcludedObject(body, val, objects))
					return true;
				var sym = body.aux(row);
				for (existing in written)
					if (existing == sym)
						return false;
				written.push(sym);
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
				return mayWriteUnknownField(body, row);
		}
	}
}
