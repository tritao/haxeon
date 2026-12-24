package haxeon.ui.host;

import haxeon.platform.event.EventPump;
import std.async.Scheduler;

/**
 * Runs tasks on the thread that polls an `EventPump`, in the order they were scheduled. `schedule` may be called from any
 * thread and wakes a pump waiting for events, so nothing has to poll for the work. A hosted application has one as
 * `UiHostContext.scheduler`.
 */
class EventPumpScheduler implements Scheduler {
	final events:EventPump;

	/** A scheduler running its tasks as `events` is polled. */
	public function new(events:EventPump) this.events = events;

	/** Runs `task` at the pump's next poll, never inside this call. */
	public function schedule(escaping task:Void->Void):Void events.post(task);
}
