// Record updates (`value with { field: replacement }`): structs with and without a memberwise constructor, structures with
// optional and `final` fields, generic records, nested updates, evaluation order, and `with` as an ordinary name.
import runtime.DynamicAccess;
import std.async.Future;

struct Point {
	public var x:Int;
	public final y:Int;
	public var tag:Null<String> = null;
}

struct Seeded {
	public var a:Int;
	public final b:String;

	public function new(a:Int) {
		this.a = a * 10;
		this.b = "b" + a;
	}
}

struct Clamped {
	public var level(default, set):Int = 0;

	function set_level(value:Int):Int
		return level = value > 10 ? 10 : value;
}

struct Pair<T> {
	public var first:T;
	public final second:T;
}

struct Holder {
	public var point:Point;
	public var list:Array<Int>;
}

typedef Options = {
	name:String,
	?count:Int,
	final id:Int,
	?note:String
};

typedef Box<T> = {
	value:T,
	label:String
};

typedef Inner = {x:Int, y:Int};
typedef Outer = {inner:Inner, point:Point, n:Int};
typedef Hooks = {run:Int->Int, name:String};

class Site {
	public var options:Options = {name: "site", id: 1};
	public var log:Array<String> = [];

	public function new() {}

	public function record():Options {
		log.push("record");
		return options;
	}

	public function point():Point {
		log.push("point");
		return new Point(1, 2, "t");
	}

	public function value(name:String, result:Int):Int {
		log.push(name);
		return result;
	}

	// `with` stays a name: of a method, a parameter and a local.
	public function with(with:Int):Int
		return with + 1;
}

/** Writes `inner` while an update of it is being evaluated. */
function disturbed(inner:Inner):Int {
	inner.y = 99;
	return 5;
}

function replaced<T>(box:Box<T>, value:T):Box<T>
	return box with {value: value};

function second<T>(pair:Pair<T>, value:T):Pair<T>
	return pair with {second: value};

async function later(value:Int):Future<Int>
	return value;

async function updated(point:Point, inner:Inner):Future<Int> {
	final next = point with {x: await later(20)};
	final moved = inner with {x: await later(3), y: await later(4)};
	return next.x + next.y + moved.x + moved.y;
}

function structs():Int {
	final p = new Point(1, 2, "t"), q = p with {y: 5};
	if (p.x != 1 || p.y != 2 || q.x != 1 || q.y != 5 || q.tag != "t")
		return 1;
	final seeded = new Seeded(4), renamed = seeded with {b: "z"};
	if (renamed.a != 40 || renamed.b != "z" || seeded.b != "b4")
		return 2;
	if ((new Clamped() with {level: 50}).level != 10)
		return 3;
	final pair = second(new Pair("a", "b"), "c"), numbers = second(new Pair(1, 2), 3);
	if (pair.first + pair.second != "ac" || numbers.first + numbers.second != 4)
		return 4;
	final holder = new Holder(p, [1]), other = holder with {point: holder.point with {x: 77}};
	if (holder.point.x != 1 || other.point.x != 77 || other.point.y != 2 || other.list != holder.list)
		return 5;
	final points = [p, q], third = points[1] with {x: 6, tag: null};
	if (points[1].x != 1 || third.x != 6 || third.y != 5 || third.tag != null || points[1].tag != "t")
		return 6;
	return 0;
}

function structures():Int {
	final site = new Site(), base = site.options, next = base with {name: "n", id: 8};
	if (base.name != "site" || base.id != 1 || next.name != "n" || next.id != 8)
		return 11;
	// An optional field stays absent, keeps its value, and can be set or cleared.
	if (next.count != null || DynamicAccess.hasField(next, "count") || '$next' != "{id : 8, name : n}")
		return 12;
	final counted = next with {count: 3};
	if (counted.count != 3 || next.count != null || (counted with {name: "m"}).count != 3)
		return 13;
	if (DynamicAccess.hasField(counted with {count: null}, "count"))
		return 14;
	final outer:Outer = {inner: {x: 1, y: 2}, point: new Point(1, 2), n: 9};
	final moved = outer with {inner: outer.inner with {x: 3}, point: outer.point with {x: 4}};
	if (outer.inner.x != 1 || outer.point.x != 1 || moved.inner.x != 3 || moved.inner.y != 2 || moved.point.x != 4
		|| moved.n != 9)
		return 15;
	if (replaced({value: 1, label: "l"}, 2).value != 2 || replaced({value: "a", label: "l"}, "b").value != "b")
		return 16;
	// A literal's own type, chained updates, and a member read of an update.
	final loose = {x: 1, y: 2}, swapped = loose with {x: loose.y, y: loose.x} with {y: 10};
	if (loose.x != 1 || swapped.x != 2 || swapped.y != 10 || (loose with {x: 5}).x + loose.x != 6)
		return 17;
	final copy = loose with {};
	if (copy == loose || copy.x != 1 || copy.y != 2)
		return 18;
	final scale = 3, hooks:Hooks = {run: value -> value, name: "h"}, scaled = hooks with {run: value -> value * scale};
	if (hooks.run(2) != 2 || scaled.run(2) != 6 || scaled.name != "h")
		return 19;
	return 0;
}

function evaluation():Int {
	final site = new Site();
	final next = site.record() with {name: "n"};
	if (site.log.join(",") != "record" || next.id != 1)
		return 21;
	final log = site.log;
	log.splice(0, log.length);
	final point = site.point() with {y: site.value("y", 7), x: site.value("x", 8)};
	if (log.join(",") != "point,y,x" || point.x != 8 || point.y != 7 || point.tag != "t")
		return 22;
	// The record is copied before the values are evaluated.
	final source:Inner = {x: 1, y: 2};
	final kept = source with {x: disturbed(source)};
	if (kept.x != 5 || kept.y != 2 || source.y != 99)
		return 23;
	var narrowed:Null<Inner> = source;
	if (narrowed == null || (narrowed with {x: 4}).x != 4)
		return 24;
	return 0;
}

function names():Int {
	var with = {with: 3};
	with = with with {with: 4};
	final site = new Site();
	final fields = {with: with.with};
	switch fields {
		case {with: 4}:
		default:
			return 31;
	}
	return site.with(with.with) == 5 && new Point(1, 2).with(x: 6).x == 6 ? 0 : 32;
}

function main():Int {
	for (part in [structs, structures, evaluation, names]) {
		final failed = part();
		if (failed != 0)
			return failed;
	}
	var total = 0;
	updated(new Point(1, 2), {x: 0, y: 0}).onComplete(outcome -> switch outcome {
		case Success(value): total = value;
		default:
	});
	return total == 29 ? 42 : 41;
}
