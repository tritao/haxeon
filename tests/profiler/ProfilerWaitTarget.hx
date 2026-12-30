import std.time.Clock;

class ProfilerWaitTarget {
	static function main():Void {
		println("started");
		var until = Clock.unixTime() + 2.0;
		while (Clock.unixTime() < until)
			Clock.sleep(0.01);
	}
}
