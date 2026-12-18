package std.thread;

#if wasm
/**
 * A fixed-size pool of worker threads for running independent tasks over arrays.
 *
 * On Wasm, modules run on a single thread, so `forEach` and `map` execute sequentially on the calling thread while
 * keeping the same API and lifecycle semantics (`close` prevents further submissions).
 */
@:threadSafe
class WorkerPool {
	/** Maximum number of concurrent workers configured for this pool (at least 1). */
	public final workerCount:Int;

	var closed = false;

	/** Creates a pool configured for `workerCount` workers (values below 1 are clamped to 1). */
	public function new(workerCount:Int) {
		this.workerCount = workerCount < 1 ? 1 : workerCount;
	}

	/** Runs `work` on every element of `items` in order on the calling thread. Throws if the pool is closed. */
	public function forEach<T>(items:Array<T>, @:escaping work:T->Void):Void {
		ensureOpen();
		for (item in items)
			work(item);
	}

	/**
	 * Applies `work` to every element of `items` and returns the results in the same order as `items`. Throws if the
	 * pool is closed.
	 */
	public function map<T, R>(items:Array<T>, @:escaping work:T->R):Array<R> {
		ensureOpen();
		var results:Array<R> = [];
		results.reserve(items.length);
		for (item in items)
			results.push(work(item));
		return results;
	}

	/** Marks the pool closed so subsequent calls to `forEach` or `map` throw. Calling `close` more than once is safe. */
	public function close():Void {
		closed = true;
	}

	function ensureOpen():Void {
		if (closed)
			throw new Exception("std.thread.WorkerPool is closed");
	}
}
#else

/**
 * A fixed-size pool of reusable worker threads for running independent tasks over arrays (`forEach` and `map`).
 *
 * The calling thread participates alongside `workerCount - 1` background workers. When `workerCount <= 1` (or when a
 * nested call re-enters a busy pool), work runs sequentially on the calling thread without spawning threads or
 * deadlocking. If any item throws an `Exception`, unstarted items are skipped and the first exception is rethrown on
 * the calling thread once all active workers have finished their current item.
 *
 * Call `close()` when finished with the pool to stop and join all background worker threads.
 */
@:threadSafe
class WorkerPool {
	/** Maximum number of concurrent workers configured for this pool (at least 1). */
	public final workerCount:Int;

	final state = new Condition();
	final threads:Array<Thread<Void>> = [];
	var closed = false;
	var busy = false;
	var epoch = 0;
	var currentJob:Null<Void->Void> = null;
	var remainingWorkers = 0;

	/**
	 * Creates a fixed-size pool with `workerCount` total workers (values below 1 are clamped to 1).
	 * Spawns `workerCount - 1` background worker threads; the calling thread acts as the remaining worker.
	 */
	public function new(workerCount:Int) {
		var count = workerCount < 1 ? 1 : workerCount;
		this.workerCount = count;
		if (count > 1) {
			threads.reserve(count - 1);
			for (index in 0...(count - 1))
				threads.push(Thread.spawn('std.worker.$index', workerLoop));
		}
	}

	/**
	 * Runs `work` on every element of `items` across the pool's workers and waits until all items finish.
	 *
	 * If any call throws an `Exception`, remaining unstarted items are skipped and the first exception is rethrown on
	 * the calling thread after all active workers finish. Throws if the pool has been closed.
	 */
	public function forEach<T>(items:Array<T>, @:escaping work:T->Void):Void {
		var count = items.length;
		if (count == 0) {
			ensureOpen();
			return;
		}
		if (workerCount <= 1 || count == 1) {
			ensureOpen();
			for (item in items)
				work(item);
			return;
		}
		runIndexed(count, index -> work(items[index]));
	}

	/**
	 * Applies `work` to every element of `items` across the pool's workers and returns the results in the exact order
	 * of `items`.
	 *
	 * If any call throws an `Exception`, remaining unstarted items are skipped and the first exception is rethrown on
	 * the calling thread after all active workers finish. Throws if the pool has been closed.
	 */
	public function map<T, R>(items:Array<T>, @:escaping work:T->R):Array<R> {
		var count = items.length;
		if (count == 0) {
			ensureOpen();
			return [];
		}
		if (workerCount <= 1 || count == 1) {
			ensureOpen();
			var results:Array<R> = [];
			results.reserve(count);
			for (item in items)
				results.push(work(item));
			return results;
		}
		var slots:Array<Null<R>> = [];
		slots.resize(count, null);
		runIndexed(count, index -> slots[index] = work(items[index]));
		var results:Array<R> = [];
		results.reserve(count);
		for (index in 0...count)
			results.push((cast slots[index]:R));
		return results;
	}

	/**
	 * Stops and joins all background worker threads. Subsequent calls to `forEach` or `map` throw.
	 * Calling `close` more than once is a no-op.
	 */
	public function close():Void {
		state.acquire();
		if (closed) {
			state.release();
			return;
		}
		while (busy)
			state.wait();
		closed = true;
		state.broadcast();
		state.release();

		for (thread in threads)
			thread.join();
		threads.truncate(0);
	}

	function ensureOpen():Void {
		state.acquire();
		var isClosed = closed;
		state.release();
		if (isClosed)
			throw new Exception("std.thread.WorkerPool is closed");
	}

	function runIndexed(count:Int, @:escaping work:Int->Void):Void {
		var next = 0;
		var failed = false;
		var failure:Null<Exception> = null;
		var mutex = new Mutex();

		function take():Int {
			mutex.acquire();
			var index = !failed && next < count ? next++ : -1;
			mutex.release();
			return index;
		}

		function run():Void {
			var index = take();
			while (index >= 0) {
				try {
					work(index);
				} catch (error:Exception) {
					mutex.acquire();
					if (!failed) {
						failed = true;
						failure = error;
					}
					mutex.release();
				}
				index = take();
			}
		}

		dispatch(run);
		var thrown = failure;
		if (thrown != null)
			throw thrown;
	}

	function dispatch(@:escaping job:Void->Void):Void {
		state.acquire();
		if (closed) {
			state.release();
			throw new Exception("std.thread.WorkerPool is closed");
		}
		if (busy || threads.length == 0) {
			state.release();
			job();
			return;
		}
		busy = true;
		currentJob = job;
		remainingWorkers = threads.length;
		epoch++;
		state.broadcast();
		state.release();

		var callerError:Null<Exception> = null;
		try {
			job();
		} catch (error:Exception) {
			callerError = error;
		}

		state.acquire();
		while (remainingWorkers > 0)
			state.wait();
		currentJob = null;
		busy = false;
		state.broadcast();
		state.release();

		if (callerError != null)
			throw callerError;
	}

	function workerLoop():Void {
		var seenEpoch = 0;
		while (true) {
			state.acquire();
			while (!closed && epoch == seenEpoch)
				state.wait();
			if (closed && epoch == seenEpoch) {
				state.release();
				return;
			}
			seenEpoch = epoch;
			var job = currentJob;
			state.release();

			if (job != null) {
				try {
					job();
				} catch (_:Exception) {
					// `runIndexed` catches and records worker exceptions inside `job`.
				}
			}
			job = null;

			state.acquire();
			remainingWorkers--;
			if (remainingWorkers == 0)
				state.broadcast();
			state.release();
		}
	}
}
#end
