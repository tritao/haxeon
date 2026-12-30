import std.Exception;
import std.RuntimeError;
import std.thread.AtomicBool;
import std.thread.AtomicInt;
import std.thread.CancellationToken.CancellationSource;
import std.thread.Parallel;
#if !wasm
import std.thread.Thread;
#end

// std.thread.AtomicInt, AtomicBool, CancellationToken/CancellationSource, and Parallel (forRange, forEach, map).
function main():Int {
	// AtomicInt basic operations.
	var ai = new AtomicInt(10);
	if (ai.load() != 10)
		return 1;
	ai.store(25);
	if (ai.load() != 25)
		return 2;
	if (ai.exchange(40) != 25 || ai.load() != 40)
		return 3;
	if (ai.fetchAdd(7) != 40 || ai.load() != 47)
		return 4;
	if (ai.fetchSub(5) != 47 || ai.load() != 42)
		return 5;
	if (ai.increment() != 43 || ai.load() != 43)
		return 6;
	if (ai.decrement() != 42 || ai.load() != 42)
		return 7;
	if (ai.compareExchange(99, 100) || ai.load() != 42)
		return 8;
	if (!ai.compareExchange(42, 100) || ai.load() != 100)
		return 9;

	var defaultInt = new AtomicInt();
	if (defaultInt.load() != 0)
		return 10;

	#if !wasm
	// AtomicInt multi-threaded contention: 4 threads x 2500 increments = 10000 with zero lost updates.
	var counter = new AtomicInt(0);
	var threads:Array<Thread<Void>> = [];
	for (t in 0...4) {
		threads.push(Thread.spawn('atomic.inc.$t', () -> {
			for (_ in 0...2500)
				counter.increment();
		}));
	}
	for (thread in threads)
		thread.join();
	if (counter.load() != 10000)
		return 11;
	#end

	// AtomicBool operations.
	var ab = new AtomicBool();
	if (ab.load())
		return 12;
	ab.store(true);
	if (!ab.load())
		return 13;
	if (!ab.exchange(false) || ab.load())
		return 14;
	if (ab.compareExchange(true, true) || ab.load())
		return 15;
	if (!ab.compareExchange(false, true) || !ab.load())
		return 16;

	// CancellationSource / CancellationToken.
	var source = new CancellationSource();
	var token = source.token();
	if (source.isCancelled() || token.isCancelled())
		return 17;
	token.throwIfCancelled();
	if (!source.cancel())
		return 18;
	if (source.cancel())
		return 19;
	if (!source.isCancelled() || !token.isCancelled())
		return 20;
	var cancelledThrown = false;
	try {
		token.throwIfCancelled();
	} catch (error:RuntimeError) {
		cancelledThrown = error.message == "Operation was cancelled";
	}
	if (!cancelledThrown)
		return 21;

	// Parallel.forRange: empty, single, and 200 items.
	var emptyRangeHits = new AtomicInt(0);
	Parallel.forRange(5, 5, _ -> emptyRangeHits.increment(), 4);
	Parallel.forRange(10, 5, _ -> emptyRangeHits.increment(), 4);
	if (emptyRangeHits.load() != 0)
		return 22;

	var singleRangeSum = new AtomicInt(0);
	Parallel.forRange(7, 8, index -> singleRangeSum.fetchAdd(index), 4);
	if (singleRangeSum.load() != 7)
		return 23;

	var rangeSum = new AtomicInt(0);
	Parallel.forRange(0, 200, index -> rangeSum.fetchAdd(index), 4);
	if (rangeSum.load() != 19900)
		return 24;

	// Parallel.forEach: empty, single, and 200 items.
	var emptyEachHits = new AtomicInt(0);
	Parallel.forEach(([]:Array<Int>), _ -> emptyEachHits.increment(), 4);
	if (emptyEachHits.load() != 0)
		return 25;

	var singleEachSum = new AtomicInt(0);
	Parallel.forEach([21], value -> singleEachSum.fetchAdd(value), 4);
	if (singleEachSum.load() != 21)
		return 26;

	var items = [for (i in 0...200) i];
	var eachSum = new AtomicInt(0);
	Parallel.forEach(items, value -> eachSum.fetchAdd(value), 4);
	if (eachSum.load() != 19900)
		return 27;

	// Parallel.map: empty, single, and 200 items preserving output order.
	var emptyMapped = Parallel.map(([]:Array<Int>), x -> x * 2, 4);
	if (emptyMapped.length != 0)
		return 28;

	var singleMapped = Parallel.map([21], x -> x * 2, 4);
	if (singleMapped.length != 1 || singleMapped[0] != 42)
		return 29;

	var mapped = Parallel.map(items, value -> value * 3 + 1, 4);
	if (mapped.length != 200)
		return 30;
	for (i in 0...200)
		if (mapped[i] != i * 3 + 1)
			return 31;

	var labels = Parallel.map([for (i in 0...64) i], value -> 'p-$value', 4);
	if (labels.length != 64)
		return 32;
	for (i in 0...64)
		if (labels[i] != 'p-$i')
			return 33;

	// Cancellation stops Parallel early (pre-cancelled and mid-flight).
	var preCancelledHits = new AtomicInt(0);
	Parallel.forRange(0, 100, _ -> preCancelledHits.increment(), 4, token);
	if (preCancelledHits.load() != 0)
		return 34;

	var midSource = new CancellationSource();
	var midToken = midSource.token();
	var midProcessed = new AtomicInt(0);
	Parallel.forRange(0, 1000, _ -> {
		var seen = midProcessed.increment();
		if (seen >= 10)
			midSource.cancel();
	}, 1, midToken);
	if (midProcessed.load() != 10)
		return 35;

	var midMapSource = new CancellationSource();
	var midMapToken = midMapSource.token();
	var midMapped = Parallel.map([for (i in 0...100) i], value -> {
		if (value == 5)
			midMapSource.cancel();
		return value;
	}, 1, midMapToken);
	if (midMapped.length != 6 || midMapped[5] != 5)
		return 36;

	// Exception propagation in forRange / forEach / map.
	var rangeErr = "";
	try {
		Parallel.forRange(0, 100, index -> {
			if (index == 17)
				throw new Exception("range-boom-17");
		}, 4);
		return 37;
	} catch (error:Exception) {
		rangeErr = error.message;
	}
	if (rangeErr != "range-boom-17")
		return 38;

	var mapErr = "";
	try {
		Parallel.map([for (i in 0...100) i], value -> {
			if (value == 23)
				throw new Exception("map-boom-23");
			return value;
		}, 4);
		return 39;
	} catch (error:Exception) {
		mapErr = error.message;
	}
	if (mapErr != "map-boom-23")
		return 40;

	return 42;
}
