package std.async;

import std.collections.Deque;
#if !wasm
import std.thread.WorkerPool;
#end

/**
 * Dispatches deferred work units according to a scheduling policy.
 */
interface Scheduler {
	/** Enqueues or dispatches `task` for execution. */
	function schedule(@:escaping task:Void->Void):Void;
}

/**
 * Deterministic single-threaded FIFO scheduler backed by a `Deque`.
 *
 * Tasks are queued by `schedule` and executed explicitly via `step` or `drain`. Calling `schedule` from inside a
 * running task appends to the queue without recursing, preventing stack overflow on deep continuation chains.
 */
class TrampolineScheduler implements Scheduler {
	final queue = new Deque<Void->Void>();

	/** Creates an empty trampoline scheduler. */
	public function new() {}

	/** Appends `task` to the back of the FIFO queue. */
	public function schedule(@:escaping task:Void->Void):Void {
		queue.pushBack(task);
	}

	/**
	 * Executes at most one queued task in FIFO order.
	 * Returns `true` if a task ran, or `false` if the queue was empty.
	 */
	public function step():Bool {
		final task = queue.popFront();
		if (task == null)
			return false;
		task();
		return true;
	}

	/**
	 * Executes queued tasks in FIFO order until the queue is empty, including tasks scheduled re-entrantly while
	 * draining. Returns the total number of tasks executed.
	 */
	public function drain():Int {
		var executed = 0;
		while (true) {
			final task = queue.popFront();
			if (task == null)
				break;
			executed++;
			task();
		}
		return executed;
	}

	/** Returns the number of tasks currently waiting in the queue. */
	public function pending():Int
		return queue.length;
}

#if wasm
/**
 * Cross-target scheduler that wraps a `std.thread.WorkerPool` on threaded targets and falls back to a
 * `TrampolineScheduler` on single-threaded Wasm targets.
 */
class WorkerPoolScheduler implements Scheduler {
	final trampoline = new TrampolineScheduler();
	var closed = false;

	/** Creates a scheduler backed by a `TrampolineScheduler` on Wasm targets. */
	public function new(workers:Int = 0) {}

	/** Queues `task` on the underlying trampoline. Throws if the scheduler has been closed. */
	public function schedule(@:escaping task:Void->Void):Void {
		if (closed)
			throw new Exception("std.async.WorkerPoolScheduler is closed");
		trampoline.schedule(task);
	}

	/** Executes all queued tasks on the underlying trampoline and returns the number executed. */
	public function drain():Int
		return trampoline.drain();

	/** Returns the number of queued tasks waiting to be drained. */
	public function pending():Int
		return trampoline.pending();

	/** Marks the scheduler closed so subsequent `schedule` calls throw. Calling `close` more than once is safe. */
	public function close():Void {
		closed = true;
	}
}
#else
/**
 * Cross-target scheduler that wraps a `std.thread.WorkerPool` on threaded targets and falls back to a
 * `TrampolineScheduler` on single-threaded Wasm targets.
 */
class WorkerPoolScheduler implements Scheduler {
	static final DEFAULT_WORKERS = 4;

	final pool:WorkerPool;

	/**
	 * Creates a scheduler backed by a `std.thread.WorkerPool`.
	 * Values `<= 0` use the default worker count.
	 */
	public function new(workers:Int = 0) {
		final count = workers <= 0 ? DEFAULT_WORKERS : workers;
		pool = new WorkerPool(count);
	}

	/** Dispatches `task` onto the underlying `WorkerPool`. Throws if the scheduler has been closed. */
	public function schedule(@:escaping task:Void->Void):Void {
		final batch:Array<Void->Void> = [task];
		pool.forEach(batch, run -> run());
	}

	/** No-op on threaded targets where `schedule` dispatches immediately; returns `0` for cross-target parity. */
	public function drain():Int
		return 0;

	/** Returns `0` on threaded targets where `schedule` dispatches immediately. */
	public function pending():Int
		return 0;

	/** Stops and joins the underlying `WorkerPool`. Calling `close` more than once is a no-op. */
	public function close():Void {
		pool.close();
	}
}
#end
