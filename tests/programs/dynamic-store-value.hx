// A store into a Dynamic place used as a value, as the body of an arrow function of type Void is: the value is converted to the
// place's type before it is bound, so a bare null has a type to be held at (it once failed as an uncoerced null literal).
struct Point {
	public var x:Float;
	public var y:Float;
}

class Box {
	public static var shared:Dynamic = 1;
	public var value:Dynamic = 1;
	public var text:Null<String> = "a";
	public function new() {}
	public function clear():Void run(() -> value = null);
	public function clearThis():Void run(() -> this.value = null);
}

function run(action:() -> Void):Void
	action();

function result(action:() -> Dynamic):Dynamic
	return action();

function fields():Int {
	var d:Dynamic = {x: 1};
	run(() -> d.x = null);
	if (d.x != null) return 1;
	run(() -> d.x = 123);
	if (d.x != 123) return 2;
	run(() -> d.x = "hi");
	if (d.x != "hi") return 3;
	run(() -> d.x = 1.5);
	if (d.x != 1.5) return 4;
	run(() -> d.x = true);
	if (d.x != true) return 5;
	run(() -> d.x = new Point(1.0, 2.0));
	if (d.x.y != 2.0) return 6;
	run(() -> d.x = [1, 2]);
	if (d.x[1] != 2) return 7;
	run(function() d.x = null);
	if (d.x != null) return 8;
	d.x = 3;
	run(() -> d.x += 1);
	return d.x == 4 ? 0 : 9;
}

function elements():Int {
	var values:Array<Dynamic> = [1, 2],
		d:Dynamic = values,
		names:Array<Null<String>> = ["a"],
		map:Map<String, Dynamic> = ["k" => 1];
	run(() -> d[0] = null);
	if (values[0] != null) return 1;
	run(() -> d[0] = "s");
	if (values[0] != "s") return 2;
	run(() -> d[0] = 7);
	if (values[0] != 7) return 3;
	run(() -> values[1] = null);
	if (values[1] != null) return 4;
	run(() -> names[0] = null);
	if (names[0] != null) return 5;
	run(() -> map["k"] = null);
	return map.exists("k") && map["k"] == null ? 0 : 6;
}

function variables():Int {
	var box = new Box(), local:Dynamic = 1;
	box.clear();
	if (box.value != null) return 1;
	box.value = 2;
	box.clearThis();
	if (box.value != null) return 2;
	run(() -> Box.shared = null);
	if (Box.shared != null) return 3;
	run(() -> box.text = null);
	if (box.text != null) return 4;
	run(() -> local = null);
	return local == null ? 0 : 5;
}

/** The store's value is the value stored, a Dynamic as in Haxe, evaluated once. */
function values():Int {
	var d:Dynamic = {x: 1, y: 1}, calls = 0;
	function next():Int return ++calls;
	if (result(() -> d.x = null) != null || d.x != null) return 1;
	if (result(() -> d.x = 5) != 5 || d.x != 5) return 2;
	var held = (d.x = null);
	if (held != null) return 3;
	d.x = d.y = null;
	if (d.x != null || d.y != null) return 4;
	d.x = d.y = next();
	if (calls != 1 || d.x != 1 || d.y != 1) return 5;
	var number:Int = d.x = 6;
	return number == 6 && d.x == 6 ? 0 : 6;
}

function main():Int {
	var groups = [fields, elements, variables, values];
	for (index in 0...groups.length) {
		var failed = groups[index]();
		if (failed != 0)
			return 100 + index * 10 + failed;
	}
	return 42;
}
