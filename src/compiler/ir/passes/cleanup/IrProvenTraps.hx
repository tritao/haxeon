package compiler.ir.passes.cleanup;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrPosition;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrEffectQueries;
import compiler.ir.analysis.IrLoopForest;

/**
 * Removes the checks a library writes as `if (index < 0 || index >= length) outside();`, as `ArenaSlice` and `BytesView` do, where
 * they cannot fail. What a backend checks itself is `IrBoundsCheckElimination`'s.
 *
 * A check is a `Branch` with one arm that only throws (`onlyThrows`). Two things are done to them:
 *
 * 1. **Folding** (`fold`). A check whose outcome follows from the branches that dominate it, or from how a loop counts, becomes a
 *    `Jump`. A counter is at least zero when it starts so and each step is known not to overflow: before every back edge, a branch
 *    bounds it from above. Values are SSA, so what holds of two of them at a branch holds wherever that branch dominates.
 * 2. **Hoisting** (`hoist`). A check that a value from outside a loop is not null, as whether a slice's chunk is held is once
 *    `IrLicm` moved the question, gives the same answer in every iteration. It is made once before the loop, when the loop would
 *    have reached it in its first iteration before anything that can be observed; the loop's own condition is asked first, so a
 *    loop of no iterations still throws nothing.
 *
 * Functions with a try region are left alone, as their handlers' edges are not in the dominators.
 */
class IrProvenTraps {
	static inline final INT32_MAX = 0x7FFFFFFF;

	/** How many dominators a proof looks at, so that a long function does not take time quadratic in its length. */
	static inline final MAX_WALK = 64;

	/** How many facts one proof chains. */
	static inline final MAX_DEPTH = 3;

	/** How many blocks of a loop's first iteration `hoist` follows. */
	static inline final MAX_PATH = 64;

	@:processWide("per-thread scratch for parallel IR stages")
	static final threadWorker = new std.thread.ThreadLocal<Null<IrProvenTraps>>();

	public static function worker():IrProvenTraps {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrProvenTraps();
			threadWorker.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached proven-traps scratch. */
	public static function releaseThreadScratch():Void
		threadWorker.value = null;

	/** Whether a block of `body` ends in a check. Reads the body alone, so a body without one costs no graph. */
	public static function mayHaveCandidates(body:IrBody):Bool
		return body.mayContain(IrOpcode.Branch)
			&& (body.mayContain(IrOpcode.Unreachable) || body.mayContain(IrOpcode.Throw));

	/** The caller's graph of the body, reset after each change. */
	var graph = new IrBodyGraph();

	/** By row, the id of the block that holds it; empty until one is asked for (`blockOf`). */
	final homes:Array<Int> = [];

	final marks = new IrValueMarks();

	/** The checks `fold` decided: block id, the arm taken. */
	final folds:Array<Int> = [];

	/** The blocks of the checks one loop's `hoist` moves, in the order the loop makes them. */
	final tests:Array<Int> = [];

	/** The values of the conditions no branch reads any more. */
	final conditions:Array<IrValueId> = [];

	/** The block that asks the loop's own condition before the first of `tests`, or -1, and its arm that stays in the loop. */
	var guard = -1;

	var guardArm = 0;

	public var lastFolded = 0;
	public var lastHoisted = 0;

	public function new() {}

	/**
	 * Folds and hoists the checks of `body`. `edit` gives the body to change, asked for once there is something to change;
	 * null when there was nothing. `shared` may hold the graph of `body` (`IrBodyGraph.holds`), and is left holding it when nothing
	 * changed.
	 */
	public function run(body:IrBody, shared:IrBodyGraph, scratch:IrPassScratch, edit:() -> IrBody):Null<IrBody> {
		graph = shared;
		lastFolded = 0;
		lastHoisted = 0;
		conditions.truncate(0);
		homes.truncate(0);
		if (!graph.holds(body))
			graph.reset(body);
		if (graph.hasTry || !hasCheck(body))
			return null;
		var edited:Null<IrBody> = null;
		if (findFolds(body)) {
			var target = edit();
			edited = target;
			fold(target, scratch);
			reread(target);
		}
		var current = edited ?? body, loops = graph.loopForest(), loopCount = loops.count();
		for (loop in 0...loopCount) {
			findHoists(current, loops, loop);
			if (tests.length == 0)
				continue;
			if (edited == null) {
				edited = edit();
				current = edited;
			}
			hoist(current, loops.header(loop));
			// The hoist adds blocks, which the loops not looked at yet may hold.
			reread(current);
			loops = graph.loopForest();
			if (loops.count() != loopCount)
				break;
		}
		if (edited != null) {
			dropConditions(edited);
			graph.releaseBody();
		}
		return edited;
	}

	function reread(body:IrBody):Void {
		graph.reset(body);
		homes.truncate(0);
	}

	// ---- Checks ----

	function hasCheck(body:IrBody):Bool {
		for (id in graph.order)
			if (trapArm(body, body.terminatorRow(graph.indexOf(id))) >= 0)
				return true;
		return false;
	}

	/** Which arm of the branch `row` only throws, 0 or 1; -1 when `row` is no such branch. */
	function trapArm(body:IrBody, row:Int):Int {
		if (row < 0 || body.opcode(row) != IrOpcode.Branch)
			return -1;
		var yes = body.successor(row, 0), no = body.successor(row, 1);
		if (yes == no)
			return -1;
		return onlyThrows(body, yes) ? 0 : onlyThrows(body, no) ? 1 : -1;
	}

	function onlyThrows(body:IrBody, block:Int):Bool {
		var row = body.terminatorRow(graph.indexOf(block));
		return row >= 0 && (body.opcode(row) == IrOpcode.Unreachable || body.opcode(row) == IrOpcode.Throw);
	}

	// ---- Folding ----

	function findFolds(body:IrBody):Bool {
		folds.truncate(0);
		for (id in graph.order) {
			var row = body.terminatorRow(graph.indexOf(id)), trap = trapArm(body, row);
			if (trap < 0)
				continue;
			var condition = body.definingRow(body.operand(row, 0));
			if (condition < 0)
				continue;
			var outcome = decide(body, condition, id);
			// True takes arm 0, so the arm that throws is not taken when they are the same number. A check known to throw stays.
			if (outcome == trap) {
				folds.push(id);
				folds.push(1 - trap);
			}
		}
		return folds.length > 0;
	}

	/** What the comparison `row` is at the end of block `at`: 1 true, 0 false, -1 when that is not known. */
	function decide(body:IrBody, row:Int, at:Int):Int {
		if (body.operandCount(row) != 2)
			return -1;
		var op = body.opcode(row), a = body.operand(row, 0), b = body.operand(row, 1);
		if (op == IrOpcode.Equal) {
			var value = nullTested(body, row);
			return value.exists() && knownNotNull(body, value, at) ? 0 : -1;
		}
		if (!isInt(body, a) || !isInt(body, b))
			return -1;
		return switch op {
			case IrOpcode.Less:
				below(body, a, b, true, at, MAX_DEPTH) ? 1 : below(body, b, a, false, at, MAX_DEPTH) ? 0 : -1;
			case IrOpcode.LessEqual:
				below(body, a, b, false, at, MAX_DEPTH) ? 1 : below(body, b, a, true, at, MAX_DEPTH) ? 0 : -1;
			// Between a value that is not negative and one above it, both orders agree.
			case IrOpcode.UnsignedLess:
				nonnegative(body, a, at, MAX_DEPTH) && below(body, a, b, true, at, MAX_DEPTH) ? 1
					: nonnegative(body, b, at, MAX_DEPTH) && below(body, b, a, false, at, MAX_DEPTH) ? 0 : -1;
			case IrOpcode.UnsignedLessEqual:
				nonnegative(body, a, at, MAX_DEPTH) && below(body, a, b, false, at, MAX_DEPTH) ? 1
					: nonnegative(body, b, at, MAX_DEPTH) && below(body, b, a, true, at, MAX_DEPTH) ? 0 : -1;
			default: -1;
		};
	}

	/** The value the `Equal` at `row` compares with null, or none. */
	static function nullTested(body:IrBody, row:Int):IrValueId {
		if (body.opcode(row) != IrOpcode.Equal)
			return IrValueId.of(-1);
		var a = body.operand(row, 0), b = body.operand(row, 1);
		return isNull(body, b) ? a : isNull(body, a) ? b : IrValueId.of(-1);
	}

	static function isNull(body:IrBody, value:IrValueId):Bool {
		var row = body.definingRow(value);
		return row >= 0 && body.opcode(row) == IrOpcode.ConstNull;
	}

	/** Whether a branch that dominates `at` found `value` not null. */
	function knownNotNull(body:IrBody, value:IrValueId, at:Int):Bool {
		var target = at;
		for (_ in 0...MAX_WALK) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				return false;
			if (armTo(body, guard, target) == 1) {
				var row = conditionOf(body, guard);
				if (row >= 0 && nullTested(body, row) == value)
					return true;
			}
			target = guard;
		}
		return false;
	}

	/** Which arm of `guard`'s branch every path into `target` takes last: 0, 1, or -1 when that is not known. */
	function armTo(body:IrBody, guard:Int, target:Int):Int {
		var row = body.terminatorRow(graph.indexOf(guard));
		if (row < 0 || body.opcode(row) != IrOpcode.Branch)
			return -1;
		var yes = body.successor(row, 0), no = body.successor(row, 1);
		if (yes == no || (target != yes && target != no))
			return -1;
		for (index in 0...graph.predecessorCount(target)) {
			var from = graph.predecessor(target, index);
			if (from != guard && graph.isReachable(from) && !graph.dominates(target, from))
				return -1;
		}
		return target == yes ? 0 : 1;
	}

	/** The row of the condition block `guard` branches on, or -1. */
	static function conditionRow(body:IrBody, terminator:Int):Int
		return body.definingRow(body.operand(terminator, 0));

	inline function conditionOf(body:IrBody, guard:Int):Int
		return conditionRow(body, body.terminatorRow(graph.indexOf(guard)));

	/**
	 * Whether `a < b` (`strict`) or `a <= b` holds at the end of block `at`, both signed: from the constants, a dominating branch
	 * that says so of `a` and of `b` or something at most `b`, or, where `b` is a phi, for each value it takes.
	 */
	function below(body:IrBody, a:IrValueId, b:IrValueId, strict:Bool, at:Int, depth:Int):Bool {
		if (a == b)
			return !strict;
		var low = constant(body, a), high = constant(body, b);
		if (low != null && high != null)
			return strict ? low < high : low <= high;
		if (low != null && (strict ? low < 0 : low <= 0) && nonnegative(body, b, at, depth))
			return true;
		// `a <= b - 1` is `a < b`: with some `a` below it, `b - 1` does not wrap.
		if (!strict) {
			var more = oneMoreThan(body, b);
			if (more.exists() && below(body, a, more, true, at, depth))
				return true;
		}
		var target = at;
		for (_ in 0...MAX_WALK) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var arm = armTo(body, guard, target);
			if (arm >= 0) {
				var row = conditionOf(body, guard);
				if (row >= 0) {
					var known = relation(body, row, arm, a, true);
					if (known != UNRELATED) {
						var limit = other(body, row, a), knownStrict = known == STRICT;
						if (limit == b && (knownStrict || !strict))
							return true;
						var bound = constant(body, limit);
						if (bound != null && high != null
							&& (knownStrict && !strict ? bound - 1 <= high : knownStrict || !strict
							? bound <= high : bound < high)
							&& !(knownStrict && bound == INT32_MIN))
							return true;
						if (depth > 0 && limit != b && below(body, limit, b, strict && !knownStrict, at, depth - 1))
							return true;
					}
				}
			}
			target = guard;
		}
		return depth > 0 && belowEachInput(body, a, b, strict, at, depth - 1);
	}

	static inline final INT32_MIN = -2147483648;

	/** `below` for the phi `b` of a block that is no loop's header: `a` is below each value it may be, where it takes it. */
	function belowEachInput(body:IrBody, a:IrValueId, b:IrValueId, strict:Bool, at:Int, depth:Int):Bool
		return eachInput(body, a, at, (value, from) -> below(body, value, b, strict, from, depth))
			|| eachInput(body, b, at,
			(value, from) -> below(body, a, value, strict, from, depth) && definedBefore(body, a, b));

	/** Whether `value` is there before the block of the phi `phi` is entered, so that the phi's inputs can be compared with it. */
	function definedBefore(body:IrBody, value:IrValueId, phi:IrValueId):Bool {
		var row = body.definingRow(value);
		if (row < 0)
			return true;
		var home = blockOf(body, row), join = blockOf(body, body.definingRow(phi));
		return home != join && graph.dominates(home, join);
	}

	/** Whether `value` is a phi, of a block no edge comes back to, and `holds` of each value it takes at the block it comes from. */
	function eachInput(body:IrBody, value:IrValueId, at:Int, holds:(IrValueId, Int) -> Bool):Bool {
		var row = body.definingRow(value);
		if (row < 0 || body.opcode(row) != IrOpcode.Phi)
			return false;
		var join = blockOf(body, row), any = false;
		if (!graph.dominates(join, at))
			return false;
		for (index in 0...body.operandCount(row)) {
			var from = body.auxInt(row, index);
			if (!graph.isReachable(from))
				continue;
			if (graph.dominates(join, from) || !holds(body.operand(row, index), from))
				return false;
			any = true;
		}
		return any;
	}

	/** The id of the block that holds `row`. */
	function blockOf(body:IrBody, row:Int):Int {
		if (homes.length == 0) {
			IrPassScratch.filledInts(homes, body.rowLimit(), -1);
			for (block in 0...body.blockCount()) {
				var id = body.blockId(block), at = body.firstRow(block);
				while (at >= 0) {
					homes[at] = id;
					at = body.nextRow(at);
				}
			}
		}
		return homes[row];
	}

	static inline final UNRELATED = 0;
	static inline final STRICT = 1;
	static inline final LOOSE = 2;

	/** What taking arm `arm` of a branch on the comparison `row` says of `value`: that it is below (`under`) or above the other operand. */
	function relation(body:IrBody, row:Int, arm:Int, value:IrValueId, under:Bool):Int {
		if (body.operandCount(row) != 2)
			return UNRELATED;
		var a = body.operand(row, 0), b = body.operand(row, 1), op = body.opcode(row);
		if ((a != value && b != value) || a == b || !isInt(body, a) || !isInt(body, b))
			return UNRELATED;
		// Which operand is the lower one, and whether they may be equal.
		var lower = arm == 0 ? a : b;
		var kind = switch op {
			case IrOpcode.Less: arm == 0 ? STRICT : LOOSE;
			case IrOpcode.LessEqual: arm == 0 ? LOOSE : STRICT;
			// Signed as well when the upper operand is not negative.
			case IrOpcode.UnsignedLess if (triviallyNonnegative(body, arm == 0 ? b : a)): arm == 0 ? STRICT : LOOSE;
			case IrOpcode.UnsignedLessEqual if (triviallyNonnegative(body, arm == 0 ? b : a)):
				arm == 0 ? LOOSE : STRICT;
			default: UNRELATED;
		};
		return (lower == value) == under ? kind : UNRELATED;
	}

	static inline function other(body:IrBody, row:Int, value:IrValueId):IrValueId
		return body.operand(row, 0) == value ? body.operand(row, 1) : body.operand(row, 0);

	/** Whether `value` is at least zero at the end of block `at`. */
	function nonnegative(body:IrBody, value:IrValueId, at:Int, depth:Int):Bool {
		if (triviallyNonnegative(body, value))
			return true;
		if (depth <= 0)
			return false;
		var target = at;
		for (_ in 0...MAX_WALK) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var arm = armTo(body, guard, target);
			if (arm >= 0) {
				var row = conditionOf(body, guard);
				if (row >= 0) {
					var known = relation(body, row, arm, value, false);
					if (known != UNRELATED) {
						var limit = other(body, row, value), bound = constant(body, limit);
						if (bound != null
							? bound >= (known == STRICT ? -1 : 0) : nonnegative(body, limit, at, depth - 1))
							return true;
					}
					// `value` below a number that is not negative, unsigned.
					if (arm == 0 && (body.opcode(row) == IrOpcode.UnsignedLess
						|| body.opcode(row) == IrOpcode.UnsignedLessEqual)
						&& body.operand(row, 0) == value && triviallyNonnegative(body, body.operand(row, 1)))
						return true;
				}
			}
			target = guard;
		}
		return countsUp(body, value, depth - 1)
			|| eachInput(body, value, at, (input, from) -> nonnegative(body, input, from, depth - 1));
	}

	/**
	 * Whether `value` is a loop's counter that never is negative: `phi(start, value + step)`, or `phi + 1` where the phi is
	 * `phi(start - 1, value)`. It starts at zero or more, and wherever it is counted up it is known to be too low to overflow.
	 */
	function countsUp(body:IrBody, value:IrValueId, depth:Int):Bool {
		var row = body.definingRow(value);
		if (row < 0)
			return false;
		var phi = row, before = false;
		if (body.opcode(row) == IrOpcode.Add) {
			var base = constant(body, body.operand(row, 1)) == 1 ? body.operand(row, 0)
				: constant(body, body.operand(row, 0)) == 1 ? body.operand(row, 1) : IrValueId.of(-1);
			phi = base.exists() ? body.definingRow(base) : -1;
			before = true;
		}
		if (phi < 0 || body.opcode(phi) != IrOpcode.Phi)
			return false;
		var header = blockOf(body, phi), counted = false;
		for (index in 0...body.operandCount(phi)) {
			var from = body.auxInt(phi, index), input = body.operand(phi, index);
			if (!graph.isReachable(from))
				continue;
			if (graph.dominates(header, from)) {
				var step = before ? (input == value ? 1 : -1) : stepFrom(body, input, value);
				if (step < 0 || (step > 0 && highest(body, value, from) > INT32_MAX - step))
					return false;
				counted = true;
			} else if (before ? !startsAfter(body, input, from, depth) : !nonnegative(body, input, from, depth))
				return false;
		}
		return counted;
	}

	/** Whether `start + 1` is at least zero, and does not overflow, at the end of block `at`. */
	function startsAfter(body:IrBody, start:IrValueId, at:Int, depth:Int):Bool {
		var literal = constant(body, start);
		if (literal != null)
			return literal >= -1 && literal < INT32_MAX;
		var more = oneMoreThan(body, start);
		if (more.exists() && nonnegative(body, more, at, depth))
			return true;
		return highest(body, start, at) < INT32_MAX && nonnegative(body, start, at, depth);
	}

	/** `x` when `value` is `x - 1`. */
	static function oneMoreThan(body:IrBody, value:IrValueId):IrValueId {
		var row = body.definingRow(value);
		if (row >= 0) {
			if (body.opcode(row) == IrOpcode.Sub && constant(body, body.operand(row, 1)) == 1)
				return body.operand(row, 0);
			if (body.opcode(row) == IrOpcode.Add && constant(body, body.operand(row, 1)) == -1)
				return body.operand(row, 0);
		}
		return IrValueId.of(-1);
	}

	/** How much more than `value` `next` is, when that is a constant and not negative; else -1. */
	static function stepFrom(body:IrBody, next:IrValueId, value:IrValueId):Int {
		if (next == value)
			return 0;
		var row = body.definingRow(next);
		if (row < 0 || body.opcode(row) != IrOpcode.Add)
			return -1;
		var step = body.operand(row, 0) == value ? constant(body, body.operand(row, 1))
			: body.operand(row, 1) == value ? constant(body, body.operand(row, 0)) : null;
		return step != null && step > 0 ? step : -1;
	}

	/** The most `value` can be at the end of block `at`, from the branches that dominate it. */
	function highest(body:IrBody, value:IrValueId, at:Int):Int {
		var most = INT32_MAX, target = at;
		for (_ in 0...MAX_WALK) {
			var guard = graph.immediateDominator(target);
			if (guard < 0 || guard == target)
				break;
			var arm = armTo(body, guard, target);
			if (arm >= 0) {
				var row = conditionOf(body, guard);
				if (row >= 0) {
					var known = relation(body, row, arm, value, true);
					if (known != UNRELATED) {
						var bound = constant(body, other(body, row, value));
						// A branch no value satisfies says nothing.
						var limit = bound == null ? INT32_MAX : bound;
						if (known == STRICT && limit > INT32_MIN)
							limit--;
						if (limit < most)
							most = limit;
					}
				}
			}
			target = guard;
		}
		return most;
	}

	static function triviallyNonnegative(body:IrBody, value:IrValueId):Bool {
		var row = body.definingRow(value);
		if (row < 0)
			return false;
		return switch body.opcode(row) {
			case IrOpcode.ConstInt: body.aux(row) >= 0;
			case IrOpcode.ArraySize: true;
			case IrOpcode.BitAnd:
				var a = constant(body, body.operand(row, 0)), b = constant(body, body.operand(row, 1));
				(a != null && a >= 0) || (b != null && b >= 0);
			case IrOpcode.UnsignedShiftRight:
				var by = constant(body, body.operand(row, 1));
				by != null && by >= 1 && by <= 31;
			default: false;
		};
	}

	static function constant(body:IrBody, value:IrValueId):Null<Int> {
		var row = body.definingRow(value);
		return row >= 0 && body.opcode(row) == IrOpcode.ConstInt ? body.aux(row) : null;
	}

	static inline function isInt(body:IrBody, value:IrValueId):Bool
		return switch body.valueType(value) {
			case I32: true;
			default: false;
		};

	function fold(body:IrBody, scratch:IrPassScratch):Void {
		var at = 0;
		while (at < folds.length) {
			var block = body.blockIndex(folds[at]), row = body.terminatorRow(block);
			conditions.push(body.operand(row, 0));
			jumpInstead(body, block, row, body.successor(row, folds[at + 1]));
			lastFolded++;
			at += 2;
		}
		IrSccp.dropUnreached(body, scratch);
	}

	static function jumpInstead(body:IrBody, block:Int, row:Int, target:Int):Void {
		var where = body.position(row);
		body.beginRow();
		body.linkAfter(block, row, body.endRow(IrOpcode.Jump, IrValueId.of(-1), target, where));
		body.removeRow(block, row);
	}

	/** Removes the comparisons whose branches went, where nothing else reads them. */
	function dropConditions(body:IrBody):Void {
		marks.clear();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (index in 0...body.operandCount(row))
					marks.add(body.operand(row, index));
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount())
			marks.add(body.bindingValue(index));
		for (value in conditions) {
			if (!marks.add(value))
				continue;
			var row = body.definingRow(value), block = row < 0 ? -1 : body.blockIndex(blockOf(body, row));
			if (block >= 0)
				body.removeRow(block, row);
		}
	}

	// ---- Hoisting ----

	/**
	 * Finds the null checks `hoist` can move before `loop` (`tests`), following its first iteration from the header, and the
	 * loop's own condition when that comes first (`guard`).
	 */
	function findHoists(body:IrBody, loops:IrLoopForest, loop:Int):Void {
		tests.truncate(0);
		guard = -1;
		var header = loops.header(loop), entry = entryOf(body, header);
		if (entry < 0)
			return;
		var block = header;
		for (_ in 0...MAX_PATH) {
			var index = graph.indexOf(block), terminator = body.terminatorRow(index), row = body.firstRow(index);
			while (row >= 0 && row != terminator) {
				if (!unobservable(body, row))
					return;
				row = body.nextRow(row);
			}
			if (terminator < 0)
				return;
			var next = -1;
			if (body.opcode(terminator) == IrOpcode.Jump)
				next = body.successor(terminator, 0);
			else if (body.opcode(terminator) == IrOpcode.Branch) {
				var condition = conditionRow(body, terminator), trap = trapArm(body, terminator);
				if (condition < 0)
					return;
				var value = nullTested(body, condition);
				if (trap == 0 && value.exists() && definedOutside(body, loops, loop, value)
					&& standsAlone(body, body.successor(terminator, 0))) {
					tests.push(block);
					next = body.successor(terminator, 1);
				} else if (guard < 0 && tests.length == 0) {
					var yes = loops.contains(loop, body.successor(terminator, 0)),
						no = loops.contains(loop, body.successor(terminator, 1));
					if (yes == no || !computable(body, loops, loop, header, body.operand(terminator, 0), 0))
						return;
					guard = block;
					guardArm = yes ? 0 : 1;
					next = body.successor(terminator, guardArm);
				}
			}
			if (next < 0 || next == header || loops.loopOf(next) != loop)
				return;
			block = next;
		}
	}

	/** The one block outside the loop of `header` that enters it, when it does nothing else; else -1. */
	function entryOf(body:IrBody, header:Int):Int {
		var entry = -1;
		for (index in 0...graph.predecessorCount(header)) {
			var from = graph.predecessor(header, index);
			if (!graph.isReachable(from) || graph.dominates(header, from))
				continue;
			if (entry >= 0)
				return -1;
			entry = from;
		}
		if (entry < 0)
			return -1;
		var row = body.terminatorRow(graph.indexOf(entry));
		return row >= 0 && body.opcode(row) == IrOpcode.Jump ? entry : -1;
	}

	/** Whether leaving `row` out before a throw shows nowhere: it computes a value and cannot throw itself. */
	static function unobservable(body:IrBody, row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.Less, IrOpcode.LessEqual: true;
			case IrOpcode.Equal: IrEffectQueries.isPureEqual(body, row);
			case IrOpcode.PointerOffset: true;
			case IrOpcode.MemoryLoad: throughHeld(body, body.operand(row, 0));
			case IrOpcode.Call: IrEffectQueries.isBytesHeld(body, row);
			case opcode: IrDeadPureValues.removableOpcode(opcode);
		};

	/** Whether `pointer` is into memory `__bytes_held` answered for, which only its checked readers go through: a load there cannot fault. */
	static function throughHeld(body:IrBody, pointer:IrValueId):Bool {
		var row = body.definingRow(pointer);
		for (_ in 0...8) {
			if (row < 0 || body.opcode(row) != IrOpcode.PointerOffset)
				break;
			row = body.definingRow(body.operand(row, 0));
		}
		return row >= 0 && IrEffectQueries.isBytesHeld(body, row);
	}

	function definedOutside(body:IrBody, loops:IrLoopForest, loop:Int, value:IrValueId):Bool {
		var row = body.definingRow(value);
		return row < 0 || !loops.contains(loop, blockOf(body, row));
	}

	/** Whether the throwing block `id` reads nothing, so that it can be entered from before the loop as well. */
	function standsAlone(body:IrBody, id:Int):Bool {
		var row = body.firstRow(graph.indexOf(id));
		while (row >= 0) {
			if (body.operandCount(row) > 0)
				return false;
			row = body.nextRow(row);
		}
		return true;
	}

	/** Whether what `value` is in the loop's first iteration can be computed before it (`computed`). */
	function computable(body:IrBody, loops:IrLoopForest, loop:Int, header:Int, value:IrValueId, depth:Int):Bool {
		if (definedOutside(body, loops, loop, value))
			return true;
		var row = body.definingRow(value);
		return switch body.opcode(row) {
			case IrOpcode.ConstInt: true;
			case IrOpcode.Phi: blockOf(body, row) == header;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.UnsignedLess,
				IrOpcode.UnsignedLessEqual:
				depth < 4 && isInt(body, body.operand(row, 0)) && isInt(body, body.operand(row, 1))
					&& computable(body, loops, loop, header, body.operand(row, 0), depth + 1)
					&& computable(body, loops, loop, header, body.operand(row, 1), depth + 1);
			default: false;
		};
	}

	/** Adds to the end of block `block` what `value` is in the first iteration of the loop `header` heads, entered from `entry`. */
	function computed(body:IrBody, block:Int, header:Int, entry:Int, value:IrValueId):IrValueId {
		var row = body.definingRow(value);
		if (row < 0 || graph.dominates(blockOf(body, row), entry))
			return value;
		var opcode = body.opcode(row), where = body.position(row);
		if (opcode == IrOpcode.Phi) {
			for (index in 0...body.operandCount(row))
				if (body.auxInt(row, index) == entry)
					return body.operand(row, index);
			throw new compiler.core.InternalError("A loop's phi has no value from before the loop");
		}
		if (opcode == IrOpcode.ConstInt)
			return add(body, block, opcode, body.aux(row), body.valueTypeId(value), where);
		var a = computed(body, block, header, entry, body.operand(row, 0)),
			b = computed(body, block, header, entry, body.operand(row, 1));
		return add(body, block, opcode, body.aux(row), body.valueTypeId(value), where, a, b);
	}

	static function add(body:IrBody, block:Int, opcode:IrOpcode, aux:Int, type:Int, where:IrPosition, ?a:IrValueId,
			?b:IrValueId):IrValueId {
		var output = body.newValue("", type);
		body.beginRow();
		if (a != null)
			body.pushOperand(a);
		if (b != null)
			body.pushOperand(b);
		body.linkBefore(block, -1, body.endRow(opcode, output, aux, where));
		return output;
	}

	static function branch(body:IrBody, block:Int, condition:IrValueId, yes:Int, no:Int, where:IrPosition):Void {
		body.beginRow();
		body.pushOperand(condition);
		var arms = body.pushInt(yes);
		body.pushInt(no);
		body.linkBefore(block, -1, body.endRow(IrOpcode.Branch, IrValueId.of(-1), arms, where));
	}

	/**
	 * Makes the checks of `tests` between the loop's entry and its header, each in a block of its own, in their order: after the
	 * loop's condition, when `guard` is the block that asks it, which goes to the header when it says the loop does not run.
	 */
	function hoist(body:IrBody, header:Int):Void {
		var entry = entryOf(body, header), id = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= id)
				id = body.blockId(block) + 1;
		var first = id, enter = first + tests.length, from = body.blockIndex(entry);
		for (offset in 0...tests.length + 1)
			body.addBlock(from + 1 + offset, first + offset);
		// What the entry does last: the condition of the first iteration, then the checks or straight into the loop.
		var jump = body.terminatorRow(from), where = body.position(jump);
		body.removeRow(from, jump);
		if (guard >= 0) {
			var terminator = body.terminatorRow(body.blockIndex(guard));
			var runs = computed(body, from, header, entry, body.operand(terminator, 0));
			branch(body, from, runs, guardArm == 0 ? first : enter, guardArm == 0 ? enter : first,
				body.position(terminator));
		} else {
			body.beginRow();
			body.linkBefore(from, -1, body.endRow(IrOpcode.Jump, IrValueId.of(-1), first, where));
		}
		for (index in 0...tests.length) {
			var block = from + 1 + index,
				inLoop = body.blockIndex(tests[index]),
				terminator = body.terminatorRow(inLoop);
			var test = body.operand(terminator, 0), row = body.definingRow(test), value = nullTested(body, row);
			var none = add(body, block, IrOpcode.ConstNull, 0, body.valueTypeId(other(body, row, value)),
				body.position(row));
			var isNone = add(body, block, IrOpcode.Equal, body.aux(row), body.valueTypeId(test), body.position(row),
				value, none);
			branch(body, block, isNone, body.successor(terminator, 0), first + index + 1, body.position(terminator));
			conditions.push(test);
			jumpInstead(body, inLoop, terminator, body.successor(terminator, 1));
			lastHoisted++;
		}
		var last = from + 1 + tests.length;
		body.beginRow();
		body.linkBefore(last, -1, body.endRow(IrOpcode.Jump, IrValueId.of(-1), header, where));
		var row = body.firstRow(body.blockIndex(header));
		while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
			for (index in 0...body.operandCount(row))
				if (body.auxInt(row, index) == entry) {
					body.redirectPhiInput(row, index, enter);
					break;
				}
			row = body.nextRow(row);
		}
	}
}
