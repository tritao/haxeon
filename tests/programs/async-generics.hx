import std.Comparison;
import std.Exception;
import std.async.AsyncLoop;
import std.async.Future;
import std.async.Promise;

/** An `async` function's own type parameters, and those of its class, live across its `await`s as any other type does. */
struct Point implements Comparable {
	public final x:Int;
	public final y:Int;
}

struct Named {
	public final name:String;
	public final at:Point;
}

class Item {
	public var count:Int;

	public function new(count:Int)
		this.count = count;
}

class CodeError extends Exception {
	public final code:Int;

	public function new(code:Int) {
		super("code");
		this.code = code;
	}
}

/** Settles in a later turn of the loop, as a timer does. */
function tick():Future<Void> {
	final promise = new Promise<Void>(), driver = AsyncLoop.current();
	if (driver == null)
		throw new Exception("no loop");
	driver.schedule(() -> promise.complete());
	return promise.future;
}

/** Ends without an `await`, before its first one, or after it. */
async function id<T>(x:T):Future<T>
	return x;

async function early<T>(x:T, waits:Bool):Future<T> {
	if (!waits)
		return x;
	await tick();
	return x;
}

async function late<T>(x:T):Future<T> {
	await tick();
	return x;
}

/** Its result is what its body answers. */
async function inferred<T>(x:T) {
	await tick();
	return x;
}

/** Awaits other generic functions, of its own parameter and of another type, with a local of type `T` written between. */
async function chained<T>(x:T, other:T):Future<T> {
	var last = await id(other);
	last = await late(last);
	final many = await late([x, last]);
	last = await early(many[0], true);
	return await inferred(last);
}

async function largest<T:Comparable>(values:Array<T>):Future<T> {
	var best = values[0];
	for (value in values) {
		await tick();
		if (Comparison.compare(value, best) > 0)
			best = value;
	}
	return best;
}

async function counted<T:Item>(item:T):Future<T> {
	await tick();
	item.count++;
	return item;
}

async function pair<A, B>(a:A, b:B):Future<{first:B, second:A}> {
	final first = await late(b);
	return {first: first, second: a};
}

async function firstOf<T>(x:Null<T>, fallback:T):Future<T> {
	await tick();
	return x ?? fallback;
}

async function each<T>(items:Array<T>, escaping work:T->Future<Void>):Future<Void> {
	for (item in items)
		await work(item);
}

async function mapped<T, U>(items:Array<T>, escaping work:T->Future<U>):Future<Array<U>> {
	final made:Array<U> = [];
	await each(items, async item -> made.push(await work(item)));
	return made;
}

/** What the work throws, before or after it waited, answers `fallback`, once the cleanups ran. */
async function guarded<T>(escaping work:() -> Future<T>, fallback:T, log:Array<String>):Future<T> {
	defer log.push("deferred");
	var answer = fallback;
	try {
		defer log.push("inner");
		answer = await work();
		log.push("worked");
	} catch (error:CodeError) {
		await tick();
		log.push('caught ${error.code}');
	}
	return answer;
}

async function failing<T>(x:T, code:Int):Future<T> {
	await tick();
	if (code > 0)
		throw new CodeError(code);
	return x;
}

class Statics {
	public static async function of<T>(x:T):Future<Box<T>> {
		final box = new Box(await late(x));
		await box.set(await box.get());
		return box;
	}
}

interface Source<T> {
	function next():Future<T>;

	/** A default of an interface is `async` in the classes given it. */
	async function second():Future<T> {
		await next();
		return await next();
	}
}

class Counter implements Source<Int> {
	var last = 0;

	public function new() {}

	public async function next():Future<Int> {
		await tick();
		return ++last;
	}
}

class Box<T> {
	var value:T;

	public function new(value:T)
		this.value = value;

	public async function get():Future<T> {
		await tick();
		return value;
	}

	public async function ready():Future<T>
		return value;

	public async function set(next:T):Future<Void> {
		await tick();
		value = next;
	}

	public async function fetchAndMap<U>(escaping f:T->Future<U>):Future<U> {
		final before = await get();
		var made = await f(before);
		await tick();
		made = await f(value);
		return made;
	}
}

/** Its one method leaves its result to its body. */
class Unannotated<T> {
	final value:T;

	public function new(value:T)
		this.value = value;

	public async function get() {
		await tick();
		return value;
	}
}

/** A box of an array of its own type parameter, whose method is overridden. */
class Loud<T> extends Box<Array<T>> {
	public function new(value:T)
		super([value]);

	public override async function get():Future<Array<T>> {
		final held = await ready();
		return held.concat(held);
	}
}

async function functions():Future<Int> {
	if (await id(7) != 7 || await id("a") != "a" || (await id(new Point(1, 2))).y != 2)
		return 1;
	if (await early(2.5, false) != 2.5 || await early(2.5, true) != 2.5 || !(await early(true, true)))
		return 2;
	final item = new Item(3);
	if (await late(1 << 30) != 1 << 30 || await late(0.5) != 0.5 || !(await late(true)) || await late("text") != "text"
		|| await late(item) != item)
		return 3;
	final named = await late(new Named("n", new Point(4, 5)));
	if (named.name != "n" || named.at.x != 4 || named.at.y != 5)
		return 4;
	if (await inferred(9) != 9 || await inferred("i") != "i" || (await inferred(new Point(6, 7))).x != 6)
		return 5;
	if (await chained(1, 2) != 1 || await chained("x", "y") != "x" || await chained(1.25, 2.0) != 1.25
		|| (await chained(new Point(8, 9), new Point(0, 0))).y != 9)
		return 6;
	if (await largest([3, 9, 4]) != 9 || await largest(["b", "a"]) != "b"
		|| (await largest([new Point(1, 5), new Point(1, 7), new Point(0, 9)])).y != 7)
		return 7;
	if ((await counted(item)).count != 4 || item.count != 4)
		return 8;
	final both = await pair("a", 5);
	if (both.first != 5 || both.second != "a")
		return 9;
	if (await firstOf(null, 3) != 3 || await firstOf(4, 3) != 4 || await firstOf(null, "f") != "f")
		return 10;
	final sizes = await mapped(["a", "bcd"], async text -> text.byteLength());
	return sizes.join(",") == "1,3" ? 0 : 11;
}

async function handlers():Future<Int> {
	final log:Array<String> = [];
	if (await guarded(() -> failing(1, 0), 2, log) != 1 || log.join(",") != "worked,inner,deferred")
		return 20;
	log.truncate(0);
	if (await guarded(() -> failing("x", 5), "y", log) != "y" || log.join(",") != "inner,caught 5,deferred")
		return 21;
	log.truncate(0);
	final kept = await guarded(() -> failing(new Point(1, 1), 6), new Point(2, 3), log);
	if (kept.x != 2 || kept.y != 3 || log.join(",") != "inner,caught 6,deferred")
		return 22;
	try {
		await failing(0.5, 7);
	} catch (error:CodeError) {
		return error.code == 7 ? 0 : 23;
	}
	return 24;
}

async function boxes():Future<Int> {
	final number = new Box(20);
	if (await number.get() != 20 || await number.ready() != 20 || await number.fetchAndMap(async n -> n + 0.5) != 20.5)
		return 30;
	await number.set(21);
	if (await number.fetchAndMap(async n -> '$n') != "21")
		return 31;
	final point = new Box(new Point(3, 4));
	if ((await point.get()).y != 4 || await point.fetchAndMap(async p -> p.x + p.y) != 7)
		return 32;
	final swapped = await point.fetchAndMap(p -> late(new Point(p.y, p.x)));
	if (swapped.x != 4 || swapped.y != 3)
		return 33;
	if (await new Box(1.5).get() != 1.5 || !(await new Box(true).get()) || await new Box("s").get() != "s")
		return 34;
	if (await (await Statics.of(12)).get() != 12 || (await (await Statics.of(new Point(5, 6))).get()).y != 6)
		return 35;
	final loud:Box<Array<Int>> = new Loud(4);
	if ((await loud.get()).join(",") != "4,4")
		return 36;
	if (await new Unannotated("u").get() != "u" || await new Unannotated(8).get() != 8)
		return 37;
	return await new Counter().second() == 2 ? 0 : 38;
}

function main():Int {
	for (part in [functions, handlers, boxes]) {
		final failed = AsyncLoop.run(part);
		if (failed != 0)
			return failed;
	}
	return 42;
}
