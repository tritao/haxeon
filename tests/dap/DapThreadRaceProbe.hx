import std.thread.Thread;

/** Two threads run through the same breakpoint, five times each. */
class DapThreadRaceProbe {
	static function tick(round:Int):Int {
		var next = round + 1;
		return next;
	}

	static function count():Int {
		var total = 0;
		for (round in 0...5)
			total += tick(round);
		return total;
	}

	static function main():Void {
		var first = Thread.spawn("probe.first", count);
		var second = Thread.spawn("probe.second", count);
		Sys.println(first.join() + second.join());
	}
}
