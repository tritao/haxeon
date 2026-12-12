// Both coordinates are initialized immediately. The expected sum is 4096² × 4095.
class Point {
	public var x:Float;
	public var y:Float;

	public inline function new(x:Float, y:Float) {
		this.x = x;
		this.y = y;
	}
}

class Scalar {
	public static function main() {
		var points = [for (i in 0...4096) new Point(i, i)];
		var sum = 0.0;
		for (round in 0...4096) {
			for (i in 0...4096)
				points[i] = new Point(i, round);
			for (point in points)
				sum += point.x + point.y;
		}
		Sys.println(sum);
	}
}
