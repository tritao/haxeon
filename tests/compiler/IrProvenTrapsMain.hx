import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.cleanup.IrProvenTraps;

/** How the loop of `counted` runs: from `start` by `step` while `index < limit` (`index <= limit` when `inclusive`). */
typedef Loop = {
	final ?start:Int;
	final ?step:Int;
	final ?inclusive:Bool;

	/** The index is counted up before it is tested, as a for-in's is. */
	final ?before:Bool;

	/** What the checks compare the index with: the loop's limit unless given, as an argument. */
	final ?length:Bool;

	/** Whether `n <= length` is tested before the loop. */
	final ?guarded:Bool;

	/** Without the check against the length. */
	final ?lowerOnly:Bool;

	/** The loop ends at this constant instead of `n`. */
	final ?limit:Int;
}

/** `IrProvenTraps`: which checks go, which stay, and that what stays or moves throws when it did before. */
class IrProvenTrapsMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function program(functions:Array<IrFunction>):IrProgram {
		var program = new IrProgram("main");
		var thrower = new IrBuilder();
		thrower.throwValue(thrower.toDyn(thrower.constInt(7)));
		program.functions = functions.concat([thrower.finish("outside", Void, Ordinary)]);
		return program;
	}

	static function outside(b:IrBuilder):Void {
		b.call("outside", [], Void);
		b.unreachable();
	}

	/** The pass on `fn`, and how many checks it folded and hoisted. */
	static function run(fn:IrFunction):{fn:IrFunction, folded:Int, hoisted:Int} {
		var scratch = new IrPassScratch(), pass = IrProvenTraps.worker(), body = fn.encodedBody();
		var edited = pass.run(body, new IrBodyGraph(), scratch,
			() -> IrBodyEdit.acquireBody(body, scratch.bodyBuilder));
		var result = edited == null ? fn : IrFunction.ofOwnedBody(edited, fn);
		return {fn: result, folded: pass.lastFolded, hoisted: pass.lastHoisted};
	}

	/** What `fn(arguments)` gives, or -1 when it throws; the program is verified first. */
	static function outcome(fn:IrFunction, arguments:Array<Int>):Int {
		var driver = new IrBuilder();
		driver.returnValue(driver.call(fn.name, [for (argument in arguments) driver.constInt(argument)], I32));
		var program = program([driver.finish("main", I32, Ordinary), fn]);
		IrVerifier.verify(program);
		var result:Dynamic = -1;
		try {
			result = new IrInterpreter(program).run("main", []);
		} catch (_:Exception) {}
		return result;
	}

	/**
	 * `counted(n, length)`: adds up the indices of a loop that checks `index < 0` and `length <= index`, as `ArenaSlice.get` does.
	 */
	static function counted(loop:Loop):IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I32), given = b.argument("length", I32);
		var start = loop.start ?? 0, step = loop.step ?? 1, before = loop.before == true;
		var length = loop.length == true ? given : n;
		var limit = loop.limit == null ? n : b.constInt(loop.limit);
		var none = b.createBlock();
		if (loop.guarded == true) {
			var fits = b.createBlock();
			b.branch(b.less(given, n), none, fits);
			b.select(fits);
		}
		var entry = b.currentBlock(),
			header = b.createBlock(),
			first = b.createBlock(),
			second = b.createBlock(),
			inside = b.createBlock(),
			trap = b.createBlock(),
			exit = b.createBlock();
		var from = b.constInt(before ? start - step : start), zero = b.constInt(0);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: entry.id, value: from}],
			sums:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var phi = b.phi(I32, indices), sum = b.phi(I32, sums);
		var index = before ? b.add(phi, b.constInt(step)) : phi;
		b.branch(loop.inclusive == true ? b.lessEqual(index, limit) : b.less(index, limit), first, exit);
		b.select(first);
		b.branch(b.less(index, b.constInt(0)), trap, second);
		b.select(second);
		if (loop.lowerOnly == true)
			b.jump(inside);
		else
			b.branch(b.lessEqual(length, index), trap, inside);
		b.select(inside);
		var added = b.add(sum, index);
		sums.push({block: inside.id, value: added});
		indices.push({block: inside.id, value: before ? index : b.add(index, b.constInt(step))});
		b.jump(header);
		b.select(trap);
		outside(b);
		b.select(exit);
		b.returnValue(sum);
		b.select(none);
		b.returnValue(b.constInt(-2));
		return b.finish("counted", I32, Ordinary);
	}

	static function checkCounted(name:String, loop:Loop, folded:Int, inputs:Array<Array<Int>>):Void {
		var fn = counted(loop), result = run(fn);
		expect(result.folded == folded, '$name: folded ${result.folded} checks, not $folded');
		for (input in inputs) {
			var was = outcome(fn, input), now = outcome(result.fn, input);
			expect(was == now, '$name$input: gave $was, now $now');
		}
	}

	static function testCounted():Void {
		var sizes = [[0, 0], [-3, 0], [1, 1], [5, 5]], both = [[5, 5], [5, 3], [3, 5], [0, 0], [2, -1]];
		checkCounted("up to the length", {}, 2, sizes);
		checkCounted("counted before the test", {before: true}, 2, sizes);
		checkCounted("from 3", {start: 3}, 2, sizes);
		checkCounted("the limit is known to be at most the length", {length: true, guarded: true}, 2, both);
		// What is not known stays: each of these throws for one of its inputs.
		checkCounted("another length", {length: true}, 1, both);
		checkCounted("from -1", {start: -1}, 1, sizes);
		checkCounted("counted before the test from -1", {start: -1, before: true}, 1, sizes);
		// The check that stays keeps the index under the length, so that counting it up does not overflow.
		checkCounted("up to and with the length", {inclusive: true}, 1, sizes);
		checkCounted("up to and with a constant", {inclusive: true, limit: 4, length: true}, 1, both);
		// A step of 2 from just below the greatest Int is over it.
		checkCounted("by 2", {step: 2}, 1, sizes);
		checkCounted("by 2 to a constant", {step: 2, limit: 6, length: true}, 1, both.concat([[0, 6]]));
	}

	/** A counter that does pass the greatest Int is negative then, and the check that finds it stays. */
	static function testOverflow():Void {
		var max = 0x7FFFFFFF;
		function overflows(name:String, loop:Loop):Void {
			var fn = counted(loop), result = run(fn);
			expect(result.folded == 0, '$name: lost ${result.folded} checks');
			expect(outcome(fn, [max, 0]) == -1 && outcome(result.fn, [max, 0]) == -1, '$name: does not throw');
		}
		overflows("up to and with a number", {start: max - 2, inclusive: true, lowerOnly: true});
		overflows("up to and with the greatest Int", {start: max - 2, inclusive: true, limit: max, lowerOnly: true});
		overflows("counted before the test", {start: max - 2, inclusive: true, before: true, lowerOnly: true});
		overflows("by 3", {start: max - 2, step: 3, lowerOnly: true});
		// Under a number, one more is at most that number.
		checkCounted("under a number", {start: max - 2, lowerOnly: true}, 1, [[max, 0], [max - 1, 0]]);
	}

	/** `(index, length)`: a check, then the same one, or its unsigned form, which cannot fail after it. */
	static function testRepeated():Void {
		for (unsigned in [false, true]) {
			var b = new IrBuilder();
			var index = b.argument("index", I32), length = b.argument("length", I32);
			var trap = b.createBlock(), first = b.createBlock(), second = b.createBlock(), third = b.createBlock();
			b.branch(b.less(index, b.constInt(0)), trap, first);
			b.select(first);
			b.branch(b.lessEqual(length, index), trap, second);
			b.select(second);
			b.branch(unsigned ? b.unsignedLess(index, length) : b.less(index, length), third, trap);
			b.select(third);
			b.returnValue(index);
			b.select(trap);
			outside(b);
			var fn = b.finish("repeated", I32, Ordinary), result = run(fn);
			expect(result.folded == 1, 'the repeated check stays (unsigned=$unsigned)');
			for (input in [[-1, 3], [0, 3], [2, 3], [3, 3], [0, 0], [0, -1]])
				expect(outcome(fn, input) == outcome(result.fn, input), 'repeated$input');
		}
	}

	/** A check that always fails is left, and so is one that the other branch of a test is known at. */
	static function testKeepsWhatFails():Void {
		var b = new IrBuilder();
		var index = b.argument("index", I32), length = b.argument("length", I32);
		var over = b.createBlock(), fine = b.createBlock(), trap = b.createBlock(), after = b.createBlock();
		b.branch(b.less(index, length), fine, over);
		b.select(over);
		b.branch(b.lessEqual(length, index), trap, after);
		b.select(after);
		b.returnValue(b.constInt(1));
		b.select(fine);
		b.returnValue(b.constInt(2));
		b.select(trap);
		outside(b);
		var fn = b.finish("fails", I32, Ordinary), result = run(fn);
		expect(result.folded == 0, "a check that always fails was folded");
		expect(outcome(result.fn, [3, 3]) == -1 && outcome(result.fn, [2, 3]) == 2, "a check that always fails");
	}

	/**
	 * `(n, held)`: a loop that tests in each iteration that `pointer`, null unless `held`, is not, after a call when `observable`.
	 */
	static function heldLoop(observable:Bool):IrFunction {
		var b = new IrBuilder();
		var n = b.argument("n", I32), held = b.argument("held", I32);
		var entry = b.currentBlock(),
			makes = b.createBlock(),
			before = b.createBlock(),
			header = b.createBlock(),
			step = b.createBlock(),
			inside = b.createBlock(),
			trap = b.createBlock(),
			exit = b.createBlock();
		var type = Array(I32), none = b.constNull(type);
		b.branch(b.less(b.constInt(0), held), makes, before);
		b.select(makes);
		var made = b.newArray(b.constInt(1), type);
		b.jump(before);
		b.select(before);
		var pointer = b.phi(type, [{block: entry.id, value: none}, {block: makes.id, value: made}]);
		var from = b.constInt(-1), zero = b.constInt(0);
		b.jump(header);
		b.select(header);
		var indices:Array<IrPhiInput> = [{block: before.id, value: from}],
			sums:Array<IrPhiInput> = [{block: before.id, value: zero}];
		var phi = b.phi(I32, indices), sum = b.phi(I32, sums), index = b.add(phi, b.constInt(1));
		b.branch(b.less(index, n), step, exit);
		b.select(step);
		if (observable)
			b.call("seen", [], Void);
		b.branch(b.equal(pointer, b.constNull(type)), trap, inside);
		b.select(inside);
		indices.push({block: inside.id, value: index});
		sums.push({block: inside.id, value: b.add(sum, index)});
		b.jump(header);
		b.select(trap);
		outside(b);
		b.select(exit);
		b.returnValue(sum);
		return b.finish("held", I32, Ordinary);
	}

	static function natives(program:IrProgram):IrProgram {
		program.natives = [
			{
				name: "__array_alloc_i32",
				library: "haxeon_runtime",
				symbol: "__array_alloc_i32",
				arguments: [I32],
				result: Array(I32)
			}
		];
		return program;
	}

	static function heldOutcome(fn:IrFunction, n:Int, held:Int):Int {
		var driver = new IrBuilder(), seen = new IrBuilder();
		driver.returnValue(driver.call(fn.name, [driver.constInt(n), driver.constInt(held)], I32));
		seen.returnVoid();
		var program = natives(program([
			driver.finish("main", I32, Ordinary),
			fn,
			seen.finish("seen", Void, Ordinary)
		]));
		IrVerifier.verify(program);
		var result:Dynamic = -1;
		try {
			result = new IrInterpreter(program).run("main", []);
		} catch (_:Exception) {}
		return result;
	}

	static function nullTestsInLoops(body:IrBody):Int {
		var graph = new IrBodyGraph().reset(body), loops = graph.loopForest(), count = 0;
		for (block in 0...body.blockCount()) {
			var row = body.terminatorRow(block);
			if (row >= 0 && body.opcode(row) == IrOpcode.Branch && loops.loopOf(body.blockId(block)) >= 0
				&& body.opcode(body.definingRow(body.operand(row, 0))) == IrOpcode.Equal)
				count++;
		}
		return count;
	}

	static function testHoist():Void {
		var fn = heldLoop(false), result = run(fn);
		expect(result.hoisted == 1 && nullTestsInLoops(result.fn.encodedBody()) == 0,
			"the null test stays in the loop");
		// No iteration, no throw: the loop's condition is asked before the test.
		for (n in [-1, 0, 1, 4])
			for (held in 0...2) {
				var was = heldOutcome(fn, n, held), now = heldOutcome(result.fn, n, held);
				expect(was == now && (was == -1) == (n > 0 && held == 0), 'held($n, $held): gave $was, now $now');
			}
		// A call before the test runs once before the throw, so the test stays after it.
		var seen = heldLoop(true), kept = run(seen);
		expect(kept.hoisted == 0 && nullTestsInLoops(kept.fn.encodedBody()) == 1, "the null test passed a call");
	}

	public static function main():Void {
		testCounted();
		testOverflow();
		testRepeated();
		testKeepsWhatFails();
		testHoist();
		println("OK");
	}
}
