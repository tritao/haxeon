import std.Exception;
import std.async.AsyncLoop;
import std.async.Future;
import std.async.Promise;

/**
 * `super.method()` in a closure, a local function or an `async` method calls the base's body on the method's own object, however
 * deep the closure is, whenever it runs, and in whatever class the object is.
 */
struct Pair {
	public final a:Int;
	public final b:Float;
}

class Base {
	public var total = 0;

	public function new() {}

	public function add(n:Int):Int {
		total += n;
		return total;
	}

	public function name():String
		return "base";

	public function scaled(n:Int, by:Int = 3):Int
		return n * by;

	public function pair(a:Int):Pair
		return new Pair(a, a + 0.5);

	public function fail():Int
		throw new Exception("base failed");

	public async function wait(n:Int):Future<Int> {
		await tick();
		total += n;
		return total;
	}
}

class Middle extends Base {
	public function new()
		super();

	override public function name():String
		return "middle:" + super.name();
}

class Derived extends Middle {
	public function new()
		super();

	/** Each override differs from the base's, so a call that dispatched would show. */
	override public function add(n:Int):Int
		return -1000;

	override public function name():String
		return "derived";

	override public function scaled(n:Int, by:Int = 5):Int
		return -1;

	override public function pair(a:Int):Pair
		return new Pair(-1, -1.0);

	override public function fail():Int
		return 0;

	override public async function wait(n:Int):Future<Int> {
		final before = await super.wait(n);
		await tick();
		return before + await super.wait(1);
	}

	/** `super` is all the closure uses of its object. */
	public function adder():Int->Int
		return n -> super.add(n);

	public function nested():() -> (() -> String)
		return () -> () -> super.name();

	public function local(n:Int):Int {
		function step(left:Int):Int
			return left == 0 ? 0 : super.scaled(left) + step(left - 1);
		return step(n);
	}

	public function each(values:Array<Int>):Int {
		var last = 0;
		for (action in [for (value in values)() -> super.add(value)])
			last = action();
		return last;
	}

	public function pairs():Int->Pair
		return a -> super.pair(a);

	public function caught():String {
		final attempt = () -> super.fail();
		try {
			attempt();
		} catch (error:Exception) {
			return error.message;
		}
		return "none";
	}

	/** Before, between and after awaits, with an argument that waits, in a `try` and in a closure of the async body. */
	public async function work():Future<Int> {
		var sum = super.add(1);
		await tick();
		sum += super.add(await later(2));
		for (index in 0...2) {
			await tick();
			sum += super.scaled(index);
		}
		final inner = () -> super.name().byteLength();
		await tick();
		sum += inner();
		try {
			await tick();
			super.fail();
		} catch (error:Exception) {
			sum += error.message.byteLength();
		}
		final pair = super.pair(await later(4));
		return sum + pair.a;
	}

	/** An `async` lambda has the object of the method around it. */
	public function lambda():(Int) -> Future<Int>
		return async (n: Int) -> {
			await tick();
			return super.add(n);
		};
}

/** An overriding class below: `super` in `Derived` is still `Middle`. */
class Leaf extends Derived {
	public function new()
		super();

	override public function name():String
		return "leaf";
}

class Cell<T> {
	var value:T;

	public function new(value:T)
		this.value = value;

	public function swap(next:T):T {
		final old = value;
		value = next;
		return old;
	}
}

/** The base is specialized for what the class's argument is. */
class Counted<T> extends Cell<T> {
	public var swaps = 0;

	public function new(value:T)
		super(value);

	override public function swap(next:T):T {
		swaps++;
		final change = () -> super.swap(next);
		return change();
	}

	public async function swapLater(next:T):Future<T> {
		await tick();
		return super.swap(next);
	}
}

function tick():Future<Void> {
	final promise = new Promise<Void>(), driver = AsyncLoop.current();
	if (driver == null)
		throw new Exception("no loop");
	driver.schedule(() -> promise.complete());
	return promise.future;
}

async function later(n:Int):Future<Int> {
	await tick();
	return n;
}

function closures():Int {
	final derived = new Derived(), leaf = new Leaf();
	final add = derived.adder();
	if (add(4) != 4 || add(5) != 9 || derived.total != 9)
		return 1;
	if (derived.nested()()() != "middle:base" || leaf.nested()()() != "middle:base")
		return 2;
	if (derived.local(4) != 30)
		return 3;
	if (derived.each([1, 2, 3]) != 15 || leaf.each([7]) != 7)
		return 4;
	final pair = derived.pairs()(6);
	if (pair.a != 6 || pair.b != 6.5)
		return 5;
	if (derived.caught() != "base failed")
		return 6;
	final text = new Counted("one"), number = new Counted(1.5);
	if (text.swap("four").byteLength() != 3 || text.swap("").byteLength() != 4 || text.swaps != 2)
		return 7;
	if (number.swap(2.5) != 1.5 || number.swap(0) != 2.5)
		return 8;
	return 0;
}

async function awaits():Future<Int> {
	final leaf = new Leaf();
	// 1 + 3 + (0 + 3) + 11 + 11 + 4
	if (await leaf.work() != 33 || leaf.total != 3)
		return 20;
	if (await leaf.lambda()(4) != 7)
		return 21;
	// 7 + 5, then one more
	if (await leaf.wait(5) != 25 || leaf.total != 13)
		return 22;
	final text = new Counted("one");
	if ((await text.swapLater("four")).byteLength() != 3 || (await text.swapLater("")).byteLength() != 4)
		return 23;
	return 42;
}

function main():Int {
	final failed = closures();
	return failed != 0 ? failed : AsyncLoop.run(awaits);
}
