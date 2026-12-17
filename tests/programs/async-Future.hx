import std.async.Promise;

function main():Int {
	var promise = new Promise<Int>();
	var future = promise.future;
	var sum = 0;
	future.onComplete(outcome -> switch outcome {
		case Success(value): sum += value;
		case _:
	});
	promise.complete(7);
	promise.complete(40);
	future.onComplete(outcome -> switch outcome {
		case Success(value): sum += value;
		case _:
	});
	if (sum != 14 || !future.isComplete() || future.canCancel() || future.stopObserving())
		return 1;

	var cancelled = new Promise<Int>();
	var requests = 0;
	var sawCancelled = false;
	cancelled.setControls(() -> requests++);
	cancelled.future.onComplete(outcome -> sawCancelled = outcome.match(Cancelled));
	if (!cancelled.future.canCancel() || !cancelled.future.cancel() || cancelled.future.cancel()
		|| !cancelled.future.isCancellationRequested() || cancelled.future.isComplete() || requests != 1)
		return 2;
	cancelled.cancel();
	if (!sawCancelled)
		return 3;

	var detached = new Promise<Int>();
	var detaches = 0;
	var sawStopped = false;
	detached.setControls(() -> requests++, () -> {
		detaches++;
		detached.complete(99);
	});
	detached.future.onComplete(outcome -> sawStopped = outcome.match(Stopped) && detaches == 1);
	if (!detached.future.stopObserving() || detached.future.stopObserving() || !sawStopped || requests != 1
		|| detached.future.cancel())
		return 4;

	// An expected failure is the future's value.
	var failed = new Promise<Result<Int, String>>();
	var reason = "";
	failed.complete(Err("refused"));
	failed.future.onComplete(outcome -> switch outcome {
		case Success(Err(why)): reason = why;
		case _:
	});
	if (reason != "refused")
		return 5;

	// A promise of no value completes with none, and its success carries none.
	var done = new Promise<Void>();
	var completions = 0;
	done.future.onComplete(outcome -> switch outcome {
		case Success(): completions++;
		case _:
	});
	done.complete();
	if (completions != 1)
		return 6;

	// A callback that throws null still fails the completion, after the other callbacks ran.
	var failing = new Promise<Int>();
	var later = 0, rethrown = false;
	failing.future.onComplete(_ -> @:nullSafety(Off) throw null);
	failing.future.onComplete(_ -> later++);
	try failing.complete(1) catch (_:Dynamic) rethrown = true;
	return rethrown && later == 1 ? 42 : 7;
}
