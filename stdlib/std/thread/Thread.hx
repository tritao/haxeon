package std.thread;

#if wasm
#error "std.thread is not available on Wasm: a Wasm module runs on one thread"
#end
import std.thread.Semaphore.monotonicTime;

/**
 * A thread running a function, started by `spawn` under a name that debuggers, crash dumps and profiler captures show
 * (say what it does, as `"exo.git.reader"`; Linux keeps the first 15 bytes). `join` waits for it to end and answers
 * what the function returned. A function that throws is a bug: its thread ends with the exception printed, as any
 * uncaught exception is, and `join` throws it again.
 */
class Thread<T> {
	/** The name it was started with. */
	public final name:String;

	final finished = new Condition();
	/** The function the thread runs, until it starts running it. */
	var run:Null<Void->T>;
	var done = false;
	var result:T;
	var failed = false;
	var failure:Dynamic = null;
	/** Posted once the thread has left the runtime, after its function returned (nativeThreadSpawn). */
	var exited:Null<hl.Abstract<"hl_semaphore">> = null;

	function new(name:String, @:escaping run:Void->T) {
		this.name = name;
		this.run = run;
	}

	/** Starts a thread named `name` running `run`; it ends when `run` returns. */
	public static function spawn<T>(name:String, @:escaping run:Void->T):Thread<T> {
		if (name == null || name.length == 0 || run == null)
			throw new Exception("std.thread.Thread.spawn takes a name and a function");
		var thread = new Thread<T>(name, run);
		thread.exited = nativeThreadSpawn(thread.body);
		return thread;
	}

	/** Names the calling thread, one this program did not start with `spawn` (a native library's callback thread). */
	public static function nameCurrent(name:String):Void
		nativeThreadName(name);

	/**
	 * Asks the system to run the calling thread as work a person is waiting on (a build they started): on the fastest cores of a
	 * CPU with cores of two kinds, not slowed to save power. A hint, which the system may not take; work nobody waits on leaves it.
	 */
	public static function markCurrentInteractive():Void
		nativeThreadMarkInteractive();

	/**
	 * Waits until the thread has ended, and answers what its function returned; throws what it threw. An ended thread has also
	 * left the runtime: no collection after `join` scans its stack, where its function left values a collection would keep.
	 */
	public function join():T {
		finished.acquire();
		defer finished.release();
		while (!done)
			finished.wait();
		var leaving = exited;
		if (leaving != null)
			nativeAwaitExit(leaving);
		if (failed)
			throw failure;
		return result;
	}

	/**
	 * Waits up to `timeoutSeconds` (negative: without limit) for the thread's function to finish: whether it has. The thread may
	 * still be leaving the runtime; `join` waits for that too.
	 */
	public function wait(timeoutSeconds:Float):Bool {
		finished.acquire();
		defer finished.release();
		if (timeoutSeconds < 0) {
			while (!done)
				finished.wait();
			return true;
		}
		// The clock a wait is measured on must not move with the system's time.
		var deadline = monotonicTime() + timeoutSeconds;
		while (!done) {
			var remaining = deadline - monotonicTime();
			if (remaining <= 0)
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
		var call = run;
		run = null;
		if (call == null)
			throw new Exception("std.thread.Thread runs its function once");
		var value:T;
		try {
			value = call();
		} catch (error:Dynamic) {
			finish(() -> {
				failed = true;
				failure = error;
			});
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
internal extern function nativeThreadSpawn(run:Void->Void):hl.Abstract<"hl_semaphore">;

@:hlNative("haxeon_runtime", "__sys_thread_await_exit")
internal extern function nativeAwaitExit(exited:hl.Abstract<"hl_semaphore">):Void;

@:hlNative("haxeon_runtime", "__sys_thread_set_name")
internal extern function nativeThreadName(name:String):Void;

@:hlNative("haxeon_runtime", "__sys_thread_mark_interactive")
internal extern function nativeThreadMarkInteractive():Void;
