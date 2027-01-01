package editor.debug;

import std.thread.Channel;
import std.time.Clock;

/** Something `AdapterLoop` runs later, until it is cancelled. */
class LoopTimer {
	public var due:Float;
	public final interval:Float;
	public final run:Void->Void;
	public var cancelled = false;

	public function new(due:Float, interval:Float, @:escaping run:Void->Void) {
		this.due = due;
		this.interval = interval;
		this.run = run;
	}

	public function cancel():Void
		cancelled = true;
}

/**
 * The adapter's one thread of work: it runs what other threads post (the client's messages, a program's output, the debug
 * connection's bytes), its timers and its watch, one after another. The debugger must stay on it, as the systems tie a debugged process to
 * the thread that attached.
 */
class AdapterLoop {
	final posted = new Channel<Void->Void>();
	final failed:Exception->Void;
	var timers:Array<LoopTimer> = [];
	var stopped = false;

	/**
	 * Looks for what no thread can post: the stops of a debugged program, which only this thread may wait for. The loop calls it
	 * after each thing it runs, and instead of sleeping while it answers true. It may wait a few milliseconds for something to
	 * happen only when `mayWait`, as nothing is posted then; it answers false when there is nothing to wait for.
	 */
	public var watch:Null<(mayWait:Bool) -> Bool>;

	/** `failed` is told of an exception a posted function or a timer let out; the loop goes on. */
	public function new(@:escaping failed:Exception->Void)
		this.failed = failed;

	/** Has the loop run `work`; from any thread. */
	public function post(@:escaping work:Void->Void):Void
		_ = posted.send(work);

	/** Runs `run` once, `seconds` from now. */
	public function delay(seconds:Float, @:escaping run:Void->Void):LoopTimer
		return schedule(new LoopTimer(Clock.unixTime() + seconds, 0, run));

	/** Runs `run` every `seconds`. */
	public function every(seconds:Float, @:escaping run:Void->Void):LoopTimer
		return schedule(new LoopTimer(Clock.unixTime() + seconds, seconds, run));

	/** Ends `run` once the work at hand is done. */
	public function stop():Void
		stopped = true;

	public function run():Void {
		while (!stopped) {
			switch posted.tryReceive() {
				case Ok(work):
					guarded(work);
					// what is posted without end, as a program's output can be, must not keep a stop from being seen
					_ = watched(false);
				case Err(_):
					if (!watched(true))
						switch posted.receive(untilDue()) {
							case Ok(work):
								guarded(work);
							case Err(_):
						}
			}
			var now = Clock.unixTime();
			timers = timers.filter(timer -> !timer.cancelled);
			for (timer in timers.copy()) {
				if (stopped || timer.cancelled || timer.due > now)
					continue;
				if (timer.interval == 0)
					timer.cancelled = true;
				guarded(timer.run);
				timer.due = Clock.unixTime() + timer.interval;
			}
		}
	}

	/** The seconds until the next timer is due, or -1 when there is none. */
	function untilDue():Float {
		var next = -1.0, now = Clock.unixTime();
		for (timer in timers) {
			var left = Math.max(timer.due - now, 0);
			if (next < 0 || left < next)
				next = left;
		}
		return next;
	}

	/** What `watch` answers; false when it throws, so that a failure is not repeated at once and without end. */
	function watched(mayWait:Bool):Bool {
		var look = watch;
		if (stopped || look == null)
			return false;
		try
			return look(mayWait)
		catch (error:Exception) {
			failed(error);
			return false;
		}
	}

	/** Runs `timer` when it is due. */
	public function schedule(timer:LoopTimer):LoopTimer {
		timers.push(timer);
		return timer;
	}

	function guarded(work:Void->Void):Void {
		try
			work()
		catch (error:Exception)
			failed(error);
	}
}
