package std.async;

import std.collections.Deque;
import std.thread.Mutex;
import std.thread.ThreadLocal;
#if !wasm
import std.thread.Semaphore;
#end

/**
 * Runs asynchronous work to its end from synchronous code, such as `main`:
 *
 * ```haxe
 * AsyncLoop.run(async () -> {
 * 	await Timers.delay(10);
 * 	println("later");
 * });
 * ```
 *
 * It turns the thread's `EventDriver`: the one a library installed, or else a queue of its own, which is enough for timers
 * and `Future.offThread`. Everything the work awaits then settles on this thread.
 *
 * A Wasm program cannot wait, as its host's events come only after it returned: there, only work that needs no event of
 * the host ends within `run`. Any other throws; start it and return instead.
 */
class AsyncLoop {
	/**
	 * How long to wait at once. A driver is woken for what it delivers; this bounds the delay when a future of the caller's
	 * is settled on another thread without going through it, or a wake comes just before the wait.
	 */
	static inline final LongestWait = 1.0;

	static final perThread = ThreadLocal<ThreadLoop>();

	/** The driver last installed on this thread, or null. Give it to `Future.offThread` to have the result delivered here. */
	public static function current():Null<EventDriver> {
		final loop = perThread.value;
		return loop == null || loop.installed.length == 0 ? null : loop.installed[loop.installed.length - 1].driver;
	}

	/** The current driver while `run` or `runUntil` turns it on this thread, else null. */
	public static function running():Null<EventDriver> {
		final loop = perThread.value;
		return loop == null || loop.depth == 0 ? null : current();
	}

	/**
	 * Makes `driver` this thread's current one, until what it returns is disposed, on this thread too. Timers started
	 * meanwhile settle through it, so it has to be pumped, by `run` or by its owner.
	 */
	public static function install(driver:EventDriver):Disposable {
		if (driver == null)
			throw Exception("AsyncLoop.install requires a driver");
		final loop = threadLoop();
		final entry = InstalledDriver(loop, driver);
		loop.installed.push(entry);
		return entry;
	}

	/**
	 * Calls `work`, pumps until the future it answers settles, and answers its value: nothing for a `Future<Void>`, as an
	 * async lambda that ends without a value makes. Throws when it was cancelled or stopped, and what the work throws,
	 * before or after it waited. Other work it started and did not await is left where it is, but what that threw by then is
	 * thrown too, when nothing observed it.
	 *
	 * `driver` is the current one meanwhile; without it, the one that is current already.
	 */
	public static function run<T>(work:() -> Future<T>, ?driver:EventDriver):T {
		return switch within(driver, (loop, active) -> pump(loop, active, work())) {
			case Success(value): value;
			case Failed(error): UnobservedFailure.rethrow(error);
			case Cancelled: throw cancelled();
			case Stopped: throw stopped();
		};
	}

	/** Pumps the current driver until `future` settles, and answers how it did. */
	public static function runUntil<T>(future:Future<T>):Outcome<T>
		return within(null, (loop, active) -> pump(loop, active, future));

	/** Throws `failure` from the current driver's next turn, or as `run` ends, if nothing observed it by then. */
	internal static function reportLater(failure:UnobservedFailure):Void {
		final driver = current();
		if (driver == null)
			return;
		final loop = threadLoop();
		loop.unobserved.push(failure);
		driver.schedule(() -> {
			loop.unobserved.remove(failure);
			failure.report();
		});
	}

	static function cancelled():Exception
		return Exception("The asynchronous work was cancelled");

	static function stopped():Exception
		return Exception("The asynchronous work was stopped");

	static function within<R>(driver:Null<EventDriver>, body:(ThreadLoop, EventDriver) -> R):R {
		final loop = threadLoop();
		final known = current();
		final active:EventDriver = driver ?? known ?? loop.ownQueue();
		final entry:Null<Disposable> = active == known ? null : install(active);
		defer entry?.dispose();
		loop.depth++;
		defer loop.depth--;
		return body(loop, active);
	}

	static function pump<T>(loop:ThreadLoop, driver:EventDriver, future:Future<T>):Outcome<T> {
		if (!future.isComplete()) {
			future.onComplete(_ -> {
				// Settled on another thread, while this one may wait.
				if (perThread.value != loop)
					driver.schedule(() -> {});
			});
		}
		while (true) {
			final outcome = future.observe();
			if (outcome != null) {
				if (loop.depth == 1 && !outcome.match(Failed(_)))
					loop.reportUnobserved();
				return outcome;
			}
			if (driver.pumpOnce() || future.isComplete())
				continue;
			#if wasm
			throw Exception("A Wasm program cannot wait for its host's events: return, and go on in the future's onComplete");
			#else
			driver.wait(LongestWait);
			#end
		}
	}

	static function threadLoop():ThreadLoop {
		final known = perThread.value;
		if (known != null)
			return known;
		final made = ThreadLoop();
		perThread.value = made;
		return made;
	}
}

/** What one thread has installed. */
private class ThreadLoop {
	/** The drivers, the current one last. */
	public final installed:Array<InstalledDriver> = [];

	/** How many calls of `run` and `runUntil` are in progress. */
	public var depth = 0;

	/** Kept from one run to the next, with what came too late for the first. */
	var own:Null<QueueDriver> = null;

	public function new() {}

	/** The failures that wait for the driver's next turn to be reported. */
	public final unobserved:Array<UnobservedFailure> = [];

	public function reportUnobserved():Void {
		while (unobserved.length > 0)
			unobserved.shift()?.report();
	}

	public function ownQueue():QueueDriver
		return own ?? (own = QueueDriver());
}

/** One `install`. */
private class InstalledDriver implements Disposable {
	public function new(final loop:ThreadLoop, public final driver:EventDriver) {}

	public function dispose():Void
		loop.installed.remove(this);
}

/** The driver of a thread that has no event loop: tasks in the order they were scheduled. */
private class QueueDriver implements EventDriver {
	final queue = Deque<() -> Void>();
	final guard = Mutex();
	#if !wasm
	final scheduled = Semaphore(0);
	#end

	public function new() {}

	public function schedule(escaping task:() -> Void):Void {
		guard.acquire();
		queue.pushBack(task);
		guard.release();
		#if !wasm
		scheduled.release();
		#end
	}

	public function pumpOnce():Bool {
		guard.acquire();
		final task = queue.popFront();
		guard.release();
		if (task == null)
			return false;
		task();
		return true;
	}

	/** May return at once for a task that has run already: each leaves a permit. */
	public function wait(timeoutSeconds:Float):Void {
		#if !wasm
		if (timeoutSeconds == Math.POSITIVE_INFINITY)
			scheduled.acquire();
		else
			_ = scheduled.tryAcquire(timeoutSeconds);
		#end
	}
}
