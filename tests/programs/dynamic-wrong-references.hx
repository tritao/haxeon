import haxe.io.Bytes;

// A Dynamic that is no array, bytes, function or instance of the type it is stored or converted to throws an exception a `catch`
// receives, on every target. Wasm32 once stored any value in an array or bytes field, whose reads then took the value's memory
// for an array's, and Wasm GC trapped on a function of another arity.
struct Point {
	public var x:Float;
	public var y:Float;
}

class Node {
	public final id:Int;
	public function new(id:Int) this.id = id;
}

class Leaf extends Node {
	public function new(id:Int) super(id);
}

class Other {
	public function new() {}
}

enum Shape {
	Circle(radius:Int);
	Empty;
}

class Holder {
	public var ints:Array<Int> = [1, 2];
	public var strings:Array<String> = ["a", "b"];
	public var points:Array<Point> = [new Point(1.5, 2.5)];
	public var nodes:Array<Node> = [new Node(1)];
	public var anything:Array<Dynamic> = [1, "b"];
	public var nested:Array<Array<Int>> = [[1], [2]];
	public var maybeInts:Null<Array<Int>> = null;
	public var bytes:Bytes = Bytes.ofString("abc");
	public var maybeBytes:Null<Bytes> = null;
	public var node:Node = new Node(7);
	public var point:Point = new Point(3.5, 4.5);
	public var shape:Shape = Circle(2);
	public var text:String = "text";
	public var call:Int->Int = value -> value + 1;
	public function new() {}

	/** Whether every field still holds what the class gives it. */
	public function untouched():Bool
		return ints.length == 2 && ints[1] == 2 && strings.length == 2 && strings[1] == "b" && points.length == 1
			&& points[0].y == 2.5 && nodes.length == 1 && nodes[0].id == 1 && anything.length == 2 && anything[1] == "b"
			&& nested.length == 2 && nested[1][0] == 2 && maybeInts == null && bytes.length == 3 && bytes.get(1) == 98
			&& maybeBytes == null && node.id == 7 && point.y == 4.5 && shape.match(Circle(2)) && text == "text"
			&& call(1) == 2;
}

/** Whether `action` throws an exception a `catch` receives. */
function refuses(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Any) {
		return true;
	}
	return false;
}

var sink:Dynamic = null;

/** Keeps a converted value, so no target drops its conversion. */
function keep(value:Dynamic):Void
	sink = value;

/** One value of each kind a Dynamic holds. */
function kinds():Map<String, Dynamic>
	return [
		"int" => 3,
		"float" => 1.5,
		"bool" => true,
		"string" => "words",
		"struct" => new Point(8.5, 9.5),
		"class" => new Other(),
		"enum" => Circle(5),
		"case" => Empty,
		"record" => {length: 2},
		"map" => ["key" => 1],
		"array" => [1, 2, 3],
		"bytes" => Bytes.alloc(4),
		"function" => (value:Int) -> value * 2,
		"wide" => (left:Int, right:Int) -> left * right
	];

/**
 * Every kind but `accepted` is refused by the field, set by reflection, which keeps its value. `skipped` is a kind left out: a
 * reflected store does not compare the element types of two arrays.
 */
function fieldRefuses(field:String, accepted:String, skipped:String = ""):Bool {
	for (kind => value in kinds()) {
		if (kind == skipped)
			continue;
		var holder = new Holder(), refused = refuses(() -> Reflect.setField(holder, field, value));
		if (refused == (kind == accepted) || refused && !holder.untouched())
			return false;
	}
	return true;
}

function reflectedStores():Int {
	if (!fieldRefuses("ints", "array") || !fieldRefuses("maybeInts", "array")) return 1;
	if (!fieldRefuses("anything", "array")) return 2;
	var others = ["strings", "nodes", "nested"];
	for (index in 0...others.length)
		if (!fieldRefuses(others[index], "none", "array")) return index + 3;
	// An array of structs holds them inline, so an array of anything else is refused too.
	if (!fieldRefuses("points", "none")) return 10;
	if (!fieldRefuses("bytes", "bytes") || !fieldRefuses("maybeBytes", "bytes")) return 11;
	if (!fieldRefuses("node", "none")) return 12;
	if (!fieldRefuses("point", "struct")) return 13;
	if (!fieldRefuses("text", "string")) return 15;
	for (kind => value in kinds())
		if (refuses(() -> Reflect.setField(new Holder(), "shape", value)) == (kind == "enum" || kind == "case"))
			return 16;
	return fieldRefuses("call", "function") ? 0 : 14;
}

/** The same stores written `d.field = value`. */
function dynamicStores():Int {
	var holder = new Holder(), d:Dynamic = holder, boxed:Dynamic = new Point(8.5, 9.5);
	if (!refuses(() -> d.ints = boxed) || !refuses(() -> d.ints = "words") || !refuses(() -> d.ints = 3)) return 1;
	if (!refuses(() -> d.ints = new Other()) || !refuses(() -> d.strings = {length: 2})) return 2;
	if (!refuses(() -> d.nested = Bytes.alloc(4)) || !refuses(() -> d.anything = "words")) return 3;
	if (!refuses(() -> d.bytes = boxed) || !refuses(() -> d.bytes = "words") || !refuses(() -> d.bytes = [1])) return 4;
	if (!refuses(() -> d.node = new Other()) || !refuses(() -> d.node = [1])
		|| !refuses(() -> d.point = holder.node)) return 5;
	if (!refuses(() -> d.call = boxed) || !refuses(() -> d.call = [1]) || !refuses(() -> d.call = "words")) return 6;
	if (!refuses(() -> d.call = (left:Int, right:Int) -> left)) return 7;
	if (!refuses(() -> {
		d.ints = null;
	}) || !refuses(() -> {
		d.bytes = null;
	})) return 8;
	return holder.untouched() ? 0 : 9;
}

/** A Dynamic converted to a typed local, by its declaration or by a cast. */
function conversions():Int {
	for (kind => value in kinds()) {
		if (refuses(() -> {
			var ints:Array<Int> = value;
			keep(ints);
		}) == (kind == "array")) return 1;
		if (refuses(() -> {
			var anything:Array<Dynamic> = value;
			keep(anything);
		}) == (kind == "array")) return 2;
		if (!refuses(() -> {
			var strings:Array<String> = value;
			keep(strings);
		})) return 3;
		if (refuses(() -> {
			var bytes:Bytes = value;
			keep(bytes);
		}) == (kind == "bytes")) return 4;
		if (refuses(() -> {
			var point:Point = value;
			keep(point);
		}) == (kind == "struct")) return 5;
		if (refuses(() -> {
			var other:Other = value;
			keep(other);
		}) == (kind == "class")) return 6;
		if (refuses(() -> {
			var call:Int->Int = value;
			keep(call);
		}) == (kind == "function")) return 7;
		if (refuses(() -> {
			var call:(Int, Int) -> Int = value;
			keep(call);
		}) == (kind == "wide")) return 8;
	}
	return 0;
}

/** Elements stored through a Dynamic, in typed arrays and in values that are no array. */
function elements():Int {
	var holder = new Holder(), boxed:Dynamic = new Point(8.5, 9.5);
	var ints:Dynamic = holder.ints,
		strings:Dynamic = holder.strings,
		points:Dynamic = holder.points,
		nodes:Dynamic = holder.nodes,
		nested:Dynamic = holder.nested;
	if (!refuses(() -> ints[0] = "bad") || !refuses(() -> ints[0] = boxed) || !refuses(() -> ints[0] = [1])) return 1;
	if (!refuses(() -> strings[0] = 3) || !refuses(() -> strings[0] = boxed)) return 2;
	if (!refuses(() -> points[0] = "bad") || !refuses(() -> points[0] = new Other())) return 3;
	if (!refuses(() -> nodes[0] = new Other()) || !refuses(() -> nodes[0] = boxed)) return 4;
	if (!refuses(() -> nested[0] = 3) || !refuses(() -> nested[0] = "bad")) return 5;
	if (!refuses(() -> boxed[0] = 1) || !refuses(() -> keep(boxed[0]))) return 6;
	var text:Dynamic = "words", other:Dynamic = new Other();
	if (!refuses(() -> text[0] = 1) || !refuses(() -> other[0] = 1)) return 7;
	return holder.untouched() ? 0 : 8;
}

/** Stores and conversions of the right type still succeed. */
function validStores():Int {
	var holder = new Holder(), d:Dynamic = holder;
	d.ints = [4, 5, 6];
	d.strings = ["c"];
	d.points = [new Point(5.5, 6.5), new Point(7.5, 8.5)];
	d.nodes = [new Node(3)];
	d.nested = [[9]];
	d.maybeInts = [8];
	d.bytes = Bytes.ofString("xy");
	d.maybeBytes = holder.bytes;
	d.node = new Leaf(4);
	d.point = new Point(9.5, 1.5);
	d.shape = Empty;
	d.text = "other";
	d.call = (value:Int) -> value * 3;
	if (holder.ints.length != 3 || holder.ints[2] != 6 || holder.strings[0] != "c") return 1;
	if (holder.points.length != 2 || holder.points[1].x != 7.5 || holder.nodes[0].id != 3
		|| holder.nested[0][0] != 9) return 2;
	var maybeInts = holder.maybeInts, maybeBytes = holder.maybeBytes;
	if (maybeInts == null || maybeInts[0] != 8 || maybeBytes == null || maybeBytes.get(1) != 121) return 3;
	if (holder.node.id != 4 || holder.point.x != 9.5 || !holder.shape.match(Empty) || holder.text != "other") return 4;
	if (holder.call(5) != 15) return 5;
	d.maybeInts = null;
	d.maybeBytes = null;
	if (holder.maybeInts != null || holder.maybeBytes != null) return 6;
	d.ints[0] = 40;
	d.points[0] = new Point(0.5, 0.25);
	d.nodes[0] = new Leaf(6);
	if (holder.ints[0] != 40 || holder.points[0].y != 0.25 || holder.nodes[0].id != 6) return 7;
	// A function of another signature with the same arity is adapted.
	var adapted:Dynamic = (value:Float) -> value * 2.0, call:Int->Int = adapted;
	if (call(4) != 8) return 8;
	var nothing:Dynamic = null, none:Null<Array<Int>> = nothing, noBytes:Null<Bytes> = nothing;
	return none == null && noBytes == null ? 0 : 9;
}

function main():Int {
	var groups = [reflectedStores, dynamicStores, conversions, elements, validStores];
	for (index in 0...groups.length) {
		var failed = groups[index]();
		if (failed != 0)
			return 100 + index * 20 + failed;
	}
	return 42;
}
