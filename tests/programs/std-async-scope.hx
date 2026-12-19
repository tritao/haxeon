import std.async.AsyncScope;
import std.async.Outcome;
import std.async.Promise;
import std.async.Scheduler;
import std.thread.CancellationToken;

function testTrampolineScheduler():Int {
	final scheduler = new TrampolineScheduler();
	if (scheduler.pending() != 0 || scheduler.step() || scheduler.drain() != 0)
		return 1;

	// Deterministic FIFO order with step() and drain().
	final order:Array<Int> = [];
	scheduler.schedule(() -> order.push(1));
	scheduler.schedule(() -> order.push(2));
	scheduler.schedule(() -> order.push(3));
	if (scheduler.pending() != 3)
		return 2;

	if (!scheduler.step() || scheduler.pending() != 2)
		return 3;
	if (order.length != 1 || order[0] != 1)
		return 4;

	final drained = scheduler.drain();
	if (drained != 2 || scheduler.pending() != 0)
		return 5;
	if (order.length != 3 || order[0] != 1 || order[1] != 2 || order[2] != 3)
		return 6;

	// Re-entrant schedule() 100 levels deep without stack overflow.
	var depth = 0;
	final maxDepth = 100;
	function enqueueNext():Void {
		if (depth < maxDepth) {
			depth++;
			scheduler.schedule(enqueueNext);
		}
	}
	scheduler.schedule(enqueueNext);
	final executed = scheduler.drain();
	if (depth != maxDepth || executed != maxDepth + 1 || scheduler.pending() != 0)
		return 7;

	return 0;
}

function testWorkerPoolScheduler():Int {
	final pool = new WorkerPoolScheduler(2);
	final scope = new AsyncScope();

	var ran = 0;
	pool.schedule(() -> {
		ran += 10;
	});
	final f1 = scope.launch(pool, _ -> 20);
	final f2 = scope.launch(pool, _ -> 12);

	var v1 = 0;
	var v2 = 0;
	f1.onComplete(outcome -> switch outcome {
		case Success(v): v1 = v;
		case _:
	});
	f2.onComplete(outcome -> switch outcome {
		case Success(v): v2 = v;
		case _:
	});

	// Cross-target drain() + close() works identically on HL, wasm32, and wasm-gc.
	pool.drain();
	if (ran != 10 || !f1.isComplete() || !f2.isComplete() || v1 != 20 || v2 != 12)
		return 10;
	if (scope.activeCount() != 0)
		return 11;

	pool.close();
	pool.close();

	// Default workers (0) also works and closes cleanly.
	final defaultPool = new WorkerPoolScheduler();
	var defaultRan = false;
	defaultPool.schedule(() -> {
		defaultRan = true;
	});
	defaultPool.drain();
	defaultPool.close();
	if (!defaultRan)
		return 12;

	return 0;
}

function testAsyncScopeTrackLaunchAwaitAll():Int {
	final scheduler = new TrampolineScheduler();
	final scope = new AsyncScope();

	if (scope.isCancelled() || scope.token().isCancelled() || scope.activeCount() != 0)
		return 20;

	// awaitAll() resolves immediately when activeCount() == 0.
	final emptyWait = scope.awaitAll();
	if (!emptyWait.isComplete())
		return 21;

	// Already-settled future is not counted as active.
	final donePromise = new Promise<Int>();
	donePromise.complete(1);
	scope.track(donePromise.future);
	if (scope.activeCount() != 0)
		return 22;

	// Track a manual pending future and launch two scheduled futures.
	final manual = new Promise<String>();
	scope.track(manual.future);
	final launched1 = scope.launch(scheduler, tok -> tok.isCancelled() ? -1 : 100);
	final launched2 = scope.launch(scheduler, tok -> tok.isCancelled() ? -1 : 200);
	if (scope.activeCount() != 3)
		return 23;

	var allDone = false;
	final waitAll = scope.awaitAll();
	if (waitAll.isComplete())
		return 24;
	waitAll.onComplete(outcome -> allDone = outcome.match(Success(_)));

	var out1 = 0;
	var out2 = 0;
	launched1.onComplete(outcome -> switch outcome {
		case Success(v): out1 = v;
		case _:
	});
	launched2.onComplete(outcome -> switch outcome {
		case Success(v): out2 = v;
		case _:
	});

	scheduler.drain();
	if (out1 != 100 || out2 != 200 || scope.activeCount() != 1 || allDone || waitAll.isComplete())
		return 25;

	manual.complete("done");
	if (scope.activeCount() != 0 || !allDone || !waitAll.isComplete())
		return 26;

	return 0;
}

function testAsyncScopeCancellation():Int {
	final scheduler = new TrampolineScheduler();
	final scope = new AsyncScope();

	// Track a cancellable promise and launch a queued task.
	final pending = new Promise<Int>();
	pending.setControls(() -> pending.cancel());
	var pendingCancelled = false;
	scope.track(pending.future).onComplete(outcome -> pendingCancelled = outcome.match(Cancelled));

	var workExecuted = false;
	var launchedCancelled = false;
	final launched = scope.launch(scheduler, _ -> {
		workExecuted = true;
		return 7;
	});
	launched.onComplete(outcome -> launchedCancelled = outcome.match(Cancelled));

	if (scope.activeCount() != 2)
		return 30;

	var waitSettled = false;
	final wait = scope.awaitAll();
	wait.onComplete(outcome -> waitSettled = outcome.match(Success(_)));

	// Cancelling the scope cancels all pending children and resolves awaitAll.
	scope.cancel();
	if (!scope.isCancelled() || !scope.token().isCancelled())
		return 31;
	if (!pendingCancelled || !launchedCancelled || scope.activeCount() != 0 || !waitSettled)
		return 32;

	// Draining the scheduler must NOT execute the cancelled work.
	scheduler.drain();
	if (workExecuted)
		return 33;

	// Subsequently tracked future is cancelled immediately and not retained.
	final latePromise = new Promise<Int>();
	var lateCancelCalled = false;
	latePromise.setControls(() -> {
		lateCancelCalled = true;
		latePromise.cancel();
	});
	var lateCancelled = false;
	scope.track(latePromise.future).onComplete(outcome -> lateCancelled = outcome.match(Cancelled));
	if (!lateCancelCalled || !lateCancelled || scope.activeCount() != 0)
		return 34;

	// Subsequently launched work settles immediately as Cancelled without running.
	var lateLaunchRan = false;
	var lateLaunchCancelled = false;
	final lateLaunched = scope.launch(scheduler, _ -> {
		lateLaunchRan = true;
		return 9;
	});
	lateLaunched.onComplete(outcome -> lateLaunchCancelled = outcome.match(Cancelled));
	scheduler.drain();
	if (lateLaunchRan || !lateLaunchCancelled || scope.activeCount() != 0)
		return 35;

	return 0;
}

function testAsyncScopeParentToken():Int {
	// Already-cancelled parent token starts the scope cancelled immediately.
	final cancelledParent = new CancellationSource();
	cancelledParent.cancel();
	final childCancelled = new AsyncScope(cancelledParent.token());
	if (!childCancelled.isCancelled() || !childCancelled.token().isCancelled())
		return 40;

	final late = new Promise<Int>();
	late.setControls(() -> late.cancel());
	var lateWasCancelled = false;
	childCancelled.track(late.future).onComplete(outcome -> lateWasCancelled = outcome.match(Cancelled));
	if (!lateWasCancelled || childCancelled.activeCount() != 0)
		return 41;

	// Uncancelled parent token that is cancelled later propagates to child scope.
	final liveParent = new CancellationSource();
	final scheduler = new TrampolineScheduler();
	final childLive = new AsyncScope(liveParent.token());
	if (childLive.isCancelled())
		return 43;

	var ranAfterParentCancel = false;
	var cancelledByParent = false;
	final f = childLive.launch(scheduler, _ -> {
		ranAfterParentCancel = true;
		return 1;
	});
	f.onComplete(outcome -> cancelledByParent = outcome.match(Cancelled));

	liveParent.cancel();
	if (!childLive.isCancelled())
		return 44;

	scheduler.drain();
	if (ranAfterParentCancel || !cancelledByParent || childLive.activeCount() != 0)
		return 45;

	return 0;
}

function main():Int {
	var code = testTrampolineScheduler();
	if (code != 0)
		return code;
	code = testWorkerPoolScheduler();
	if (code != 0)
		return code;
	code = testAsyncScopeTrackLaunchAwaitAll();
	if (code != 0)
		return code;
	code = testAsyncScopeCancellation();
	if (code != 0)
		return code;
	code = testAsyncScopeParentToken();
	if (code != 0)
		return code;
	return 42;
}
