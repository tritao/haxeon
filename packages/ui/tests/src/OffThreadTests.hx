import haxeon.platform.app.Runtime;
import haxeon.platform.event.EventPump;
import haxeon.ui.FontCollection;
import haxeon.ui.core.AsyncOwner;
import haxeon.ui.core.AsyncTask;
import haxeon.ui.host.EventPumpScheduler;
import haxeon.ui.host.UiHostContext;
import std.async.Future;
import std.async.Outcome;
import std.test.Expect;
import std.thread.CancellationToken;
import std.time.Instant;
#if wasm
import std.async.Scheduler.TrampolineScheduler;
#else
import std.thread.AtomicBool;
import std.thread.AtomicInt;
import std.thread.Semaphore;
import std.thread.ThreadLocal;
#end

function succeeded<T>(outcome:Null<Outcome<Result<T, Exception>>>):Null<T>
	return switch outcome {
		case Success(Ok(value)): value;
		case _: null;
	};

function failure<T>(outcome:Null<Outcome<Result<T, Exception>>>):Null<String>
	return switch outcome {
		case Success(Err(error)): error.message;
		case _: null;
	};

function cancelled<T>(outcome:Null<Outcome<T>>):Bool
	return outcome != null && outcome.match(Cancelled);

@:test function offThreadWithACancelledTokenRunsNothing():Void {
	final source = new CancellationSource();
	source.cancel();
	var ran = false;
	final future = Future.offThread(_ -> ran = true, null, source.token());
	Expect.that(cancelled(future.outcome), "a cancelled token settles at once");
	Expect.that(!ran, "work must not run");
}

#if wasm
@:test function offThreadDeliversOnlyThroughItsScheduler():Void {
	final scheduler = new TrampolineScheduler();
	final future = Future.offThread(_ -> 42, scheduler);
	var delivered:Null<Int> = null;
	future.onComplete(outcome -> delivered = succeeded(outcome));
	Expect.that(!future.isComplete(), "a scheduled delivery never settles inside offThread");
	scheduler.drain();
	Expect.equal(delivered ?? -1, 42);
}

@:test function offThreadRunsInlineOnWasm():Void {
	Expect.equal(succeeded(Future.offThread(_ -> 7).outcome) ?? -1, 7);
	final fail:(CancellationToken) -> Int = _ -> throw new Exception("inline");
	final thrown = Future.offThread(fail);
	Expect.equal(failure(thrown.outcome) ?? "", "inline");
	final source = new CancellationSource();
	final during = Future.offThread(_ -> source.cancel(), null, source.token());
	Expect.that(cancelled(during.outcome), "cancelled while running");
}
#else
/** Polls and waits as a host's loop does, until `done`. */
function pumpUntil(events:EventPump, done:() -> Bool):Void {
	final deadline = Instant.now().after(10.0);
	while (!done()) {
		if (!Instant.now().isBefore(deadline)) throw new Exception("Timed out waiting for a delivery");
		if (!events.poll()) events.wait(1.0);
	}
}

@:test function offThreadSettlesOnTheEventPumpThread():Void {
	final runtime = Runtime.start();
	defer runtime.dispose();
	final events = runtime.events;
	final onUi = new ThreadLocal<Bool>();
	onUi.value = true;
	final workerWasUi = new AtomicBool(true);
	final gate = new Semaphore(0);
	final task = new AsyncTask<Result<Int, Exception>>();
	defer task.dispose();
	var callbackOnUi = false;
	var callbacks = 0;

	task.start(token -> Future.offThread(_ -> {
		gate.acquire();
		workerWasUi.store(onUi.value == true);
		return 42;
	}, new EventPumpScheduler(events), token, "ui-tests.work")).onComplete(_ -> {
		callbacks++;
		callbackOnUi = onUi.value == true;
	});
	Expect.that(task.loading, "the task loads while the worker runs");
	gate.release();
	pumpUntil(events, () -> !task.loading);

	Expect.that(!workerWasUi.load(), "work runs off the UI thread");
	Expect.that(callbackOnUi, "callbacks run on the UI thread");
	Expect.equal(callbacks, 1);
	Expect.that(task.state.value.match(Ready(Ok(42))), "the task is ready with the result");
}

@:test function offThreadWakesAWaitingPump():Void {
	final runtime = Runtime.start();
	defer runtime.dispose();
	final events = runtime.events;
	while (events.poll()) {}
	final future = Future.offThread(_ -> {
		// Long enough that the pump below is waiting when the worker ends.
		new Semaphore(0).tryAcquire(0.1);
		return 1;
	}, new EventPumpScheduler(events));
	final started = Instant.now();
	while (!future.isComplete() && started.elapsed() < 20.0) {
		if (!events.poll()) events.wait(20.0);
	}
	Expect.that(future.isComplete(), "the work was delivered");
	Expect.that(started.elapsed() < 10.0, "the delivery ended the wait, not its timeout");
}

@:test function offThreadFailureReachesTheTaskAsAValue():Void {
	final runtime = Runtime.start();
	defer runtime.dispose();
	final events = runtime.events;
	final task = new AsyncTask<Result<Int, Exception>>();
	defer task.dispose();
	final fail:(CancellationToken) -> Int = _ -> throw new Exception("disk full");
	final future = task.start(token -> Future.offThread(fail, new EventPumpScheduler(events), token));
	pumpUntil(events, future.isComplete);
	Expect.that(!task.loading, "a failure does not leave the task loading");
	Expect.equal(failure(future.outcome) ?? "", "disk full");
	Expect.that(task.state.value.match(Ready(Err(_))), "the task holds the error");
}

@:test function cancellingATaskCancelsTheWorkAndDropsItsResult():Void {
	final runtime = Runtime.start();
	defer runtime.dispose();
	final events = runtime.events;
	final scheduler = new EventPumpScheduler(events);
	final started = new Semaphore(0);
	final resume = new Semaphore(0);
	final sawCancel = new AtomicBool(false);
	final task = new AsyncTask<Result<String, Exception>>();
	defer task.dispose();

	final stale = task.start(token -> Future.offThread(inner -> {
		started.release();
		resume.acquire();
		sawCancel.store(inner.isCancelled());
		return "stale";
	}, scheduler, token));
	started.acquire();
	final fresh = task.start(token -> Future.offThread(_ -> "fresh", scheduler, token));
	Expect.that(cancelled(stale.outcome), "the replaced run is cancelled at once");
	pumpUntil(events, fresh.isComplete);
	resume.release();
	// The stale worker still posts its delivery: wait for it, so that it had its chance to overwrite the state.
	pumpUntil(events, () -> sawCancel.load());
	final after = Future.offThread(_ -> new Semaphore(0).tryAcquire(0.05), scheduler);
	pumpUntil(events, after.isComplete);
	Expect.that(task.state.value.match(Ready(Ok("fresh"))), "the stale result is ignored");

	task.start(token -> Future.offThread(inner -> {
		while (!inner.isCancelled()) new Semaphore(0).tryAcquire(0.001);
		started.release();
		return "late";
	}, scheduler, token));
	task.cancel();
	Expect.that(task.state.value.match(Cancelled), "cancel is immediate");
}

@:test function disposingAnOwnerCancelsItsWork():Void {
	final runtime = Runtime.start();
	defer runtime.dispose();
	final started = new Semaphore(0);
	final stopped = new Semaphore(0);
	final owner = new AsyncOwner();
	final future = owner.spawn(token -> Future.offThread(inner -> {
		started.release();
		while (!inner.isCancelled()) new Semaphore(0).tryAcquire(0.001);
		stopped.release();
	}, new EventPumpScheduler(runtime.events), token));
	started.acquire();
	owner.dispose();
	Expect.that(cancelled(future.outcome), "the future is cancelled");
	Expect.that(stopped.tryAcquire(10.0), "the work observed the disposal");
}

@:test function cancellingOnlyTheTokenSettlesWhenTheWorkEnds():Void {
	final source = new CancellationSource();
	final started = new Semaphore(0);
	final settled = new Semaphore(0);
	final future = Future.offThread(inner -> {
		started.release();
		while (!inner.isCancelled()) new Semaphore(0).tryAcquire(0.001);
		inner.throwIfCancelled();
	}, null, source.token());
	future.onComplete(_ -> settled.release());
	started.acquire();
	source.cancel();
	Expect.that(settled.tryAcquire(10.0), "the future settles");
	Expect.that(cancelled(future.outcome), "throwing on cancellation is a cancellation, not a failure");
}

@:test function offThreadWithoutASchedulerNeverLosesACallback():Void {
	final rounds = 500;
	final calls = new AtomicInt(0);
	final done = new Semaphore(0);
	// The worker settles while this thread registers: each callback must run exactly once whoever is first.
	for (_ in 0...rounds) {
		Future.offThread(_ -> 1).onComplete(_ -> {
			calls.fetchAdd(1);
			done.release();
		});
	}
	for (_ in 0...rounds)
		Expect.that(done.tryAcquire(10.0), "a callback was lost");
	Expect.equal(calls.load(), rounds);
}

@:test function detachedContextSchedulesOnItsPump():Void {
	final runtime = Runtime.start();
	defer runtime.dispose();
	final fonts = FontCollection.create();
	defer fonts.dispose();
	final host = UiHostContext.detached(fonts, runtime.events);
	var ran = false;
	host.scheduler.schedule(() -> ran = true);
	Expect.that(!ran, "schedule never runs the task inside the call");
	pumpUntil(runtime.events, () -> ran);

	final future = Future.offThread(_ -> "exported", host.scheduler, null, "export");
	pumpUntil(runtime.events, future.isComplete);
	Expect.equal(succeeded(future.outcome) ?? "", "exported");
}
#end
