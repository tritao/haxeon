package compiler.ir.passes.arrays;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrEffectQueries;
import compiler.ir.analysis.IrFunctionEffects.IrCalleeEffects;
import compiler.ir.analysis.IrLoopBounds;
import compiler.ir.analysis.IrLoopForest;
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
 * 1. Counted loop induction variables: `0 <= start`, step `+1` only (overflow-free because the upper-bound guard
 *    dominates every back-edge into the loop header), `index < limit` where `limit <= ArraySize(arr)` (including
 *    `ArraySize(arr)`, `ArraySize(arr) - k` for `k >= 0`, guarded `limit <= ArraySize(arr)`, or constant
 *    `limit <= knownLength`), and nothing in the loop can shrink any array.
 * 2. Dominated explicit guards: dominating single-entry branch edges proving `index >= 0` and `index < ArraySize(arr)`
 *    (or `UnsignedLess(index, ArraySize(arr))`) with no intervening array-shrinking operation on any path from the
 *    length read to the access.
 * 3. Constant indices `0 <= c < len` on known-length `__array_alloc_*(len)` allocations or dominated length guards
 *    (`ArraySize(arr) >= c + 1`), with no intervening array-shrinking operation.
 * 4. Same-block redundant accesses: a prior `ArrayGet`/`ArraySet` on the exact same `(arr, index)` in the same
 *    block with no intervening array-shrinking operation.
 */
@:allow(compiler.ir.passes.arrays.IrBodyBoundsCheckElimination)
@:allow(compiler.ir.passes.arrays.IrLoopBoundsVersioning)
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
class IrBoundsCheckElimination extends IrFunctionPass {
	public static inline final STAGE = "bounds-check-elim";

	/** `aux` flag on `ArrayGet` / `ArraySet` indicating `0 <= index < array.length` is statically proven; read it with `unchecked`. */
	public static inline final UNCHECKED_AUX = 1;

	/** Whether the auxiliary field `aux` of an `ArrayGet` / `ArraySet` marks it proven in bounds. */
	public static inline function unchecked(aux:Int):Bool
		return aux & UNCHECKED_AUX != 0;

	@:processWide("per-thread IrBodyBoundsCheckElimination scratch for parallel IR stages")
	static final threadWorker = new std.thread.ThreadLocal<IrBodyBoundsCheckElimination>();

	static function worker():IrBodyBoundsCheckElimination {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrBodyBoundsCheckElimination();
			threadWorker.value = current;
		}
		return current;
	}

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
		var edited = body.forEditing(scratch.bodyBuilder), before = edited.edits;
		if (edited != body && body.edited)
			engine.analyze(edited, allArrayTypes, null, callees);
		engine.applyMarks(edited);
		if (edited.edits == before)
			return fn;
		return IrFunction.ofOwnedBody(edited, fn);
	}

	static inline function mayHaveCandidates(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.ArrayGet) || fn.mayContain(IrOpcode.ArraySet);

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
		var edited = body.forEditing(localScratch.bodyBuilder), before = edited.edits;
		if (edited != body && body.edited)
			engine.analyze(edited, allArrayTypes);
		engine.applyMarks(edited);
		if (edited.edits == before)
			return fn;
		if (statsEnabled) {
			eliminatedLoop += engine.lastLoop;
			eliminatedGuard += engine.lastGuard;
			eliminatedConst += engine.lastConst;
			eliminatedRedundant += engine.lastRedundant;
			eliminatedFunctions++;
		}
		return IrFunction.ofOwnedBody(edited, fn);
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

	/** The graph of the body under analysis: `ownGraph`, or the one the caller shares (`analyze`). */
	var graph:IrBodyGraph;

	/** Whole-program callee effects for the current analysis, or null when unavailable. */
	var callees:Null<IrCalleeEffects> = null;
	final markedRows:Array<Int> = [];
	final rowBlocks:Array<Int> = [];
	final stableLoops:Array<Int> = [];
	final seenValues:Array<Int> = [];
	final seenBlocks:Array<Int> = [];
	final blockKeepsArrays:Array<Int> = [];
	final pending:Array<Int> = [];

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

	var stamp = 0;
	var rowsFound = false;
	var loopsFound = false;
	var cachedLoops:Null<IrLoopForest> = null;

	/** Induction variable start and step components set by `matchInduction` / `matchDescending`. */
	var startValue = IrValueId.of(-1);

	var startOffset = 0;

	var stepSize = 1;

	var descPhi = IrValueId.of(-1);

	var descPredecrement = false;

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
		blockKeepsArrays.truncate(0);
		lastLoop = 0;
		lastGuard = 0;
		lastConst = 0;
		lastRedundant = 0;

		if (body.blockCount() == 0)
			return 0;
		if (!body.mayContain(IrOpcode.ArrayGet) && !body.mayContain(IrOpcode.ArraySet))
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
				if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet) {
					if (allArrayTypes || isRawArrayType(body.valueType(body.operand(row, 0)))) {
						arrayAccessCount++;
						if (!IrBoundsCheckElimination.unchecked(body.aux(row)))
							hasCandidate = true;
					}
				} else if (op == IrOpcode.Branch) {
					hasBranch = true;
				} else if (op == IrOpcode.ArraySize) {
					hasSizeOrAlloc = true;
				} else if (op == IrOpcode.Call && !hasSizeOrAlloc && body.operandCount(row) >= 1
					&& body.symbol(row).hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY)) {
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

		rowsFound = false;
		loopsFound = false;
		cachedLoops = null;

		var order = graph.order;
		if (order.length == 0) {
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

		domArrays.truncate(0);
		domIndices.truncate(0);
		domRows.truncate(0);
		dfsNextChild.truncate(0);
		dfsUndoMark.truncate(0);
		dfsValidFloor.truncate(0);

		var rootFloor = analyzeBlock(body, entryId, allArrayTypes, hasBranch, hasSizeOrAlloc, 0);
		dfsNextChild.push(domFirstChild[entryId]);
		dfsUndoMark.push(0);
		dfsValidFloor.push(rootFloor);

		while (dfsNextChild.length > 0) {
			var top = dfsNextChild.length - 1;
			var child = dfsNextChild[top];
			if (child >= 0) {
				dfsNextChild[top] = domNextSibling[child];
				var undoMark = domArrays.length;
				var childFloor = analyzeBlock(body, child, allArrayTypes, hasBranch, hasSizeOrAlloc,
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

		cachedLoops = null;
		if (shared == null)
			graph.releaseBody();
		return markedRows.length;
	}

	function analyzeBlock(body:IrBody, blockId:Int, allArrayTypes:Bool, hasBranch:Bool, hasSizeOrAlloc:Bool,
			validFloor:Int):Int {
		var blockIdx = graph.indexOf(blockId);
		blockArrays.truncate(0);
		blockIndices.truncate(0);
		var blockStartMark = domArrays.length;
		var curFloor = validFloor;

		var row = body.firstRow(blockIdx);
		while (row >= 0) {
			var op = body.opcode(row);
			if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet) {
				var arr = body.operand(row, 0);
				var idx = body.operand(row, 1);
				var eligible = allArrayTypes || isRawArrayType(body.valueType(arr));
				var markNonLoop = allArrayTypes || op == IrOpcode.ArraySet;
				if (eligible && !IrBoundsCheckElimination.unchecked(body.aux(row))) {
					if (markNonLoop && (isInBlockPairs(arr, idx)
						|| provenByDominatingAccess(body, arr, idx, blockId, row, blockStartMark, curFloor))) {
						markedRows.push(row);
						lastRedundant++;
					} else if (hasBranch && hasSizeOrAlloc && provenByLoop(body, arr, idx, blockId)) {
						markedRows.push(row);
						lastLoop++;
					} else if (markNonLoop && hasSizeOrAlloc
						&& provenByConstOrAlloc(body, arr, idx, blockId, row)) {
						markedRows.push(row);
						lastConst++;
					} else if (markNonLoop && hasBranch && hasSizeOrAlloc
						&& provenByGuard(body, arr, idx, blockId, row)) {
						markedRows.push(row);
						lastGuard++;
					} else if (markNonLoop && hasSizeOrAlloc
						&& provenByMask(body, arr, idx, blockId, row)) {
						markedRows.push(row);
						lastGuard++;
					}
				}
				if (eligible) {
					recordBlockPair(arr, idx);
					recordDomPair(arr, idx, row, blockStartMark);
				}
			} else if (!keepsArrays(body, row)) {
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

	function provenByDominatingAccess(body:IrBody, arr:IrValueId, idx:IrValueId, accessBlock:Int, accessRow:Int,
			blockStartMark:Int, validFloor:Int):Bool {
		var a:Int = arr, i:Int = idx;
		var k = blockStartMark - 1;
		while (k >= validFloor) {
			if (domArrays[k] == a && domIndices[k] == i)
				return unchangedBetween(body, domRows[k], accessBlock, accessRow);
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
			if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet) {
				var arr = body.operand(row, 0);
				var idx = body.operand(row, 1);
				var isRaw = isRawArrayType(body.valueType(arr));
				var eligible = allArrayTypes || (op == IrOpcode.ArraySet && isRaw);
				if (eligible && !IrBoundsCheckElimination.unchecked(body.aux(row))) {
					if (isInBlockPairs(arr, idx)) {
						markedRows.push(row);
						lastRedundant++;
					} else {
						var c = constInt(body, idx);
						if (c != null && c >= 0 && c < INT32_MAX) {
							var arrDef = body.definingRow(arr);
							if (arrDef >= 0 && body.opcode(arrDef) == IrOpcode.Call && body.operandCount(arrDef) >= 1
								&& body.symbol(arrDef).hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY)) {
								var len = constInt(body, body.operand(arrDef, 0));
								if (len != null && len >= c + 1 && unchangedInSingleBlock(body, arrDef, row)) {
									markedRows.push(row);
									lastConst++;
								}
							}
						}
					}
				}
				if (allArrayTypes || isRaw)
					recordBlockPair(arr, idx);
			} else if (!keepsArrays(body, row)) {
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
			if (!keepsArrays(body, row))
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

	// ---- Lazy CFG / loop helpers ----

	function forest(body:IrBody):IrLoopForest {
		if (loopsFound && cachedLoops != null)
			return cachedLoops;
		var known = graph.loopForest();
		cachedLoops = known;
		loopsFound = true;
		IrPassScratch.filledInts(stableLoops, known.count(), 0);
		return known;
	}

	function homeOf(body:IrBody, row:Int):Int {
		if (!rowsFound) {
			IrPassScratch.filledInts(rowBlocks, body.rowLimit(), -1);
			for (block in 0...body.blockCount()) {
				var id = body.blockId(block), at = body.firstRow(block);
				while (at >= 0) {
					rowBlocks[at] = id;
					at = body.nextRow(at);
				}
			}
			rowsFound = true;
		}
		return row >= 0 && row < rowBlocks.length ? rowBlocks[row] : -1;
	}

	function leadingPhiOf(body:IrBody, row:Int, blockId:Int):Bool {
		var at = body.firstRow(graph.indexOf(blockId));
		while (at >= 0 && body.opcode(at) == IrOpcode.Phi) {
			if (at == row)
				return true;
			at = body.nextRow(at);
		}
		return false;
	}

	function stable(body:IrBody, loops:IrLoopForest, loop:Int):Bool {
		if (stableLoops[loop] == 0)
			stableLoops[loop] = resizesNothing(body, loops, loop) ? 1 : 2;
		return stableLoops[loop] == 1;
	}

	function resizesNothing(body:IrBody, loops:IrLoopForest, loop:Int):Bool {
		for (id in graph.order)
			if (loops.contains(loop, id)) {
				var row = body.firstRow(graph.indexOf(id));
				while (row >= 0) {
					if (!keepsArrays(body, row))
						return false;
					row = body.nextRow(row);
				}
			}
		return true;
	}

	// ---- Pattern (a): Counted loop induction variable ----

	function provenByLoop(body:IrBody, array:IrValueId, index:IrValueId, accessBlock:Int):Bool {
		if (!isInt(body, index) || !looksLikeLoopCounter(body, index))
			return false;
		var loops = forest(body);
		var loop = loops.loopOf(accessBlock);
		while (loop >= 0) {
			if (stable(body, loops, loop)) {
				// 1. Direct ascending induction variable `0 <= i < limit <= array.length - (step - 1)`.
				if (matchInduction(body, loops, index, loop)) {
					var value = startValue, offset = startOffset, step = stepSize;
					stamp++;
					if (startsNonnegative(body, loops, value, offset, loops.header(loop))
						&& loopGuarded(body, loops, array, index, accessBlock, loop, step - 1))
						return true;
				}
				// 2. Descending unit-step induction variable `array.length > start >= i >= 0`.
				if (matchDescending(body, loops, index, loop)) {
					var start = startValue, phi = descPhi, predec = descPredecrement;
					if (descendingGuarded(body, loops, array, index, phi, start, predec, accessBlock, loop))
						return true;
				}
				// 3. Offset from an ascending induction variable: `iv + k` or `iv - k` (k >= 1).
				if (provenLoopOffset(body, loops, array, index, accessBlock, loop))
					return true;
			}
			loop = loops.parent(loop);
		}
		return false;
	}

	/** Quick filter: `index` is a header `Phi`, or `Add`/`Sub` of a header `Phi` (or pre-increment `Add(phi, 1)`). */
	function looksLikeLoopCounter(body:IrBody, index:IrValueId):Bool {
		var row = body.definingRow(index);
		if (row < 0)
			return false;
		var op = body.opcode(row);
		if (op == IrOpcode.Add || op == IrOpcode.Sub) {
			var op0 = body.operand(row, 0), op1 = body.operand(row, 1);
			if (isHeaderPhi(body, op0))
				return true;
			if (op == IrOpcode.Add && isHeaderPhi(body, op1))
				return true;
			if (constInt(body, op1) != null && isPreincrementHeaderPhi(body, op0))
				return true;
			if (op == IrOpcode.Add && constInt(body, op0) != null && isPreincrementHeaderPhi(body, op1))
				return true;
			return false;
		}
		return isHeaderPhi(body, index);
	}

	function isPreincrementHeaderPhi(body:IrBody, value:IrValueId):Bool {
		var row = body.definingRow(value);
		if (row < 0 || body.opcode(row) != IrOpcode.Add)
			return false;
		var op0 = body.operand(row, 0), op1 = body.operand(row, 1);
		return (isOne(body, op1) && isHeaderPhi(body, op0)) || (isOne(body, op0) && isHeaderPhi(body, op1));
	}

	function isHeaderPhi(body:IrBody, value:IrValueId):Bool {
		var row = body.definingRow(value);
		if (row < 0 || body.opcode(row) != IrOpcode.Phi || body.operandCount(row) < 2)
			return false;
		for (i in 0...body.operandCount(row)) {
			var from = body.auxInt(row, i);
			if (!graph.isReachable(from))
				continue;
			for (s in 0...graph.successorCount(from)) {
				var header = graph.successor(from, s);
				if (leadingPhiOf(body, row, header)) {
					for (edge in 0...graph.predecessorCount(header)) {
						var pred = graph.predecessor(header, edge);
						if (graph.isReachable(pred) && graph.dominates(header, pred))
							return true;
					}
					return false;
				}
			}
			return false;
		}
		return false;
	}

	function matchDescending(body:IrBody, loops:IrLoopForest, index:IrValueId, loop:Int):Bool {
		var phi = index, predecrement = false, row = body.definingRow(index);
		if (row >= 0 && body.opcode(row) == IrOpcode.Sub && isOne(body, body.operand(row, 1))) {
			phi = body.operand(row, 0);
			predecrement = true;
		}
		row = body.definingRow(phi);
		if (row < 0 || body.opcode(row) != IrOpcode.Phi || !isInt(body, phi)
			|| !leadingPhiOf(body, row, loops.header(loop)))
			return false;
		var start = IrValueId.of(-1), step = false;
		for (input in 0...body.operandCount(row)) {
			var predBlock = body.auxInt(row, input);
			if (!graph.isReachable(predBlock))
				continue;
			var value = body.operand(row, input);
			if (!loops.contains(loop, predBlock)) {
				if (start.exists() && start != value)
					return false;
				start = value;
			} else if (predecrement) {
				if (value != index)
					return false;
				step = true;
			} else {
				var def = body.definingRow(value);
				if (def < 0 || body.opcode(def) != IrOpcode.Sub || body.operand(def, 0) != index
					|| !isOne(body, body.operand(def, 1)))
					return false;
				step = true;
			}
		}
		if (!step || !start.exists())
			return false;
		startValue = start;
		startOffset = 0;
		descPhi = phi;
		descPredecrement = predecrement;
		return true;
	}

	function descendingGuarded(body:IrBody, loops:IrLoopForest, array:IrValueId, index:IrValueId, phi:IrValueId,
			start:IrValueId, predecrement:Bool, accessBlock:Int, loop:Int):Bool {
		var header = loops.header(loop);
		var headerFirst = body.firstRow(graph.indexOf(header));
		if (headerFirst < 0)
			return false;
		if (predecrement) {
			stamp++;
			if (!isNonnegative(body, loops, start, header)
				|| !limitAtMostArraySize(body, array, start, header, headerFirst, 0, 0))
				return false;
		} else {
			if (!limitAtMostArraySize(body, array, start, header, headerFirst, 1, 0))
				return false;
		}
		for (id in graph.order) {
			if (!loops.contains(loop, id))
				continue;
			var termRow = body.terminatorRow(graph.indexOf(id));
			if (termRow < 0 || body.opcode(termRow) != IrOpcode.Branch)
				continue;
			var yes = body.successor(termRow, 0), no = body.successor(termRow, 1);
			if (yes == no)
				continue;
			var inLoopArm:Int;
			var negated:Bool;
			if (loops.contains(loop, yes) && !loops.contains(loop, no)) {
				inLoopArm = yes;
				negated = false;
			} else if (loops.contains(loop, no) && !loops.contains(loop, yes)) {
				inLoopArm = no;
				negated = true;
			} else {
				continue;
			}
			if (inLoopArm == header || !graph.dominates(inLoopArm, accessBlock))
				continue;
			if (dominatingBranchEdge(body, id, inLoopArm) == null || !dominatesAllBackEdges(header, inLoopArm))
				continue;
			var condRow = body.definingRow(body.operand(termRow, 0));
			if (condRow < 0 || body.operandCount(condRow) != 2)
				continue;
			var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
			if (!isInt(body, a) || !isInt(body, b))
				continue;
			var op = body.opcode(condRow);
			if (branchProvesAtLeast(body, op, a, b, index, 0, negated))
				return true;
			if (predecrement && branchProvesAtLeast(body, op, a, b, phi, 1, negated))
				return true;
		}
		return false;
	}

	function provenLoopOffset(body:IrBody, loops:IrLoopForest, array:IrValueId, index:IrValueId, accessBlock:Int,
			loop:Int):Bool {
		var row = body.definingRow(index);
		if (row < 0)
			return false;
		var op = body.opcode(row);
		if (op != IrOpcode.Add && op != IrOpcode.Sub)
			return false;
		var op0 = body.operand(row, 0), op1 = body.operand(row, 1);
		var base = IrValueId.of(-1);
		var delta = 0;
		if (op == IrOpcode.Add) {
			var c1 = constInt(body, op1);
			if (c1 != null && c1 >= 1) {
				base = op0;
				delta = c1;
			} else {
				var c0 = constInt(body, op0);
				if (c0 != null && c0 >= 1) {
					base = op1;
					delta = c0;
				}
			}
		} else {
			var c1 = constInt(body, op1);
			if (c1 != null && c1 >= 1) {
				base = op0;
				delta = -c1;
			}
		}
		if (!base.exists() || !matchInduction(body, loops, base, loop))
			return false;
		var value = startValue, offset = startOffset, step = stepSize;
		var header = loops.header(loop);
		if (delta > 0) {
			stamp++;
			if (!startsNonnegative(body, loops, value, offset, header))
				return false;
			var reqMargin = delta > step - 1 ? delta : step - 1;
			if (loopGuarded(body, loops, array, base, accessBlock, loop, reqMargin))
				return true;
			if (step == 1 && delta == 1 && testedAgainstSomeLength(body, loops, base, accessBlock, loop)
				&& dominatingUpperBoundAddOne(body, array, index, base, accessBlock))
				return true;
			return false;
		}
		var k = -delta;
		if (!loopGuarded(body, loops, array, base, accessBlock, loop, step - 1))
			return false;
		if (startsAtLeast(body, value, offset, k, header) || dominatingLowerBound(body, base, k, accessBlock))
			return true;
		return false;
	}

	function startsAtLeast(body:IrBody, value:IrValueId, offset:Int, minVal:Int, header:Int):Bool {
		var literal = constInt(body, value);
		if (literal != null)
			return (offset == 0 || literal < INT32_MAX) && literal + offset >= minVal;
		if (offset == 0)
			return dominatingLowerBound(body, value, minVal, header);
		return false;
	}

	function dominatingLowerBound(body:IrBody, value:IrValueId, minVal:Int, atBlock:Int):Bool {
		var target = atBlock;
		while (target >= 0) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var branch = dominatingBranchEdge(body, guard, target);
			if (branch != null) {
				var condRow = body.definingRow(body.operand(branch.termRow, 0));
				if (condRow >= 0 && body.operandCount(condRow) == 2) {
					var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
					if (isInt(body, a) && isInt(body, b)
						&& branchProvesAtLeast(body, body.opcode(condRow), a, b, value, minVal, branch.negated))
						return true;
				}
			}
			target = guard;
		}
		return false;
	}

	function dominatingUpperBoundAddOne(body:IrBody, array:IrValueId, value:IrValueId, base:IrValueId,
			atBlock:Int):Bool {
		var target = atBlock;
		while (target >= 0) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var branch = dominatingBranchEdge(body, guard, target);
			if (branch != null) {
				var condRow = body.definingRow(body.operand(branch.termRow, 0));
				if (condRow >= 0 && body.operandCount(condRow) == 2) {
					var op = body.opcode(condRow);
					var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
					if (isInt(body, a) && isInt(body, b)) {
						var limit = IrValueId.of(-1);
						if (!branch.negated) {
							if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess)
								&& isSameAddOne(body, a, value, base))
								limit = b;
						} else {
							if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual)
								&& isSameAddOne(body, b, value, base))
								limit = a;
						}
						if (limit.exists() && limitAtMostArraySize(body, array, limit, guard, branch.termRow, 0, 0))
							return true;
					}
				}
			}
			target = guard;
		}
		return false;
	}

	function isSameAddOne(body:IrBody, candidate:IrValueId, value:IrValueId, base:IrValueId):Bool {
		if (candidate == value)
			return true;
		var row = body.definingRow(candidate);
		if (row < 0 || body.opcode(row) != IrOpcode.Add)
			return false;
		var op0 = body.operand(row, 0), op1 = body.operand(row, 1);
		return (op0 == base && isOne(body, op1)) || (op1 == base && isOne(body, op0));
	}

	/**
	 * Matches an ascending constant-step counted loop induction variable in `loop`, either post-increment
	 * (`index = phi(start, index + step)` with optional unchanged `index` / merge-phi back-edges) or
	 * pre-increment (`index = phi(start - 1, index) + 1`).
	 */
	function matchInduction(body:IrBody, loops:IrLoopForest, index:IrValueId, loop:Int):Bool {
		var phi = index, preincrement = false, row = body.definingRow(index);
		if (row >= 0 && body.opcode(row) == IrOpcode.Add) {
			if (isOne(body, body.operand(row, 1))) {
				phi = body.operand(row, 0);
				preincrement = true;
			} else if (isOne(body, body.operand(row, 0))) {
				phi = body.operand(row, 1);
				preincrement = true;
			}
		}
		row = body.definingRow(phi);
		if (row < 0 || body.opcode(row) != IrOpcode.Phi || !isInt(body, phi)
			|| !leadingPhiOf(body, row, loops.header(loop)))
			return false;

		var start = IrValueId.of(-1), offset = 0, maxStep = 0;
		for (input in 0...body.operandCount(row)) {
			var predBlock = body.auxInt(row, input);
			if (!graph.isReachable(predBlock))
				continue;
			var value = body.operand(row, input);
			if (!loops.contains(loop, predBlock)) {
				var initial = value, initialOffset = 0;
				if (preincrement) {
					var def = body.definingRow(initial);
					switch def < 0 ? IrOpcode.Phi : body.opcode(def) {
						case IrOpcode.Sub if (isOne(body, body.operand(def, 1))):
							initial = body.operand(def, 0);
						default:
							// A constant, or some `i` where the loop starts at `i + 1`.
							initialOffset = 1;
					}
				}
				if (start.exists() && (start != initial || offset != initialOffset))
					return false;
				start = initial;
				offset = initialOffset;
			} else if (preincrement) {
				if (value != index)
					return false;
				if (maxStep < 1)
					maxStep = 1;
			} else {
				var edgeStep = matchPostIncStep(body, loops, loop, index, value, 0);
				if (edgeStep < 0)
					return false;
				if (edgeStep > maxStep)
					maxStep = edgeStep;
			}
		}
		if (maxStep <= 0 || !start.exists())
			return false;
		startValue = start;
		startOffset = offset;
		stepSize = maxStep;
		return true;
	}

	/**
	 * Returns the non-negative constant step (`0` for unchanged `index`, `1..1024` for `Add(index, k)`),
	 * or `-1` if `value` is not a sound constant-step update of `index`. Allows a single level of
	 * non-header in-loop merge `Phi` whose reachable inputs are all sound updates of `index`.
	 */
	function matchPostIncStep(body:IrBody, loops:IrLoopForest, loop:Int, index:IrValueId, value:IrValueId,
			depth:Int):Int {
		if (value == index)
			return 0;
		var def = body.definingRow(value);
		if (def < 0)
			return -1;
		var op = body.opcode(def);
		if (op == IrOpcode.Add) {
			var op0 = body.operand(def, 0), op1 = body.operand(def, 1);
			if (op0 == index) {
				var k = constInt(body, op1);
				return k != null && k >= 1 && k <= 1024 ? k : -1;
			}
			if (op1 == index) {
				var k = constInt(body, op0);
				return k != null && k >= 1 && k <= 1024 ? k : -1;
			}
			return -1;
		}
		if (depth == 0 && op == IrOpcode.Phi && body.operandCount(def) >= 2) {
			var phiBlock = homeOf(body, def);
			if (phiBlock < 0 || phiBlock == loops.header(loop) || !loops.contains(loop, phiBlock))
				return -1;
			var best = 0;
			var any = false;
			for (i in 0...body.operandCount(def)) {
				var pred = body.auxInt(def, i);
				if (!graph.isReachable(pred))
					continue;
				if (graph.dominates(phiBlock, pred))
					return -1;
				any = true;
				var s = matchPostIncStep(body, loops, loop, index, body.operand(def, i), 1);
				if (s < 0)
					return -1;
				if (s > best)
					best = s;
			}
			return any ? best : -1;
		}
		return -1;
	}

	function startsNonnegative(body:IrBody, loops:IrLoopForest, value:IrValueId, offset:Int, header:Int):Bool {
		if (offset == 0)
			return isNonnegative(body, loops, value, header);
		var literal = constInt(body, value);
		if (literal != null)
			return literal < INT32_MAX && literal + offset >= 0;
		// An index below some array's length: one more is no overflow.
		return isBoundedLoopCounter(body, loops, value, header);
	}

	/**
	 * Verifies a branch in `loop` tests `index < limit` (where `limit <= ArraySize(array) - minMargin`),
	 * whose in-loop arm `yes` dominates BOTH `accessBlock` AND every back-edge predecessor of `header`
	 * (guaranteeing `index <= INT32_MAX - 1` before every `+1` increment, so signed overflow is impossible).
	 */
	function loopGuarded(body:IrBody, loops:IrLoopForest, array:IrValueId, index:IrValueId, accessBlock:Int,
			loop:Int, minMargin:Int):Bool {
		var header = loops.header(loop);
		for (id in graph.order) {
			if (!loops.contains(loop, id))
				continue;
			var termRow = body.terminatorRow(graph.indexOf(id));
			if (termRow < 0 || body.opcode(termRow) != IrOpcode.Branch)
				continue;
			var yes = body.successor(termRow, 0), no = body.successor(termRow, 1);
			if (yes == no)
				continue;

			var inLoopArm:Int;
			var negated:Bool;
			if (loops.contains(loop, yes) && !loops.contains(loop, no)) {
				inLoopArm = yes;
				negated = false;
			} else if (loops.contains(loop, no) && !loops.contains(loop, yes)) {
				inLoopArm = no;
				negated = true;
			} else {
				continue;
			}

			if (inLoopArm == header || !graph.dominates(inLoopArm, accessBlock))
				continue;
			if (dominatingBranchEdge(body, id, inLoopArm) == null)
				continue;
			if (!dominatesAllBackEdges(header, inLoopArm))
				continue;

			var condRow = body.definingRow(body.operand(termRow, 0));
			if (condRow < 0)
				continue;
			var limit = extractUpperBound(body, condRow, index, negated);
			if (!limit.exists())
				continue;
			if (limitAtMostArraySize(body, array, limit, id, termRow, minMargin, 0))
				return true;
		}
		return false;
	}

	inline function dominatesAllBackEdges(header:Int, arm:Int):Bool
		return IrLoopBounds.dominatesAllBackEdgesOf(graph, header, arm);

	inline function extractUpperBound(body:IrBody, condRow:Int, index:IrValueId, negated:Bool):IrValueId
		return IrLoopBounds.extractUpperBoundOf(body, condRow, index, negated);

	/**
	 * Proves `limit <= ArraySize(array) - minMargin` (with `minMargin >= 0`) at `(atBlock, atRow)` with no intervening
	 * array-shrinking operations.
	 */
	function limitAtMostArraySize(body:IrBody, array:IrValueId, limit:IrValueId, atBlock:Int, atRow:Int,
			minMargin:Int = 0, depth:Int = 0):Bool {
		// Direct: limit == ArraySize(array) (when minMargin == 0)
		if (minMargin == 0 && isArraySizeOf(body, limit, array))
			return unchangedBetween(body, body.definingRow(limit), atBlock, atRow);

		// Sub(lhs, k) with k >= 0 (never underflows I32 when lhs >= 0 and k <= INT32_MAX):
		// direct Sub(ArraySize(array), k), Sub(allocLen, k), or recursive Sub(limit2, k) when limit2 >= 0.
		var def = body.definingRow(limit);
		if (def >= 0 && body.opcode(def) == IrOpcode.Sub) {
			var lhs = body.operand(def, 0);
			var k = constInt(body, body.operand(def, 1));
			if (k != null && k >= 0) {
				if (k >= minMargin && isArraySizeOf(body, lhs, array))
					return unchangedBetween(body, body.definingRow(lhs), atBlock, atRow);
				if (depth < 2) {
					var arrDef2 = body.definingRow(array);
					if (k >= minMargin && arrDef2 >= 0 && body.opcode(arrDef2) == IrOpcode.Call
						&& body.operandCount(arrDef2) >= 1
						&& body.symbol(arrDef2).hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY)
						&& body.operand(arrDef2, 0) == lhs && unchangedBetween(body, arrDef2, atBlock, atRow)) {
						// Only valid if lhs >= 0 so `lhs - k` cannot wrap past INT32_MIN; allocation lengths are >= 0.
						return true;
					}
					var remMargin = minMargin > k ? minMargin - k : 0;
					if (isTriviallyNonnegative(body, lhs) || dominatingLowerBound(body, lhs, 0, atBlock)) {
						if (limitAtMostArraySize(body, array, lhs, atBlock, atRow, remMargin, depth + 1))
							return true;
					}
				}
			}
		}

		// Array allocated with known length `__array_alloc_*(allocLen)` where `allocLen == limit` (when minMargin == 0)
		var arrDef = body.definingRow(array);
		if (minMargin == 0 && arrDef >= 0 && body.opcode(arrDef) == IrOpcode.Call && body.operandCount(arrDef) >= 1
			&& body.symbol(arrDef).hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY) && body.operand(arrDef, 0) == limit) {
			if (unchangedBetween(body, arrDef, atBlock, atRow))
				return true;
		}

		// Constant limit `c`: safe if `c <= 0` (when minMargin == 0) or known length >= c + minMargin
		var c = constInt(body, limit);
		if (c != null) {
			if (minMargin == 0 && c <= 0)
				return true;
			if (c >= 0 && c <= INT32_MAX - minMargin)
				return arrayLengthAtLeast(body, array, c + minMargin, atBlock, atRow);
		}

		// Dominated guard proving `limit <= ArraySize(array) - minMargin`
		// (including `limit <= ArraySize(array)`, `limit < ArraySize(array)`, or `limit <= ArraySize(array) - k`).
		{
			var target = atBlock;
			while (target >= 0) {
				var guard = graph.immediateDominator(target);
				if (guard < 0 || guard == target)
					break;
				var branch = dominatingBranchEdge(body, guard, target);
				if (branch != null) {
					var condRow = body.definingRow(body.operand(branch.termRow, 0));
					if (condRow >= 0 && body.operandCount(condRow) == 2) {
						var op = body.opcode(condRow);
						var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
						if (isInt(body, a) && isInt(body, b)) {
							var sizeVal = IrValueId.of(-1);
							if (minMargin == 0) {
								if (!branch.negated) {
									if ((op == IrOpcode.LessEqual || op == IrOpcode.Less || op == IrOpcode.UnsignedLess
										|| op == IrOpcode.UnsignedLessEqual || op == IrOpcode.Equal)
										&& a == limit && isArraySizeOf(body, b, array))
										sizeVal = b;
									else if (op == IrOpcode.Equal && b == limit && isArraySizeOf(body, a, array))
										sizeVal = a;
									else if ((op == IrOpcode.LessEqual || op == IrOpcode.Less) && a == limit)
										sizeVal = arraySizeMinusAtLeast(body, b, array, 0);
								} else {
									if ((op == IrOpcode.Less || op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLess
										|| op == IrOpcode.UnsignedLessEqual)
										&& b == limit && isArraySizeOf(body, a, array))
										sizeVal = a;
									else if ((op == IrOpcode.Less || op == IrOpcode.LessEqual) && b == limit)
										sizeVal = arraySizeMinusAtLeast(body, a, array, 0);
								}
							} else {
								if (!branch.negated) {
									if (minMargin == 1 && (op == IrOpcode.Less || op == IrOpcode.UnsignedLess)
										&& a == limit && isArraySizeOf(body, b, array))
										sizeVal = b;
									else if (op == IrOpcode.LessEqual && a == limit)
										sizeVal = arraySizeMinusAtLeast(body, b, array, minMargin);
									else if (op == IrOpcode.Less && a == limit)
										sizeVal = arraySizeMinusAtLeast(body, b, array, minMargin - 1);
								} else {
									if (minMargin == 1
										&& (op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && b == limit
										&& isArraySizeOf(body, a, array))
										sizeVal = a;
									else if (op == IrOpcode.Less && b == limit)
										sizeVal = arraySizeMinusAtLeast(body, a, array, minMargin);
									else if (op == IrOpcode.LessEqual && b == limit)
										sizeVal = arraySizeMinusAtLeast(body, a, array, minMargin - 1);
								}
							}
							if (sizeVal.exists() && unchangedBetween(body, body.definingRow(sizeVal), atBlock, atRow))
								return true;
						}
					}
				}
				target = guard;
			}
		}

		// `Phi` limit (e.g. `min(a.length, b.length)`): every reachable incoming value satisfies the bound at its
		// predecessor, and nothing shrinks `array` between the `Phi` and `(atBlock, atRow)`.
		if (depth < 2 && def >= 0 && body.opcode(def) == IrOpcode.Phi && body.operandCount(def) >= 2) {
			var phiBlock = homeOf(body, def);
			if (phiBlock >= 0 && phiBlock != atBlock && graph.dominates(phiBlock, atBlock)
				&& unchangedBetween(body, def, atBlock, atRow)) {
				var allOk = true, anyReachable = false;
				for (i in 0...body.operandCount(def)) {
					var pred = body.auxInt(def, i);
					if (!graph.isReachable(pred))
						continue;
					if (graph.dominates(phiBlock, pred)) {
						allOk = false;
						break;
					}
					anyReachable = true;
					var predTerm = body.terminatorRow(graph.indexOf(pred));
					if (predTerm < 0
						|| !limitAtMostArraySize(body, array, body.operand(def, i), pred, predTerm, minMargin,
						depth + 1)) {
						allOk = false;
						break;
					}
				}
				if (allOk && anyReachable)
					return true;
			}
		}

		return false;
	}

	// ---- Pattern (b): Dominated explicit guard ----

	function provenByGuard(body:IrBody, array:IrValueId, index:IrValueId, accessBlock:Int, accessRow:Int):Bool {
		if (!isInt(body, index))
			return false;

		var hasLower = false;
		var hasUpper = false;

		// Walk dominating single-entry branch edges from `accessBlock` up to entry.
		var target = accessBlock;
		while (target >= 0 && (!hasLower || !hasUpper)) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var branch = dominatingBranchEdge(body, guard, target);
			if (branch != null) {
				var condRow = body.definingRow(body.operand(branch.termRow, 0));
				if (condRow >= 0 && body.operandCount(condRow) == 2) {
					var op = body.opcode(condRow);
					var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
					if (isInt(body, a) && isInt(body, b)) {
						// Check combined unsigned bounds: UnsignedLess(index, size) or !(UnsignedLessEqual(size, index))
						if (!branch.negated && op == IrOpcode.UnsignedLess && a == index
							&& limitAtMostArraySize(body, array, b, accessBlock, accessRow)) {
							// UnsignedLess(index, limit) where 0 <= limit <= arr.length proves BOTH index >= 0 and index < arr.length!
							// Verify limit >= 0 (always true if limit is ArraySize or proven >= 0).
							if (isArraySizeOf(body, b, array) || isTriviallyNonnegative(body, b)) {
								return true;
							}
						}
						if (branch.negated && op == IrOpcode.UnsignedLessEqual && b == index
							&& limitAtMostArraySize(body, array, a, accessBlock, accessRow)) {
							if (isArraySizeOf(body, a, array) || isTriviallyNonnegative(body, a)) {
								return true;
							}
						}

						// Check lower bound: index >= 0
						if (!hasLower && branchProvesNonnegative(body, op, a, b, index, branch.negated))
							hasLower = true;

						// Check upper bound: index < ArraySize(array) (or index < limit <= ArraySize(array))
						if (!hasUpper) {
							var limit = extractUpperBound(body, condRow, index, branch.negated);
							if (limit.exists() && limitAtMostArraySize(body, array, limit, accessBlock, accessRow))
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
		if (isTriviallyNonnegative(body, index))
			return true;
		stamp++;
		return isNonnegative(body, forest(body), index, accessBlock);
	}

	// ---- Pattern (d): Bitmask-bounded index (`BitAnd(x, mask)` or `Phi` of `BitAnd(_, mask)`) ----

	/**
	 * Proves `0 <= index < ArraySize(array)` when `index` is masked by `mask` (`x & mask`, or a `Phi` whose
	 * reachable incoming values are all `BitAnd(_, mask)`) where `0 <= mask <= ArraySize(array) - 1` holds at
	 * `(accessBlock, accessRow)` with no intervening array-shrinking operation.
	 */
	function provenByMask(body:IrBody, array:IrValueId, index:IrValueId, accessBlock:Int, accessRow:Int):Bool {
		if (!isInt(body, index))
			return false;
		var def = body.definingRow(index);
		if (def < 0)
			return false;
		var op = body.opcode(def);
		if (op == IrOpcode.BitAnd)
			return bitAndBounded(body, array, def, accessBlock, accessRow);
		if (op == IrOpcode.Phi && body.operandCount(def) >= 2) {
			var any = false;
			for (i in 0...body.operandCount(def)) {
				var pred = body.auxInt(def, i);
				if (!graph.isReachable(pred))
					continue;
				any = true;
				var inDef = body.definingRow(body.operand(def, i));
				if (inDef < 0 || body.opcode(inDef) != IrOpcode.BitAnd)
					return false;
				if (!bitAndBounded(body, array, inDef, accessBlock, accessRow))
					return false;
			}
			return any;
		}
		return false;
	}

	function bitAndBounded(body:IrBody, array:IrValueId, row:Int, accessBlock:Int, accessRow:Int):Bool {
		var a = body.operand(row, 0), b = body.operand(row, 1);
		return isValidMaskForArray(body, array, b, accessBlock, accessRow)
			|| isValidMaskForArray(body, array, a, accessBlock, accessRow);
	}

	function isValidMaskForArray(body:IrBody, array:IrValueId, mask:IrValueId, accessBlock:Int,
			accessRow:Int):Bool {
		if (!isInt(body, mask))
			return false;
		if (!limitAtMostArraySize(body, array, mask, accessBlock, accessRow, 1, 0))
			return false;
		return maskNonnegative(body, array, mask, accessBlock, accessRow);
	}

	function maskNonnegative(body:IrBody, array:IrValueId, mask:IrValueId, accessBlock:Int, accessRow:Int):Bool {
		if (isTriviallyNonnegative(body, mask) || dominatingLowerBound(body, mask, 0, accessBlock))
			return true;
		var def = body.definingRow(mask);
		if (def >= 0 && body.opcode(def) == IrOpcode.Sub) {
			var lhs = body.operand(def, 0);
			var k = constInt(body, body.operand(def, 1));
			if (k != null && k >= 1 && k <= INT32_MAX) {
				if (isArraySizeOf(body, lhs, array)
					&& arrayLengthAtLeast(body, array, k, accessBlock, accessRow))
					return true;
				if (dominatingLowerBound(body, lhs, k, accessBlock))
					return true;
				// `lhs = 1 << s` with `0 <= s <= 30` is at least 1 (power of two >= 1).
				if (k == 1) {
					var ldef = body.definingRow(lhs);
					if (ldef >= 0 && body.opcode(ldef) == IrOpcode.ShiftLeft && isOne(body, body.operand(ldef, 0))) {
						var s = constInt(body, body.operand(ldef, 1));
						if (s != null && s >= 0 && s <= 30)
							return true;
					}
				}
			}
		}
		return false;
	}

	function branchProvesNonnegative(body:IrBody, op:IrOpcode, a:IrValueId, b:IrValueId, value:IrValueId,
			negated:Bool):Bool
		return branchProvesAtLeast(body, op, a, b, value, 0, negated);

	function branchProvesAtLeast(body:IrBody, op:IrOpcode, a:IrValueId, b:IrValueId, value:IrValueId, minVal:Int,
			negated:Bool):Bool {
		if (!negated) {
			// c <= value with c >= minVal
			if (op == IrOpcode.LessEqual && b == value) {
				var c = constInt(body, a);
				if (c != null && c >= minVal)
					return true;
			}
			// c < value with c >= minVal - 1
			if (op == IrOpcode.Less && b == value) {
				var c = constInt(body, a);
				if (c != null && c >= minVal - 1)
					return true;
			}
			// value == c with c >= minVal
			if (op == IrOpcode.Equal) {
				if (a == value) {
					var c = constInt(body, b);
					if (c != null && c >= minVal)
						return true;
				} else if (b == value) {
					var c = constInt(body, a);
					if (c != null && c >= minVal)
						return true;
				}
			}
		} else {
			// !(value < c) with c >= minVal  =>  value >= c >= minVal
			if (op == IrOpcode.Less && a == value) {
				var c = constInt(body, b);
				if (c != null && c >= minVal)
					return true;
			}
			// !(value <= c) with c >= minVal - 1  =>  value >= c + 1 >= minVal
			if (op == IrOpcode.LessEqual && a == value) {
				var c = constInt(body, b);
				if (c != null && c >= minVal - 1)
					return true;
			}
		}
		return false;
	}

	// ---- Pattern (c): Constant index on known-length allocation or guarded length ----

	function provenByConstOrAlloc(body:IrBody, array:IrValueId, index:IrValueId, accessBlock:Int,
			accessRow:Int):Bool {
		var c = constInt(body, index);
		if (c == null || c < 0 || c == INT32_MAX)
			return false;
		return arrayLengthAtLeast(body, array, c + 1, accessBlock, accessRow);
	}

	/**
	 * Proves `ArraySize(array) >= minLen` (where `minLen >= 1`) at `(accessBlock, accessRow)`
	 * from either a known-length `__array_alloc_*(len)` or a dominating length guard, with no
	 * intervening array-shrinking operation.
	 */
	function arrayLengthAtLeast(body:IrBody, array:IrValueId, minLen:Int, accessBlock:Int, accessRow:Int):Bool {
		// 1. Known-length allocation: `__array_alloc_*(ConstInt(len))` with `len >= minLen`
		// Skip cold reference-array literal initialization writes (`ArraySet` on non-raw arrays) so we do not
		// thaw and copy bodies that have no other bounds-check wins.
		var arrDef = body.definingRow(array);
		if (arrDef >= 0 && body.opcode(arrDef) == IrOpcode.Call && body.operandCount(arrDef) >= 1
			&& body.symbol(arrDef).hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY)
			&& (body.opcode(accessRow) != IrOpcode.ArraySet || isRawArrayType(body.valueType(array)))) {
			var len = constInt(body, body.operand(arrDef, 0));
			if (len != null && len >= minLen && unchangedBetween(body, arrDef, accessBlock, accessRow))
				return true;
		}

		// 2. Dominating length guard proving `ArraySize(array) >= minLen`
		var target = accessBlock;
		while (target >= 0) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var branch = dominatingBranchEdge(body, guard, target);
			if (branch != null) {
				var condRow = body.definingRow(body.operand(branch.termRow, 0));
				if (condRow >= 0 && body.operandCount(condRow) == 2) {
					var op = body.opcode(condRow);
					var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
					if (isInt(body, a) && isInt(body, b)) {
						var sizeVal = matchLengthAtLeast(body, op, a, b, array, minLen, branch.negated);
						if (sizeVal.exists()
							&& unchangedBetween(body, body.definingRow(sizeVal), accessBlock, accessRow))
							return true;
					}
				}
			}
			target = guard;
		}
		return false;
	}

	function matchLengthAtLeast(body:IrBody, op:IrOpcode, a:IrValueId, b:IrValueId, array:IrValueId, minLen:Int,
			negated:Bool):IrValueId {
		if (!negated) {
			// c < size  =>  size >= c + 1 >= minLen  (when c >= minLen - 1)
			if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && isArraySizeOf(body, b, array)) {
				var c = constInt(body, a);
				if (c != null && (op == IrOpcode.Less ? c >= minLen - 1 : c >= 0 && c >= minLen - 1))
					return b;
			}
			// c <= size  =>  size >= c >= minLen  (when c >= minLen)
			if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && isArraySizeOf(body, b, array)) {
				var c = constInt(body, a);
				if (c != null && c >= minLen)
					return b;
			}
			// size == c with c >= minLen
			if (op == IrOpcode.Equal) {
				if (isArraySizeOf(body, a, array)) {
					var c = constInt(body, b);
					if (c != null && c >= minLen)
						return a;
				} else if (isArraySizeOf(body, b, array)) {
					var c = constInt(body, a);
					if (c != null && c >= minLen)
						return b;
				}
			}
		} else {
			// !(size == 0)  =>  size >= 1  (ArraySize is always >= 0)
			if (minLen == 1 && op == IrOpcode.Equal) {
				if (isArraySizeOf(body, a, array)) {
					var c = constInt(body, b);
					if (c != null && c == 0)
						return a;
				} else if (isArraySizeOf(body, b, array)) {
					var c = constInt(body, a);
					if (c != null && c == 0)
						return b;
				}
			}
			// !(size < c)  =>  size >= c >= minLen
			if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && isArraySizeOf(body, a, array)) {
				var c = constInt(body, b);
				if (c != null && c >= minLen)
					return a;
			}
			// !(size <= c)  =>  size >= c + 1 >= minLen  (when c >= minLen - 1)
			if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && isArraySizeOf(body, a, array)) {
				var c = constInt(body, b);
				if (c != null && (op == IrOpcode.LessEqual ? c >= minLen - 1 : c >= 0 && c >= minLen - 1))
					return a;
			}
		}
		return IrValueId.of(-1);
	}

	// ---- Dominating branch edge check ----

	inline function dominatingBranchEdge(body:IrBody, guard:Int, target:Int):Null<{termRow:Int, negated:Bool}>
		return IrLoopBounds.dominatingBranchEdgeOf(body, graph, guard, target);

	// ---- Non-negativity helpers ----

	function isTriviallyNonnegative(body:IrBody, value:IrValueId):Bool {
		var c = constInt(body, value);
		if (c != null)
			return c >= 0;
		var row = body.definingRow(value);
		if (row < 0)
			return false;
		return switch body.opcode(row) {
			case IrOpcode.ArraySize: true;
			case IrOpcode.BitAnd:
				var a = constInt(body, body.operand(row, 0));
				if (a != null && a >= 0) true;
				else {
					var b = constInt(body, body.operand(row, 1));
					b != null && b >= 0;
				}
			case IrOpcode.UnsignedShiftRight:
				var s = constInt(body, body.operand(row, 1));
				s != null && s >= 1 && s <= 31;
			default: false;
		};
	}

	function isNonnegative(body:IrBody, loops:IrLoopForest, value:IrValueId, atBlock:Int):Bool {
		if (isTriviallyNonnegative(body, value))
			return true;
		var id:Int = value;
		while (seenValues.length <= id)
			seenValues.push(0);
		if (seenValues[id] == stamp)
			return false;
		seenValues[id] = stamp;

		// Check dominating guard proving value >= 0
		var target = atBlock;
		while (target >= 0) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var branch = dominatingBranchEdge(body, guard, target);
			if (branch != null) {
				var condRow = body.definingRow(body.operand(branch.termRow, 0));
				if (condRow >= 0 && body.operandCount(condRow) == 2) {
					var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
					if (isInt(body, a) && isInt(body, b)
						&& branchProvesNonnegative(body, body.opcode(condRow), a, b, value, branch.negated))
						return true;
				}
			}
			target = guard;
		}

		// Non-loop Phi whose reachable incoming values are all non-negative at their predecessors.
		var row = body.definingRow(value);
		if (row >= 0 && body.opcode(row) == IrOpcode.Phi && body.operandCount(row) >= 2) {
			var phiBlock = homeOf(body, row);
			if (phiBlock >= 0 && graph.dominates(phiBlock, atBlock)) {
				var allOk = true, any = false;
				for (i in 0...body.operandCount(row)) {
					var pred = body.auxInt(row, i);
					if (!graph.isReachable(pred))
						continue;
					if (graph.dominates(phiBlock, pred)) {
						allOk = false;
						break;
					}
					any = true;
					if (!isNonnegative(body, loops, body.operand(row, i), pred)) {
						allOk = false;
						break;
					}
				}
				if (allOk && any)
					return true;
			}
		}

		// Nested i+1 where i is a bounded loop counter (proving i <= INT32_MAX - 1)
		if (row >= 0 && body.opcode(row) == IrOpcode.Add) {
			if (isOne(body, body.operand(row, 1)))
				return isBoundedLoopCounter(body, loops, body.operand(row, 0), atBlock);
			if (isOne(body, body.operand(row, 0)))
				return isBoundedLoopCounter(body, loops, body.operand(row, 1), atBlock);
		}
		return isBoundedLoopCounter(body, loops, value, atBlock);
	}

	function isBoundedLoopCounter(body:IrBody, loops:IrLoopForest, value:IrValueId, atBlock:Int):Bool {
		var loop = loops.loopOf(atBlock);
		while (loop >= 0) {
			if (stable(body, loops, loop) && matchInduction(body, loops, value, loop) && stepSize == 1
				&& startsNonnegative(body, loops, startValue, startOffset, loops.header(loop))
				&& testedAgainstSomeLength(body, loops, value, atBlock, loop))
				return true;
			loop = loops.parent(loop);
		}
		return false;
	}

	function testedAgainstSomeLength(body:IrBody, loops:IrLoopForest, value:IrValueId, atBlock:Int, loop:Int):Bool {
		var header = loops.header(loop);
		for (id in graph.order) {
			if (!loops.contains(loop, id))
				continue;
			var termRow = body.terminatorRow(graph.indexOf(id));
			if (termRow < 0 || body.opcode(termRow) != IrOpcode.Branch)
				continue;
			var yes = body.successor(termRow, 0), no = body.successor(termRow, 1);
			if (yes == no)
				continue;
			var inLoopArm:Int;
			var negated:Bool;
			if (loops.contains(loop, yes) && !loops.contains(loop, no)) {
				inLoopArm = yes;
				negated = false;
			} else if (loops.contains(loop, no) && !loops.contains(loop, yes)) {
				inLoopArm = no;
				negated = true;
			} else {
				continue;
			}
			if (inLoopArm == header || !graph.dominates(inLoopArm, atBlock)
				|| dominatingBranchEdge(body, id, inLoopArm) == null || !dominatesAllBackEdges(header, inLoopArm))
				continue;
			var condRow = body.definingRow(body.operand(termRow, 0));
			if (condRow < 0)
				continue;
			var limit = extractUpperBound(body, condRow, value, negated);
			if (limit.exists()) {
				var limitDef = body.definingRow(limit);
				if (limitDef >= 0 && body.opcode(limitDef) == IrOpcode.ArraySize)
					return true;
			}
		}
		return false;
	}

	// ---- Path-wise array stability check ----

	/**
	 * Verifies that `defRow` dominates `accessBlock` (or precedes `accessRow` in `accessBlock`) and that
	 * EVERY instruction on EVERY path from `defRow` to `accessRow` satisfies `keepsArrays`.
	 */
	function unchangedBetween(body:IrBody, defRow:Int, accessBlock:Int, accessRow:Int):Bool {
		if (defRow < 0)
			return false;
		var home = homeOf(body, defRow);
		if (home < 0 || !graph.dominates(home, accessBlock))
			return false;

		if (home == accessBlock) {
			if (defRow == accessRow)
				return true;
			// Same block: walk forward from `defRow` to `accessRow`.
			var row = body.nextRow(defRow);
			while (row >= 0 && row != accessRow) {
				if (!keepsArrays(body, row))
					return false;
				row = body.nextRow(row);
			}
			return row == accessRow;
		}

		// Different blocks: first check rows strictly before `accessRow` in `accessBlock`.
		var row = body.firstRow(graph.indexOf(accessBlock));
		while (row >= 0 && row != accessRow) {
			if (!keepsArrays(body, row))
				return false;
			row = body.nextRow(row);
		}
		if (row != accessRow)
			return false;

		// Walk backwards through predecessors until reaching `home`.
		// Note: if `accessBlock` is re-entered around a loop without passing through `home`,
		// we scan ALL rows of `accessBlock` (including those at/after `accessRow`).
		stamp++;
		pending.truncate(0);
		for (i in 0...graph.predecessorCount(accessBlock)) {
			var pred = graph.predecessor(accessBlock, i);
			if (graph.isReachable(pred))
				pending.push(pred);
		}

		while (pending.length > 0) {
			var id = pending.pop();
			if (id == null)
				break;
			while (seenBlocks.length <= id)
				seenBlocks.push(0);
			if (seenBlocks[id] == stamp)
				continue;
			seenBlocks[id] = stamp;

			if (id == home) {
				var at = body.nextRow(defRow);
				while (at >= 0) {
					if (!keepsArrays(body, at))
						return false;
					at = body.nextRow(at);
				}
			} else {
				while (blockKeepsArrays.length <= id)
					blockKeepsArrays.push(0);
				var status = blockKeepsArrays[id];
				if (status == 0) {
					status = 1;
					var at = body.firstRow(graph.indexOf(id));
					while (at >= 0) {
						if (!keepsArrays(body, at)) {
							status = 2;
							break;
						}
						at = body.nextRow(at);
					}
					blockKeepsArrays[id] = status;
				}
				if (status != 1)
					return false;
				for (i in 0...graph.predecessorCount(id)) {
					var pred = graph.predecessor(id, i);
					if (graph.isReachable(pred))
						pending.push(pred);
				}
			}
		}
		return true;
	}

	// ---- Utility & instruction effect classification ----

	static inline function isArraySizeOf(body:IrBody, value:IrValueId, array:IrValueId):Bool {
		var row = body.definingRow(value);
		return row >= 0 && body.opcode(row) == IrOpcode.ArraySize && body.operand(row, 0) == array;
	}

	/**
	 * Matches `Sub(ArraySize(array), ConstInt(k))` with `k >= minK` (and `0 <= k <= INT32_MAX`).
	 * Because `0 <= ArraySize(array) <= INT32_MAX` and `0 <= k <= INT32_MAX`, `ArraySize(array) - k` never overflows
	 * or wraps in signed 32-bit arithmetic. Returns the `ArraySize(array)` value, or `-1` if no match.
	 */
	static function arraySizeMinusAtLeast(body:IrBody, value:IrValueId, array:IrValueId, minK:Int):IrValueId {
		var row = body.definingRow(value);
		if (row < 0 || body.opcode(row) != IrOpcode.Sub)
			return IrValueId.of(-1);
		var lhs = body.operand(row, 0);
		var k = constInt(body, body.operand(row, 1));
		if (k != null && k >= 0 && k >= minK && isArraySizeOf(body, lhs, array))
			return lhs;
		return IrValueId.of(-1);
	}

	static inline function isOne(body:IrBody, value:IrValueId):Bool {
		var c = constInt(body, value);
		return c != null && c == 1;
	}

	static function constInt(body:IrBody, value:IrValueId):Null<Int> {
		var row = body.definingRow(value);
		if (row < 0)
			return null;
		return body.opcode(row) == IrOpcode.ConstInt ? body.aux(row) : null;
	}

	static inline function isRawArrayType(type:IrType):Bool
		return switch type {
			case Array(I32), Array(F64): true;
			default: false;
		};

	static inline function isInt(body:IrBody, value:IrValueId):Bool
		return switch body.valueType(value) {
			case I32: true;
			default: false;
		};

	inline function keepsArrays(body:IrBody, row:Int):Bool
		return keepsArraysWithCallees(body, row, callees);

	/**
	 * Returns true ONLY if `row` cannot run arbitrary user code and cannot shrink any array.
	 * 100% conservative on all calls (except whitelisted pure scalar math / read-only or append-only runtime helpers,
	 * or direct calls whose whole-program callee effects prove `!callees.mayResize`),
	 * `MethodCall`, `CallClosure`, `CNativeCall`, `MemoryStore`, `IteratorNext`, etc.
	 */
	public static function keepsArraysWithCallees(body:IrBody, row:Int, ?callees:IrCalleeEffects):Bool {
		var op = body.opcode(row);
		if (op == IrOpcode.Call) {
			var sym = body.symbol(row);
			var name = sym.name;
			return sym.hasFlag(IrSymbol.FLAG_RECEIVER_CHECK | IrSymbol.FLAG_REFERENCE_IDENTITY
				| IrSymbol.FLAG_ALLOCATES_ARRAY | IrSymbol.FLAG_STRING_EQUAL)
				|| IrEffectQueries.isPureScalarMathCall(body, row, name)
				|| IrEffectQueries.readsValueArray(sym)
				|| IrLoopBounds.isNonShrinkingRuntimeSymbol(name)
				|| IrEffectQueries.isLengthPreservingRuntimeCall(name, true)
				|| isNonShrinkingArrayRuntimeCall(name)
				|| (callees != null && !callees.mayResize(body, row));
		}
		// In non-try functions (guaranteed by `analyze`), `SafeCast` only checks runtime types and either
		// produces the cast value or unwinds out of the function; it never runs user code or shrinks arrays.
		if (op == IrOpcode.SafeCast)
			return true;
		if (op == IrOpcode.FieldSet) {
			return switch body.valueType(body.operand(row, 0)) {
				case Obj(_), Nullable(Obj(_)): true;
				default: false;
			};
		}
		return IrEffectQueries.keepsArraysNonCall(body, row);
	}

	/** Verified `haxeon_runtime` array helpers that run no user code and never shrink any existing array. */
	static function isNonShrinkingArrayRuntimeCall(name:String):Bool {
		if (!name.startsWith("__array_"))
			return false;
		if (name.startsWith("__array_index_of_"))
			return name != "__array_index_of_any";
		return name.startsWith("__array_copy_")
			|| name.startsWith("__array_concat_")
			|| name.startsWith("__array_slice_")
			|| name.startsWith("__array_reverse_")
			|| name.startsWith("__array_insert_")
			|| name.startsWith("__array_unshift_")
			|| name == "__array_get_any"
			|| name == "__array_set_any";
	}
}
