package lib;

interface Shape {
	function area():Float;
	function name():String;
}

class Square implements Shape {
	final side:Float;

	public function new(side:Float)
		this.side = side;

	public function area():Float
		return side * side;

	public function name():String
		return "square";
}

class Circle implements Shape {
	final radius:Float;

	public function new(radius:Float)
		this.radius = radius;

	public function area():Float
		return Math.PI * radius * radius;

	public function name():String
		return "circle";
}

/** Fields whose storage holds another kind of value: an Int8 and an Int16 as ui8 and ui16, a UInt32 as i32 (flavored types). */
class Widths {
	public final small:Int8;
	public final medium:Int16;
	public final wide:UInt32;

	public function new(small:Int8, medium:Int16, wide:UInt32) {
		this.small = small;
		this.medium = medium;
		this.wide = wide;
	}
}

class Shapes {
	static var made = 0;

	public static function unit():Shape {
		made++;
		return new Square(1);
	}

	public static function check(value:Int):Void
		if (value < 0)
			throw "negative " + value + " after " + made;

	public static function describe(list:{name:String, value:Int}):String
		return list.name + " " + list.value;
}
