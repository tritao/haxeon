package std.thread;

#if wasm
#error "std.thread is not available on Wasm: a Wasm module runs on one thread"
#end
import runtime.NativeHandle;
import std.thread.Semaphore.monotonicTime;
import std.time.Duration;

/**
 * A thread running a function, started by `spawn` under a name that debuggers, crash dumps and profiler captures show
 * (say what it does, as `"exo.git.reader"`; Linux keeps the first 15 bytes). `join` waits for it to end and answers
 * what the function returned. A function that throws is a bug: its thread ends with the exception printed, as any
 * uncaught exception is, and `join` throws it again.
 */
@:threadSafe
class Thread<T> {
	/** The name it was started with. */
	public final name:String;

	/** How soon it asked the system to run its work, or null for the system's default. */
	public final urgency:Null<ThreadUrgency>;

	final finished:Condition = Condition();
	/** The function the thread runs, until it starts running it. */
	var run:Null<Void->T>;
	var done = false;
	var result:T;
	var failure:Null<Exception> = null;
	/** Posted once the thread has left the runtime, after its function returned (nativeThreadSpawn). */
	var exited:Null<runtime.NativeHandle<"hl_semaphore">> = null;

	function new(name:String, escaping run:Void->T, urgency:Null<ThreadUrgency>) {
		this.name = name;
		this.run = run;
		this.urgency = urgency;
	}

	/**
	 * Starts a thread named `name` running `run`; it ends when `run` returns. `urgency` says how soon the system should run its
	 * work (`ThreadUrgency`); without it, the system schedules it as it does any thread.
	 */
	public static function spawn<T>(name:String, escaping run:Void->T, ?urgency:ThreadUrgency):Thread<T> {
		if (name == null || name.isEmpty() || run == null)
			throw Exception("std.thread.Thread.spawn takes a name and a function");
		var thread = Thread<T>(name, run, urgency);
		thread.exited = nativeThreadSpawn(thread.body);
		return thread;
	}

	/** Names the calling thread, one this program did not start with `spawn` (a native library's callback thread). */
	public static function nameCurrent(name:String):Void
		nativeThreadName(name);

	/** Says how soon the system should run the calling thread's work, for a thread this program did not start with `spawn`. */
	public static function setCurrentUrgency(urgency:ThreadUrgency):Void
		nativeThreadUrgency(urgencyLevel(urgency));

	/**
	 * Internal Windows CRT guard-page recovery helper: after a stack overflow the calling thread caught as an
	 * exception, restores the stack guard page so a subsequent overflow raises an exception again instead of
	 * terminating the process. Call only from a shallow frame (such as a worker loop between tasks); returns false
	 * when no guard page needed recovery.
	 */
	@:noCompletion
	public static function recoverStackOverflow():Bool
		return nativeRecoverStack();

	static function urgencyLevel(urgency:ThreadUrgency):Int
		return switch urgency {
			case Normal: 0;
			case Interactive: 1;
		}

	/**
	 * Waits until the thread has ended, and answers what its function returned; throws what it threw, as the `Exception` a
	 * catch of one sees, so a typed catch still finds the thrown value. An ended thread has also left the runtime: no
	 * collection after `join` scans its stack, where its function left values a collection would keep.
	 */
	@:noWarning("throw-non-exception")
	public function join():T {
		finished.acquire();
		defer finished.release();
		while (!done)
			finished.wait();
		var leaving = exited;
		if (leaving != null)
			nativeAwaitExit(leaving);
		var thrown = failure;
		if (thrown != null)
			throw thrown;
		return result;
	}

	/**
	 * Waits up to `timeoutSeconds` (negative: without limit) for the thread's function to finish: whether it has. The thread may
	 * still be leaving the runtime; `join` waits for that too. Throws when `timeoutSeconds` is NaN.
	 */
	public function wait(timeoutSeconds:Float):Bool
		return waitFor(Duration.fromTimeoutSeconds(timeoutSeconds));

	/**
	 * Waits up to `timeout` (`Duration.forever()`: without limit) for the thread's function to finish: whether it has. The
	 * thread may still be leaving the runtime; `join` waits for that too.
	 */
	public function waitFor(timeout:Duration):Bool {
		finished.acquire();
		defer finished.release();
		if (timeout.isForever()) {
			while (!done)
				finished.wait();
			return true;
		}
		// The clock a wait is measured on must not move with the system's time.
		var deadline = monotonicTime() + timeout.inSeconds();
		while (!done) {
			var remaining = deadline - monotonicTime();
			if (!(remaining > 0))
				return false;
			finished.wait(remaining);
		}
		return true;
	}

	/** Whether the thread has finished, without waiting. */
	public function isFinished():Bool {
		finished.acquire();
		defer finished.release();
		return done;
	}

	function body():Void {
		nativeThreadName(name);
		var asked = urgency;
		if (asked != null)
			nativeThreadUrgency(urgencyLevel(asked));
		var call = run;
		run = null;
		if (call == null)
			throw Exception("std.thread.Thread runs its function once");
		var value:T;
		try {
			value = call();
		} catch (error:Exception) {
			finish(() -> failure = error);
			// Uncaught, so the runtime prints it where it happened.
			throw error;
		}
		finish(() -> result = value);
	}

	function finish(record:Void->Void):Void {
		finished.acquire();
		defer finished.release();
		record();
		done = true;
		finished.broadcast();
	}
}

@:hlNative("haxeon_runtime", "__sys_thread_spawn")
internal extern function nativeThreadSpawn(run:Void->Void):runtime.NativeHandle<"hl_semaphore">;

@:hlNative("haxeon_runtime", "__sys_thread_await_exit")
internal extern function nativeAwaitExit(exited:runtime.NativeHandle<"hl_semaphore">):Void;

@:hlNative("haxeon_runtime", "__sys_thread_set_name")
internal extern function nativeThreadName(name:String):Void;

/**
 * How soon the system should run a thread's work: a hint each platform maps to its own scheduling (Linux: the utilization clamp,
 * Apple: the quality of service class, Windows: power throttling), which it may not take.
 */
enum ThreadUrgency {
	/** Someone is waiting on it now (a build they started, an editor request, a frame): the fastest cores, not slowed to save power. */
	Interactive;

	/** As the system schedules any thread. */
	Normal;
}

@:hlNative("haxeon_runtime", "__sys_thread_set_urgency")
internal extern function nativeThreadUrgency(level:Int):Void;

@:hlNative("haxeon_runtime", "__sys_thread_recover_stack")
internal extern function nativeRecoverStack():Bool;
