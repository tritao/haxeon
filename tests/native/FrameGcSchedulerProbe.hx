import haxeon.ui.host.FrameGcScheduler;
import std.memory.Collector;

class FrameGcSchedulerProbe {
	static function main() {
		var scheduler = new FrameGcScheduler(true, true, 0.001);
		if (!scheduler.incremental)
			throw "incremental unavailable";
		scheduler.beginFrame();
		scheduler.beginFrame();
		var keep:Array<Dynamic> = [];
		keep.resize(1000000);
		scheduler.endFrame();
		scheduler.endFrame();
		// Force a pending cycle without depending on host allocation-pressure thresholds.
		Collector.setAutomatic(false);
		Collector.collectIncrementally(1e-9);
		if (!Collector.isMarking())
			throw "expected pending collection";
		scheduler.beginFrame();
		scheduler.endFrame();
		if (scheduler.incrementalSlices != 1)
			throw "frame did not advance marking";
		scheduler.idle();
		if (Collector.isMarking() || scheduler.idleCollections != 1)
			throw "idle did not complete collection";
		if (keep.length != 1000000)
			throw "live array lost";
		var bounded = new FrameGcScheduler(true, true, 1e-9);
		bounded.beginFrame();
		Collector.collectIncrementally(0.001);
		if (Collector.frameSecondsLeft() != 0.0)
			throw "step did not consume frame allowance";
		bounded.beginFrame();
		if (Collector.frameSecondsLeft() != 0.0)
			throw "duplicate begin reset allowance";
		bounded.endFrame();
		bounded.endFrame();
		if (bounded.incrementalSlices != 0 || Collector.frameSecondsLeft() != Math.POSITIVE_INFINITY)
			throw "end added another slice or leaked allowance";
		bounded.idle();
		Sys.println("PASS: frame-boundary incremental slice and idle completion");
	}
}
