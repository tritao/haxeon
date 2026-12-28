package haxeon.platform.app;

import haxeon.platform.event.EventPump;

/** One platform event cycle for applications and hosts that supply their own frame scheduling. */
class EventLoop {
	/** Whether the last drain reached its batch limit. */
	public private(set) var batchExhausted = false;

	/** A loop over `events`. */
	public function new(final events:EventPump) {}

	/** Drains a bounded batch without blocking. */
	public function drain(?keepPolling:() -> Bool):Bool {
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
	 * or 0 or less not to. Whether it waited. `keepPolling` ends the batch early, as for `drain`.
	 */
	public function step(afterPoll:(Bool) -> Float, ?keepPolling:() -> Bool):Bool {
		var waitSeconds = afterPoll(drain(keepPolling));
		if (waitSeconds <= 0.0)
			return false;
		events.wait(waitSeconds);
		return true;
	}

	/** Drives a desktop session until its current iteration reports that it is finished. */
	public static function run(tick:() -> Bool):Void {
		while (tick()) {}
	}
}
