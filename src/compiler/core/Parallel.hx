package compiler.core;

import sys.thread.Lock;
import sys.thread.Mutex;
import sys.thread.Thread;

private class PoolWorker {
	public final wake = new Lock();
	public var job:Null<() -> Void> = null;
	public var done:Null<Lock> = null;
	public var stopped = false;

	public function new() {
		Thread.create(loop);
	}

	function loop():Void {
		while (true) {
			wake.wait();
			if (stopped) {
				var signal = done;
				done = null;
				if (signal != null)
					signal.release();
				return;
			}
			runOnce();
		}
	}

	function runOnce():Void {
		var fn = job, signal = done;
		job = null;
		done = null;
		if (fn != null)
			fn();
		fn = null;
		if (signal != null)
			signal.release();
		signal = null;
	}
}

/**
 * Runs independent pieces of work on several threads, the caller's among them. A piece is an index: `work(index)` must write
 * only what belongs to its index, such as a slot of an array the caller sized, and read nothing another piece writes. The caller
 * then sees the same results whatever the scheduling. The first exception a piece throws stops the pieces not yet started and is
 * rethrown to the caller once every thread is done.
 */
class Parallel {
	@:processWide("synchronizes access to the shared worker pool")
	static final poolLock = new Mutex();

	@:processWide("reusable worker threads shared across parallel compiler phases")
	static final pool:Array<PoolWorker> = [];

	@:processWide("prevents nested parallel calls from deadlocking on the shared pool")
	static var poolBusy = false;

	static function dispatch(workerCount:Int, @:escaping run:() -> Void):Void {
		poolLock.acquire();
		if (poolBusy) {
			poolLock.release();
			run();
			return;
		}
		poolBusy = true;
		while (pool.length < workerCount)
			pool.push(new PoolWorker());
		poolLock.release();
		var finished = new Lock();
		for (i in 0...workerCount) {
			var worker = pool[i];
			worker.job = run;
			worker.done = finished;
			worker.wake.release();
		}
		run();
		for (_ in 0...workerCount)
			finished.wait();
		poolLock.acquire();
		poolBusy = false;
		poolLock.release();
	}

	/** Stops all parked pool workers so their stacks and TLS scratch are reclaimed at memory boundaries: a phase's end, a request's. */
	public static function releaseWorkers():Void {
		poolLock.acquire();
		if (poolBusy || pool.length == 0) {
			poolLock.release();
			return;
		}
		poolBusy = true;
		var stopping = pool.copy();
		pool.truncate(0);
		poolLock.release();
		var finished = new Lock();
		for (worker in stopping) {
			worker.stopped = true;
			worker.done = finished;
			worker.wake.release();
		}
		for (_ in 0...stopping.length)
			finished.wait();
		poolLock.acquire();
		poolBusy = false;
		poolLock.release();
	}

	/** `work` is marked escaping because the threads that run it hold it; they all end before this returns. */
	public static function forEach(count:Int, threads:Int, @:parallel @:escaping work:Int->Void):Void {
		if (count <= 0)
			return;
		if (threads > count)
			threads = count;
		if (threads <= 1) {
			for (index in 0...count)
				work(index);
			return;
		}
		var next = 0, failure:Null<haxe.Exception> = null, mutex = new Mutex();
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
		dispatch(threads - 1, run);
		var thrown = failure;
		if (thrown != null)
			throw thrown;
	}

	/**
	 * Like `forEach`, but creates one per-worker state via `makeState()` (dropped when the worker finishes, never pinned in TLS)
	 * and claims work in chunks of `chunk` indices to reduce lock contention.
	 */
	public static function forEachWith<S>(count:Int, threads:Int, @:escaping makeState:() -> S,
			@:parallel @:escaping work:(Int, S) -> Void, chunk = 32):Void {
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
		var next = 0, failure:Null<haxe.Exception> = null, mutex = new Mutex();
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
		dispatch(threads - 1, run);
		var thrown = failure;
		if (thrown != null)
			throw thrown;
	}
}
