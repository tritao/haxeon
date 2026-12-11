import std.thread.Guarded;
import sys.thread.Lock;
import sys.thread.Thread;

// Guarded<T> owns its value under a recursive lock: concurrent updates lose no writes, tryWith succeeds when free,
// replace swaps atomically, and throwing inside with() still releases the lock via defer.
function main():Int {
	var state = new Guarded<Array<Int>>([0]);
	if (!state.tryWith(a -> a[0] = 1))
		return 1;
	var prev = state.replace([0]);
	if (prev[0] != 1)
		return 2;
	try {
		state.withVoid(_ -> throw "boom");
		return 3;
	} catch (_:Dynamic) {}
	// Lock must be released after exception so subsequent threads do not deadlock.
	var done = new Lock();
	for (_ in 0...4)
		Thread.create(() -> {
			for (_ in 0...10000)
				state.withVoid(a -> a[0] = a[0] + 1);
			done.release();
		});
	for (_ in 0...4)
		done.wait();
	return state.with(a -> a[0]) == 40000 ? 42 : 4;
}
