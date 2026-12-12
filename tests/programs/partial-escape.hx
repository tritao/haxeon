class PartialPoint {
	public var x:Int;
	public var y:Int;

	public inline function new(x:Int, y:Int) {
		this.x = x;
		this.y = y;
	}
}

class ConditionalPublication {
	public static var history:Array<PartialPoint> = [];

	@:noInline static function publish(point:PartialPoint):Void {
		history.push(point);
		point.x += 10;
	}

	@:noInline public static function calculate(x:Int, save:Bool):Int {
		var point = new PartialPoint(x, x + 1);
		if (save)
			publish(point);
		return point.x + point.y;
	}
}

function main():Int {
	for (i in 0...12) {
		var save = i % 3 == 0;
		if (ConditionalPublication.calculate(i, save) != 2 * i + 1 + (save ? 10 : 0))
			return 1;
	}
	var saved = ConditionalPublication.history;
	if (saved.length != 4)
		return 2;
	for (i in 0...4)
		if (saved[i].x != i * 3 + 10 || saved[i].y != i * 3 + 1)
			return 3;
	return 42;
}
