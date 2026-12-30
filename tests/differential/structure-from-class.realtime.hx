// A class instance stands for a structure through its public fields, inherited ones included, its methods and its
// `(default, null)` fields, as the same object: writes through the structure are seen through the instance, and the instance
// is still of its class (docs/design/STRUCTURE_VALUES.md, slice 4).
typedef Measured = {
	final name:String;
	function area():Int;
}

typedef Positioned = {
	var x:Int;
	var y(default, null):Int;
	var z:Int;
}

class Rectangle {
	public final name = "rectangle";
	final width:Int;
	final height:Int;

	public function new(width:Int, height:Int) {
		this.width = width;
		this.height = height;
	}

	public function area():Int
		return width * height;
}

class Point {
	public var x:Int;
	public var y(default, null):Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

class Point3 extends Point {
	public var z = 3;

	public function new(x:Int, y:Int)
		super(x, y);
}

class Main {
	static function main() {
		var shape:Measured = new Rectangle(3, 4);
		println(shape.name + " " + shape.area());
		var area = shape.area;
		println(area());
		var point = new Point3(1, 2);
		var positioned:Positioned = point;
		positioned.x = 7;
		positioned.z += 1;
		println(point.x + " " + positioned.y + " " + point.z);
		println(positioned == point);
		println((positioned is Point3));
	}
}
