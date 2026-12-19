import std.async.AsyncChannel;
import std.async.Future;
import std.async.Outcome;
import std.async.Promise;

function testFutureAll():Int {
	// Empty array resolves immediately with [].
	var emptyResult:Null<Array<Int>> = null;
	final emptyFuture = Future.all<Int>([]);
	if (!emptyFuture.isComplete())
		return 1;
	emptyFuture.onComplete(outcome -> switch outcome {
		case Success(values): emptyResult = values;
		case _:
	});
	if (emptyResult == null || emptyResult.length != 0)
		return 2;

	// Already-resolved futures resolve immediately in order.
	final r1 = new Promise<Int>();
	final r2 = new Promise<Int>();
	r1.complete(10);
	r2.complete(20);
	var readyResult:Null<Array<Int>> = null;
	final readyAll = Future.all([r1.future, r2.future]);
	if (!readyAll.isComplete())
		return 3;
	readyAll.onComplete(outcome -> switch outcome {
		case Success(values): readyResult = values;
		case _:
	});
	if (readyResult == null || readyResult.length != 2 || readyResult[0] != 10 || readyResult[1] != 20)
		return 4;

	// Out-of-order completion preserves input order.
	final p0 = new Promise<String>();
	final p1 = new Promise<String>();
	final p2 = new Promise<String>();
	var ordered:Null<Array<String>> = null;
	final combined = Future.all([p0.future, p1.future, p2.future]);
	combined.onComplete(outcome -> switch outcome {
		case Success(values): ordered = values;
		case _:
	});
	p2.complete("third");
	if (combined.isComplete())
		return 5;
	p0.complete("first");
	if (combined.isComplete())
		return 6;
	p1.complete("second");
	if (!combined.isComplete() || ordered == null || ordered.length != 3)
		return 7;
	if (ordered[0] != "first" || ordered[1] != "second" || ordered[2] != "third")
		return 8;

	// Failure propagation: settles immediately on first Cancelled, ignoring later completions.
	final f0 = new Promise<Int>();
	final f1 = new Promise<Int>();
	var failedCancelled = false;
	var failedCount = 0;
	final failingAll = Future.all([f0.future, f1.future]);
	failingAll.onComplete(outcome -> {
		failedCount++;
		failedCancelled = outcome.match(Cancelled);
	});
	f1.cancel();
	if (!failingAll.isComplete() || !failedCancelled || failedCount != 1)
		return 9;
	f0.complete(99);
	if (failedCount != 1)
		return 10;

	// Stopped propagation.
	final s0 = new Promise<Int>();
	final s1 = new Promise<Int>();
	var sawStopped = false;
	final stoppedAll = Future.all([s0.future, s1.future]);
	stoppedAll.onComplete(outcome -> sawStopped = outcome.match(Stopped));
	s0.future.stopObserving();
	if (!stoppedAll.isComplete() || !sawStopped)
		return 11;

	return 0;
}

function testFutureRace():Int {
	// First resolve wins, ignoring later settlements.
	final p1 = new Promise<Int>();
	final p2 = new Promise<Int>();
	var winner = -1;
	var settlements = 0;
	final raced = Future.race([p1.future, p2.future]);
	raced.onComplete(outcome -> {
		settlements++;
		switch outcome {
			case Success(v): winner = v;
			case _:
		}
	});
	p2.complete(22);
	p1.complete(11);
	p1.cancel();
	if (winner != 22 || settlements != 1)
		return 20;

	// First failure (Cancelled) wins, ignoring later resolve.
	final c1 = new Promise<Int>();
	final c2 = new Promise<Int>();
	var raceCancelled = false;
	var cancelSettlements = 0;
	final racedCancel = Future.race([c1.future, c2.future]);
	racedCancel.onComplete(outcome -> {
		cancelSettlements++;
		raceCancelled = outcome.match(Cancelled);
	});
	c1.cancel();
	c2.complete(55);
	if (!raceCancelled || cancelSettlements != 1)
		return 21;

	// Already-settled future wins immediately.
	final done = new Promise<String>();
	final slow = new Promise<String>();
	done.complete("fast");
	var fastWinner = "";
	final racedDone = Future.race([slow.future, done.future]);
	if (!racedDone.isComplete())
		return 22;
	racedDone.onComplete(outcome -> switch outcome {
		case Success(v): fastWinner = v;
		case _:
	});
	slow.complete("slow");
	if (fastWinner != "fast")
		return 23;

	return 0;
}

function testFutureAny():Int {
	// Ignores earlier failures and resolves on first success.
	final p1 = new Promise<Int>();
	final p2 = new Promise<Int>();
	final p3 = new Promise<Int>();
	var winner = -1;
	var count = 0;
	final anyFuture = Future.any([p1.future, p2.future, p3.future]);
	anyFuture.onComplete(outcome -> {
		count++;
		switch outcome {
			case Success(v): winner = v;
			case _:
		}
	});
	p1.cancel();
	if (anyFuture.isComplete())
		return 30;
	p2.future.stopObserving();
	if (anyFuture.isComplete())
		return 31;
	p3.complete(77);
	if (!anyFuture.isComplete() || winner != 77 || count != 1)
		return 32;

	// Fails (Cancelled) when all fail.
	final a1 = new Promise<Int>();
	final a2 = new Promise<Int>();
	var allFailed = false;
	final anyFail = Future.any([a1.future, a2.future]);
	anyFail.onComplete(outcome -> allFailed = outcome.match(Cancelled));
	a1.future.stopObserving();
	if (anyFail.isComplete())
		return 33;
	a2.cancel();
	if (!anyFail.isComplete() || !allFailed)
		return 34;

	// Settles as Stopped when every input is Stopped.
	final b1 = new Promise<Int>();
	final b2 = new Promise<Int>();
	var allStopped = false;
	final anyStopped = Future.any([b1.future, b2.future]);
	anyStopped.onComplete(outcome -> allStopped = outcome.match(Stopped));
	b1.future.stopObserving();
	b2.future.stopObserving();
	if (!anyStopped.isComplete() || !allStopped)
		return 35;

	// Empty array settles immediately as Cancelled.
	var emptyCancelled = false;
	final emptyAny = Future.any<Int>([]);
	if (!emptyAny.isComplete())
		return 36;
	emptyAny.onComplete(outcome -> emptyCancelled = outcome.match(Cancelled));
	if (!emptyCancelled)
		return 37;

	return 0;
}

function testAsyncChannelUnbounded():Int {
	final ch = new AsyncChannel<Int>();
	if (ch.isClosed() || ch.length() != 0 || ch.tryReceive() != null)
		return 50;

	// Unbounded FIFO send and receive.
	final s1 = ch.send(1);
	final s2 = ch.send(2);
	final s3 = ch.send(3);
	if (!s1.isComplete() || !s2.isComplete() || !s3.isComplete() || ch.length() != 3)
		return 51;

	var v1:Null<Int> = null;
	var v2:Null<Int> = null;
	ch.receive().onComplete(outcome -> switch outcome {
		case Success(v): v1 = v;
		case _:
	});
	ch.receive().onComplete(outcome -> switch outcome {
		case Success(v): v2 = v;
		case _:
	});
	final v3 = ch.tryReceive();
	if (v1 != 1 || v2 != 2 || v3 != 3 || ch.length() != 0)
		return 52;

	// Receiver waiting before sender (direct handoff).
	var handed:Null<Int> = null;
	final rWait = ch.receive();
	if (rWait.isComplete())
		return 53;
	rWait.onComplete(outcome -> switch outcome {
		case Success(v): handed = v;
		case _:
	});
	final sDirect = ch.send(88);
	if (!sDirect.isComplete() || !rWait.isComplete() || handed != 88 || ch.length() != 0)
		return 54;

	// trySend delivers directly to waiting receiver.
	var tryHanded:Null<Int> = null;
	final rWait2 = ch.receive();
	rWait2.onComplete(outcome -> switch outcome {
		case Success(v): tryHanded = v;
		case _:
	});
	if (!ch.trySend(99) || tryHanded != 99 || ch.length() != 0)
		return 55;

	return 0;
}

function testAsyncChannelBoundedAndClose():Int {
	final ch = new AsyncChannel<String>(2);
	if (!ch.trySend("a") || !ch.trySend("b"))
		return 60;
	if (ch.length() != 2 || ch.trySend("overflow"))
		return 61;

	// 3rd send suspends due to backpressure.
	var thirdSent = false;
	final s3 = ch.send("c");
	if (s3.isComplete())
		return 62;
	s3.onComplete(outcome -> thirdSent = outcome.match(Success(_)));

	// 4th send also suspends.
	var fourthCancelled = false;
	final s4 = ch.send("d");
	if (s4.isComplete())
		return 63;
	s4.onComplete(outcome -> fourthCancelled = outcome.match(Cancelled));

	// Draining one item wakes s3 and buffers "c".
	final first = ch.tryReceive();
	if (first != "a" || !thirdSent || !s3.isComplete() || ch.length() != 2 || s4.isComplete())
		return 64;

	// Close channel: rejects waiting sender s4, preserves buffered "b" and "c".
	ch.close();
	if (!ch.isClosed() || !fourthCancelled || !s4.isComplete())
		return 65;

	// Subsequent trySend returns false, send settles as Cancelled.
	if (ch.trySend("after"))
		return 66;
	var afterCancelled = false;
	final sAfter = ch.send("after");
	if (!sAfter.isComplete())
		return 67;
	sAfter.onComplete(outcome -> afterCancelled = outcome.match(Cancelled));
	if (!afterCancelled)
		return 68;

	// Buffered items drain in FIFO order, then receive settles with null.
	var drained1:Null<String> = null;
	var drained2:Null<String> = null;
	var drainedEof:Null<String> = "sentinel";
	var sawEof = false;
	ch.receive().onComplete(outcome -> switch outcome {
		case Success(v): drained1 = v;
		case _:
	});
	ch.receive().onComplete(outcome -> switch outcome {
		case Success(v): drained2 = v;
		case _:
	});
	ch.receive().onComplete(outcome -> switch outcome {
		case Success(v):
			drainedEof = v;
			sawEof = true;
		case _:
	});
	if (drained1 != "b" || drained2 != "c" || !sawEof || drainedEof != null || ch.length() != 0)
		return 69;

	// Close wakes waiting receivers with null.
	final ch2 = new AsyncChannel<Int>();
	var woken = false;
	var wokenVal:Null<Int> = 123;
	final pendingRecv = ch2.receive();
	pendingRecv.onComplete(outcome -> switch outcome {
		case Success(v):
			woken = true;
			wokenVal = v;
		case _:
	});
	if (woken)
		return 70;
	ch2.close();
	if (!woken || wokenVal != null)
		return 71;

	return 0;
}

function main():Int {
	var code = testFutureAll();
	if (code != 0)
		return code;
	code = testFutureRace();
	if (code != 0)
		return code;
	code = testFutureAny();
	if (code != 0)
		return code;
	code = testAsyncChannelUnbounded();
	if (code != 0)
		return code;
	code = testAsyncChannelBoundedAndClose();
	if (code != 0)
		return code;
	return 42;
}
