import std.time.Clock;

class ProfilerAllocationTarget {
	static function main():Void {
		Clock.sleep(1.0);
		var until = Clock.unixTime() + 10.0, retained:Array<Array<Int>> = [], value = 0;
		while (Clock.unixTime() < until) {
			var allocation = [for (index in 0...256) index + value];
			retained.push(allocation);
			if (retained.length > 128)
				retained.shift();
			value++;
		}
		println(value);
	}
}
