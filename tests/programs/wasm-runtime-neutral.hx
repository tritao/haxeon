import std.bytes.Bytes;

struct RuntimeNeutralPoint {
	public var x:Int;

	public function new(x:Int) {
		this.x = x;
	}
}

class RuntimeNeutralMarker {
	public var value:Int;

	public function new(value:Int) {
		this.value = value;
	}
}

class RuntimeNeutralProbe {
	static var cleanupCount = 0;

	static function throwFromCallee():Void {
		throw new RuntimeNeutralMarker(42);
	}

	static function throwThroughClosure():Void {
		var callback:Void->Void = throwFromCallee;
		callback();
	}

	static function cleanupOnBothPaths(shouldThrow:Bool):Int {
		var value = 0;
		try {
			if (shouldThrow)
				throwThroughClosure();
			value = 40;
		} catch (error:Dynamic) {
			cleanupCount++;
			var keepPendingRooted:Array<Dynamic> = [error];
			if (keepPendingRooted.length == 0)
				return 0;
			throw error;
		}
		cleanupCount++;
		return value + 2;
	}

	static function loopChecksum(count:Int):Int {
		var value = 0;
		var index = 0;
		while (index < count) {
			value += index;
			index++;
		}
		return value;
	}

	/**
	 * Failed runtime checks in runtime functions that return a value: in this profile they set the pending exception and return
	 * their result's zero, which the caller then throws on.
	 */
	static function failedChecksThrow():Bool {
		var bytes = Bytes.alloc(4);
		bytes.set(1, 7);
		if (Bytes.view(bytes, 1, 2).get(0) != 7)
			return false;
		try {
			Bytes.view(bytes, 2, 8);
			return false;
		} catch (_:Exception) {}
		var points = [new RuntimeNeutralPoint(5), new RuntimeNeutralPoint(6)];
		if (points[1].x != 6)
			return false;
		try {
			return points[points.length + 3].x < 0;
		} catch (_:Exception) {}
		return true;
	}

	public static function fuelLoop(count:Int):Int {
		var index = 0;
		while (index < count)
			index++;
		return index;
	}

	/** Throws to the export boundary when `value` is positive, so the host sees an exception nothing handled. */
	public static function uncaught(value:Int):Int {
		if (value > 0)
			throw new RuntimeNeutralMarker(value);
		return value;
	}

	public static function fuelTrapCatch(count:Int):Int {
		try {
			fuelLoop(count);
		} catch (error:Dynamic) {
			return 0;
		}
		return 42;
	}

	public static function main():Int {
		var normal = cleanupOnBothPaths(false);
		var caught = false;
		try {
			cleanupOnBothPaths(true);
		} catch (error:Dynamic) {
			var marker:RuntimeNeutralMarker = cast error;
			caught = marker.value == 42;
		}
		if (normal != 42 || !caught || cleanupCount != 2)
			return 1;
		if (loopChecksum(1000) != 499500)
			return 2;
		if (!failedChecksThrow())
			return 3;
		return 42;
	}
}

function main():Int
	return RuntimeNeutralProbe.main();
