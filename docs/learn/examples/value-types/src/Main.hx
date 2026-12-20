struct Cell implements Hashable {
	public var row:Int;
	public var column:Int;

	public function new(row:Int, column:Int) {
		this.row = row;
		this.column = column;
	}
}

struct Vec2<T:Numeric> {
	public var x:T;
	public var y:T;

	public function add(other:Vec2<T>):Vec2<T> {
		return Vec2(x + other.x, y + other.y);
	}
}

function clampValue<T:Numeric>(value:T, low:T, high:T):T {
	return value < low ? low : value > high ? high : value;
}

function lerp<T:Floating>(a:T, b:T, t:T):T {
	return a + (b - a) * t;
}

function main():Void {
	final original = Cell(2, 5);
	var copy = original;
	copy.column = 6;
	println(original.column);
	println(copy == original);
	final names:Map<Cell, String> = [original => "start"];
	println(names.get(Cell(2, 5)) ?? "missing");
	final a = Vec2(1.5, 2.5);
	final sum = a.add(Vec2(0.5, 1.5));
	println('${sum.x}, ${sum.y}');
	println(clampValue(15, 0, 10));
	println(lerp(10.0, 20.0, 0.25));
}
