import std.async.Outcome;
import std.async.Timers;
import std.time.Instant;
#if !wasm
import std.thread.Semaphore;
#end

function main():Int {
	final start = Instant.now();

	// 1. Long timer cancelled immediately must settle as Cancelled without waiting.
	final longTimer = Timers.delay(5000);
	if (longTimer.isComplete())
		return 1;
	if (!longTimer.canCancel())
		return 2;
	var cancelledOutcome = false;
	longTimer.onComplete(outcome -> switch outcome {
		case Cancelled:
			cancelledOutcome = true;
		case _:
	});
	if (!longTimer.cancel())
		return 3;
	if (!longTimer.isComplete())
		return 4;
	if (!cancelledOutcome)
		return 5;
	if (longTimer.cancel())
		return 6;

	// 2. stopObserving() on a pending long timer must settle as Stopped and detach cleanly.
	final detachedTimer = Timers.delay(5000);
	var stoppedOutcome = false;
	detachedTimer.onComplete(outcome -> switch outcome {
		case Stopped:
			stoppedOutcome = true;
		case _:
	});
	if (!detachedTimer.stopObserving())
		return 7;
	if (!detachedTimer.isComplete() || !stoppedOutcome)
		return 8;

	#if !wasm
	// 3. Zero and negative delays resolve immediately with Success on native targets.
	final zeroTimer = Timers.delay(0);
	var zeroOk = false;
	zeroTimer.onComplete(outcome -> switch outcome {
		case Success(_):
			zeroOk = true;
		case _:
	});
	if (!zeroTimer.isComplete() || !zeroOk)
		return 9;

	final negTimer = Timers.delay(-10);
	var negOk = false;
	negTimer.onComplete(outcome -> switch outcome {
		case Success(_):
			negOk = true;
		case _:
	});
	if (!negTimer.isComplete() || !negOk)
		return 10;

	// 4. Short delay (5 ms) resolves asynchronously with Success.
	final done = new Semaphore(0);
	var shortOk = false;
	final shortTimer = Timers.delay(5);
	shortTimer.onComplete(outcome -> {
		switch outcome {
			case Success(_):
				shortOk = true;
			case _:
		}
		done.release();
	});
	if (!done.tryAcquire(2.0))
		return 11;
	if (!shortOk || !shortTimer.isComplete())
		return 12;
	#else
	// 3. Zero and negative delays schedule a cancellable host timer on Wasm.
	final zeroTimer = Timers.delay(0);
	if (!zeroTimer.canCancel() || !zeroTimer.cancel() || !zeroTimer.isComplete())
		return 9;
	final negTimer = Timers.delay(-10);
	if (!negTimer.canCancel() || !negTimer.cancel() || !negTimer.isComplete())
		return 10;
	#end

	// Ensure cancelled 5000 ms timers did not block execution.
	if (start.elapsed() > 1.0)
		return 13;

	return 42;
}
