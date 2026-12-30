// The prelude's print and println (ADR 0007 section 2): any value to the standard output, converted as interpolation
// converts it, println ending the line. A program's own function of either name is the one its code calls.
class Point {
	public final x:Int;
	public final y:Int;

	public function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}

	public function toString():String
		return '($x, $y)';
}

enum Shape {
	Circle(radius:Float);
	Square;
}

class Shadow {
	static var calls = 0;

	static function println(text:String):Void
		calls += text.byteLength();

	public static function run():Int {
		println("four");
		return calls;
	}
}

function main():Int {
	var total = 40 + 2, missing:Null<Int> = null;
	print("prelude ");
	println('print: $total');
	println(total);
	println(1.5);
	println(true);
	println(new Point(1, 2));
	println(Circle(2.5));
	println(Square);
	println([1, 2, 3]);
	println(missing);
	println("");
	// The same values interpolated print the same text.
	println('$total ${1.5} ${true} ${new Point(1, 2)} ${Circle(2.5)} ${Square} ${[1, 2, 3]} $missing');
	function print(text:String):Int
		return text.byteLength();
	return Shadow.run() == 4 && print("ab") == 2 ? total : 1;
}
