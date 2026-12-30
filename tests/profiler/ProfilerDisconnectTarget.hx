import std.time.Clock;

class ProfilerDisconnectTarget {
	static function main():Void {
		println("started");
		var until = Clock.unixTime() + 0.4;
		while (Clock.unixTime() < until)
			Clock.sleep(0.01);
	}
}
