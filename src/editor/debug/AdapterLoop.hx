package editor.debug;

import std.thread.Channel;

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
 * connection's bytes) and its timers, one after another. The debugger must stay on it, as the systems tie a debugged process to
 * the thread that attached.
 */
class AdapterLoop {
	final posted = new Channel<Void->Void>();
	final failed:haxe.Exception->Void;
	var timers:Array<LoopTimer> = [];
	var stopped = false;

	/** `failed` is told of an exception a posted function or a timer let out; the loop goes on. */
	public function new(@:escaping failed:haxe.Exception->Void)
		this.failed = failed;

	/** Has the loop run `work`; from any thread. */
	public function post(@:escaping work:Void->Void):Void
		_ = posted.send(work);

	/** Runs `run` once, `seconds` from now. */
	public function delay(seconds:Float, @:escaping run:Void->Void):LoopTimer
		return schedule(new LoopTimer(haxe.Timer.stamp() + seconds, 0, run));

	/** Runs `run` every `seconds`. */
	public function every(seconds:Float, @:escaping run:Void->Void):LoopTimer
		return schedule(new LoopTimer(haxe.Timer.stamp() + seconds, seconds, run));

	/** Ends `run` once the work at hand is done. */
	public function stop():Void
		stopped = true;

	public function run():Void {
		while (!stopped) {
			timers = timers.filter(timer -> !timer.cancelled);
			var next = -1.0, now = haxe.Timer.stamp();
			for (timer in timers) {
				var left = Math.max(timer.due - now, 0);
				if (next < 0 || left < next)
					next = left;
			}
			switch posted.receive(next) {
				case Ok(work):
					guarded(work);
				case Err(_):
			}
			now = haxe.Timer.stamp();
			for (timer in timers.copy()) {
				if (stopped || timer.cancelled || timer.due > now)
					continue;
				if (timer.interval == 0)
					timer.cancelled = true;
				guarded(timer.run);
				timer.due = haxe.Timer.stamp() + timer.interval;
			}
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
		catch (error:haxe.Exception)
			failed(error);
	}
}
