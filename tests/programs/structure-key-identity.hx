import haxeon.Equality;
import haxeon.Hashing;
import std.collections.Set;

/** A structure key compares by identity, as in Haxe; a declared value type's key compares by value. */
typedef Pair = {x:Int, y:Int};

typedef ReversePair = {y:Int, x:Int};

struct Point implements Hashable {
	public final x:Int;
	public final y:Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

function main():Int {
	var a:Pair = {x: 0, y: 1}, b:Pair = {x: 0, y: 1};
	if (a == b || a != a)
		return 1;

	// Two equal structures are two keys; each finds its own entry, and an equal fresh literal finds none.
	var map:Map<Pair, Int> = [];
	map.set(a, 1);
	map.set(b, 2);
	if (Lambda.count(map) != 2 || map.get(a) != 1 || map.get(b) != 2)
		return 2;
	if (map.exists({x: 0, y: 1}))
		return 3;
	// One object through another typedef of the same structure is the same key.
	var alias:ReversePair = a;
	if (map.get(alias) != 1)
		return 4;
	map.set(a, 3);
	if (Lambda.count(map) != 2 || map.get(a) != 3)
		return 5;
	for (key in map.keys())
		if (key != a && key != b)
			return 6;
	if (!map.remove(a) || map.exists(a) || !map.exists(b))
		return 7;

	// A map literal keeps equal structures apart too.
	var literal:Map<{name:String}, Int> = [{name: "n"} => 1, {name: "n"} => 2];
	if (Lambda.count(literal) != 2)
		return 8;

	// So does a map constructed for a structure key written in place.
	var constructed = new Map<{id:Int}, Int>(), key = {id: 1};
	constructed.set(key, 1);
	if (constructed.exists({id: 1}) || constructed.get(key) != 1)
		return 14;

	// A writable structure key stays found after a write to its fields: identity does not read them.
	var mutable = {count: 0};
	var counts:Map<{count:Int}, String> = [];
	counts.set(mutable, "kept");
	mutable.count = 5;
	if (counts.get(mutable) != "kept")
		return 9;

	// A declared value type compares and hashes by value.
	var points:Map<Point, Int> = [];
	points.set(new Point(1, 2), 10);
	if (points.get(new Point(1, 2)) != 10 || points.exists(new Point(2, 1)))
		return 10;
	points.set(new Point(1, 2), 11);
	var pointKeys = 0;
	for (_ in points.keys())
		pointKeys++;
	if (pointKeys != 1 || points.get(new Point(1, 2)) != 11)
		return 11;
	if (!Equality.equals(new Point(1, 2), new Point(1, 2))
		|| Hashing.hash(new Point(1, 2)) != Hashing.hash(new Point(1, 2)))
		return 12;
	var set = Set.of([new Point(1, 2), new Point(1, 2), new Point(3, 4)]);
	if (set.size() != 2 || !set.has(new Point(3, 4)) || set.add(new Point(1, 2)))
		return 13;
	return 42;
}
