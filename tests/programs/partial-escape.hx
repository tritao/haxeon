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

	@:noInline public static function calculate(x:Int, enabled:Bool, save:Bool):Int {
		var point = new PartialPoint(x, x + 1);
		if (enabled) {
			if (save)
				publish(point);
		}
		return point.x + point.y;
	}
}

function main():Int {
	for (i in 0...24) {
		var enabled = i % 2 == 0, save = i % 3 == 0;
		if (ConditionalPublication.calculate(i, enabled, save) != 2 * i + 1 + (enabled && save ? 10 : 0))
			return 1;
	}
	var saved = ConditionalPublication.history;
	if (saved.length != 4)
		return 2;
	for (i in 0...4)
		if (saved[i].x != i * 6 + 10 || saved[i].y != i * 6 + 1)
			return 3;
	return 42;
}
