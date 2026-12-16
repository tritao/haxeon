// A `(get, set)` property is not a structure's plain field: Haxe reports "Inconsistent access for field x".
class Point {
	public var x(get, set):Int;

	public function new() {}

	function get_x():Int
		return 1;

	function set_x(value:Int):Int
		return value;
}

class Main {
	static function main() {
		var point:{x:Int} = new Point();
		Sys.println(point.x);
	}
}
