package compiler.core;

import compiler.core.ErrorStream;
import runtime.NumberText;
#if !wasm
import std.process.Command;
import std.process.Environment;
import std.process.OperatingSystem;
#end
import std.regex.Regex;
import std.thread.Mutex;
import std.thread.Semaphore;

#if !wasm
private class PoolWorker {
	public final wake = new Semaphore();
	public var job:Null<() -> Void> = null;
	public var done:Null<Semaphore> = null;
	public var stopped = false;
	final thread:std.thread.Thread<Void>;

	public function new() {
		thread = std.thread.Thread.spawn("compiler.worker", loop);
	}

	/** Asks the worker, parked between jobs, to end; `awaitEnd` waits for it. */
	public function stop():Void {
		stopped = true;
		wake.release();
	}

	/**
	 * Waits until the worker has ended. The thread is joined, which also waits until it has left the runtime: until
	 * then a collection scans its stack, where its jobs left values it would keep, more or fewer as the thread happens to be
	 * further along leaving.
	 */
	public function awaitEnd():Void {
		thread.join();
	}

	function loop():Void {
		while (true) {
			wake.acquire();
			if (stopped)
				return;
			runOnce();
		}
	}

	function runOnce():Void {
		var fn = job, signal = done;
		job = null;
		done = null;
		try {
			if (fn != null)
				fn();
		} catch (error:Exception) {
			// `forEach`/`forEachWith` catch inside `run`, so reaching here means a caller passed an unguarded job.
			// Still release `signal` so `dispatch` never deadlocks.
			ErrorStream.write("compiler.worker uncaught error: " + '$error' + "\n");
		}
		fn = null;
		if (signal != null)
			signal.release();
		signal = null;
	}
}

#end

/**
 * Runs independent pieces of work on several threads, the caller's among them. A piece is an index: `work(index)` must write
 * only what belongs to its index, such as a slot of an array the caller sized, and read nothing another piece writes. The caller
 * then sees the same results whatever the scheduling. The first exception a piece throws stops the pieces not yet started and is
 * rethrown to the caller once every thread is done.
 */
class Parallel {
	@:processWide("synchronizes access to the shared worker pool")
	static final poolLock = new Mutex();

	#if !wasm
	@:processWide("reusable worker threads shared across parallel compiler phases")
	static final pool:Array<PoolWorker> = [];
	#end

	@:processWide("prevents nested parallel calls from deadlocking on the shared pool")
	static var poolBusy = false;

	@:processWide("caches the detected default thread count once per process")
	static var cachedDefaultThreads = 0;

	static inline final FALLBACK_THREADS = 4;
	static inline final MAX_DEFAULT_THREADS = 8;
	static inline final MAX_CONFIGURED_THREADS = 256;

	/**
	 * Default worker count for parallel compiler phases: scales with logical processors while avoiding oversubscription
	 * on small VMs and HashLink GC/allocator contention past 8 threads (`1..4 -> cores`, `5..15 -> clamp(cores / 2, 4, 8)`,
	 * `16+ -> 8`, unknown -> 4). Cached once per process.
	 */
	public static function defaultThreads():Int {
		poolLock.acquire();
		var cached = cachedDefaultThreads;
		poolLock.release();
		if (cached > 0)
			return cached;
		var computed = computeDefaultThreads(logicalProcessors());
		poolLock.acquire();
		if (cachedDefaultThreads <= 0)
			cachedDefaultThreads = computed;
		cached = cachedDefaultThreads;
		poolLock.release();
		return cached;
	}

	/** Worker count for a phase: parses `envVar` if set to a positive integer (clamped to `1..256`), otherwise `defaultThreads()`. */
	public static function configuredThreads(envVar:String):Int {
		var parsed = parsePositiveInt(HostEnv.variable(envVar));
		if (parsed != null)
			return parsed > MAX_CONFIGURED_THREADS ? MAX_CONFIGURED_THREADS : parsed;
		return defaultThreads();
	}

	/** Maps a detected logical processor count (or `null` when unavailable) to the default worker thread count. */
	public static function computeDefaultThreads(cores:Null<Int>):Int {
		if (cores == null || cores <= 0)
			return FALLBACK_THREADS;
		if (cores <= FALLBACK_THREADS)
			return cores;
		var half = Math.trunc(cores / 2);
		if (half < FALLBACK_THREADS)
			return FALLBACK_THREADS;
		return half > MAX_DEFAULT_THREADS ? MAX_DEFAULT_THREADS : half;
	}

	/**
	 * Logical processors of this machine, or `null` when unavailable: reads `NUMBER_OF_PROCESSORS` on Windows (and
	 * anywhere it is set), then what Linux lets this process run on, and otherwise runs `sysctl -n hw.logicalcpu` on macOS
	 * or `nproc` elsewhere.
	 */
	public static function logicalProcessors():Null<Int> {
		#if wasm
		return 1;
		#else
		var envCount = parsePositiveInt(Environment.variable("NUMBER_OF_PROCESSORS"));
		if (envCount != null)
			return envCount;
		if (Environment.operatingSystem() == OperatingSystem.Windows)
			return null;
		var allowed = allowedProcessors();
		if (allowed != null)
			return allowed;
		var system = Environment.operatingSystem(),
			mac = system == OperatingSystem.MacOs || system == OperatingSystem.Ios,
			command = new Command(mac ? "sysctl" : "nproc").args(mac ? ["-n", "hw.logicalcpu"] : []);
		return switch command.output() {
			case Ok(finished) if (finished.succeeded()): parsePositiveInt(finished.stdoutText());
			case _: null;
		}
		#end
	}

	/** The number of processors Linux lets this process run on, as `nproc` counts them, or `null` on another system. */
	static function allowedProcessors():Null<Int> {
		#if wasm
		return null;
		#else
		try {
			var status = DiskFiles.readStream("/proc/self/status");
			var list = Regex.compile("(?m)^Cpus_allowed_list:[ \\t]*([0-9,-]+)$").unwrap();
			var found = list.find(status);
			return found == null ? null : countProcessorList(found.group(1) ?? "");
		} catch (_:Exception) {
			return null;
		}
		#end
	}

	/** The number of processors a Linux list such as `0-3,8` names, or `null` when it is not one. */
	public static function countProcessorList(list:String):Null<Int> {
		var count = 0;
		for (range in list.split(",")) {
			var ends = range.split("-"),
				first = NumberText.parseIntPrefix(ends[0]),
				last = NumberText.parseIntPrefix(ends[ends.length - 1]);
			if (ends.length > 2 || first == null || last == null || last < first)
				return null;
			count += last - first + 1;
		}
		return count;
	}

	/** Parses a strictly decimal positive integer (rejecting trailing junk or overflow), or `null`. */
	static function parsePositiveInt(raw:Null<String>):Null<Int> {
		if (raw == null)
			return null;
		var text = raw.trim();
		var length = text.byteLength();
		if (length == 0 || length > 9)
			return null;
		var value = 0;
		for (i in 0...length) {
			var code = text.utf8Bytes().get(i);
			if (code < "0".code || code > "9".code)
				return null;
			value = value * 10 + (code - "0".code);
		}
		return value > 0 ? value : null;
	}

	static function dispatch(workerCount:Int, @:escaping run:() -> Void):Void {
		#if wasm
		run();
		#else
		poolLock.acquire();
		if (poolBusy) {
			poolLock.release();
			run();
			return;
		}
		poolBusy = true;
		try {
			while (pool.length < workerCount)
				pool.push(new PoolWorker());
		} catch (error:Exception) {
			poolBusy = false;
			poolLock.release();
			throw error;
		}
		poolLock.release();
		var finished = new Semaphore();
		for (i in 0...workerCount) {
			var worker = pool[i];
			worker.job = run;
			worker.done = finished;
			worker.wake.release();
		}
		var thrown:Null<Exception> = null;
		try
			run()
		catch (error:Exception)
			thrown = error;
		for (_ in 0...workerCount)
			finished.acquire();
		poolLock.acquire();
		poolBusy = false;
		poolLock.release();
		if (thrown != null)
			throw thrown;
		#end
	}

	/** Whether any worker threads are currently parked in the shared pool. */
	public static function hasWorkers():Bool {
		#if wasm
		return false;
		#else
		poolLock.acquire();
		var active = pool.length > 0;
		poolLock.release();
		return active;
		#end
	}

	/**
	 * Ends all parked pool workers and waits until they have (`PoolWorker.awaitEnd`), so that no collection after scans their stacks
	 * or keeps their TLS scratch: at memory boundaries, a phase's end, a request's.
	 */
	public static function releaseWorkers():Void {
		#if !wasm
		poolLock.acquire();
		if (poolBusy || pool.length == 0) {
			poolLock.release();
			return;
		}
		poolBusy = true;
		var stopping = pool.copy();
		pool.truncate(0);
		poolLock.release();
		try {
			for (worker in stopping)
				worker.stop();
			for (worker in stopping)
				worker.awaitEnd();
		} catch (error:Exception) {
			poolLock.acquire();
			poolBusy = false;
			poolLock.release();
			throw error;
		}
		poolLock.acquire();
		poolBusy = false;
		poolLock.release();
		#end
	}

	/** `work` is marked escaping because the threads that run it hold it; they all end before this returns. */
	public static function forEach(count:Int, threads:Int, @:parallel @:escaping work:(Int) -> Void):Void {
		if (count <= 0)
			return;
		if (threads > count)
			threads = count;
		if (threads <= 1) {
			for (index in 0...count)
				work(index);
			return;
		}
		var next = 0, failed = false, failure:Null<Exception> = null, mutex = new Mutex();
		function take():Int {
			mutex.acquire();
			var index = !failed && next < count ? next++ : -1;
			mutex.release();
			return index;
		}
		function run():Void {
			var index = take();
			while (index >= 0) {
				try
					work(index)
				catch (error:Exception) {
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
		// A worker past the last chunk would make its state and find no work.
		var chunks = Math.trunc((count + chunk - 1) / chunk);
		if (threads > chunks)
			threads = chunks;
		if (threads <= 1) {
			var state = makeState();
			for (index in 0...count)
				work(index, state);
			return;
		}
		var next = 0, failed = false, failure:Null<Exception> = null, mutex = new Mutex();
		function take():Int {
			mutex.acquire();
			var start = !failed && next < count ? next : -1;
			if (start >= 0)
				next = start + chunk < count ? start + chunk : count;
			mutex.release();
			return start;
		}
		function run():Void {
			var state:S;
			try
				state = makeState()
			catch (error:Exception) {
				mutex.acquire();
				if (!failed) {
					failed = true;
					failure = error;
				}
				mutex.release();
				return;
			}
			var start = take();
			while (start >= 0) {
				var end = start + chunk < count ? start + chunk : count;
				try {
					for (index in start...end)
						work(index, state);
				} catch (error:Exception) {
					mutex.acquire();
					if (!failed) {
						failed = true;
						failure = error;
					}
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
