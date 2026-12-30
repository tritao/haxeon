// Structure patterns, as Haxe matches them: field by field, nested, with captures of the whole value or of a field, on a
// structure or a class instance, in a switch used as a value or as a statement.
enum Shape {
	Circle(radius:Int);
	Square;
}

class Point {
	public var x:Int;
	public var y:Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

class Main {
	static function describe(point:{x:Int, y:Int}):String
		return switch point {
			case {x: 0, y: 0}: "origin";
			case {x: 0, y: y}: "on y at " + y;
			case {y: 0}: "on x";
			case whole = {x: x} if (x > 10): "far " + whole.y;
			case _: "somewhere";
		};

	static function main():Void {
		println(describe({x: 0, y: 0}));
		println(describe({x: 0, y: 4}));
		println(describe({x: 3, y: 0}));
		println(describe({x: 30, y: 2}));
		println(describe({x: 3, y: 2}));
		var item = {name: "a", shape: Circle(2), at: {x: 1, y: 2}};
		switch item {
			case {shape: Circle(radius), at: {x: 1}}: println("circle " + radius);
			case {shape: Square}: println("square");
			case {shape: Circle(_)}: println("other circle");
		}
		var total:Int = switch item {
			case {name: name, at: inner = {y: y}}: name.byteLength() + y + inner.x;
		};
		println(total);
		switch new Point(5, 6) {
			case {x: 5, y: y}: println("point " + y);
			case _:
				println("no point");
		}
		// A statement may leave values of an Int field unmatched.
		var plain = {x: 1, y: 2};
		switch plain {
			case {x: 1, y: y}: println("y " + y);
		}
		switch plain {
			case {x: 9}: println("nine");
		}
		var label = switch {
			flag: true, text: "t"
		} {
			case {flag: true, text: text}: "on " + text;
			case {flag: false}: "off";
		};
		println(label);
	}
}
