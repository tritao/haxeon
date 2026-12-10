package compiler.core;

import sys.thread.Lock;
import sys.thread.Mutex;
import sys.thread.Thread;

/**
 * Runs independent pieces of work on several threads, the caller's among them. A piece is an index: `work(index)` must write
 * only what belongs to its index, such as a slot of an array the caller sized, and read nothing another piece writes. The caller
 * then sees the same results whatever the scheduling. The first exception a piece throws stops the pieces not yet started and is
 * rethrown to the caller once every thread is done.
 */
class Parallel {
	/** `work` is marked escaping because the threads that run it hold it; they all end before this returns. */
	public static function forEach(count:Int, threads:Int, @:escaping work:Int->Void):Void {
		if (count <= 0)
			return;
		if (threads > count)
			threads = count;
		if (threads <= 1) {
			for (index in 0...count)
				work(index);
			return;
		}
		var next = 0, failure:Null<haxe.Exception> = null, mutex = new Mutex(), finished = new Lock();
		function take():Int {
			mutex.acquire();
			var index = failure == null && next < count ? next++ : -1;
			mutex.release();
			return index;
		}
		function run():Void {
			var index = take();
			while (index >= 0) {
				try
					work(index)
				catch (error:haxe.Exception) {
					mutex.acquire();
					if (failure == null)
						failure = error;
					mutex.release();
				}
				index = take();
			}
		}
		for (_ in 1...threads)
			Thread.create(() -> {
				run();
				finished.release();
			});
		run();
		for (_ in 1...threads)
			finished.wait();
		var thrown = failure;
		if (thrown != null)
			throw thrown;
	}

	/**
	 * Like `forEach`, but creates one per-worker state via `makeState()` (dropped when the worker finishes, never pinned in TLS)
	 * and claims work in chunks of `chunk` indices to reduce lock contention.
	 */
	public static function forEachWith<S>(count:Int, threads:Int, @:escaping makeState:() -> S,
			@:escaping work:(Int, S) -> Void, chunk = 32):Void {
		if (count <= 0)
			return;
		if (chunk < 1)
			chunk = 1;
		if (threads > count)
			threads = count;
		if (threads <= 1) {
			var state = makeState();
			for (index in 0...count)
				work(index, state);
			return;
		}
		var next = 0, failure:Null<haxe.Exception> = null, mutex = new Mutex(), finished = new Lock();
		function take():Int {
			mutex.acquire();
			var start = failure == null && next < count ? next : -1;
			if (start >= 0)
				next = start + chunk < count ? start + chunk : count;
			mutex.release();
			return start;
		}
		function run():Void {
			var state = makeState();
			var start = take();
			while (start >= 0) {
				var end = start + chunk < count ? start + chunk : count;
				try {
					for (index in start...end)
						work(index, state);
				} catch (error:haxe.Exception) {
					mutex.acquire();
					if (failure == null)
						failure = error;
					mutex.release();
				}
				start = take();
			}
		}
		for (_ in 1...threads)
			Thread.create(() -> {
				run();
				finished.release();
			});
		run();
		for (_ in 1...threads)
			finished.wait();
		var thrown = failure;
		if (thrown != null)
			throw thrown;
	}
}
