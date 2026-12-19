import std.async.AsyncScope;
import std.async.Future;
import std.async.Outcome;
import std.events.Connections;
import std.events.Event;
import std.events.EventEmitter;
import std.thread.CancellationToken;

async function awaitTwoInts(event:Event<Int>):Future<Int> {
	final first = await event.next();
	final second = await event.next();
	return first + second;
}

function testEventNextAsyncAwait():Int {
	final emitter = new EventEmitter<Int>();
	final event = emitter.event;

	// Single next() resolved once even across multiple emissions.
	var resolvedCount = 0;
	var resolvedValue = 0;
	final single = event.next();
	if (single.isComplete() || !event.hasListeners() || event.listenerCount() != 1)
		return 1;
	single.onComplete(outcome -> switch outcome {
		case Success(v):
			resolvedCount++;
			resolvedValue = v;
		case _:
	});
	emitter.emit(19);
	if (!single.isComplete() || event.hasListeners() || resolvedCount != 1 || resolvedValue != 19)
		return 2;
	emitter.emit(99);
	if (resolvedCount != 1 || resolvedValue != 19)
		return 3;

	// Awaiting sequential event.next() calls inside an async function.
	var sum = 0;
	var sumDone = false;
	final totalFuture = awaitTwoInts(event);
	totalFuture.onComplete(outcome -> switch outcome {
		case Success(v):
			sum = v;
			sumDone = true;
		case _:
	});
	if (sumDone || event.listenerCount() != 1)
		return 4;
	emitter.emit(15);
	if (sumDone || event.listenerCount() != 1)
		return 5;
	emitter.emit(27);
	if (!sumDone || sum != 42 || event.hasListeners())
		return 6;

	return 0;
}

function testEventNextWithToken():Int {
	final emitter = new EventEmitter<String>();
	final event = emitter.event;

	// Already-cancelled token returns Future.cancelled() immediately without attaching a listener.
	final alreadySource = new CancellationSource();
	alreadySource.cancel();
	final immediate = event.next(alreadySource.token());
	if (!immediate.isComplete() || event.hasListeners())
		return 10;
	final immediateOutcome = immediate.outcome;
	if (immediateOutcome == null || !immediateOutcome.match(Cancelled))
		return 11;

	// Token cancelled before emission disconnects listener and settles as Cancelled.
	final source = new CancellationSource();
	final pending = event.next(source.token());
	if (pending.isComplete() || !event.hasListeners() || event.listenerCount() != 1)
		return 12;
	var sawCancelled = false;
	pending.onComplete(outcome -> sawCancelled = outcome.match(Cancelled));
	source.cancel();
	if (!sawCancelled || !pending.isComplete() || event.hasListeners())
		return 13;
	final pendingOutcome = pending.outcome;
	if (pendingOutcome == null || !pendingOutcome.match(Cancelled))
		return 14;
	// Later emission does nothing.
	emitter.emit("late");
	if (event.hasListeners())
		return 15;

	// Emission before token cancel resolves normally and unregisters from the token.
	final liveSource = new CancellationSource();
	final liveFuture = event.next(liveSource.token());
	var liveValue = "";
	liveFuture.onComplete(outcome -> switch outcome {
		case Success(v): liveValue = v;
		case _:
	});
	emitter.emit("ok");
	if (liveValue != "ok" || event.hasListeners())
		return 16;
	liveSource.cancel();
	if (liveValue != "ok")
		return 17;

	return 0;
}

function testEventNextFutureCancelAndScope():Int {
	final emitter = new EventEmitter<Int>();
	final event = emitter.event;

	// Direct future.cancel() disconnects listener and unregisters token.
	final source = new CancellationSource();
	final f1 = event.next(source.token());
	if (!event.hasListeners() || !f1.canCancel())
		return 20;
	var f1Cancelled = false;
	f1.onComplete(outcome -> f1Cancelled = outcome.match(Cancelled));
	if (!f1.cancel() || !f1Cancelled || !f1.isComplete() || event.hasListeners())
		return 21;
	source.cancel();

	// future.stopObserving() disconnects listener and settles as Stopped.
	final f2 = event.next();
	if (!event.hasListeners())
		return 22;
	var f2Stopped = false;
	f2.onComplete(outcome -> f2Stopped = outcome.match(Stopped));
	if (!f2.stopObserving() || !f2Stopped || !f2.isComplete() || event.hasListeners())
		return 23;

	// AsyncScope tracking and cancelling event.next().
	final scope = new AsyncScope();
	final f3 = scope.track(event.next(scope.token()));
	if (!event.hasListeners() || scope.activeCount() != 1)
		return 24;
	var f3Cancelled = false;
	f3.onComplete(outcome -> f3Cancelled = outcome.match(Cancelled));
	scope.cancel();
	if (!f3Cancelled || !f3.isComplete() || event.hasListeners() || scope.activeCount() != 0)
		return 25;

	return 0;
}

function testCancellationTokenOnCancel():Int {
	final source = new CancellationSource();
	final token = source.token();
	var hits = 0;
	var disposedHits = 0;

	final kept = token.onCancel(() -> hits++);
	final removed = token.onCancel(() -> disposedHits++);
	removed.dispose();
	removed.dispose();

	source.cancel();
	if (hits != 1 || disposedHits != 0)
		return 30;

	// Disposing after cancellation is a safe no-op.
	kept.dispose();

	// Registering on an already-cancelled token runs immediately.
	var lateHits = 0;
	final lateReg = token.onCancel(() -> lateHits++);
	lateReg.dispose();
	if (lateHits != 1)
		return 31;

	return 0;
}

function testConnectionsBag():Int {
	final a = new EventEmitter<Int>();
	final b = new EventEmitter<Int>();
	var sum = 0;

	// add, length, clear, and idempotent clear/dispose.
	final conns = new Connections();
	if (conns.length != 0)
		return 40;
	final c1 = conns.add(a.event.connect(v -> sum += v));
	final c2 = conns.add(b.event.connect(v -> sum += v * 10));
	if (conns.length != 2 || !c1.isConnected() || !c2.isConnected())
		return 41;

	a.emit(2);
	b.emit(4);
	if (sum != 42)
		return 42;

	conns.clear();
	if (conns.length != 0 || c1.isConnected() || c2.isConnected() || a.hasListeners() || b.hasListeners())
		return 43;

	// Idempotent clear and dispose.
	conns.clear();
	conns.dispose();
	a.emit(100);
	b.emit(100);
	if (sum != 42)
		return 44;

	// scoped var automatic disposal on block exit.
	var scopedSum = 0;
	{
		scoped var scopedConns = new Connections();
		scopedConns.add(a.event.connect(v -> scopedSum += v));
		scopedConns.add(b.event.connect(v -> scopedSum += v));
		if (scopedConns.length != 2 || a.listenerCount() != 1 || b.listenerCount() != 1)
			return 45;
		a.emit(3);
		b.emit(4);
		if (scopedSum != 7)
			return 46;
	}
	if (a.hasListeners() || b.hasListeners())
		return 47;
	a.emit(10);
	b.emit(20);
	if (scopedSum != 7)
		return 48;

	return 0;
}

function main():Int {
	var code = testEventNextAsyncAwait();
	if (code != 0)
		return code;
	code = testEventNextWithToken();
	if (code != 0)
		return code;
	code = testEventNextFutureCancelAndScope();
	if (code != 0)
		return code;
	code = testCancellationTokenOnCancel();
	if (code != 0)
		return code;
	code = testConnectionsBag();
	if (code != 0)
		return code;
	return 42;
}
