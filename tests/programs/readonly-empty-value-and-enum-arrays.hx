// expect-exit: 42

import std.collections.ReadonlyArray;

@:hlNative("std", "sys_exit")
extern function exit(code:Int):Void;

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
	static function emptyVecs():ReadonlyArray<Vec2>
		return [];

	static function emptyLabelled():ReadonlyArray<Labelled>
		return [];

	static function emptyColors():ReadonlyArray<Color>
		return [];

	static function emptyEscapingTags():ReadonlyArray<EscapingTag>
		return [];

	static function emptyShapes():ReadonlyArray<Shape>
		return [];

	static function main() {
		// Force EscapingTag to stay an open EnumTag rather than closing to I32.
		var boxed:Dynamic = One;
		if (boxed == null)
			exit(1);

		var v1 = emptyVecs();
		var v2 = emptyVecs();
		if (v1.length != 0 || v1 != v2)
			exit(2);

		var l1 = emptyLabelled();
		var l2 = emptyLabelled();
		if (l1.length != 0 || l1 != l2)
			exit(3);

		var c1 = emptyColors();
		var c2 = emptyColors();
		if (c1.length != 0 || c1 != c2)
			exit(4);

		var e1 = emptyEscapingTags();
		var e2 = emptyEscapingTags();
		if (e1.length != 0 || e1 != e2)
			exit(5);

		var s1 = emptyShapes();
		var s2 = emptyShapes();
		if (s1.length != 0 || s2.length != 0)
			exit(6);

		// Also construct non-empty values so all three enum/struct paths are active.
		var p = new Vec2(10, 12);
		var sh = Box(20);
		var score = p.x + p.y + switch sh {
			case Box(n): n;
			case Dot: 0;
		};
		exit(score);
	}
}
