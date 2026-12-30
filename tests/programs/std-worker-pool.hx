import std.Exception;
import std.thread.Mutex;
import std.thread.WorkerPool;

// std.thread.WorkerPool: fixed-size parallel forEach/map, deterministic ordering, sequential fallback, exception propagation, and close.
function main():Int {
	var pool = new WorkerPool(4);
	if (pool.workerCount != 4)
		return 1;

	// Empty and single-item inputs.
	var emptyCount = 0;
	pool.forEach(([]:Array<Int>), _ -> emptyCount++);
	if (emptyCount != 0)
		return 2;
	var emptyMapped = pool.map(([]:Array<Int>), x -> x * 2);
	if (emptyMapped.length != 0)
		return 3;
	var singleMapped = pool.map([21], x -> x * 2);
	if (singleMapped.length != 1 || singleMapped[0] != 42)
		return 4;

	// Parallel forEach across 200 items.
	var items = [for (i in 0...200) i];
	var lock = new Mutex();
	var sum = 0;
	var seen = 0;
	pool.forEach(items, value -> {
		lock.acquire();
		sum += value;
		seen++;
		lock.release();
	});
	if (seen != 200 || sum != 19900)
		return 5;

	// Deterministic ordering for map with Int and String outputs.
	var doubled = pool.map(items, value -> value * 3 + 1);
	if (doubled.length != 200)
		return 6;
	for (i in 0...200)
		if (doubled[i] != i * 3 + 1)
			return 7;

	var labels = pool.map([for (i in 0...64) i], value -> 'item-$value');
	if (labels.length != 64)
		return 8;
	for (i in 0...64)
		if (labels[i] != 'item-$i')
			return 9;

	// Nested call on the same pool must not deadlock.
	var nested = pool.map([1, 2, 3, 4], outer -> {
		var inner = pool.map([10, 20], x -> outer * x);
		return inner[0] + inner[1];
	});
	if (nested.join(",") != "30,60,90,120")
		return 10;

	// Exception propagation on calling thread, and pool remains usable afterwards.
	var caught = "";
	try {
		pool.forEach([for (i in 0...50) i], value -> {
			if (value == 17)
				throw new Exception("boom-17");
		});
		return 11;
	} catch (error:Exception) {
		caught = error.message;
	}
	if (caught != "boom-17")
		return 12;

	var mapCaught = "";
	try {
		pool.map([for (i in 0...50) i], value -> {
			if (value == 23)
				throw new Exception("map-boom-23");
			return value;
		});
		return 13;
	} catch (error:Exception) {
		mapCaught = error.message;
	}
	if (mapCaught != "map-boom-23")
		return 14;

	// Pool still works after exceptions.
	var afterError = pool.map([1, 2, 3], x -> x + 10);
	if (afterError.join(",") != "11,12,13")
		return 15;

	// Closing is idempotent, and submissions after close throw.
	pool.close();
	pool.close();
	if (!throws(() -> pool.forEach([1, 2], _ -> {})))
		return 16;
	if (!throws(() -> pool.map([1, 2], x -> x)))
		return 17;
	if (!throws(() -> pool.forEach(([]:Array<Int>), _ -> {})))
		return 18;

	// Sequential fallback for workerCount <= 1.
	var seq = new WorkerPool(1);
	if (seq.workerCount != 1)
		return 19;
	var seqOut = seq.map([3, 4, 5], x -> x * x);
	if (seqOut.join(",") != "9,16,25")
		return 20;
	seq.close();

	var clamped = new WorkerPool(0);
	if (clamped.workerCount != 1)
		return 21;
	var clampedOut = clamped.map([7, 8], x -> x + 1);
	if (clampedOut.join(",") != "8,9")
		return 22;
	clamped.close();

	return 42;
}

function throws(action:Void->Void):Bool {
	try
		action()
	catch (_:Exception)
		return true;
	return false;
}
