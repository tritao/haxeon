package compiler.ir.passes.arrays;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrLoopBounds;
import compiler.ir.analysis.IrLoopForest;
import compiler.ir.passes.scalars.IrScalarWordBits;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;

/**
 * Sound intra-procedural bounds-check elimination (BCE) for `ArrayGet` and `ArraySet`.
 *
 * Marks proven in-bounds `ArrayGet` and `ArraySet` rows with the `UNCHECKED_AUX` (1) flag of their `aux` so every backend
 * (`HlLower`, `HlcFunctionLower`, `WasmFunctionLower`) can elide runtime bounds checks safely.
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
@:allow(compiler.ir.passes.cleanup.IrPostInlineCleanup)
@:nullSafety(Strict)
class IrBoundsCheckElimination extends IrFunctionPass {
	public static inline final STAGE = "bounds-check-elim";

	/** `aux` flag on `ArrayGet` / `ArraySet` indicating `0 <= index < array.length` is statically proven; read it with `unchecked`. */
	public static inline final UNCHECKED_AUX = 1;

	/** Whether the auxiliary field `aux` of an `ArrayGet` / `ArraySet` marks it proven in bounds. */
	public static inline function unchecked(aux:Int):Bool
		return aux & UNCHECKED_AUX != 0;

	@:processWide("per-thread IrBodyBoundsCheckElimination scratch for parallel IR stages")
	static final threadWorker = new sys.thread.Tls<IrBodyBoundsCheckElimination>();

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
		var stats = Sys.getEnv("HAXEON_IR_BCE_STATS");
		var statsEnabled = stats != null && stats.length > 0 && stats != "0";
		// On Wasm, all array types emit inline bounds checks. On HashLink bytecode, only raw scalar
		// arrays (`Array<I32>` / `Array<F64>`) lower with inline checks, so filtering to raw arrays
		// avoids thawing and retaining duplicate `IrBody` copies in stage memos for reference arrays.
		var allArrayTypes = context.profile.kind == Wasm;
		return new IrBoundsCheckElimination(context.passScratch, context.stageMemos == null, statsEnabled,
			allArrayTypes);
	}

	/** Runs BCE on `body` in place. Returns the number of newly eliminated bounds checks. */
	public static function runBody(body:IrBody, allArrayTypes:Bool = true):Int {
		var engine = worker();
		var count = engine.analyze(body, allArrayTypes);
		if (count == 0)
			return 0;
		engine.applyMarks(body);
		return count;
	}

	/** Rewrites `fn` if any bounds checks can be eliminated; returns `fn` unchanged without copying otherwise. */
	public static function rewriteBody(fn:IrFunction, scratch:IrPassScratch, allArrayTypes:Bool = true):IrFunction {
		if (!mayHaveCandidates(fn))
			return fn;
		var body = fn.encodedBody();
		var engine = worker();
		var count = engine.analyze(body, allArrayTypes);
		if (count == 0)
			return fn;
		var edited = body.forEditing(scratch.bodyBuilder), before = edited.edits;
		if (edited != body && body.edited)
			engine.analyze(edited, allArrayTypes);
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
			Sys.stderr()
				.writeString('IR_BCE total=$total loop=$eliminatedLoop guard=$eliminatedGuard const=$eliminatedConst redundant=$eliminatedRedundant functions=$eliminatedFunctions\n');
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
@:nullSafety(Strict)
class IrBodyBoundsCheckElimination {
	static inline final INT32_MAX = 0x7FFFFFFF;

	final graph = new IrBodyGraph();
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

	var stamp = 0;
	var rowsFound = false;
	var loopsFound = false;
	var cachedLoops:Null<IrLoopForest> = null;

	/** Induction variable start components set by `matchInduction` / `matchDescending`. */
	var startValue = IrValueId.of(-1);

	var startOffset = 0;

	var descPhi = IrValueId.of(-1);

	var descPredecrement = false;

	public var lastLoop = 0;
	public var lastGuard = 0;
	public var lastConst = 0;
	public var lastRedundant = 0;

	public function new() {}

	/**
	 * Read-only analysis of `body`. Populates `markedRows` with row indices of `ArrayGet`/`ArraySet`
	 * whose bounds check is statically proven redundant, and returns `markedRows.length`.
	 */
	public function analyze(body:IrBody, allArrayTypes:Bool):Int {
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

		graph.reset(body);
		// Conservative on exception handlers: exceptional edges can bypass normal dominance.
		if (graph.hasTry)
			return 0;

		rowsFound = false;
		loopsFound = false;
		cachedLoops = null;

		for (blockId in graph.order) {
			var blockIdx = graph.indexOf(blockId);
			blockArrays.truncate(0);
			blockIndices.truncate(0);

			var row = body.firstRow(blockIdx);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet) {
					var arr = body.operand(row, 0);
					var idx = body.operand(row, 1);
					var eligible = allArrayTypes || isRawArrayType(body.valueType(arr));
					var markNonLoop = allArrayTypes || op == IrOpcode.ArraySet;
					if (eligible && !IrBoundsCheckElimination.unchecked(body.aux(row))) {
						if (markNonLoop && isInBlockPairs(arr, idx)) {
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
						}
					}
					if (eligible)
						recordBlockPair(arr, idx);
				} else if (!keepsArrays(body, row)) {
					blockArrays.truncate(0);
					blockIndices.truncate(0);
				}
				row = body.nextRow(row);
			}
		}

		cachedLoops = null;
		graph.releaseBody();
		return markedRows.length;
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

	static function unchangedInSingleBlock(body:IrBody, defRow:Int, accessRow:Int):Bool {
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
		var known = new IrLoopForest(body, graph);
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
				// 1. Direct ascending unit-step induction variable `0 <= i < limit <= array.length`.
				if (matchInduction(body, loops, index, loop)) {
					var value = startValue, offset = startOffset;
					stamp++;
					if (startsNonnegative(body, loops, value, offset, loops.header(loop))
						&& loopGuarded(body, loops, array, index, accessBlock, loop, 0))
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
		var value = startValue, offset = startOffset;
		var header = loops.header(loop);
		if (delta > 0) {
			stamp++;
			if (!startsNonnegative(body, loops, value, offset, header))
				return false;
			if (loopGuarded(body, loops, array, base, accessBlock, loop, delta))
				return true;
			if (delta == 1 && testedAgainstSomeLength(body, loops, base, accessBlock, loop)
				&& dominatingUpperBoundAddOne(body, array, index, base, accessBlock))
				return true;
			return false;
		} else {
			var k = -delta;
			if (!loopGuarded(body, loops, array, base, accessBlock, loop, 0))
				return false;
			if (startsAtLeast(body, value, offset, k, header) || dominatingLowerBound(body, base, k, accessBlock))
				return true;
			return false;
		}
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
	 * Matches a unit-step (+1 only) counted loop induction variable in `loop`, either post-increment
	 * (`index = phi(start, index + 1)`) or pre-increment (`index = phi(start - 1, index) + 1`).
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

		var start = IrValueId.of(-1), offset = 0, step = false;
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
						case IrOpcode.ConstInt:
							initialOffset = 1;
						default:
							return false;
					}
				}
				if (start.exists() && (start != initial || offset != initialOffset))
					return false;
				start = initial;
				offset = initialOffset;
			} else if (preincrement) {
				if (value != index)
					return false;
				step = true;
			} else {
				var def = body.definingRow(value);
				if (def < 0 || body.opcode(def) != IrOpcode.Add)
					return false;
				var op0 = body.operand(def, 0), op1 = body.operand(def, 1);
				var isStepOne = (op0 == index && isOne(body, op1)) || (op1 == index && isOne(body, op0));
				if (!isStepOne)
					return false;
				step = true;
			}
		}
		if (!step || !start.exists())
			return false;
		startValue = start;
		startOffset = offset;
		return true;
	}

	function startsNonnegative(body:IrBody, loops:IrLoopForest, value:IrValueId, offset:Int, header:Int):Bool {
		if (offset == 0)
			return isNonnegative(body, loops, value, header);
		var literal = constInt(body, value);
		return literal != null && literal < INT32_MAX && literal + offset >= 0;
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

	function dominatesAllBackEdges(header:Int, arm:Int):Bool {
		var foundBackEdge = false;
		for (edge in 0...graph.predecessorCount(header)) {
			var pred = graph.predecessor(header, edge);
			if (!graph.isReachable(pred))
				continue;
			if (graph.dominates(header, pred)) {
				foundBackEdge = true;
				if (!graph.dominates(arm, pred))
					return false;
			}
		}
		return foundBackEdge;
	}

	/**
	 * If `condRow` (when `!negated` is true, or when `negated` is false) proves `index < limit` (strict `<`),
	 * returns `limit`; otherwise returns `IrValueId.of(-1)`.
	 */
	function extractUpperBound(body:IrBody, condRow:Int, index:IrValueId, negated:Bool):IrValueId {
		if (body.operandCount(condRow) != 2)
			return IrValueId.of(-1);
		var op = body.opcode(condRow);
		var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
		if (!isInt(body, a) || !isInt(body, b))
			return IrValueId.of(-1);
		if (!negated) {
			// True arm: Less(index, limit) or UnsignedLess(index, limit)
			if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && a == index)
				return b;
		} else {
			// False arm: !(LessEqual(limit, index)) => index < limit
			//            !(UnsignedLessEqual(limit, index)) => (unsigned)index < (unsigned)limit
			if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && b == index)
				return a;
		}
		return IrValueId.of(-1);
	}

	/**
	 * Proves `limit <= ArraySize(array) - minMargin` (with `minMargin >= 0`) at `(atBlock, atRow)` with no intervening
	 * array-shrinking operations.
	 */
	function limitAtMostArraySize(body:IrBody, array:IrValueId, limit:IrValueId, atBlock:Int, atRow:Int,
			minMargin:Int = 0, depth:Int = 0):Bool {
		// Direct: limit == ArraySize(array) (when minMargin == 0)
		if (minMargin == 0 && isArraySizeOf(body, limit, array))
			return unchangedBetween(body, body.definingRow(limit), atBlock, atRow);

		// Sub(ArraySize(array), k) with k >= minMargin (never underflows I32 since ArraySize >= 0 and k <= INT32_MAX)
		var def = body.definingRow(limit);
		if (def >= 0 && body.opcode(def) == IrOpcode.Sub) {
			var lhs = body.operand(def, 0);
			var k = constInt(body, body.operand(def, 1));
			if (k != null && k >= minMargin && isArraySizeOf(body, lhs, array))
				return unchangedBetween(body, body.definingRow(lhs), atBlock, atRow);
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

		// Dominated guard proving `limit <= ArraySize(array)` or `limit < ArraySize(array)`
		if (minMargin <= 1) {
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
								} else {
									if ((op == IrOpcode.Less || op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLess
										|| op == IrOpcode.UnsignedLessEqual)
										&& b == limit && isArraySizeOf(body, a, array))
										sizeVal = a;
								}
							} else {
								if (!branch.negated) {
									if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && a == limit
										&& isArraySizeOf(body, b, array))
										sizeVal = b;
								} else {
									if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && b == limit
										&& isArraySizeOf(body, a, array))
										sizeVal = a;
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

		// Lower bound might come from `index` being non-negative by definition (e.g. ConstInt >= 0, ArraySize, BitAnd, etc.)
		return isTriviallyNonnegative(body, index);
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

	/**
	 * Checks whether `(guard -> target)` is a single-entry dominating branch edge (every reachable predecessor of
	 * `target` is either `guard` or dominated by `target`, and `guard`'s terminator is `Branch` with distinct arms).
	 */
	function dominatingBranchEdge(body:IrBody, guard:Int, target:Int):Null<{termRow:Int, negated:Bool}> {
		var termRow = body.terminatorRow(graph.indexOf(guard));
		if (termRow < 0 || body.opcode(termRow) != IrOpcode.Branch)
			return null;
		var yes = body.successor(termRow, 0), no = body.successor(termRow, 1);
		if (yes == no)
			return null;
		var negated:Bool;
		if (target == yes)
			negated = false;
		else if (target == no)
			negated = true;
		else
			return null;

		for (i in 0...graph.predecessorCount(target)) {
			var pred = graph.predecessor(target, i);
			if (!graph.isReachable(pred))
				continue;
			if (pred != guard && !graph.dominates(target, pred))
				return null;
		}
		return {termRow: termRow, negated: negated};
	}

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

		// Nested i+1 where i is a bounded loop counter (proving i <= INT32_MAX - 1)
		var row = body.definingRow(value);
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
			if (stable(body, loops, loop) && matchInduction(body, loops, value, loop)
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

	static inline function isScalar(type:IrType):Bool
		return switch type {
			case F64, F32, I32, I64, Bool, EnumTag(_): true;
			default: false;
		};

	static inline function isPureEqualType(type:IrType):Bool
		return switch type {
			case F64, F32, I32, I64, Bool, EnumTag(_), Bytes, TypeRef, Array(_), Enum(_): true;
			case Nullable(inner):
				switch inner {
					case F64, F32, I32, I64, Bool, EnumTag(_), Bytes, TypeRef, Array(_), Enum(_): true;
					default: false;
				}
			default: false;
		};

	static function isPureScalarMathCall(body:IrBody, row:Int, name:String):Bool {
		switch name {
			case "__math_sqrt", "__math_abs", "__math_floor", "__math_ceil", "__math_min", "__math_max",
				"__math_is_finite", "__math_is_nan", "__math_fmod", "__std_int_f64":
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

	static function readsValueArray(sym:compiler.ir.IrSymbol):Bool {
		if (IrScalarWordBits.isTransport(sym.intrinsic()))
			return true;
		var name = sym.name;
		return StringTools.startsWith(name, "__value_array_read_") || name == "__value_array_validate"
			|| name == "__value_array_check_index" || name == "__value_array_is_initialized";
	}

	/**
	 * Returns true ONLY if `row` cannot run arbitrary user code and cannot shrink any array.
	 * 100% conservative on all calls (except whitelisted pure scalar math / read-only or append-only runtime helpers),
	 * `MethodCall`, `CallClosure`, `CNativeCall`, `MemoryStore`, `SafeCast`, `IteratorNext`, etc.
	 */
	static function keepsArrays(body:IrBody, row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet,
				IrOpcode.ToDyn, IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Upcast,
				IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.GlobalGet,
				IrOpcode.TypeDescriptor, IrOpcode.GlobalSet,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.ValueInit,
				IrOpcode.FieldGet, IrOpcode.ArrayGet, IrOpcode.ArraySet, IrOpcode.ArraySize, IrOpcode.MakeEnum,
				IrOpcode.EnumIndex, IrOpcode.EnumField, IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch,
				IrOpcode.Unreachable, IrOpcode.Return,
				IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch:
				true;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				isScalar(body.valueType(body.operand(row, 0))) && isScalar(body.valueType(body.operand(row, 1)));
			case IrOpcode.Equal:
				var a = body.operand(row, 0), b = body.operand(row, 1);
				var ra = body.definingRow(a), rb = body.definingRow(b);
				(ra >= 0 && body.opcode(ra) == IrOpcode.ConstNull)
					|| (rb >= 0 && body.opcode(rb) == IrOpcode.ConstNull)
					|| (isPureEqualType(body.valueType(a)) && isPureEqualType(body.valueType(b)));
			case IrOpcode.FieldSet:
				switch body.valueType(body.operand(row, 0)) {
					case Obj(_): true;
					default: false;
				}
			case IrOpcode.Call:
				var sym = body.symbol(row);
				sym.hasFlag(IrSymbol.FLAG_RECEIVER_CHECK | IrSymbol.FLAG_REFERENCE_IDENTITY
					| IrSymbol.FLAG_ALLOCATES_ARRAY | IrSymbol.FLAG_STRING_LENGTH)
					|| isPureScalarMathCall(body, row, sym.name) || readsValueArray(sym)
					|| IrLoopBounds.isNonShrinkingRuntimeSymbol(sym.name);
			default:
				false;
		};
}
