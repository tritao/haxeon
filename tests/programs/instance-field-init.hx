class Point {
	public function new() {}
	public var value:Int = 40;
}

function main():Int {
	var point = new Point();
	return point.value + 2;
}
