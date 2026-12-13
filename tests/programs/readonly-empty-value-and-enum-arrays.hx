// expect-exit: 42

import haxe.ds.ReadOnlyArray;

struct Vec2 {
	public var x:Int;
	public var y:Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

struct Labelled {
	public var id:Int;
	public var tag:String;

	public function new(id:Int, tag:String) {
		this.id = id;
		this.tag = tag;
	}
}

enum Color {
	Red;
	Green;
	Blue;
}

enum EscapingTag {
	One;
	Two;
}

enum Shape {
	Dot;
	Box(size:Int);
}

class Main {
	static function emptyVecs():ReadOnlyArray<Vec2>
		return [];

	static function emptyLabelled():ReadOnlyArray<Labelled>
		return [];

	static function emptyColors():ReadOnlyArray<Color>
		return [];

	static function emptyEscapingTags():ReadOnlyArray<EscapingTag>
		return [];

	static function emptyShapes():ReadOnlyArray<Shape>
		return [];

	static function main() {
		// Force EscapingTag to stay an open EnumTag rather than closing to I32.
		var boxed:Dynamic = One;
		if (boxed == null)
			Sys.exit(1);

		var v1 = emptyVecs();
		var v2 = emptyVecs();
		if (v1.length != 0 || v1 != v2)
			Sys.exit(2);

		var l1 = emptyLabelled();
		var l2 = emptyLabelled();
		if (l1.length != 0 || l1 != l2)
			Sys.exit(3);

		var c1 = emptyColors();
		var c2 = emptyColors();
		if (c1.length != 0 || c1 != c2)
			Sys.exit(4);

		var e1 = emptyEscapingTags();
		var e2 = emptyEscapingTags();
		if (e1.length != 0 || e1 != e2)
			Sys.exit(5);

		var s1 = emptyShapes();
		var s2 = emptyShapes();
		if (s1.length != 0 || s2.length != 0)
			Sys.exit(6);

		// Also construct non-empty values so all three enum/struct paths are active.
		var p = new Vec2(10, 12);
		var sh = Box(20);
		var score = p.x + p.y + switch sh {
			case Box(n): n;
			case Dot: 0;
		};
		Sys.exit(score);
	}
}
