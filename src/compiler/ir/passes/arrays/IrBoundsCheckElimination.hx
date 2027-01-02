package compiler.ir.passes.arrays;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrEffectQueries;
import compiler.ir.analysis.IrFunctionEffects.IrCalleeEffects;
import compiler.ir.analysis.IrLoopBounds;
import compiler.ir.analysis.IrLoopBounds.IrLoopBoundsTables;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;

/**
 * Sound intra-procedural bounds-check elimination (BCE) for `ArrayGet` and `ArraySet`.
 *
 * Marks proven in-bounds `ArrayGet` and `ArraySet` rows with the `UNCHECKED_AUX` (1) flag of their `aux` so every backend
 * (`HlLower`, `CFunctionLower`, `WasmFunctionLower`) can elide runtime bounds checks safely.
 *
 * Proved safe patterns (100% conservative on any call or instruction that may shrink an array, and conservative
 * on functions with exception handlers):
 * 1. Counted loop induction variables (delegated to `IrLoopBounds`): ascending constant-step loops, descending
 *    unit-step loops, and constant offsets (`iv + k` / `iv - k`) in stable loops.
 * 2. Dominated explicit guards: dominating single-entry branch edges proving `index >= 0` and `index < ArraySize(arr)`
 *    (or `UnsignedLess(index, ArraySize(arr))`) with no intervening array-shrinking operation on any path from the
 *    length read to the access.
 * 3. Constant indices `0 <= c < len` on known-length `__array_alloc_*(len)` allocations or dominated length guards
 *    (`ArraySize(arr) >= c + 1`), with no intervening array-shrinking operation.
 * 4. Bitmask-bounded indices (`x & mask` where `0 <= mask < ArraySize(arr)`).
 * 5. Same-block and cross-block dominating redundant accesses: a prior `ArrayGet`/`ArraySet` on the exact same
 *    `(arr, index)` with no intervening array-shrinking operation.
 */
@:allow(compiler.ir.passes.arrays.IrBodyBoundsCheckElimination)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrBoundsCheckElimination extends IrFunctionPass {
	public static inline final STAGE = "bounds-check-elim";

	/** `aux` flag on `ArrayGet` / `ArraySet` indicating `0 <= index < array.length` is statically proven; read it with `unchecked`. */
	public static inline final UNCHECKED_AUX = 1;

	/** Whether the auxiliary field `aux` of an `ArrayGet` / `ArraySet` marks it proven in bounds. */
	public static inline function unchecked(aux:Int):Bool
		return aux & UNCHECKED_AUX != 0;

	@:processWide("per-thread IrBodyBoundsCheckElimination scratch for parallel IR stages")
	static final threadWorker = new std.thread.ThreadLocal<Null<IrBodyBoundsCheckElimination>>();

	static function worker():IrBodyBoundsCheckElimination {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrBodyBoundsCheckElimination();
			threadWorker.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached BCE scratch buffers. */
	public static function releaseThreadScratch():Void
		threadWorker.value = null;

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var stats = HostEnv.variable("HAXEON_IR_BCE_STATS");
		var statsEnabled = stats != null && !stats.isEmpty() && stats != "0";
		// All backends (C AOT, Wasm, and HashLink unchecked RefData+RefOffset+Unref/Setref lowering)
		// benefit from `UNCHECKED_AUX` across every array element type.
		var allArrayTypes = true;
		return new IrBoundsCheckElimination(context.passScratch, context.stageMemos == null, statsEnabled,
			allArrayTypes);
	}

	/** Runs BCE on `body` in place. Returns the number of newly eliminated bounds checks. */
	public static function runBody(body:IrBody, allArrayTypes:Bool = true, ?callees:IrCalleeEffects):Int {
		var engine = worker();
		var count = engine.analyze(body, allArrayTypes, null, callees);
		if (count == 0)
			return 0;
		engine.applyMarks(body);
		return count;
	}

	/** Rewrites `fn` if any bounds checks can be eliminated; returns `fn` unchanged without copying otherwise. */
	public static function rewriteBody(fn:IrFunction, scratch:IrPassScratch, allArrayTypes:Bool = true,
			?callees:IrCalleeEffects):IrFunction {
		if (!mayHaveCandidates(fn))
			return fn;
		var body = fn.encodedBody();
		var engine = worker();
		var count = engine.analyze(body, allArrayTypes, null, callees);
		if (count == 0)
			return fn;
		var edit = IrBodyEdit.open(body, scratch.bodyBuilder);
		var edited = edit.acquire(scratch.bodyBuilder);
		if (edited != body && body.edited)
			engine.analyze(edited, allArrayTypes, null, callees);
		engine.applyMarks(edited);
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	static inline function mayHaveCandidates(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.ArrayGet) || fn.mayContain(IrOpcode.ArraySet)
			|| fn.mayContain(IrOpcode.StringByteAt);

	final scratch:IrPassScratch;
	final parallelTransform:Bool;
	final statsEnabled:Bool;
	final allArrayTypes:Bool;
	var eliminatedLoop = 0;
	var eliminatedGuard = 0;
	var eliminatedConst = 0;
	var eliminatedRedundant = 0;
	var eliminatedFunctions = 0;

	public function new(scratch:IrPassScratch, parallelTransform:Bool = false, statsEnabled:Bool = false,
			allArrayTypes:Bool = true) {
		this.scratch = scratch;
		this.parallelTransform = parallelTransform;
		this.statsEnabled = statsEnabled;
		this.allArrayTypes = allArrayTypes;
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

	override public function fact(kind:Int, key:String):Int
		return 0;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (!mayHaveCandidates(fn))
			return fn;
		var body = fn.encodedBody();
		var engine = worker();
		var count = engine.analyze(body, allArrayTypes);
		if (count == 0)
			return fn;
		var localScratch = parallel() ? IrPassScratch.worker() : scratch;
		var edit = IrBodyEdit.open(body, localScratch.bodyBuilder);
		var edited = edit.acquire(localScratch.bodyBuilder);
		if (edited != body && body.edited)
			engine.analyze(edited, allArrayTypes);
		engine.applyMarks(edited);
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		if (statsEnabled) {
			eliminatedLoop += engine.lastLoop;
			eliminatedGuard += engine.lastGuard;
			eliminatedConst += engine.lastConst;
			eliminatedRedundant += engine.lastRedundant;
			eliminatedFunctions++;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("Bounds check elimination asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (statsEnabled) {
			var total = eliminatedLoop + eliminatedGuard + eliminatedConst + eliminatedRedundant;
			ErrorStream.write('IR_BCE total=$total loop=$eliminatedLoop guard=$eliminatedGuard const=$eliminatedConst redundant=$eliminatedRedundant functions=$eliminatedFunctions\n');
		}
		return functions;
	}
}

/**
 * Per-thread reusable analysis engine for `IrBoundsCheckElimination`.
 * Performs a read-only pass over `IrBody` to collect provably in-bounds `ArrayGet`/`ArraySet` rows,
 * avoiding any body copy when nothing qualifies.
 */
@:allow(compiler.ir.passes.arrays.IrBoundsCheckElimination)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrBodyBoundsCheckElimination {
	static inline final INT32_MAX = 0x7FFFFFFF;

	final ownGraph = new IrBodyGraph();
	final loopTables = new IrLoopBoundsTables([]);

	/** The graph of the body under analysis: `ownGraph`, or the one the caller shares (`analyze`). */
	var graph:IrBodyGraph;

	/** Whole-program callee effects for the current analysis, or null when unavailable. */
	var callees:Null<IrCalleeEffects> = null;

	final markedRows:Array<Int> = [];

	/** Same-block proven `(array, index)` pairs since the last array-shrinking row. */
	final blockArrays:Array<Int> = [];

	final blockIndices:Array<Int> = [];

	/** Dominator-tree traversal and scoped `(array, index, row)` stacks for cross-block redundant BCE. */
	final domFirstChild:Array<Int> = [];

	final domNextSibling:Array<Int> = [];
	final dfsNextChild:Array<Int> = [];
	final dfsUndoMark:Array<Int> = [];
	final dfsValidFloor:Array<Int> = [];
	final domArrays:Array<Int> = [];
	final domIndices:Array<Int> = [];
	final domRows:Array<Int> = [];

	public var lastLoop = 0;
	public var lastGuard = 0;
	public var lastConst = 0;
	public var lastRedundant = 0;

	public function new() {
		graph = ownGraph;
	}

	/**
	 * Read-only analysis of `body`. Populates `markedRows` with row indices of `ArrayGet`/`ArraySet`
	 * whose bounds check is statically proven redundant, and returns `markedRows.length`.
	 * A graph the caller shares is left holding the body, and is not reset when it does already (`IrBodyGraph.holds`).
	 */
	public function analyze(body:IrBody, allArrayTypes:Bool, ?shared:IrBodyGraph, ?callees:IrCalleeEffects):Int {
		this.callees = callees;
		var result = analyzeBody(body, allArrayTypes, shared);
		this.callees = null;
		return result;
	}

	function analyzeBody(body:IrBody, allArrayTypes:Bool, shared:Null<IrBodyGraph>):Int {
		graph = shared ?? ownGraph;
		markedRows.truncate(0);
		lastLoop = 0;
		lastGuard = 0;
		lastConst = 0;
		lastRedundant = 0;

		if (body.blockCount() == 0)
			return 0;
		if (!body.mayContain(IrOpcode.ArrayGet) && !body.mayContain(IrOpcode.ArraySet)
			&& !body.mayContain(IrOpcode.StringByteAt))
			return 0;

		// Fast pre-scan: verify at least one eligible unchecked ArrayGet/ArraySet exists before building CFG.
		// Also detect whether the body is single-block (no loops or branch guards possible).
		var blockCount = body.blockCount();
		if (blockCount == 1)
			return analyzeSingleBlock(body, allArrayTypes);

		var hasCandidate = false;
		var hasBranch = false;
		var hasSizeOrAlloc = false;
		var arrayAccessCount = 0;
		for (block in 0...blockCount) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet || op == IrOpcode.StringByteAt) {
					if (op == IrOpcode.StringByteAt || allArrayTypes
						|| IrLoopBounds.isRawArrayType(body.valueType(body.operand(row, 0)))) {
						arrayAccessCount++;
						if (!IrBoundsCheckElimination.unchecked(body.aux(row)))
							hasCandidate = true;
					}
				} else if (op == IrOpcode.Branch) {
					hasBranch = true;
				} else if (op == IrOpcode.ArraySize || op == IrOpcode.NewArray || op == IrOpcode.StringLength) {
					hasSizeOrAlloc = true;
				}
				row = body.nextRow(row);
			}
		}
		if (!hasCandidate)
			return 0;
		if (!hasSizeOrAlloc && arrayAccessCount < 2)
			return 0;

		if (!graph.holds(body))
			graph.reset(body);
		// Conservative on exception handlers: exceptional edges can bypass normal dominance.
		if (graph.hasTry)
			return 0;

		var order = graph.order;
		if (order.length == 0) {
			if (shared == null)
				graph.releaseBody();
			return 0;
		}
		var entryId = order[0];
		graph.immediateDominator(entryId);

		var maxBlockId = 0;
		for (id in order)
			if (id >= maxBlockId)
				maxBlockId = id + 1;
		IrPassScratch.filledInts(domFirstChild, maxBlockId, -1);
		IrPassScratch.filledInts(domNextSibling, maxBlockId, -1);
		var oi = order.length - 1;
		while (oi >= 1) {
			var id = order[oi];
			var idom = graph.immediateDominator(id);
			if (idom >= 0 && idom != id) {
				domNextSibling[id] = domFirstChild[idom];
				domFirstChild[idom] = id;
			}
			oi--;
		}

		var bounds = IrLoopBounds.forPass(loopTables, body, graph, callees);

		domArrays.truncate(0);
		domIndices.truncate(0);
		domRows.truncate(0);
		dfsNextChild.truncate(0);
		dfsUndoMark.truncate(0);
		dfsValidFloor.truncate(0);

		var rootFloor = analyzeBlock(body, bounds, entryId, allArrayTypes, hasBranch, hasSizeOrAlloc, 0);
		dfsNextChild.push(domFirstChild[entryId]);
		dfsUndoMark.push(0);
		dfsValidFloor.push(rootFloor);

		while (dfsNextChild.length > 0) {
			var top = dfsNextChild.length - 1;
			var child = dfsNextChild[top];
			if (child >= 0) {
				dfsNextChild[top] = domNextSibling[child];
				var undoMark = domArrays.length;
				var childFloor = analyzeBlock(body, bounds, child, allArrayTypes, hasBranch, hasSizeOrAlloc,
					dfsValidFloor[top]);
				dfsNextChild.push(domFirstChild[child]);
				dfsUndoMark.push(undoMark);
				dfsValidFloor.push(childFloor);
			} else {
				var mark = dfsUndoMark[top];
				dfsNextChild.pop();
				dfsUndoMark.pop();
				dfsValidFloor.pop();
				domArrays.resize(mark);
				domIndices.resize(mark);
				domRows.resize(mark);
			}
		}

		if (shared == null)
			graph.releaseBody();
		return markedRows.length;
	}

	function analyzeBlock(body:IrBody, bounds:IrLoopBounds, blockId:Int, allArrayTypes:Bool, hasBranch:Bool,
			hasSizeOrAlloc:Bool, validFloor:Int):Int {
		var blockIdx = graph.indexOf(blockId);
		blockArrays.truncate(0);
		blockIndices.truncate(0);
		var blockStartMark = domArrays.length;
		var curFloor = validFloor;

		var row = body.firstRow(blockIdx);
		while (row >= 0) {
			var op = body.opcode(row);
			if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet || op == IrOpcode.StringByteAt) {
				var arr = body.operand(row, 0);
				var idx = body.operand(row, 1);
				var isString = op == IrOpcode.StringByteAt;
				var eligible = isString || allArrayTypes || IrLoopBounds.isRawArrayType(body.valueType(arr));
				var markNonLoop = isString || allArrayTypes || op == IrOpcode.ArraySet;
				if (eligible && !IrBoundsCheckElimination.unchecked(body.aux(row))) {
					if (markNonLoop && (isInBlockPairs(arr, idx)
						|| provenByDominatingAccess(bounds, arr, idx, blockId, row, blockStartMark, curFloor))) {
						markedRows.push(row);
						lastRedundant++;
					} else if (hasBranch && hasSizeOrAlloc && bounds.proven(arr, idx, blockId)) {
						markedRows.push(row);
						lastLoop++;
					} else if (!isString && markNonLoop && hasSizeOrAlloc
						&& provenByConstOrAlloc(body, bounds, arr, idx, blockId, row)) {
						markedRows.push(row);
						lastConst++;
					} else if (markNonLoop && hasBranch && hasSizeOrAlloc
						&& provenByGuard(body, bounds, arr, idx, blockId, row)) {
						markedRows.push(row);
						lastGuard++;
					} else if (markNonLoop && hasSizeOrAlloc
						&& provenByMask(body, bounds, arr, idx, blockId, row)) {
						markedRows.push(row);
						lastGuard++;
					}
				}
				// A checked StringByteAt returns 0/-1 on OOB without throwing, so only an already-proven
				// unchecked StringByteAt establishes that `(arr, idx)` is in bounds for dominated reads.
				if (eligible && (!isString || IrBoundsCheckElimination.unchecked(body.aux(row)))) {
					recordBlockPair(arr, idx);
					recordDomPair(arr, idx, row, blockStartMark);
				}
			} else if (!IrEffectQueries.keepsArrays(body, row, callees)) {
				blockArrays.truncate(0);
				blockIndices.truncate(0);
				domArrays.resize(blockStartMark);
				domIndices.resize(blockStartMark);
				domRows.resize(blockStartMark);
				curFloor = blockStartMark;
			}
			row = body.nextRow(row);
		}
		return curFloor;
	}

	function provenByDominatingAccess(bounds:IrLoopBounds, arr:IrValueId, idx:IrValueId, accessBlock:Int,
			accessRow:Int, blockStartMark:Int, validFloor:Int):Bool {
		var a:Int = arr, i:Int = idx;
		var k = blockStartMark - 1;
		while (k >= validFloor) {
			if (domArrays[k] == a && domIndices[k] == i)
				return bounds.unchangedBetween(domRows[k], accessBlock, accessRow);
			k--;
		}
		return false;
	}

	function recordDomPair(arr:IrValueId, idx:IrValueId, row:Int, blockStartMark:Int):Void {
		var a:Int = arr, i:Int = idx;
		var k = domArrays.length - 1;
		while (k >= blockStartMark) {
			if (domArrays[k] == a && domIndices[k] == i) {
				domRows[k] = row;
				return;
			}
			k--;
		}
		domArrays.push(a);
		domIndices.push(i);
		domRows.push(row);
	}

	/** Zero-CFG linear fast path for single-block functions (no loops or branch guards exist). */
	function analyzeSingleBlock(body:IrBody, allArrayTypes:Bool):Int {
		blockArrays.truncate(0);
		blockIndices.truncate(0);
		var row = body.firstRow(0);
		while (row >= 0) {
			var op = body.opcode(row);
			if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet || op == IrOpcode.StringByteAt) {
				var arr = body.operand(row, 0);
				var idx = body.operand(row, 1);
				var isString = op == IrOpcode.StringByteAt;
				var isRaw = !isString && IrLoopBounds.isRawArrayType(body.valueType(arr));
				var eligible = isString || allArrayTypes || (op == IrOpcode.ArraySet && isRaw);
				if (eligible && !IrBoundsCheckElimination.unchecked(body.aux(row))) {
					if (isInBlockPairs(arr, idx)) {
						markedRows.push(row);
						lastRedundant++;
					} else if (!isString) {
						var c = IrLoopBounds.evalConstInt(body, idx);
						if (c != null && c >= 0 && c < INT32_MAX) {
							var arrDef = body.definingRow(arr);
							if (arrDef >= 0 && IrLoopBounds.isArrayAlloc(body, arrDef)) {
								var len = IrLoopBounds.evalConstInt(body, body.operand(arrDef, 0));
								if (len != null && len >= c + 1 && unchangedInSingleBlock(body, arrDef, row)) {
									markedRows.push(row);
									lastConst++;
								}
							}
						}
					}
				}
				if ((isString && IrBoundsCheckElimination.unchecked(body.aux(row)))
					|| (!isString && (allArrayTypes || isRaw)))
					recordBlockPair(arr, idx);
			} else if (!IrEffectQueries.keepsArrays(body, row, callees)) {
				blockArrays.truncate(0);
				blockIndices.truncate(0);
			}
			row = body.nextRow(row);
		}
		return markedRows.length;
	}

	function unchangedInSingleBlock(body:IrBody, defRow:Int, accessRow:Int):Bool {
		var row = body.nextRow(defRow);
		while (row >= 0 && row != accessRow) {
			if (!IrEffectQueries.keepsArrays(body, row, callees))
				return false;
			row = body.nextRow(row);
		}
		return row == accessRow;
	}

	/** Applies all collected `UNCHECKED_AUX` marks to `edited` (which shares row indices with the analyzed body). */
	public function applyMarks(edited:IrBody):Void {
		for (row in markedRows)
			edited.setAux(row, edited.aux(row) | IrBoundsCheckElimination.UNCHECKED_AUX);
	}

	// ---- Same-block redundant pair tracking ----

	function isInBlockPairs(arr:IrValueId, idx:IrValueId):Bool {
		var a:Int = arr, i:Int = idx;
		for (k in 0...blockArrays.length)
			if (blockArrays[k] == a && blockIndices[k] == i)
				return true;
		return false;
	}

	function recordBlockPair(arr:IrValueId, idx:IrValueId):Void {
		if (!isInBlockPairs(arr, idx)) {
			blockArrays.push((arr:Int));
			blockIndices.push((idx:Int));
		}
	}

	// ---- Pattern (b): Dominated explicit guard ----

	function provenByGuard(body:IrBody, bounds:IrLoopBounds, array:IrValueId, index:IrValueId, accessBlock:Int,
			accessRow:Int):Bool {
		if (!IrLoopBounds.isIntValue(body, index))
			return false;

		var hasLower = false;
		var hasUpper = false;

		// Walk dominating single-entry branch edges from `accessBlock` up to entry.
		var target = accessBlock;
		while (target >= 0 && (!hasLower || !hasUpper)) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var branch = IrLoopBounds.dominatingBranchEdgeOf(body, graph, guard, target);
			if (branch != null) {
				var condRow = body.definingRow(body.operand(branch.termRow, 0));
				if (condRow >= 0 && body.operandCount(condRow) == 2) {
					var op = body.opcode(condRow);
					var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
					if (IrLoopBounds.isIntValue(body, a) && IrLoopBounds.isIntValue(body, b)) {
						// Check combined unsigned bounds: UnsignedLess(index, size) or !(UnsignedLessEqual(size, index))
						if (!branch.negated && op == IrOpcode.UnsignedLess && a == index
							&& bounds.limitAtMostArraySize(array, b, accessBlock, accessRow, 0, 0, true)) {
							// UnsignedLess(index, limit) where 0 <= limit <= arr.length proves BOTH index >= 0 and index < arr.length.
							if (IrLoopBounds.isArraySizeOf(body, b, array)
								|| IrLoopBounds.isTriviallyNonnegativeOf(body, b))
								return true;
						}
						if (branch.negated && op == IrOpcode.UnsignedLessEqual && b == index
							&& bounds.limitAtMostArraySize(array, a, accessBlock, accessRow, 0, 0, true)) {
							if (IrLoopBounds.isArraySizeOf(body, a, array)
								|| IrLoopBounds.isTriviallyNonnegativeOf(body, a))
								return true;
						}

						// Check lower bound: index >= 0
						if (!hasLower
							&& IrLoopBounds.branchProvesAtLeastOf(body, op, a, b, index, 0, branch.negated))
							hasLower = true;

						// Check upper bound: index < ArraySize(array) (or index < limit <= ArraySize(array))
						if (!hasUpper) {
							var limit = IrLoopBounds.extractUpperBoundOf(body, condRow, index, branch.negated);
							if (limit.exists()
								&& bounds.limitAtMostArraySize(array, limit, accessBlock, accessRow, 0, 0, true))
								hasUpper = true;
						}
					}
				}
			}
			target = guard;
		}

		if (!hasUpper)
			return false;
		if (hasLower)
			return true;

		// Lower bound might come from `index` being non-negative by definition, dominating guard, or bounded loop counter.
		if (IrLoopBounds.isTriviallyNonnegativeOf(body, index))
			return true;
		return bounds.checkNonnegative(index, accessBlock);
	}

	// ---- Pattern (c): Constant index on known-length allocation or guarded length ----

	function provenByConstOrAlloc(body:IrBody, bounds:IrLoopBounds, array:IrValueId, index:IrValueId,
			accessBlock:Int, accessRow:Int):Bool {
		var c = IrLoopBounds.evalConstInt(body, index);
		if (c == null || c < 0 || c == INT32_MAX)
			return false;
		return bounds.arrayLengthAtLeast(array, c + 1, accessBlock, accessRow, true);
	}

	// ---- Pattern (d): Bitmask-bounded index (`BitAnd(x, mask)` or `Phi` of `BitAnd(_, mask)`) ----

	/**
	 * Proves `0 <= index < ArraySize(array)` when `index` is masked by `mask` (`x & mask`, or a `Phi` whose
	 * reachable incoming values are all `BitAnd(_, mask)`) where `0 <= mask <= ArraySize(array) - 1` holds at
	 * `(accessBlock, accessRow)` with no intervening array-shrinking operation.
	 */
	function provenByMask(body:IrBody, bounds:IrLoopBounds, array:IrValueId, index:IrValueId, accessBlock:Int,
			accessRow:Int, depth:Int = 0):Bool {
		if (!IrLoopBounds.isIntValue(body, index))
			return false;
		var def = body.definingRow(index);
		if (def < 0)
			return false;
		var op = body.opcode(def);
		if (op == IrOpcode.BitAnd)
			return bitAndBounded(body, bounds, array, def, accessBlock, accessRow);
		if (depth < 2 && op == IrOpcode.Phi && body.operandCount(def) >= 2) {
			var any = false;
			for (i in 0...body.operandCount(def)) {
				var pred = body.auxInt(def, i);
				if (!graph.isReachable(pred))
					continue;
				any = true;
				var inVal = body.operand(def, i);
				var inDef = body.definingRow(inVal);
				if (inDef < 0)
					return false;
				var inOp = body.opcode(inDef);
				if (inOp == IrOpcode.BitAnd) {
					if (!bitAndBounded(body, bounds, array, inDef, accessBlock, accessRow))
						return false;
				} else if (inOp == IrOpcode.Phi && depth + 1 < 2) {
					if (!provenByMask(body, bounds, array, inVal, accessBlock, accessRow, depth + 1))
						return false;
				} else {
					return false;
				}
			}
			return any;
		}
		return false;
	}

	function bitAndBounded(body:IrBody, bounds:IrLoopBounds, array:IrValueId, row:Int, accessBlock:Int,
			accessRow:Int):Bool {
		var a = body.operand(row, 0), b = body.operand(row, 1);
		return isValidMaskForArray(body, bounds, array, b, accessBlock, accessRow)
			|| isValidMaskForArray(body, bounds, array, a, accessBlock, accessRow);
	}

	function isValidMaskForArray(body:IrBody, bounds:IrLoopBounds, array:IrValueId, mask:IrValueId, accessBlock:Int,
			accessRow:Int):Bool {
		if (!IrLoopBounds.isIntValue(body, mask))
			return false;
		if (!bounds.limitAtMostArraySize(array, mask, accessBlock, accessRow, 1, 0, true))
			return false;
		return maskNonnegative(body, bounds, array, mask, accessBlock, accessRow);
	}

	function maskNonnegative(body:IrBody, bounds:IrLoopBounds, array:IrValueId, mask:IrValueId, accessBlock:Int,
			accessRow:Int):Bool {
		if (IrLoopBounds.isTriviallyNonnegativeOf(body, mask) || bounds.dominatingLowerBound(mask, 0, accessBlock))
			return true;
		var def = body.definingRow(mask);
		if (def >= 0 && body.opcode(def) == IrOpcode.Sub) {
			var lhs = body.operand(def, 0);
			var k = IrLoopBounds.evalConstInt(body, body.operand(def, 1));
			if (k != null && k >= 1 && k <= INT32_MAX) {
				if (IrLoopBounds.isArraySizeOf(body, lhs, array)
					&& bounds.arrayLengthAtLeast(array, k, accessBlock, accessRow, true))
					return true;
				if (bounds.dominatingLowerBound(lhs, k, accessBlock))
					return true;
				// `lhs = 1 << s` with `0 <= s <= 30` is at least 1 (power of two >= 1).
				if (k == 1) {
					var ldef = body.definingRow(lhs);
					if (ldef >= 0 && body.opcode(ldef) == IrOpcode.ShiftLeft
						&& IrLoopBounds.isOneOf(body, body.operand(ldef, 0))) {
						var s = IrLoopBounds.evalConstInt(body, body.operand(ldef, 1));
						if (s != null && s >= 0 && s <= 30)
							return true;
					}
				}
				// `lhs = base >> s` or `base >>> s` with `1 <= s <= 30` is at least `k` when `base >= k << s`.
				var ldef = body.definingRow(lhs);
				if (ldef >= 0 && (body.opcode(ldef) == IrOpcode.ShiftRight
					|| body.opcode(ldef) == IrOpcode.UnsignedShiftRight)) {
					var base = body.operand(ldef, 0);
					var s = IrLoopBounds.evalConstInt(body, body.operand(ldef, 1));
					if (s != null && s >= 1 && s <= 30 && k <= (INT32_MAX >> s)) {
						var minBase = k << s;
						if (IrLoopBounds.isArraySizeOf(body, base, array)
							&& bounds.arrayLengthAtLeast(array, minBase, accessBlock, accessRow, true))
							return true;
						if (bounds.dominatingLowerBound(base, minBase, accessBlock))
							return true;
					}
				}
			}
		}
		return false;
	}
}
