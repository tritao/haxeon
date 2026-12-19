package haxeon.platform.app;

import haxeon.platform.event.EventPump;

/** One platform event cycle for applications and hosts that supply their own frame scheduling. */
class EventLoop {
	final events:EventPump;
	/** Whether the last drain reached its batch limit. */
	public var batchExhausted(default, null) = false;

	/** A loop over `events`. */
	public function new(events:EventPump) {
		this.events = events;
	}

	/** Drains a bounded batch without blocking. */
	public function drain(?keepPolling:Void->Bool):Bool {
		batchExhausted = false;
		for (index in 0...64) {
			if ((keepPolling != null && !keepPolling()) || !events.poll())
				return index > 0;
		}
		batchExhausted = true;
		return true;
	}

	/**
	 * Drains a batch, then waits for events as long as `afterPoll` says, given whether there were any: the seconds to wait,
	 * or 0 or less not to. Whether it waited.
	 */
	public function step(afterPoll:Bool->Float):Bool {
		var waitSeconds = afterPoll(drain());
		if (waitSeconds <= 0.0)
			return false;
		events.wait(waitSeconds);
		return true;
	}

	/** Drives a desktop session until its current iteration reports that it is finished. */
	public static function run(tick:Void->Bool):Void {
		while (tick()) {}
	}
}
