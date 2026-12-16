package compiler.ir.analysis;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.passes.scalars.IrScalarWordBits;

/**
 * Read-only proofs for unit-step counted loops, including ascending post/pre-increment loops, descending
 * post/pre-decrement loops, and small constant offsets (`i + k` / `i - k`): an index proven in `0 <= index < array.length`
 * while nothing in the loop can shrink an array or run arbitrary user code. Read from a body's rows and its graph
 * (`IrBodyGraph`), which the caller has made. The loops are found when a proof first needs them, and the tables are kept
 * from one body to the next (`IrLoopBoundsTables`), so a backend asks of every access at little cost.
 */
@:nullSafety(Strict)
class IrLoopBounds {
	static inline final INT32_MAX = 0x7FFFFFFF;

	final tables:IrLoopBoundsTables;
	final body:IrBody;
	final graph:IrBodyGraph;

	/** The body's loops, once a proof has asked for them (`forest`). */
	var loops:Null<IrLoopForest> = null;

	/** Whether `IrLoopBoundsTables.rowBlocks` holds this body's (`homeOf`). */
	var rowsFound = false;

	/** Where the induction variable `inductionStart` found starts: `startValue` plus `startOffset`. */
	var startValue = IrValueId.of(-1);

	var startOffset = 0;

	/** Induction variable phi found by `descendingStart`, along with its initial value and whether it is pre-decrement. */
	var descPhi = IrValueId.of(-1);

	var descPredecrement = false;

	/** Starts reading `body`, whose graph `graph` is, with the tables `tables` the previous body's proofs left. */
	public function new(tables:IrLoopBoundsTables, body:IrBody, graph:IrBodyGraph, ?loops:IrLoopForest) {
		this.tables = tables;
		this.body = body;
		this.graph = graph;
		tables.blockKeepsArrays.truncate(0);
		if (loops != null) {
			this.loops = loops;
			IrPassScratch.filledInts(tables.stableLoops, loops.count(), 0);
		}
	}

	/** The body's loops, found the first time they are asked for. */
	function forest():IrLoopForest {
		var known = loops;
		if (known != null)
			return known;
		known = new IrLoopForest(body, graph);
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
		if (!inductionStart(body.operand(test, 0), loop))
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
	function homeOf(row:Int):Int {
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
	function leadingPhiOf(row:Int, id:Int):Bool {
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
	 * array. Math natives require scalar arguments and result; string, bytes, map, and append-only/allocating array runtime
	 * natives never shrink any existing array. The natives are keyed by the id of their name's symbol (`IrSymbol.id`), as a call
	 * row names its target.
	 */
	public static function pureNativeCalls(natives:Array<IrNative>):Map<Int, Bool> {
		var result:Map<Int, Bool> = [];
		for (native in natives)
			if (native.library == "haxeon_runtime") {
				switch native.symbol {
					case "__math_sqrt", "__math_abs", "__math_floor", "__math_ceil", "__math_min", "__math_max",
						"__math_is_finite", "__math_is_nan", "__math_fmod", "__std_int_f64":
						var scalar = isScalar(native.result);
						for (argument in native.arguments)
							if (!isScalar(argument))
								scalar = false;
						if (scalar)
							result.set(IrSymbol.of(native.name).id, true);
					default:
						if (isNonShrinkingRuntimeSymbol(native.symbol))
							result.set(IrSymbol.of(native.name).id, true);
				}
			}
		return result;
	}

	/**
	 * Runtime symbols in `haxeon_runtime` guaranteed to run no user code and shrink no existing array:
	 * string operations, bytes operations, and array allocation / append-only push.
	 */
	public static function isNonShrinkingRuntimeSymbol(symbol:String):Bool {
		switch symbol {
			case "__string_length", "__string_equal", "__string_compare_full", "__string_hash", "__string_index_of",
				"__string_index_of_from", "__string_last_index_of", "__string_last_index_of_from", "__string_substring",
				"__string_from_char_code", "__string_char_at", "__string_char_code_at", "__string_concat",
				"__string_from_int", "__string_from_f64", "__string_to_lower_case", "__string_to_upper_case",
				"__string_split", "__string_from_bytes", "__string_bytes",
				"__bytes_length", "__bytes_get", "__bytes_get_data", "__bytes_get_i32", "__bytes_get_float",
				"__bytes_get_double", "__bytes_try_set", "__bytes_try_set_i32", "__bytes_try_set_float",
				"__bytes_try_set_double", "__bytes_try_blit", "__bytes_compare", "__bytes_to_string", "__bytes_alloc":
				return true;
			default:
		}
		return StringTools.startsWith(symbol, "__array_push_") || StringTools.startsWith(symbol, "__array_alloc_");
	}

	/** Whether values of `type` are numbers, booleans or enum tags, held in place. */
	static function isScalar(type:IrType):Bool
		return switch type {
			case F64, F32, I32, I64, Bool, EnumTag(_): true;
			default: false;
		};

	/** Whether `IrOpcode.Equal` between values of `type` cannot invoke user code (`__compare` / `hl_dyn_compare`). */
	static function isPureEqualType(type:IrType):Bool
		return switch type {
			case F64, F32, I32, I64, Bool, EnumTag(_), Bytes, TypeRef, Array(_), Enum(_): true;
			case Nullable(inner):
				switch inner {
					case F64, F32, I32, I64, Bool, EnumTag(_), Bytes, TypeRef, Array(_), Enum(_): true;
					default: false;
				}
			default: false;
		};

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
				// 1. Direct ascending unit-step induction variable `0 <= i < limit <= array.length`.
				if (inductionStart(index, loop)) {
					var value = startValue, offset = startOffset;
					tables.stamp++;
					if (startsNonnegative(value, offset, loops.header(loop))
						&& guarded(array, index, accessBlock, loop, 0))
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
			if (integer(op1, 0) != null && isPreincrementHeaderPhi(op0))
				return true;
			if (op == IrOpcode.Add && integer(op0, 0) != null && isPreincrementHeaderPhi(op1))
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
	 * Proves `index = iv + k` or `index = iv - k` (for constant `k >= 1`) where `iv` is an ascending unit-step induction
	 * variable in `loop`.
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
			var c1 = integer(op1, 0);
			if (c1 != null && c1 >= 1) {
				base = op0;
				delta = c1;
			} else {
				var c0 = integer(op0, 0);
				if (c0 != null && c0 >= 1) {
					base = op1;
					delta = c0;
				}
			}
		} else {
			var c1 = integer(op1, 0);
			if (c1 != null && c1 >= 1) {
				base = op0;
				delta = -c1;
			}
		}
		if (!base.exists() || !inductionStart(base, loop))
			return false;
		var value = startValue, offset = startOffset;
		var header = forest().header(loop);
		if (delta > 0) {
			// `iv + delta`: need `iv >= 0` and either `iv < array.length - m` (m >= delta),
			// or (for delta == 1) `iv` bounded by some length (so `iv + 1` cannot overflow) plus dominating `iv + 1 < array.length`.
			tables.stamp++;
			if (!startsNonnegative(value, offset, header))
				return false;
			if (guarded(array, base, accessBlock, loop, delta))
				return true;
			if (delta == 1 && testedAgainstLength(base, accessBlock, loop)
				&& dominatingUpperBoundAddOne(array, index, base, accessBlock))
				return true;
			return false;
		} else {
			// `iv - k` (k = -delta >= 1): need `iv < array.length` and `iv >= k` (either from start >= k or dominating guard).
			var k = -delta;
			if (!guarded(array, base, accessBlock, loop, 0))
				return false;
			if (startsAtLeast(value, offset, k, header) || dominatingLowerBound(base, k, accessBlock))
				return true;
			return false;
		}
	}

	function startsAtLeast(value:IrValueId, offset:Int, minVal:Int, header:Int):Bool {
		var literal = integer(value, 0);
		if (literal != null)
			return (offset == 0 || literal < INT32_MAX) && literal + offset >= minVal;
		if (offset == 0)
			return dominatingLowerBound(value, minVal, header);
		return false;
	}

	function dominatingLowerBound(value:IrValueId, minVal:Int, atBlock:Int):Bool {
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
						&& branchProvesAtLeast(body.opcode(condRow), a, b, value, minVal, branch.negated))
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
	 * Verifies a branch in `loop` tests `index < limit` where `limit <= ArraySize(array) - minMargin`,
	 * whose in-loop arm dominates both `accessBlock` and every back-edge predecessor of `header`.
	 */
	function guarded(array:IrValueId, index:IrValueId, accessBlock:Int, loop:Int, minMargin:Int):Bool {
		var loops = forest(), header = loops.header(loop);
		for (id in graph.order)
			if (loops.contains(loop, id)) {
				var row = body.terminatorRow(graph.indexOf(id));
				if (row < 0 || body.opcode(row) != IrOpcode.Branch)
					continue;
				var yes = body.successor(row, 0), no = body.successor(row, 1);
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
				if (dominatingBranchEdge(id, inLoopArm) == null || !dominatesAllBackEdges(header, inLoopArm))
					continue;
				var condition = body.definingRow(body.operand(row, 0));
				if (condition < 0)
					continue;
				var limit = extractUpperBound(condition, index, negated);
				if (!limit.exists())
					continue;
				if (limitAtMostArraySize(array, limit, id, row, minMargin, 0))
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
			tables.stamp++;
			if (!nonnegative(start, header) || !limitAtMostArraySize(array, start, header, headerFirst, 0, 0))
				return false;
		} else {
			// `start` must satisfy `start <= ArraySize(array) - 1` (e.g. `ArraySize(array) - k` with `k >= 1`).
			if (!limitAtMostArraySize(array, start, header, headerFirst, 1, 0))
				return false;
		}
		for (id in graph.order)
			if (loops.contains(loop, id)) {
				var row = body.terminatorRow(graph.indexOf(id));
				if (row < 0 || body.opcode(row) != IrOpcode.Branch)
					continue;
				var yes = body.successor(row, 0), no = body.successor(row, 1);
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
				if (dominatingBranchEdge(id, inLoopArm) == null || !dominatesAllBackEdges(header, inLoopArm))
					continue;
				var condRow = body.definingRow(body.operand(row, 0));
				if (condRow < 0 || body.operandCount(condRow) != 2)
					continue;
				var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
				if (!isInt(a) || !isInt(b))
					continue;
				var op = body.opcode(condRow);
				if (branchProvesAtLeast(op, a, b, index, 0, negated))
					return true;
				if (predecrement && branchProvesAtLeast(op, a, b, phi, 1, negated))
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

	function dominatingBranchEdge(guard:Int, target:Int):Null<{termRow:Int, negated:Bool}> {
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

	function extractUpperBound(condRow:Int, index:IrValueId, negated:Bool):IrValueId {
		if (body.operandCount(condRow) != 2)
			return IrValueId.of(-1);
		var op = body.opcode(condRow);
		var a = body.operand(condRow, 0), b = body.operand(condRow, 1);
		if (!isInt(a) || !isInt(b))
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

	/**
	 * Proves `limit <= ArraySize(array) - minMargin` (with `minMargin >= 0`) at `(atBlock, atRow)` with no intervening
	 * array-shrinking operations.
	 */
	function limitAtMostArraySize(array:IrValueId, limit:IrValueId, atBlock:Int, atRow:Int, minMargin:Int,
			depth:Int):Bool {
		// 1. Direct: `limit == ArraySize(array)` (when `minMargin == 0`).
		if (minMargin == 0 && isArraySizeOf(limit, array))
			return unchangedBetween(body.definingRow(limit), atBlock, atRow);

		// 2. `Sub(ArraySize(array), k)` with `k >= minMargin` (never underflows I32 since `ArraySize >= 0` and `k <= INT32_MAX`).
		var def = body.definingRow(limit);
		if (def >= 0 && body.opcode(def) == IrOpcode.Sub) {
			var lhs = body.operand(def, 0);
			var k = integer(body.operand(def, 1), 0);
			if (k != null && k >= minMargin && isArraySizeOf(lhs, array))
				return unchangedBetween(body.definingRow(lhs), atBlock, atRow);
		}

		// 3. Array allocated with known length `__array_alloc_*(allocLen)` where `allocLen == limit` (when `minMargin == 0`).
		var arrDef = body.definingRow(array);
		if (minMargin == 0 && arrDef >= 0 && body.opcode(arrDef) == IrOpcode.Call && body.operandCount(arrDef) >= 1
			&& body.symbol(arrDef).hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY) && body.operand(arrDef, 0) == limit) {
			if (unchangedBetween(arrDef, atBlock, atRow))
				return true;
		}

		// 4. Constant limit `c`.
		var c = integer(limit, 0);
		if (c != null) {
			if (minMargin == 0 && c <= 0)
				return true;
			if (c >= 0 && c <= INT32_MAX - minMargin)
				return arrayLengthAtLeast(array, c + minMargin, atBlock, atRow);
		}

		// 5. Dominating branch guard proving `limit <= ArraySize(array)` / `limit < ArraySize(array)` / `limit == ArraySize(array)`.
		if (minMargin <= 1) {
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
										&& a == limit && isArraySizeOf(b, array))
										sizeVal = b;
									else if (op == IrOpcode.Equal && b == limit && isArraySizeOf(a, array))
										sizeVal = a;
								} else {
									if ((op == IrOpcode.Less || op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLess
										|| op == IrOpcode.UnsignedLessEqual)
										&& b == limit && isArraySizeOf(a, array))
										sizeVal = a;
								}
							} else {
								// Strict `limit < ArraySize(array)` => `limit <= ArraySize(array) - 1`.
								if (!branch.negated) {
									if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && a == limit
										&& isArraySizeOf(b, array))
										sizeVal = b;
								} else {
									if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && b == limit
										&& isArraySizeOf(a, array))
										sizeVal = a;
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
					if (predTerm < 0 || !limitAtMostArraySize(array, body.operand(def, i), pred, predTerm, minMargin,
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

	function arrayLengthAtLeast(array:IrValueId, minLen:Int, atBlock:Int, atRow:Int):Bool {
		if (minLen <= 0)
			return true;
		var arrDef = body.definingRow(array);
		if (arrDef >= 0 && body.opcode(arrDef) == IrOpcode.Call && body.operandCount(arrDef) >= 1
			&& body.symbol(arrDef).hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY)) {
			var len = integer(body.operand(arrDef, 0), 0);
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
						var sizeVal = matchLengthAtLeast(op, a, b, array, minLen, branch.negated);
						if (sizeVal.exists() && unchangedBetween(body.definingRow(sizeVal), atBlock, atRow))
							return true;
					}
				}
			}
			target = guard;
		}
		return false;
	}

	function matchLengthAtLeast(op:IrOpcode, a:IrValueId, b:IrValueId, array:IrValueId, minLen:Int,
			negated:Bool):IrValueId {
		if (!negated) {
			if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && isArraySizeOf(b, array)) {
				var c = integer(a, 0);
				if (c != null && (op == IrOpcode.Less ? c >= minLen - 1 : c >= 0 && c >= minLen - 1))
					return b;
			}
			if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && isArraySizeOf(b, array)) {
				var c = integer(a, 0);
				if (c != null && c >= minLen)
					return b;
			}
			if (op == IrOpcode.Equal) {
				if (isArraySizeOf(a, array)) {
					var c = integer(b, 0);
					if (c != null && c >= minLen)
						return a;
				} else if (isArraySizeOf(b, array)) {
					var c = integer(a, 0);
					if (c != null && c >= minLen)
						return b;
				}
			}
		} else {
			if ((op == IrOpcode.Less || op == IrOpcode.UnsignedLess) && isArraySizeOf(a, array)) {
				var c = integer(b, 0);
				if (c != null && c >= minLen)
					return a;
			}
			if ((op == IrOpcode.LessEqual || op == IrOpcode.UnsignedLessEqual) && isArraySizeOf(a, array)) {
				var c = integer(b, 0);
				if (c != null && (op == IrOpcode.LessEqual ? c >= minLen - 1 : c >= 0 && c >= minLen - 1))
					return a;
			}
		}
		return IrValueId.of(-1);
	}

	function branchProvesAtLeast(op:IrOpcode, a:IrValueId, b:IrValueId, value:IrValueId, minVal:Int,
			negated:Bool):Bool {
		if (!negated) {
			if (op == IrOpcode.LessEqual && b == value) {
				var c = integer(a, 0);
				if (c != null && c >= minVal)
					return true;
			}
			if (op == IrOpcode.Less && b == value) {
				var c = integer(a, 0);
				if (c != null && c >= minVal - 1)
					return true;
			}
			if (op == IrOpcode.Equal) {
				if (a == value) {
					var c = integer(b, 0);
					if (c != null && c >= minVal)
						return true;
				} else if (b == value) {
					var c = integer(a, 0);
					if (c != null && c >= minVal)
						return true;
				}
			}
		} else {
			if (op == IrOpcode.Less && a == value) {
				var c = integer(b, 0);
				if (c != null && c >= minVal)
					return true;
			}
			if (op == IrOpcode.LessEqual && a == value) {
				var c = integer(b, 0);
				if (c != null && c >= minVal - 1)
					return true;
			}
		}
		return false;
	}

	/** Whether the first index the loop tests, `value + offset`, is at least zero. */
	function startsNonnegative(value:IrValueId, offset:Int, header:Int):Bool {
		if (offset == 0)
			return nonnegative(value, header);
		var literal = integer(value, 0);
		return literal != null && literal < INT32_MAX && literal + offset >= 0;
	}

	/**
	 * Where `index` starts in `loop` (`startValue` and `startOffset`), when it is an induction variable counting up by one from
	 * a value before the loop, or that value plus one, tested before its first use (`index = i + 1` with `i` starting at
	 * `start - 1`, or at a constant, as a for-in over an array counts from -1).
	 */
	function inductionStart(index:IrValueId, loop:Int):Bool {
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
		var start = IrValueId.of(-1), offset = 0, step = false;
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
				var definition = body.definingRow(value);
				if (definition < 0 || body.opcode(definition) != IrOpcode.Add)
					return false;
				var op0 = body.operand(definition, 0), op1 = body.operand(definition, 1);
				if (!((op0 == index && one(op1)) || (op1 == index && one(op0))))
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

	function one(value:IrValueId):Bool {
		var n = integer(value, 0);
		return n != null && n == 1;
	}

	/** The constant `value` is, adding and subtracting constants; `depth` bounds the walk. */
	function integer(value:IrValueId, depth:Int):Null<Int> {
		var row = body.definingRow(value);
		if (row < 0 || depth > 32)
			return null;
		return switch body.opcode(row) {
			case IrOpcode.ConstInt: body.aux(row);
			case IrOpcode.Add, IrOpcode.Sub:
				var a = integer(body.operand(row, 0), depth + 1), b = integer(body.operand(row, 1), depth + 1);
				if (a == null || b == null) null;
				else body.opcode(row) == IrOpcode.Add ? a + b : a - b;
			default: null;
		};
	}

	function isTriviallyNonnegative(value:IrValueId):Bool {
		var literal = integer(value, 0);
		if (literal != null)
			return literal >= 0;
		var row = body.definingRow(value);
		if (row < 0)
			return false;
		return switch body.opcode(row) {
			case IrOpcode.ArraySize: true;
			case IrOpcode.BitAnd:
				var a = integer(body.operand(row, 0), 0);
				if (a != null && a >= 0) true;
				else {
					var b = integer(body.operand(row, 1), 0);
					b != null && b >= 0;
				}
			case IrOpcode.UnsignedShiftRight:
				var s = integer(body.operand(row, 1), 0);
				s != null && s >= 1 && s <= 31;
			default: false;
		};
	}

	function nonnegative(value:IrValueId, atBlock:Int):Bool {
		if (isTriviallyNonnegative(value))
			return true;
		var id:Int = value, seenValues = tables.seenValues;
		while (seenValues.length <= id)
			seenValues.push(0);
		if (seenValues[id] == tables.stamp)
			return false;
		seenValues[id] = tables.stamp;
		if (dominatingLowerBound(value, 0, atBlock))
			return true;
		// Nested i+1 is safe: its enclosing length guard proves i <= Int.MAX_VALUE-1.
		var row = body.definingRow(value);
		if (row >= 0 && body.opcode(row) == IrOpcode.Add) {
			if (one(body.operand(row, 1)))
				return boundedIndex(body.operand(row, 0), atBlock);
			if (one(body.operand(row, 0)))
				return boundedIndex(body.operand(row, 1), atBlock);
		}
		return boundedIndex(value, atBlock);
	}

	function boundedIndex(value:IrValueId, atBlock:Int):Bool {
		var loops = forest(), loop = loops.loopOf(atBlock);
		while (loop >= 0) {
			if (stable(loop) && inductionStart(value, loop)
				&& startsNonnegative(startValue, startOffset, loops.header(loop))
				&& testedAgainstLength(value, atBlock, loop))
				return true;
			loop = loops.parent(loop);
		}
		return false;
	}

	/** Whether a branch of `loop` that stays in it only while `value` is below some array's length dominates `atBlock` and all back-edges. */
	function testedAgainstLength(value:IrValueId, atBlock:Int, loop:Int):Bool {
		var loops = forest(), header = loops.header(loop);
		for (id in graph.order)
			if (loops.contains(loop, id)) {
				var row = body.terminatorRow(graph.indexOf(id));
				if (row < 0 || body.opcode(row) != IrOpcode.Branch)
					continue;
				var yes = body.successor(row, 0), no = body.successor(row, 1);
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
					|| dominatingBranchEdge(id, inLoopArm) == null || !dominatesAllBackEdges(header, inLoopArm))
					continue;
				var condition = body.definingRow(body.operand(row, 0));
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

	function stable(loop:Int):Bool {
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
	function unchangedBetween(defRow:Int, accessBlock:Int, accessRow:Int):Bool {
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
	 * Calls that leave every array's size as it is: the runtime's value array reads and checks, and the conversions of a
	 * scalar to and from its storage word (`IrScalarWordBits`).
	 */
	static function readsValueArray(sym:compiler.ir.IrSymbol):Bool {
		if (IrScalarWordBits.isTransport(sym.intrinsic()))
			return true;
		var name = sym.name;
		return StringTools.startsWith(name, "__value_array_read_") || name == "__value_array_validate"
			|| name == "__value_array_check_index" || name == "__value_array_is_initialized";
	}

	/**
	 * Whether row `row` of the body being read leaves every array at least as long as it is: it runs no code of the
	 * program's and shrinks no array. Only the rows named here do; anything else, every other call included, may. Both the
	 * loops' proofs and the HashLink backends' proofs within a block (`HlArrayBounds`) ask this.
	 *
	 * Arithmetic and ordering comparisons run no code on scalars only; `Equal` also runs no code when comparing against
	 * `ConstNull` or between non-object/non-dynamic types that cannot define `__compare`. A write of an array element or of
	 * a class's field only ever grows an array, and a throw leaves the proofs with the code it leaves.
	 */
	public function keepsArrays(row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString,
				IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue, IrOpcode.StaticDataAddress,
				IrOpcode.PointerOffset,
				IrOpcode.MemoryLoad, IrOpcode.SpanGet, IrOpcode.ToDyn, IrOpcode.IntToFloat, IrOpcode.IntToInt64,
				IrOpcode.Int64ToInt,
				IrOpcode.Int64ToFloat, IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt,
				IrOpcode.FloatToFloat, IrOpcode.Upcast, IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest,
				IrOpcode.GlobalGet,
				IrOpcode.TypeDescriptor,
				IrOpcode.GlobalSet,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.ValueInit,
				IrOpcode.FieldGet,
				IrOpcode.ArrayGet, IrOpcode.ArraySet, IrOpcode.ArraySize, IrOpcode.MakeEnum, IrOpcode.EnumIndex,
				IrOpcode.EnumField, IrOpcode.BeginTry,
				IrOpcode.EndTry,
				IrOpcode.Catch, IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Jump,
				IrOpcode.Branch, IrOpcode.Switch:
				true;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedDiv,
				IrOpcode.UnsignedMod:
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
					|| tables.pureCalls.exists(sym.id) || readsValueArray(sym);
			default: false;
		};

	inline function isArraySizeOf(value:IrValueId, array:IrValueId):Bool {
		var row = body.definingRow(value);
		return row >= 0 && body.opcode(row) == IrOpcode.ArraySize && body.operand(row, 0) == array;
	}

	function isInt(value:IrValueId):Bool
		return switch body.valueType(value) {
			case I32: true;
			default: false;
		};
}

/**
 * What the loop proofs (`IrLoopBounds`) of one body after another share: the native calls that resize no array, and tables each
 * body's proofs fill again, kept so a backend that reads every function allocates them once.
 */
@:nullSafety(Strict)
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
