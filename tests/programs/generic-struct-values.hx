// Generic structs (docs/design/STRUCTS.md, generic structs): a struct with type parameters is a value like any other,
// copied on binding and stored inline. A number or a struct it is given is held in place, in a layout of its own; instantiations
// whose arguments are references share one.
struct Pair<A, B> {
	public var first:A;
	public var second:B;

	public function new(first:A, second:B) {
		this.first = first;
		this.second = second;
	}

	public function swapped():Pair<B, A>
		return new Pair(second, first);
}

/** A callback whose equality is its presence: the shape UI descriptions use. */
struct Handler<F> implements Equatable {
	public final call:F;

	public function new(call:F)
		this.call = call;

	public function equals(other:Handler<F>):Bool
		return true;
}

/** An object shared by identity: reads another instance's field inside its own body. */
struct Shared<T> implements Equatable {
	public final value:T;

	public function new(value:T)
		this.value = value;

	public function equals(other:Shared<T>):Bool
		return (value:Dynamic) == (other.value:Dynamic);
}

class Controller {
	public function new() {}
}

/** A plain struct holding a generic one: its synthesized equality calls the generic struct's. */
struct Owner implements Equatable {
	public final controller:Shared<Controller>;
	public final vertical:Bool;

	public function new(controller:Controller, vertical:Bool) {
		this.controller = new Shared(controller);
		this.vertical = vertical;
	}
}

abstract Meters(Int) from Int to Int {}

enum abstract Level(Int) {
	var Low = 1;
	var High = 3;
}

/** A struct that holds others of its kind through an array, by itself and in a generic struct. */
struct Tree {
	public var kids:Array<Tree>;
	public var tagged:Array<Pair<Tree, Int>>;

	public function new() {
		kids = [];
		tagged = [];
	}
}

struct Point {
	public var x:Int;

	public function new(x:Int)
		this.x = x;
}

class Holder {
	public var pair:Pair<Int, String>;
	public var maybe:Null<Pair<Int, String>> = null;

	public function new(pair:Pair<Int, String>)
		this.pair = pair;
}

class Box<T> {
	public var item:Pair<T, Int>;

	public function new(value:T)
		item = new Pair(value, 0);
}

function main():Int {
	var a = new Pair(1, "one");
	if (a.first != 1 || a.second != "one")
		return 1;
	// Binding copies: changing the copy leaves the original.
	var copy = a;
	copy.first = 9;
	if (a.first != 1 || copy.first != 9)
		return 2;
	var swapped = a.swapped();
	if (swapped.first != "one" || swapped.second != 1)
		return 3;
	// Inline in a class field, written in place.
	var holder = new Holder(a);
	holder.pair.first = 5;
	if (holder.pair.first != 5 || a.first != 1)
		return 4;
	if (holder.maybe != null)
		return 5;
	holder.maybe = new Pair(7, "seven");
	var maybe = holder.maybe;
	if (maybe == null || maybe.first != 7)
		return 6;
	// In arrays, each element its own.
	var pairs = [new Pair(1, "a"), new Pair(2, "b")];
	var second = pairs[1];
	pairs[1].first = 3;
	if (pairs[1].first != 3 || second.first != 2)
		return 7;
	// A struct argument is copied with its holder: the copy's point is its own, changed whole or in place.
	var points = new Pair(new Point(1), 0);
	var pointsCopy = points;
	var point = pointsCopy.first;
	point.x = 8;
	pointsCopy.first = point;
	if (points.first.x != 1 || pointsCopy.first.x != 8)
		return 8;
	pointsCopy.first.x += 2;
	if (points.first.x != 1 || pointsCopy.first.x != 10 || point.x != 8)
		return 15;
	// Presence equality over any function type.
	var left = new Handler((n:Int) -> n + 1), right = new Handler((n:Int) -> n * 2);
	if (left != right || left.call(41) != 42)
		return 9;
	var none:Null<Handler<Int->Int>> = null;
	if (none == left)
		return 10;
	// Equality through a generic struct's own field reads, nested in a plain struct's.
	var shared = new Controller();
	if (new Owner(shared, true) != new Owner(shared, true)
		|| new Owner(shared, true) == new Owner(new Controller(), true)
		|| new Owner(shared, true) == new Owner(shared, false))
		return 12;
	// Inside a generic class.
	var box = new Box("k");
	if (box.item.first != "k" || box.item.second != 0)
		return 11;
	// An abstract of a number, and a struct of one, name the number's layout.
	var levels = new Pair(new Pair<Int, Meters>(200, 5), Level.High), turned = levels.swapped();
	if (levels.first.first != 200 || levels.first.second != 5 || turned.first != Level.High
		|| turned.second.second != 5)
		return 13;
	var tree = new Tree();
	tree.kids.push(new Tree());
	tree.tagged.push(new Pair(new Tree(), 7));
	if (tree.kids[0].kids.length != 0 || tree.tagged[0].second != 7)
		return 14;
	return 42;
}
