// A class stands for a structure through its public fields only. Haxe reports "The field x is not public".
class Point {
	var x = 1;

	public function new() {}
}

class Main {
	static function main() {
		var point:{x:Int} = new Point();
		Sys.println(point.x);
	}
}
