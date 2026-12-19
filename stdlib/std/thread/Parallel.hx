package std.thread;

#if wasm
/**
 * Runs `body` for every integer in `[start, end)` sequentially on the calling thread.
 *
 * Stops early if `token` is cancelled.
 */
function forRange(start:Int, end:Int, @:escaping body:Int->Void, ?workers:Int, ?token:CancellationToken):Void {
	if (end <= start)
		return;
	for (index in start...end) {
		if (token != null && token.isCancelled())
			return;
		body(index);
	}
}

/**
 * Runs `body` on every element of `items` sequentially on the calling thread.
 *
 * Stops early if `token` is cancelled.
 */
function forEach<T>(items:Array<T>, @:escaping body:T->Void, ?workers:Int, ?token:CancellationToken):Void {
	for (item in items) {
		if (token != null && token.isCancelled())
			return;
		body(item);
	}
}

/**
 * Applies `transform` to every element of `items` sequentially on the calling thread and returns the results in order.
 *
 * Stops early if `token` is cancelled, returning only the completed prefix.
 */
function map<T, R>(items:Array<T>, @:escaping transform:T->R, ?workers:Int, ?token:CancellationToken):Array<R> {
	var results:Array<R> = [];
	results.reserve(items.length);
	for (item in items) {
		if (token != null && token.isCancelled())
			break;
		results.push(transform(item));
	}
	return results;
}
#else
private final DEFAULT_WORKERS = 4;

/**
 * Runs `body` for every integer in `[start, end)` using structured fork-join parallelism.
 *
 * When the range has more than one element and more than one worker is active, spawns a scoped `WorkerPool`, claims
 * indices lock-free with `AtomicInt`, and joins all workers before returning. Stops claiming new indices if `token` is
 * cancelled, and propagates the first thrown `Exception` once all active workers finish their in-flight iteration.
 */
function forRange(start:Int, end:Int, @:escaping body:Int->Void, ?workers:Int, ?token:CancellationToken):Void {
	var count = end - start;
	if (count <= 0)
		return;
	if (token != null && token.isCancelled())
		return;
	var requested = workers != null ? workers : DEFAULT_WORKERS;
	var effectiveWorkers = requested < 1 ? 1 : (requested > count ? count : requested);
	if (count <= 1 || effectiveWorkers <= 1) {
		for (index in start...end) {
			if (token != null && token.isCancelled())
				return;
			body(index);
		}
		return;
	}

	final next = new AtomicInt(0);
	final failed = new AtomicBool(false);
	final pool = new WorkerPool(effectiveWorkers);
	defer pool.close();

	final workerSlots = [for (i in 0...effectiveWorkers) i];
	pool.forEach(workerSlots, _ -> {
		while (true) {
			if (failed.load() || (token != null && token.isCancelled()))
				return;
			var offset = next.fetchAdd(1);
			if (offset >= count)
				return;
			try {
				body(start + offset);
			} catch (error:Exception) {
				failed.store(true);
				throw error;
			}
		}
	});
}

/**
 * Runs `body` on every element of `items` using structured fork-join parallelism.
 *
 * Stops claiming new items if `token` is cancelled, and propagates the first thrown `Exception` after joining all workers.
 */
function forEach<T>(items:Array<T>, @:escaping body:T->Void, ?workers:Int, ?token:CancellationToken):Void {
	if (items.length == 0)
		return;
	forRange(0, items.length, index -> body(items[index]), workers, token);
}

/**
 * Applies `transform` to every element of `items` using structured fork-join parallelism and returns the results in the
 * exact order of `items`.
 *
 * Stops claiming new items if `token` is cancelled (returning only completed entries in order), and propagates the first
 * thrown `Exception` after joining all workers.
 */
function map<T, R>(items:Array<T>, @:escaping transform:T->R, ?workers:Int, ?token:CancellationToken):Array<R> {
	var count = items.length;
	if (count == 0)
		return [];
	if (token != null && token.isCancelled())
		return [];
	var requested = workers != null ? workers : DEFAULT_WORKERS;
	var effectiveWorkers = requested < 1 ? 1 : (requested > count ? count : requested);
	if (count <= 1 || effectiveWorkers <= 1) {
		var results:Array<R> = [];
		results.reserve(count);
		for (item in items) {
			if (token != null && token.isCancelled())
				break;
			results.push(transform(item));
		}
		return results;
	}

	var slots:Array<Null<R>> = [];
	slots.resize(count, null);
	var completed:Array<Int> = [];
	completed.resize(count, 0);
	forRange(0, count, index -> {
		slots[index] = transform(items[index]);
		completed[index] = 1;
	}, effectiveWorkers, token);

	var results:Array<R> = [];
	results.reserve(count);
	for (index in 0...count)
		if (completed[index] != 0)
			results.push((cast slots[index]:R));
	return results;
}
#end
