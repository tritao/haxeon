import std.time.Clock;

class ProfilerRestartTarget {
	static function main():Void {
		var until = Clock.unixTime() + 2.0, value = 1;
		while (Clock.unixTime() < until)
			value = (value * 33) ^ 17;
		if (value == 0)
			println(value);
	}
}
