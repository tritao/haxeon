import runtime.ValueText;
import std.async.AsyncLoop;
import std.async.Future;
import std.async.Promise;

enum Option<T> {
	Some(value:T);
	None;
}

/**
 * The result of a generic function that nobody has written holds its type parameters as its body tells: in a future, an array, a
 * structure, an enum, a map, a closure or another generic class. Each is made and read for every kind of argument.
 */
struct Point implements Equatable {
	public final x:Int;
	public final y:Float;
}

class Item {
	public final count:Int;

	public function new(count:Int)
		this.count = count;
}

class Holder<T> {
	public final value:T;

	public function new(value:T)
		this.value = value;

	public function futureOf()
		return Future.resolved(value);

	public function listOf()
		return [value];

	public function optionOf()
		return Some(value);

	public function pairedWith<U>(other:U)
		return {left: value, right: other};
}

function settled<T>(x:T)
	return Future.resolved(x);

function promised<T>(x:T) {
	final promise = new Promise<T>();
	promise.complete(x);
	return promise.future;
}

function box<T>(x:T)
	return [x];

function grid<T>(x:T)
	return [[x], [x, x]];

function record<T>(x:T)
	return {value: x};

function option<T>(x:T)
	return Some(x);

function outcome<T>(x:T, fails:Bool) {
	final result:Result<T, String> = fails ? Err("failed") : Ok(x);
	return result;
}

function keyed<T>(x:T)
	return ["key" => x];

function later<T>(x:T)
	return () -> x;

function held<T>(x:T)
	return new Holder(x);

function same<T>(x:T)
	return x;

/** The result comes from another function whose result nobody has written either. */
function chained<T>(x:T)
	return settled(box(x));

/** Answers nothing: its type parameter is only an argument. */
function dropped<T>(x:T) {
	_ = ValueText.of(x);
}

class Makers {
	public static function settled<T>(x:T)
		return Future.resolved(x);

	final calls:Array<Int> = [];

	public function new() {}

	public function box<T>(x:T) {
		calls.push(1);
		return [x];
	}

	public function both<A, B>(a:A, b:B)
		return Future.resolved({first: a, second: b});

	public function count():Int
		return calls.length;
}

/** The value `future` settled with, which it has already. */
function taken<T>(future:Future<T>, otherwise:T):T {
	var result = otherwise;
	future.onComplete(outcome -> switch outcome {
		case Success(value): result = value;
		case _:
	});
	return result;
}

function ints():Int {
	if (taken(settled(41), 0) + 1 != 42 || taken(promised(7), 0) != 7 || taken(Makers.settled(3), 0) != 3)
		return 1;
	if (box(5)[0] + 1 != 6 || grid(2)[1][1] != 2 || record(9).value != 9 || same(8) + 1 != 9)
		return 2;
	final list = box(1);
	list.push(2);
	if (list[0] + list[1] != 3 || keyed(4)["key"] != 4 || later(6)() != 6 || held(5).value != 5)
		return 3;
	switch option(12) {
		case Some(value):
			if (value + 1 != 13)
				return 4;
		case None:
			return 5;
	}
	switch outcome(3, false) {
		case Ok(value):
			if (value != 3)
				return 6;
		case Err(_):
			return 7;
	}
	if (taken(chained(5), [])[0] != 5)
		return 8;
	return 0;
}

function floats():Int {
	if (taken(settled(1.5), 0.0) + 1 != 2.5 || taken(promised(0.25), 0.0) != 0.25
		|| taken(Makers.settled(3.5), 0.0) != 3.5)
		return 1;
	if (box(5.5)[0] + 1 != 6.5 || grid(2.5)[1][1] != 2.5 || record(9.5).value != 9.5 || same(8.5) + 1 != 9.5)
		return 2;
	if (keyed(4.5)["key"] != 4.5 || later(6.5)() != 6.5 || held(5.5).value != 5.5)
		return 3;
	if (!option(1.5).match(Some(1.5)) || !outcome(2.5, false).match(Ok(2.5)))
		return 4;
	if (taken(chained(0.5), [])[0] != 0.5)
		return 5;
	return 0;
}

function strings():Int {
	if (taken(settled("one"), "").byteLength() != 3 || taken(promised("four"), "").byteLength() != 4
		|| taken(Makers.settled("a"), "") != "a")
		return 1;
	if (box("two")[0].byteLength() != 3 || grid("ab")[1][1].byteLength() != 2 || record("xyz").value.byteLength() != 3
		|| same("word").toUpperCase() != "WORD")
		return 2;
	if ((keyed("v")["key"] ?? "") != "v" || later("late")().byteLength() != 4 || held("held").value.byteLength() != 4)
		return 3;
	switch option("some") {
		case Some(value):
			if (value.byteLength() != 4)
				return 4;
		case None:
			return 5;
	}
	switch outcome("fine", true) {
		case Ok(_):
			return 6;
		case Err(text):
			if (text != "failed")
				return 7;
	}
	if (taken(chained("deep"), [])[0].byteLength() != 4)
		return 8;
	return 0;
}

function bools():Int {
	if (!taken(settled(true), false) || !taken(promised(true), false) || !taken(Makers.settled(true), false))
		return 1;
	if (!box(true)[0] || !grid(true)[1][1] || !record(true).value || !same(true))
		return 2;
	if (keyed(true)["key"] != true || !later(true)() || !held(true).value)
		return 3;
	if (!option(true).match(Some(true)) || !taken(chained(true), [])[0])
		return 4;
	return 0;
}

function objects():Int {
	final item = new Item(9), none = new Item(0);
	if (taken(settled(item), none).count != 9 || taken(promised(item), none) != item
		|| taken(Makers.settled(item), none).count != 9)
		return 1;
	if (box(item)[0].count != 9 || grid(item)[1][1] != item || record(item).value.count != 9 || same(item).count != 9)
		return 2;
	if (keyed(item)["key"] != item || later(item)().count != 9 || held(item).value.count != 9)
		return 3;
	switch option(item) {
		case Some(value):
			if (value.count != 9)
				return 4;
		case None:
			return 5;
	}
	if (taken(chained(item), [])[0].count != 9)
		return 6;
	return 0;
}

function structs():Int {
	final point = new Point(3, 4.5), origin = new Point(0, 0.0);
	if (taken(settled(point), origin).y != 4.5 || taken(promised(point), origin) != point
		|| taken(Makers.settled(point), origin).x != 3)
		return 1;
	if (box(point)[0].x != 3 || grid(point)[1][1].y != 4.5 || record(point).value.x != 3 || same(point).y != 4.5)
		return 2;
	if (later(point)().x != 3 || held(point).value.y != 4.5)
		return 3;
	switch option(point) {
		case Some(value):
			if (value.x != 3)
				return 4;
		case None:
			return 5;
	}
	if (taken(chained(point), [])[0].y != 4.5)
		return 6;
	return 0;
}

/** The unwritten results of a generic class's own methods, and of an ordinary class's generic ones. */
function methods():Int {
	final number = new Holder(5), text = new Holder("text"), point = new Holder(new Point(1, 2.5));
	if (taken(number.futureOf(), 0) + 1 != 6 || taken(text.futureOf(), "").byteLength() != 4
		|| taken(point.futureOf(), new Point(0, 0.0)).y != 2.5)
		return 1;
	if (number.listOf()[0] != 5 || text.listOf()[0].byteLength() != 4 || point.listOf()[0].x != 1)
		return 2;
	if (!number.optionOf().match(Some(5)) || !text.optionOf().match(Some("text")))
		return 3;
	if (number.pairedWith("b").right.byteLength() != 1 || text.pairedWith(2.5).right != 2.5
		|| text.pairedWith(1).left.byteLength() != 4)
		return 4;
	final makers = new Makers();
	if (makers.box("abc")[0].byteLength() != 3 || makers.box(4)[0] != 4 || makers.box(1.5)[0] != 1.5
		|| makers.count() != 3)
		return 5;
	final both = taken(makers.both("ab", 3), {first: "", second: 0});
	if (both.first.byteLength() != 2 || both.second != 3)
		return 6;
	dropped("text");
	dropped(1);
	return 0;
}

/** An `await` reads the future as its type says. */
async function awaited():Future<Int> {
	final text = await settled("four"), item = await promised(new Item(30)), many = await chained(8);
	return text.byteLength() + item.count + many[0];
}

function main():Int {
	for (index => check in [ints, floats, strings, bools, objects, structs, methods]) {
		final failed = check();
		if (failed != 0)
			return (index + 1) * 10 + failed;
	}
	return AsyncLoop.run(awaited);
}
