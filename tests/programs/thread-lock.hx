import std.thread.Semaphore;
import std.thread.Thread;

// A counting lock passes each release to one waiter, before or after it waits, and times out without one.
function main():Int {
	var early = new Semaphore();
	early.release();
	if (!early.tryAcquire(0.0))
		return 1;
	if (early.tryAcquire(0.01))
		return 2;
	var done = new Semaphore();
	for (_ in 0...4)
		Thread.spawn("worker", () -> done.release());
	for (_ in 0...4)
		if (!done.tryAcquire(5.0))
			return 3;
	return 42;
}
