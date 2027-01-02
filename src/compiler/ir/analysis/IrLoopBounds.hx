package compiler.ir.analysis;

import compiler.core.RuntimeNativeFlags;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrFunctionEffects.IrCalleeEffects;

/**
 * Shared read-only analysis for counted loops and array bounds: ascending constant-step post/pre-increment loops,
 * descending unit-step post/pre-decrement loops, small constant offsets (`i + k` / `i - k`), non-negativity,
 * dominating array-length guards, and path-wise array stability.
 *
 * Used by backend bounds proofs (`HlArrayBounds`), `IrOpportunityCensus`, `IrLicm`, `IrBoundsCheckElimination`, and
 * `IrLoopBoundsVersioning`. Loops are found lazily from `graph` and scratch tables are reused across bodies via
 * `IrLoopBoundsTables`.
 */
class IrLoopBounds {
	static inline final INT32_MAX = 0x7FFFFFFF;

	/** Maximum constant ascending induction step recognized by `matchInduction`. */
	public static inline final MAX_STEP = 1024;

	final tables:IrLoopBoundsTables;
	final body:IrBody;
	final graph:IrBodyGraph;
	final useCalleeEffects:Bool;
	final callees:Null<IrCalleeEffects>;

	/** The body's loops, once a proof has asked for them (`forest`). */
	var loops:Null<IrLoopForest> = null;

	/** Whether `IrLoopBoundsTables.rowBlocks` holds this body's (`homeOf`). */
	var rowsFound = false;

	/** Where the induction variable `matchInduction` / `descendingStart` found starts: `startValue` plus `startOffset`. */
	public var startValue(default, null) = IrValueId.of(-1);

	public var startOffset(default, null) = 0;

	/** Maximum positive step found by `matchInduction` (`1..MAX_STEP`). */
	public var stepSize(default, null) = 1;

	/** Loop guard branch details populated by `matchLoopGuardBranch`. */
	public var guardTermRow(default, null) = -1;

	public var guardArm(default, null) = -1;

	public var guardNegated(default, null) = false;

	/** Induction variable phi found by `descendingStart`, and whether it is pre-decrement. */
	var descPhi = IrValueId.of(-1);

	var descPredecrement = false;

	/** Starts reading `body`, whose graph `graph` is, with the tables `tables` the previous body's proofs left. */
	public function new(tables:IrLoopBoundsTables, body:IrBody, graph:IrBodyGraph, ?loops:IrLoopForest,
			useCalleeEffects:Bool = false, ?callees:IrCalleeEffects) {
		this.tables = tables;
		this.body = body;
		this.graph = graph;
		this.useCalleeEffects = useCalleeEffects;
		this.callees = callees;
		tables.blockKeepsArrays.truncate(0);
		if (loops != null) {
			this.loops = loops;
			IrPassScratch.filledInts(tables.stableLoops, loops.count(), 0);
		}
	}

	/** Creates an `IrLoopBounds` for IR optimization passes using `IrEffectQueries.keepsArrays` with `callees`. */
	public static inline function forPass(tables:IrLoopBoundsTables, body:IrBody, graph:IrBodyGraph,
			?callees:IrCalleeEffects, ?loops:IrLoopForest):IrLoopBounds
		return new IrLoopBounds(tables, body, graph, loops, true, callees);

	/** The body's loops, found the first time they are asked for. */
	public function forest():IrLoopForest {
		var known = loops;
		if (known != null)
			return known;
		known = graph.loopForest();
		loops = known;
		IrPassScratch.filledInts(tables.stableLoops, known.count(), 0);
		return known;
	}

	/**
	 * A profitability hint for a unit-step loop whose true edge enters the body.
	 * An exclusive constant bound or a nonnegative mask can rule out a second
	 * iteration. Unknown bounds leave normal loop optimizations enabled.
	 */
	public function atMostOneIteration(loop:Int):Bool {
		var loops = forest(), branch = body.terminatorRow(graph.indexOf(loops.header(loop)));
		// Counted for-in loops put the increment and test in a separate block.
		if (branch >= 0 && body.opcode(branch) == IrOpcode.Jump) {
			var guard = body.successor(branch, 0);
			if (!loops.contains(loop, guard) || graph.predecessorCount(guard) != 1)
				return false;
			branch = body.terminatorRow(graph.indexOf(guard));
		}
		if (branch < 0 || body.opcode(branch) != IrOpcode.Branch || !loops.contains(loop, body.successor(branch, 0))
			|| loops.contains(loop, body.successor(branch, 1)))
			return false;
		var test = body.definingRow(body.operand(branch, 0));
		if (test < 0 || body.opcode(test) != IrOpcode.Less)
			return false;
		var bound = body.definingRow(body.operand(test, 1));
		if (bound < 0)
			return false;
		var limit:Int;
		switch body.opcode(bound) {
			case IrOpcode.ConstInt:
				limit = body.aux(bound);
			case IrOpcode.BitAnd:
				var mask = body.definingRow(body.operand(bound, 1));
				if (mask < 0 || body.opcode(mask) != IrOpcode.ConstInt)
					mask = body.definingRow(body.operand(bound, 0));
				if (mask < 0 || body.opcode(mask) != IrOpcode.ConstInt || body.aux(mask) < 0)
					return false;
				limit = body.aux(mask);
			default:
				return false;
		}
		if (!matchInduction(body.operand(test, 0), loop, 1))
			return false;
		var first = body.definingRow(startValue);
		if (first < 0 || body.opcode(first) != IrOpcode.ConstInt)
			return false;
		var start = body.aux(first);
		if (startOffset != 0 && start == INT32_MAX)
			return false;
		start += startOffset;
		return limit <= start || limit == start + 1;
	}

	/** The id of the block that links `row`, or -1; the blocks of every row are found the first time one is asked for. */
	public function homeOf(row:Int):Int {
		if (!rowsFound) {
			IrPassScratch.filledInts(tables.rowBlocks, body.rowLimit(), -1);
			for (block in 0...body.blockCount()) {
				var id = body.blockId(block), at = body.firstRow(block);
				while (at >= 0) {
					tables.rowBlocks[at] = id;
					at = body.nextRow(at);
				}
			}
			rowsFound = true;
		}
		return row >= 0 && row < tables.rowBlocks.length ? tables.rowBlocks[row] : -1;
	}

	/** Whether `row` is one of the phis block `id` starts with. */
	public function leadingPhiOf(row:Int, id:Int):Bool {
		var at = body.firstRow(graph.indexOf(id));
		while (at >= 0 && body.opcode(at) == IrOpcode.Phi) {
			if (at == row)
				return true;
			at = body.nextRow(at);
		}
		return false;
	}

	/**
	 * Whitelist by ABI binding, not by source function name: `haxeon_runtime` natives that run no user code and shrink no
	 * array. Math natives require scalar arguments and result; string, bytes, and non-shrinking array runtime natives
	 * never shrink any existing array. The natives are keyed by the id of their name's symbol (`IrSymbol.id`), as a call
	 * row names its target.
	 */
	public static function pureNativeCalls(natives:Array<IrNative>):Map<Int, Bool> {
		var result:Map<Int, Bool> = [];
		for (native in natives)
			if (native.library == "haxeon_runtime") {
				var flags = RuntimeNativeFlags.classify(native.symbol);
				if ((flags & RuntimeNativeFlags.PURE_SCALAR_MATH) != 0) {
					var scalar = IrEffectQueries.isScalar(native.result);
					for (argument in native.arguments)
						if (!IrEffectQueries.isScalar(argument))
							scalar = false;
					if (scalar)
						result.set(IrSymbol.of(native.name).id, true);
				} else if ((flags & (RuntimeNativeFlags.LENGTH_PRESERVING
					| RuntimeNativeFlags.NON_SHRINKING_ARRAY)) != 0) {
					result.set(IrSymbol.of(native.name).id, true);
				}
			}
		return result;
	}

	/**
	 * Runtime symbols in `haxeon_runtime` guaranteed to run no user code and shrink no existing array:
	 * string operations, bytes operations, and non-shrinking array runtime helpers.
	 */
	public static inline function isNonShrinkingRuntimeSymbol(symbol:String):Bool
		return RuntimeNativeFlags.hasAny(symbol,
			RuntimeNativeFlags.LENGTH_PRESERVING | RuntimeNativeFlags.NON_SHRINKING_ARRAY);

	/** How many loops hold block `id`. */
	public function depth(id:Int):Int
		return forest().depthOf(id);

	public function dominates(a:Int, b:Int):Bool
		return graph.dominates(a, b);

	/**
	 * Whether a loop around block `id` defines none of `inputs` but constants, so an operation of them could be computed
	 * before it.
	 */
	public function invariantInputs(inputs:Array<IrValueId>, id:Int):Bool {
		var loops = forest(), loop = loops.loopOf(id);
		while (loop >= 0) {
			var invariant = true;
			for (input in inputs) {
				var definition = body.definingRow(input);
				if (definition >= 0 && loops.contains(loop, homeOf(definition)))
					switch body.opcode(definition) {
						case IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat, IrOpcode.ConstBool:
						default:
							invariant = false;
					}
			}
			if (invariant)
				return true;
			loop = loops.parent(loop);
		}
		return false;
	}

	/** Whether `index` is in range of `array` at an access in block `accessBlock`, by a loop around it. */
	public function proven(array:IrValueId, index:IrValueId, accessBlock:Int):Bool {
		// A handler's entry from inside the loop carries none of its facts.
		if (graph.hasTry || !isInt(index) || !looksLikeLoopIndex(index))
			return false;
		var loops = forest(), loop = loops.loopOf(accessBlock);
		while (loop >= 0) {
			if (stable(loop)) {
				// 1. Direct ascending constant-step induction variable `0 <= i < limit <= array.length - (step - 1)`.
				if (matchInduction(index, loop, MAX_STEP)) {
					var value = startValue, offset = startOffset, step = stepSize;
					if (checkStartsNonnegative(value, offset, loops.header(loop))
						&& guarded(array, index, accessBlock, loop, step - 1))
						return true;
				}
				// 2. Descending unit-step induction variable `array.length > start >= i >= 0`.
				if (descendingStart(index, loop)) {
					var start = startValue, phi = descPhi, predec = descPredecrement;
					if (descendingGuarded(array, index, phi, start, predec, accessBlock, loop))
						return true;
				}
				// 3. Offset from an ascending induction variable: `iv + k` or `iv - k` (k >= 1).
				if (provenOffset(array, index, accessBlock, loop))
					return true;
			}
			loop = loops.parent(loop);
		}
		return false;
	}

	/**
	 * Quick filter: `index` is a header `Phi`, or `Add`/`Sub` of a header `Phi` (or pre-increment `Add(phi, 1)`) and a
	 * constant. Avoids building the loop forest for unrelated indices.
	 */
	function looksLikeLoopIndex(index:IrValueId):Bool {
		var row = body.definingRow(index);
		if (row < 0)
			return false;
		var op = body.opcode(row);
		if (op == IrOpcode.Add || op == IrOpcode.Sub) {
			var op0 = body.operand(row, 0), op1 = body.operand(row, 1);
			if (isHeaderPhi(op0))
				return true;
			if (op == IrOpcode.Add && isHeaderPhi(op1))
				return true;
			// Pre-increment counter `iv = Add(phi, 1)` used in `Add(iv, k)` or `Sub(iv, k)`.
			if (integer(op1) != null && isPreincrementHeaderPhi(op0))
				return true;
			if (op == IrOpcode.Add && integer(op0) != null && isPreincrementHeaderPhi(op1))
				return true;
			return false;
		}
		return isHeaderPhi(index);
	}

	function isPreincrementHeaderPhi(value:IrValueId):Bool {
		var row = body.definingRow(value);
		if (row < 0 || body.opcode(row) != IrOpcode.Add)
			return false;
		var op0 = body.operand(row, 0), op1 = body.operand(row, 1);
		return (one(op1) && isHeaderPhi(op0)) || (one(op0) && isHeaderPhi(op1));
	}

	function isHeaderPhi(value:IrValueId):Bool {
		var row = body.definingRow(value);
		if (row < 0 || body.opcode(row) != IrOpcode.Phi || body.operandCount(row) < 2)
			return false;
		for (i in 0...body.operandCount(row)) {
			var from = body.auxInt(row, i);
			if (!graph.isReachable(from))
				continue;
			for (successor in 0...graph.successorCount(from)) {
				var header = graph.successor(from, successor);
				if (leadingPhiOf(row, header)) {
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

	/**
	 * Proves `index = iv + k` or `index = iv - k` (for constant `k >= 1`) where `iv` is an ascending constant-step
	 * induction variable in `loop`.
	 */
	function provenOffset(array:IrValueId, index:IrValueId, accessBlock:Int, loop:Int):Bool {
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
			var c1 = integer(op1);
			if (c1 != null && c1 >= 1) {
				base = op0;
				delta = c1;
			} else {
				var c0 = integer(op0);
				if (c0 != null && c0 >= 1) {
					base = op1;
					delta = c0;
				}
			}
		} else {
			var c1 = integer(op1);
			if (c1 != null && c1 >= 1) {
				base = op0;
				delta = -c1;
			}
		}
		if (!base.exists() || !matchInduction(base, loop, MAX_STEP))
			return false;
		var value = startValue, offset = startOffset, step = stepSize;
		var header = forest().header(loop);
		if (delta > 0) {
			// `iv + delta`: need `iv >= 0` and either `iv < array.length - m` (m >= max(delta, step - 1)),
			// or (for step == 1, delta == 1) `iv` bounded by some length (so `iv + 1` cannot overflow)
			// plus dominating `iv + 1 < array.length`.
			if (!checkStartsNonnegative(value, offset, header))
				return false;
			var reqMargin = delta > step - 1 ? delta : step - 1;
			if (guarded(array, base, accessBlock, loop, reqMargin))
				return true;
			if (step == 1 && delta == 1 && testedAgainstLength(base, accessBlock, loop)
				&& dominatingUpperBoundAddOne(array, index, base, accessBlock))
				return true;
			return false;
		}
		var k = -delta;
		if (!guarded(array, base, accessBlock, loop, step - 1))
			return false;
		if (startsAtLeast(value, offset, k, header) || dominatingLowerBound(base, k, accessBlock))
			return true;
		return false;
	}

	/** Whether `value + offset >= minVal` at `header` (by constant evaluation or optional dominating guard). */
	public function startsAtLeast(value:IrValueId, offset:Int, minVal:Int, header:Int,
			checkDominators:Bool = true):Bool {
		var literal = integer(value);
		if (literal != null)
			return (offset == 0 || literal < INT32_MAX) && literal + offset >= minVal;
		if (checkDominators && offset == 0 && header >= 0)
			return dominatingLowerBound(value, minVal, header);
		return false;
	}

	/** Whether a dominating single-entry branch proves `value >= minVal` at `atBlock`. */
	public function dominatingLowerBound(value:IrValueId, minVal:Int, atBlock:Int):Bool {
		var target = atBlock;
		while (target >= 0) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var branch = dominatingBranchEdge(guard, target);
			if (branch != null) {
				var condRow = body.definingRow(body.operand(branch.termRow, 0));
				if (condRow >= 0 && body.operandCount(condRow) == 2) {
					var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
					if (isInt(a) && isInt(b)
						&& branchProvesAtLeastOf(body, body.opcode(condRow), a, b, value, minVal, branch.negated))
						return true;
				}
			}
			target = guard;
		}
		return false;
	}

	function dominatingUpperBoundAddOne(array:IrValueId, value:IrValueId, base:IrValueId, atBlock:Int):Bool {
		var target = atBlock;
		while (target >= 0) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var branch = dominatingBranchEdge(guard, target);
			if (branch != null) {
				var condRow = body.definingRow(body.operand(branch.termRow, 0));
				if (condRow >= 0 && body.operandCount(condRow) == 2) {
					var op = body.opcode(condRow);
					var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
					if (isInt(a) && isInt(b)) {
						var limit = IrValueId.of(-1);
						if (!branch.negated) {
							if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && isSameAddOne(a, value, base))
								limit = b;
						} else {
							if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual)
								&& isSameAddOne(b, value, base))
								limit = a;
						}
						if (limit.exists() && limitAtMostArraySize(array, limit, guard, branch.termRow, 0, 0))
							return true;
					}
				}
			}
			target = guard;
		}
		return false;
	}

	function isSameAddOne(candidate:IrValueId, value:IrValueId, base:IrValueId):Bool {
		if (candidate == value)
			return true;
		var row = body.definingRow(candidate);
		if (row < 0 || body.opcode(row) != IrOpcode.Add)
			return false;
		var op0 = body.operand(row, 0), op1 = body.operand(row, 1);
		return (op0 == base && one(op1)) || (op1 == base && one(op0));
	}

	/**
	 * Checks whether block `id` in `loop` ends in a single-exit `Branch` whose in-loop arm is distinct from `header`,
	 * dominates `targetBlock` (when `targetBlock >= 0`), is entered exclusively through that branch edge, and dominates
	 * every back-edge predecessor of `header`. On success populates `guardTermRow`, `guardArm`, and `guardNegated`.
	 */
	public function matchLoopGuardBranch(loop:Int, id:Int, targetBlock:Int):Bool {
		var loops = forest(), header = loops.header(loop);
		var termRow = body.terminatorRow(graph.indexOf(id));
		if (termRow < 0 || body.opcode(termRow) != IrOpcode.Branch)
			return false;
		var yes = body.successor(termRow, 0), no = body.successor(termRow, 1);
		if (yes == no)
			return false;
		var inLoopArm:Int;
		var negated:Bool;
		if (loops.contains(loop, yes) && !loops.contains(loop, no)) {
			inLoopArm = yes;
			negated = false;
		} else if (loops.contains(loop, no) && !loops.contains(loop, yes)) {
			inLoopArm = no;
			negated = true;
		} else {
			return false;
		}
		if (inLoopArm == header)
			return false;
		if (targetBlock >= 0 && !graph.dominates(inLoopArm, targetBlock))
			return false;
		if (dominatingBranchEdge(id, inLoopArm) == null || !dominatesAllBackEdges(header, inLoopArm))
			return false;
		guardTermRow = termRow;
		guardArm = inLoopArm;
		guardNegated = negated;
		return true;
	}

	/**
	 * Verifies a branch in `loop` tests `index < limit` where `limit <= ArraySize(array) - minMargin`,
	 * whose in-loop arm dominates both `accessBlock` and every back-edge predecessor of `header`.
	 */
	function guarded(array:IrValueId, index:IrValueId, accessBlock:Int, loop:Int, minMargin:Int):Bool {
		var loops = forest();
		for (id in graph.order)
			if (loops.contains(loop, id) && matchLoopGuardBranch(loop, id, accessBlock)) {
				var termRow = guardTermRow, negated = guardNegated;
				var condition = body.definingRow(body.operand(termRow, 0));
				if (condition < 0)
					continue;
				var limit = extractUpperBound(condition, index, negated);
				if (!limit.exists())
					continue;
				if (limitAtMostArraySize(array, limit, id, termRow, minMargin, 0, useCalleeEffects))
					return true;
			}
		return false;
	}

	/**
	 * Matches a descending unit-step (-1) induction variable in `loop`:
	 * - post-decrement: `index = phi(start, Sub(index, 1))`
	 * - pre-decrement: `index = Sub(phi, 1)` where `phi = phi(start, index)`
	 */
	function descendingStart(index:IrValueId, loop:Int):Bool {
		var loops = forest();
		var phi = index, predecrement = false, row = body.definingRow(index);
		if (row >= 0 && body.opcode(row) == IrOpcode.Sub && one(body.operand(row, 1))) {
			phi = body.operand(row, 0);
			predecrement = true;
		}
		row = body.definingRow(phi);
		if (row < 0 || body.opcode(row) != IrOpcode.Phi || !isInt(phi) || !leadingPhiOf(row, loops.header(loop)))
			return false;
		var start = IrValueId.of(-1), step = false;
		for (input in 0...body.operandCount(row)) {
			var pred = body.auxInt(row, input);
			if (!graph.isReachable(pred))
				continue;
			var value = body.operand(row, input);
			if (!loops.contains(loop, pred)) {
				if (start.exists() && start != value)
					return false;
				start = value;
			} else if (predecrement) {
				if (value != index)
					return false;
				step = true;
			} else {
				var definition = body.definingRow(value);
				if (definition < 0 || body.opcode(definition) != IrOpcode.Sub || body.operand(definition, 0) != index
					|| !one(body.operand(definition, 1)))
					return false;
				step = true;
			}
		}
		if (!step || !start.exists())
			return false;
		startValue = start;
		startOffset = 0;
		stepSize = 1;
		descPhi = phi;
		descPredecrement = predecrement;
		return true;
	}

	/**
	 * Verifies a descending loop's lower-bound guard (`index >= 0`, or `phi > 0` for pre-decrement) dominates
	 * `accessBlock` and all back-edges, and `start` satisfies the upper bound (`start <= ArraySize(array) - 1` for
	 * post-decrement, or `0 <= start <= ArraySize(array)` for pre-decrement).
	 */
	function descendingGuarded(array:IrValueId, index:IrValueId, phi:IrValueId, start:IrValueId, predecrement:Bool,
			accessBlock:Int, loop:Int):Bool {
		var loops = forest(), header = loops.header(loop);
		var headerFirst = body.firstRow(graph.indexOf(header));
		if (headerFirst < 0)
			return false;
		if (predecrement) {
			// `start` must be in `0 <= start <= ArraySize(array)` so `start - 1` cannot underflow INT32_MIN and `index < ArraySize(array)`.
			if (!checkNonnegative(start, header)
				|| !limitAtMostArraySize(array, start, header, headerFirst, 0, 0, useCalleeEffects))
				return false;
		} else {
			// `start` must satisfy `start <= ArraySize(array) - 1` (e.g. `ArraySize(array) - k` with `k >= 1`).
			if (!limitAtMostArraySize(array, start, header, headerFirst, 1, 0, useCalleeEffects))
				return false;
		}
		for (id in graph.order)
			if (loops.contains(loop, id) && matchLoopGuardBranch(loop, id, accessBlock)) {
				var termRow = guardTermRow, negated = guardNegated;
				var condRow = body.definingRow(body.operand(termRow, 0));
				if (condRow < 0 || body.operandCount(condRow) != 2)
					continue;
				var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
				if (!isInt(a) || !isInt(b))
					continue;
				var op = body.opcode(condRow);
				if (branchProvesAtLeastOf(body, op, a, b, index, 0, negated))
					return true;
				if (predecrement && branchProvesAtLeastOf(body, op, a, b, phi, 1, negated))
					return true;
			}
		return false;
	}

	public static function dominatesAllBackEdgesOf(graph:IrBodyGraph, header:Int, arm:Int):Bool {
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

	public static function dominatingBranchEdgeOf(body:IrBody, graph:IrBodyGraph, guard:Int,
			target:Int):Null<{
				termRow:Int,
				negated:Bool
			}> {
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

	public static function extractUpperBoundOf(body:IrBody, condRow:Int, index:IrValueId, negated:Bool):IrValueId {
		if (body.operandCount(condRow) != 2)
			return IrValueId.of(-1);
		var op = body.opcode(condRow);
		var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
		if (!isIntValue(body, a) || !isIntValue(body, b))
			return IrValueId.of(-1);
		if (!negated) {
			if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && a == index)
				return b;
		} else {
			if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && b == index)
				return a;
		}
		return IrValueId.of(-1);
	}

	public static inline function isIntValue(body:IrBody, value:IrValueId):Bool
		return switch body.valueType(value) {
			case I32: true;
			default: false;
		};

	public static inline function isRawArrayType(type:IrType):Bool
		return switch type {
			case Array(I32), Array(F64): true;
			default: false;
		};

	public static inline function isArraySizeOf(body:IrBody, value:IrValueId, array:IrValueId):Bool {
		var row = body.definingRow(value);
		return row >= 0
			&& (body.opcode(row) == IrOpcode.ArraySize || body.opcode(row) == IrOpcode.StringLength)
			&& body.operand(row, 0) == array;
	}

	/** Whether `row` allocates a fresh array of known length operand 0 (`NewArray`). */
	public static inline function isArrayAlloc(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.NewArray;

	/**
	 * Matches `Sub(ArraySize(array), ConstInt(k))` with `k >= minK` (and `0 <= k <= INT32_MAX`).
	 * Because `0 <= ArraySize(array) <= INT32_MAX` and `0 <= k <= INT32_MAX`, `ArraySize(array) - k` never overflows
	 * or wraps in signed 32-bit arithmetic. Returns the `ArraySize(array)` value, or `-1` if no match.
	 */
	public static function arraySizeMinusAtLeastOf(body:IrBody, value:IrValueId, array:IrValueId, minK:Int):IrValueId {
		var row = body.definingRow(value);
		if (row < 0 || body.opcode(row) != IrOpcode.Sub)
			return IrValueId.of(-1);
		var lhs = body.operand(row, 0);
		var k = evalConstInt(body, body.operand(row, 1), 0);
		if (k != null && k >= 0 && k >= minK && isArraySizeOf(body, lhs, array))
			return lhs;
		return IrValueId.of(-1);
	}

	/** Evaluates `value` as a constant `I32`, folding constant `Add`/`Sub` trees up to `depth`. */
	public static function evalConstInt(body:IrBody, value:IrValueId, depth:Int = 0):Null<Int> {
		var row = body.definingRow(value);
		if (row < 0 || depth > 32)
			return null;
		return switch body.opcode(row) {
			case IrOpcode.ConstInt: body.aux(row);
			case IrOpcode.Add, IrOpcode.Sub:
				var a = evalConstInt(body, body.operand(row, 0), depth + 1),
					b = evalConstInt(body, body.operand(row, 1), depth + 1);
				if (a == null || b == null) null;
				else body.opcode(row) == IrOpcode.Add ? a + b : a - b;
			default: null;
		};
	}

	public static inline function isOneOf(body:IrBody, value:IrValueId):Bool {
		var n = evalConstInt(body, value, 0);
		return n != null && n == 1;
	}

	public static function isTriviallyNonnegativeOf(body:IrBody, value:IrValueId):Bool {
		var literal = evalConstInt(body, value, 0);
		if (literal != null)
			return literal >= 0;
		var row = body.definingRow(value);
		if (row < 0)
			return false;
		return switch body.opcode(row) {
			case IrOpcode.ArraySize, IrOpcode.StringLength: true;
			case IrOpcode.BitAnd:
				var a = evalConstInt(body, body.operand(row, 0), 0);
				if (a != null && a >= 0) true;
				else {
					var b = evalConstInt(body, body.operand(row, 1), 0);
					b != null && b >= 0;
				}
			case IrOpcode.UnsignedShiftRight:
				var s = evalConstInt(body, body.operand(row, 1), 0);
				s != null && s >= 1 && s <= 31;
			default: false;
		};
	}

	public static function branchProvesAtLeastOf(body:IrBody, op:IrOpcode, a:IrValueId, b:IrValueId, value:IrValueId,
			minVal:Int, negated:Bool):Bool {
		if (!negated) {
			if (op == IrOpcode.LessEqual && b == value) {
				var c = evalConstInt(body, a, 0);
				if (c != null && c >= minVal)
					return true;
			}
			if (op == IrOpcode.Less && b == value) {
				var c = evalConstInt(body, a, 0);
				if (c != null && c >= minVal - 1)
					return true;
			}
			if (op == IrOpcode.Equal) {
				if (a == value) {
					var c = evalConstInt(body, b, 0);
					if (c != null && c >= minVal)
						return true;
				} else if (b == value) {
					var c = evalConstInt(body, a, 0);
					if (c != null && c >= minVal)
						return true;
				}
			}
			if (minVal <= 0 && (op == IrOpcode.UnsignedLess || op == IrOpcode.UnsignedLessEqual) && a == value
				&& isTriviallyNonnegativeOf(body, b))
				return true;
		} else {
			if (op == IrOpcode.Less && a == value) {
				var c = evalConstInt(body, b, 0);
				if (c != null && c >= minVal)
					return true;
			}
			if (op == IrOpcode.LessEqual && a == value) {
				var c = evalConstInt(body, b, 0);
				if (c != null && c >= minVal - 1)
					return true;
			}
			if (minVal <= 0 && (op == IrOpcode.UnsignedLess || op == IrOpcode.UnsignedLessEqual) && b == value
				&& isTriviallyNonnegativeOf(body, a))
				return true;
		}
		return false;
	}

	public static function matchLengthAtLeastOf(body:IrBody, op:IrOpcode, a:IrValueId, b:IrValueId, array:IrValueId,
			minLen:Int, negated:Bool):IrValueId {
		if (!negated) {
			if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && isArraySizeOf(body, b, array)) {
				var c = evalConstInt(body, a, 0);
				if (c != null && (op == IrOpcode.Less ? c >= minLen - 1 : c >= 0 && c >= minLen - 1))
					return b;
			}
			if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && isArraySizeOf(body, b, array)) {
				var c = evalConstInt(body, a, 0);
				if (c != null && c >= minLen)
					return b;
			}
			if (op == IrOpcode.Equal) {
				if (isArraySizeOf(body, a, array)) {
					var c = evalConstInt(body, b, 0);
					if (c != null && c >= minLen)
						return a;
				} else if (isArraySizeOf(body, b, array)) {
					var c = evalConstInt(body, a, 0);
					if (c != null && c >= minLen)
						return b;
				}
			}
		} else {
			if (minLen == 1 && op == IrOpcode.Equal) {
				if (isArraySizeOf(body, a, array)) {
					var c = evalConstInt(body, b, 0);
					if (c != null && c == 0)
						return a;
				} else if (isArraySizeOf(body, b, array)) {
					var c = evalConstInt(body, a, 0);
					if (c != null && c == 0)
						return b;
				}
			}
			if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && isArraySizeOf(body, a, array)) {
				var c = evalConstInt(body, b, 0);
				if (c != null && c >= minLen)
					return a;
			}
			if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && isArraySizeOf(body, a, array)) {
				var c = evalConstInt(body, b, 0);
				if (c != null && (op == IrOpcode.LessEqual ? c >= minLen - 1 : c >= 0 && c >= minLen - 1))
					return a;
			}
		}
		return IrValueId.of(-1);
	}

	inline function dominatesAllBackEdges(header:Int, arm:Int):Bool
		return dominatesAllBackEdgesOf(graph, header, arm);

	inline function dominatingBranchEdge(guard:Int, target:Int):Null<{termRow:Int, negated:Bool}>
		return dominatingBranchEdgeOf(body, graph, guard, target);

	inline function extractUpperBound(condRow:Int, index:IrValueId, negated:Bool):IrValueId
		return extractUpperBoundOf(body, condRow, index, negated);

	/**
	 * Proves `limit <= ArraySize(array) - minMargin` (with `minMargin >= 0`) at `(atBlock, atRow)` with no intervening
	 * array-shrinking operations.
	 */
	public function limitAtMostArraySize(array:IrValueId, limit:IrValueId, atBlock:Int, atRow:Int, minMargin:Int = 0,
			depth:Int = 0, skipNonRawAllocWrite:Bool = false):Bool {
		// 1. Direct: `limit == ArraySize(array)` (when `minMargin == 0`).
		if (minMargin == 0 && isArraySizeOf(body, limit, array))
			return unchangedBetween(body.definingRow(limit), atBlock, atRow);

		// 2. `Sub(lhs, k)` with `k >= 0` (never underflows I32 when `lhs >= 0` and `k <= INT32_MAX`):
		//    direct `Sub(ArraySize(array), k)`, `Sub(allocLen, k)`, or recursive `Sub(limit2, k)` when `limit2 >= 0`.
		var def = body.definingRow(limit);
		if (def >= 0 && body.opcode(def) == IrOpcode.Sub) {
			var lhs = body.operand(def, 0);
			var k = integer(body.operand(def, 1));
			if (k != null && k >= 0) {
				if (k >= minMargin && isArraySizeOf(body, lhs, array))
					return unchangedBetween(body.definingRow(lhs), atBlock, atRow);
				if (depth < 2) {
					var arrDef2 = body.definingRow(array);
					if (k >= minMargin && arrDef2 >= 0 && isArrayAlloc(body, arrDef2)
						&& allocLengthAtLeast(arrDef2, lhs, atBlock) && unchangedBetween(arrDef2, atBlock, atRow))
						return true;
					var remMargin = minMargin > k ? minMargin - k : 0;
					if (isTriviallyNonnegativeOf(body, lhs) || dominatingLowerBound(lhs, 0, atBlock)) {
						if (limitAtMostArraySize(array, lhs, atBlock, atRow, remMargin, depth + 1,
							skipNonRawAllocWrite))
							return true;
					}
					var ldef = body.definingRow(lhs);
					if (ldef >= 0 && (body.opcode(ldef) == IrOpcode.ShiftRight
						|| body.opcode(ldef) == IrOpcode.UnsignedShiftRight)) {
						var base = body.operand(ldef, 0);
						var s = integer(body.operand(ldef, 1));
						if (s != null && s >= 1 && s <= 30
							&& (isTriviallyNonnegativeOf(body, base) || dominatingLowerBound(base, 0, atBlock))
							&& limitAtMostArraySize(array, base, atBlock, atRow, remMargin, depth + 1,
							skipNonRawAllocWrite))
							return true;
					}
				}
			}
		}

		// 3. Array allocated with known length `NewArray(allocLen)` or `__array_alloc_*(allocLen)` where `allocLen >= limit` (when `minMargin == 0`).
		var arrDef = body.definingRow(array);
		if (minMargin == 0 && arrDef >= 0 && isArrayAlloc(body, arrDef)
			&& allocLengthAtLeast(arrDef, limit, atBlock)) {
			if (unchangedBetween(arrDef, atBlock, atRow))
				return true;
		}

		// 4. Constant limit `c`.
		var c = integer(limit);
		if (c != null) {
			if (minMargin == 0 && c <= 0)
				return true;
			if (c >= 0 && c <= INT32_MAX - minMargin)
				return arrayLengthAtLeast(array, c + minMargin, atBlock, atRow, skipNonRawAllocWrite);
		}

		// 5. Dominating branch guard proving `limit <= ArraySize(array) - minMargin`.
		{
			var target = atBlock;
			while (target >= 0) {
				var guard = graph.immediateDominator(target);
				if (guard < 0 || guard == target)
					break;
				var branch = dominatingBranchEdge(guard, target);
				if (branch != null) {
					var condRow = body.definingRow(body.operand(branch.termRow, 0));
					if (condRow >= 0 && body.operandCount(condRow) == 2) {
						var op = body.opcode(condRow);
						var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
						if (isInt(a) && isInt(b)) {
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
										sizeVal = arraySizeMinusAtLeastOf(body, b, array, 0);
								} else {
									if ((op == IrOpcode.Less || op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLess
										|| op == IrOpcode.UnsignedLessEqual)
										&& b == limit && isArraySizeOf(body, a, array))
										sizeVal = a;
									else if ((op == IrOpcode.Less || op == IrOpcode.LessEqual) && b == limit)
										sizeVal = arraySizeMinusAtLeastOf(body, a, array, 0);
								}
							} else {
								if (!branch.negated) {
									if (minMargin == 1 && (op == IrOpcode.Less || op == IrOpcode.UnsignedLess)
										&& a == limit && isArraySizeOf(body, b, array))
										sizeVal = b;
									else if (op == IrOpcode.LessEqual && a == limit)
										sizeVal = arraySizeMinusAtLeastOf(body, b, array, minMargin);
									else if (op == IrOpcode.Less && a == limit)
										sizeVal = arraySizeMinusAtLeastOf(body, b, array, minMargin - 1);
								} else {
									if (minMargin == 1
										&& (op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && b == limit
										&& isArraySizeOf(body, a, array))
										sizeVal = a;
									else if (op == IrOpcode.Less && b == limit)
										sizeVal = arraySizeMinusAtLeastOf(body, a, array, minMargin);
									else if (op == IrOpcode.LessEqual && b == limit)
										sizeVal = arraySizeMinusAtLeastOf(body, a, array, minMargin - 1);
								}
							}
							if (sizeVal.exists() && unchangedBetween(body.definingRow(sizeVal), atBlock, atRow))
								return true;
						}
					}
				}
				target = guard;
			}
		}

		// 6. `Phi` limit (e.g. `min(a.length, b.length)`): every reachable incoming value satisfies the bound at its
		//    predecessor, and nothing shrinks `array` between the `Phi` and `(atBlock, atRow)`.
		if (depth < 2 && def >= 0 && body.opcode(def) == IrOpcode.Phi && body.operandCount(def) >= 2) {
			var phiBlock = homeOf(def);
			if (phiBlock >= 0 && phiBlock != atBlock && graph.dominates(phiBlock, atBlock)
				&& unchangedBetween(def, atBlock, atRow)) {
				var allOk = true, anyReachable = false;
				for (i in 0...body.operandCount(def)) {
					var pred = body.auxInt(def, i);
					if (!graph.isReachable(pred))
						continue;
					// Do not chase back-edges into `phiBlock`.
					if (graph.dominates(phiBlock, pred)) {
						allOk = false;
						break;
					}
					anyReachable = true;
					var predTerm = body.terminatorRow(graph.indexOf(pred));
					if (predTerm < 0
						|| !limitAtMostArraySize(array, body.operand(def, i), pred, predTerm, minMargin, depth + 1,
						skipNonRawAllocWrite)) {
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

	/**
	 * Whether a completed `NewArray(allocLen)` row proves `allocLen >= minLen`.
	 * For `allocLen = Add(a, b)` where both `a >= 0` and `b >= 0`, `NewArray` having completed without trapping
	 * guarantees `allocLen >= 0` in signed 32-bit arithmetic, which rules out overflow and proves `allocLen >= a`
	 * and `allocLen >= b`.
	 */
	function allocLengthAtLeast(arrDef:Int, minLen:IrValueId, atBlock:Int):Bool {
		var allocLen = body.operand(arrDef, 0);
		if (allocLen == minLen)
			return true;
		var lenDef = body.definingRow(allocLen);
		if (lenDef < 0 || body.opcode(lenDef) != IrOpcode.Add || body.operandCount(lenDef) != 2)
			return false;
		var a = body.operand(lenDef, 0), b = body.operand(lenDef, 1);
		if (a == minLen)
			return (isTriviallyNonnegativeOf(body, a) || dominatingLowerBound(a, 0, atBlock))
				&& (isTriviallyNonnegativeOf(body, b) || dominatingLowerBound(b, 0, atBlock));
		if (b == minLen)
			return (isTriviallyNonnegativeOf(body, a) || dominatingLowerBound(a, 0, atBlock))
				&& (isTriviallyNonnegativeOf(body, b) || dominatingLowerBound(b, 0, atBlock));
		return false;
	}

	/**
	 * Proves `ArraySize(array) >= minLen` at `(atBlock, atRow)` from either a known-length `__array_alloc_*(len)`
	 * or a dominating length guard, with no intervening array-shrinking operation.
	 */
	public function arrayLengthAtLeast(array:IrValueId, minLen:Int, atBlock:Int, atRow:Int,
			skipNonRawAllocWrite:Bool = false):Bool {
		if (minLen <= 0)
			return true;
		var arrDef = body.definingRow(array);
		if (arrDef >= 0 && isArrayAlloc(body, arrDef)
			&& (!skipNonRawAllocWrite || body.opcode(atRow) != IrOpcode.ArraySet
			|| isRawArrayType(body.valueType(array)))) {
			var len = integer(body.operand(arrDef, 0));
			if (len != null && len >= minLen && unchangedBetween(arrDef, atBlock, atRow))
				return true;
		}
		var target = atBlock;
		while (target >= 0) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var branch = dominatingBranchEdge(guard, target);
			if (branch != null) {
				var condRow = body.definingRow(body.operand(branch.termRow, 0));
				if (condRow >= 0 && body.operandCount(condRow) == 2) {
					var op = body.opcode(condRow);
					var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
					if (isInt(a) && isInt(b)) {
						var sizeVal = matchLengthAtLeastOf(body, op, a, b, array, minLen, branch.negated);
						if (sizeVal.exists() && unchangedBetween(body.definingRow(sizeVal), atBlock, atRow))
							return true;
					}
				}
			}
			target = guard;
		}
		return false;
	}

	/**
	 * Top-level entry point for checking whether `value + offset >= 0` at `header`.
	 * When `allowAnySignedBound` is true (used by loop versioning), outer loop counters bounded by any signed `<`
	 * guard (not just `ArraySize`) are accepted as overflow-free non-negative values.
	 */
	public function checkStartsNonnegative(value:IrValueId, offset:Int, header:Int,
			allowAnySignedBound:Bool = false):Bool {
		tables.stamp++;
		return startsNonnegative(value, offset, header, allowAnySignedBound);
	}

	/** Top-level entry point for checking whether `value >= 0` at `atBlock`. */
	public function checkNonnegative(value:IrValueId, atBlock:Int, allowAnySignedBound:Bool = false):Bool {
		tables.stamp++;
		return nonnegative(value, atBlock, allowAnySignedBound);
	}

	/** Whether the first index the loop tests, `value + offset`, is at least zero. */
	function startsNonnegative(value:IrValueId, offset:Int, header:Int, allowAnySignedBound:Bool):Bool {
		if (offset == 0)
			return nonnegative(value, header, allowAnySignedBound);
		var literal = integer(value);
		if (literal != null)
			return literal < INT32_MAX && literal + offset >= 0;
		// An index below some upper bound: one more is no overflow.
		return boundedIndex(value, header, allowAnySignedBound);
	}

	/**
	 * Matches an ascending constant-step counted loop induction variable in `loop`, either post-increment
	 * (`index = phi(start, index + step)` with optional unchanged `index` / 1-level merge-phi back-edges) or
	 * pre-increment (`index = phi(start - 1, index) + 1`). Populates `startValue`, `startOffset`, and `stepSize`.
	 */
	public function matchInduction(index:IrValueId, loop:Int, maxAllowedStep:Int = MAX_STEP):Bool {
		var loops = forest();
		var phi = index, preincrement = false, row = body.definingRow(index);
		if (row >= 0 && body.opcode(row) == IrOpcode.Add) {
			if (one(body.operand(row, 1))) {
				phi = body.operand(row, 0);
				preincrement = true;
			} else if (one(body.operand(row, 0))) {
				phi = body.operand(row, 1);
				preincrement = true;
			}
		}
		row = body.definingRow(phi);
		if (row < 0 || body.opcode(row) != IrOpcode.Phi || !isInt(phi) || !leadingPhiOf(row, loops.header(loop)))
			return false;
		var start = IrValueId.of(-1), offset = 0, maxStep = 0;
		for (input in 0...body.operandCount(row)) {
			var pred = body.auxInt(row, input);
			if (!graph.isReachable(pred))
				continue;
			var value = body.operand(row, input);
			if (!loops.contains(loop, pred)) {
				var initial = value, initialOffset = 0;
				if (preincrement) {
					var definition = body.definingRow(initial);
					switch definition < 0 ? IrOpcode.Phi : body.opcode(definition) {
						case IrOpcode.Sub if (one(body.operand(definition, 1))):
							initial = body.operand(definition, 0);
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
				var edgeStep = matchPostIncStep(loops, loop, index, value, maxAllowedStep, 0);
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
	 * Returns the non-negative constant step (`0` for unchanged `index`, `1..maxAllowedStep` for `Add(index, k)`),
	 * or `-1` if `value` is not a sound constant-step update of `index`. Allows a single level of non-header
	 * in-loop merge `Phi` whose reachable inputs are all sound updates of `index`.
	 */
	function matchPostIncStep(loops:IrLoopForest, loop:Int, index:IrValueId, value:IrValueId, maxAllowedStep:Int,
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
				var k = integer(op1);
				return k != null && k >= 1 && k <= maxAllowedStep ? k : -1;
			}
			if (op1 == index) {
				var k = integer(op0);
				return k != null && k >= 1 && k <= maxAllowedStep ? k : -1;
			}
			return -1;
		}
		if (depth == 0 && op == IrOpcode.Phi && body.operandCount(def) >= 2) {
			var phiBlock = homeOf(def);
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
				var s = matchPostIncStep(loops, loop, index, body.operand(def, i), maxAllowedStep, 1);
				if (s < 0)
					return -1;
				if (s > best)
					best = s;
			}
			return any ? best : -1;
		}
		return -1;
	}

	inline function one(value:IrValueId):Bool
		return isOneOf(body, value);

	inline function integer(value:IrValueId):Null<Int>
		return evalConstInt(body, value, 0);

	function nonnegative(value:IrValueId, atBlock:Int, allowAnySignedBound:Bool):Bool {
		if (isTriviallyNonnegativeOf(body, value))
			return true;
		var id:Int = value, seenValues = tables.seenValues;
		while (seenValues.length <= id)
			seenValues.push(0);
		if (seenValues[id] == tables.stamp)
			return false;
		seenValues[id] = tables.stamp;
		if (dominatingLowerBound(value, 0, atBlock))
			return true;
		// Non-loop Phi whose reachable incoming values are all non-negative at their predecessors.
		var row = body.definingRow(value);
		if (row >= 0 && body.opcode(row) == IrOpcode.Phi && body.operandCount(row) >= 2) {
			var phiBlock = homeOf(row);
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
					if (!nonnegative(body.operand(row, i), pred, allowAnySignedBound)) {
						allOk = false;
						break;
					}
				}
				if (allOk && any)
					return true;
			}
		}
		// Nested i+1 is safe: its enclosing upper-bound guard proves i <= Int.MAX_VALUE - 1.
		if (row >= 0 && body.opcode(row) == IrOpcode.Add) {
			if (one(body.operand(row, 1)))
				return boundedIndex(body.operand(row, 0), atBlock, allowAnySignedBound);
			if (one(body.operand(row, 0)))
				return boundedIndex(body.operand(row, 1), atBlock, allowAnySignedBound);
		}
		return boundedIndex(value, atBlock, allowAnySignedBound);
	}

	function boundedIndex(value:IrValueId, atBlock:Int, allowAnySignedBound:Bool):Bool {
		var loops = forest(), loop = loops.loopOf(atBlock);
		while (loop >= 0) {
			if (allowAnySignedBound) {
				if (matchInduction(value, loop, 1)
					&& startsNonnegative(startValue, startOffset, loops.header(loop), true)
					&& hasSignedUpperBound(value, atBlock, loop))
					return true;
			} else {
				if (stable(loop) && matchInduction(value, loop, 1)
					&& startsNonnegative(startValue, startOffset, loops.header(loop), false)
					&& testedAgainstLength(value, atBlock, loop))
					return true;
			}
			loop = loops.parent(loop);
		}
		return false;
	}

	/** Whether a branch of `loop` that stays in it only while `value` is below some array's length dominates `atBlock` and all back-edges. */
	function testedAgainstLength(value:IrValueId, atBlock:Int, loop:Int):Bool {
		var loops = forest();
		for (id in graph.order)
			if (loops.contains(loop, id) && matchLoopGuardBranch(loop, id, atBlock)) {
				var termRow = guardTermRow, negated = guardNegated;
				var condition = body.definingRow(body.operand(termRow, 0));
				if (condition < 0)
					continue;
				var limit = extractUpperBound(condition, value, negated);
				if (limit.exists()) {
					var size = body.definingRow(limit);
					if (size >= 0 && body.opcode(size) == IrOpcode.ArraySize)
						return true;
				}
			}
		return false;
	}

	/** Whether a branch of `loop` tests `value < someInt` (signed) and dominates `atBlock` and all back-edges. */
	function hasSignedUpperBound(value:IrValueId, atBlock:Int, loop:Int):Bool {
		var loops = forest();
		for (id in graph.order)
			if (loops.contains(loop, id) && matchLoopGuardBranch(loop, id, atBlock)) {
				var termRow = guardTermRow, negated = guardNegated;
				var condRow = body.definingRow(body.operand(termRow, 0));
				if (condRow < 0 || body.operandCount(condRow) != 2)
					continue;
				var op = body.opcode(condRow);
				var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
				if (!isInt(a) || !isInt(b))
					continue;
				if ((!negated && op == IrOpcode.Less && a == value)
					|| (negated && op == IrOpcode.LessEqual && b == value))
					return true;
			}
		return false;
	}

	public function stable(loop:Int):Bool {
		var stableLoops = tables.stableLoops;
		if (stableLoops[loop] == 0)
			stableLoops[loop] = resizesNothing(loop) ? 1 : 2;
		return stableLoops[loop] == 1;
	}

	function resizesNothing(loop:Int):Bool {
		var loops = forest();
		for (id in graph.order)
			if (loops.contains(loop, id)) {
				var row = body.firstRow(graph.indexOf(id));
				while (row >= 0) {
					if (!keepsArrays(row))
						return false;
					row = body.nextRow(row);
				}
			}
		return true;
	}

	/**
	 * Verifies that `defRow` dominates `accessBlock` (or precedes `accessRow` in `accessBlock`) and that
	 * every instruction on every path from `defRow` to `accessRow` satisfies `keepsArrays`.
	 */
	public function unchangedBetween(defRow:Int, accessBlock:Int, accessRow:Int):Bool {
		if (defRow < 0)
			return false;
		var home = homeOf(defRow);
		if (home < 0 || !graph.dominates(home, accessBlock))
			return false;
		if (home == accessBlock) {
			if (defRow == accessRow)
				return true;
			var row = body.nextRow(defRow);
			while (row >= 0 && row != accessRow) {
				if (!keepsArrays(row))
					return false;
				row = body.nextRow(row);
			}
			return row == accessRow;
		}
		var row = body.firstRow(graph.indexOf(accessBlock));
		while (row >= 0 && row != accessRow) {
			if (!keepsArrays(row))
				return false;
			row = body.nextRow(row);
		}
		if (row != accessRow)
			return false;
		tables.stamp++;
		var stamp = tables.stamp, pending = tables.pending, seenBlocks = tables.seenBlocks;
		pending.truncate(0);
		for (index in 0...graph.predecessorCount(accessBlock)) {
			var pred = graph.predecessor(accessBlock, index);
			if (graph.isReachable(pred))
				pending.push(pred);
		}
		while (true) {
			var id = pending.pop() ?? break;
			while (seenBlocks.length <= id)
				seenBlocks.push(0);
			if (seenBlocks[id] == stamp)
				continue;
			seenBlocks[id] = stamp;
			if (id == home) {
				var at = body.nextRow(defRow);
				while (at >= 0) {
					if (!keepsArrays(at))
						return false;
					at = body.nextRow(at);
				}
			} else {
				var blockStatus = tables.blockKeepsArrays;
				while (blockStatus.length <= id)
					blockStatus.push(0);
				var status = blockStatus[id];
				if (status == 0) {
					status = 1;
					var at = body.firstRow(graph.indexOf(id));
					while (at >= 0) {
						if (!keepsArrays(at)) {
							status = 2;
							break;
						}
						at = body.nextRow(at);
					}
					blockStatus[id] = status;
				}
				if (status != 1)
					return false;
				for (index in 0...graph.predecessorCount(id)) {
					var pred = graph.predecessor(id, index);
					if (graph.isReachable(pred))
						pending.push(pred);
				}
			}
		}
		return true;
	}

	/**
	 * Whether row `row` of the body being read leaves every array at least as long as it is: it runs no code of the
	 * program's and shrinks no array. Only the rows named here do; anything else, every other call included, may. Both the
	 * loops' proofs and the HashLink backends' proofs within a block (`HlArrayBounds`) ask this.
	 */
	public function keepsArrays(row:Int):Bool {
		if (useCalleeEffects)
			return IrEffectQueries.keepsArrays(body, row, callees);
		if (body.opcode(row) == IrOpcode.Call) {
			var sym = body.symbol(row);
			return tables.pureCalls.exists(sym.id) || IrEffectQueries.keepsValueArrayElements(sym);
		}
		return IrEffectQueries.keepsArraysNonCall(body, row);
	}

	inline function isInt(value:IrValueId):Bool
		return isIntValue(body, value);
}

/**
 * What the loop proofs (`IrLoopBounds`) of one body after another share: the native calls that resize no array, and tables each
 * body's proofs fill again, kept so a backend or pass that reads every function allocates them once.
 */
class IrLoopBoundsTables {
	/** The calls of natives that resize no array, by symbol id (`IrLoopBounds.pureNativeCalls`). */
	public final pureCalls:Map<Int, Bool>;

	/** By row, the id of the block that links it, or -1 (`IrLoopBounds.homeOf`). */
	public final rowBlocks:Array<Int> = [];

	/** By loop, 1 when nothing in it may resize an array, 2 when something may, 0 until asked. */
	public final stableLoops:Array<Int> = [];

	/** By value id, the `stamp` of the proof that has asked whether the value is nonnegative, so a cycle stops. */
	public final seenValues:Array<Int> = [];

	/** By block id, the `stamp` of the walk that visited it (`IrLoopBounds.unchangedBetween`). */
	public final seenBlocks:Array<Int> = [];

	/** By block id, 1 when every row in the block satisfies `keepsArrays`, 2 when not, 0 until asked. */
	public final blockKeepsArrays:Array<Int> = [];

	public final pending:Array<Int> = [];

	/** Counts the proofs and walks of every body, so a mark one left in `seenValues` or `seenBlocks` is never current again. */
	public var stamp = 0;

	public function new(pureCalls:Map<Int, Bool>) {
		this.pureCalls = pureCalls;
	}
}
