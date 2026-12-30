import std.Exception;
import std.async.AsyncChannel;
import std.async.AsyncScope;
import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import std.async.Scheduler.TrampolineScheduler;
import std.async.Timers;
#if !wasm
import std.thread.Semaphore;
#end

function resolvedInt(value:Int):Future<Int> {
	return Future.resolved(value);
}

function resolvedString(value:String):Future<String> {
	return Future.resolved(value);
}

function resolvedVoid():Future<Void> {
	return Future.resolvedVoid();
}

function deferredInt(scheduler:TrampolineScheduler, value:Int):Future<Int> {
	final p = new Promise<Int>();
	scheduler.schedule(() -> p.complete(value));
	return p.future;
}

function deferredString(scheduler:TrampolineScheduler, value:String):Future<String> {
	final p = new Promise<String>();
	scheduler.schedule(() -> p.complete(value));
	return p.future;
}

// Module async functions: Future<Int>, Future<String>, Future<Void>, and inferred Future<Int>.
async function addSequential(scheduler:TrampolineScheduler, x:Int, y:Int):Future<Int> {
	var a = await deferredInt(scheduler, x);
	var b = await deferredInt(scheduler, y);
	return a + b;
}

async function addSubExpressions(scheduler:TrampolineScheduler):Future<Int> {
	return (await deferredInt(scheduler, 10)) + (await deferredInt(scheduler, 32));
}

function combineInts(a:Int, b:Int):Int
	return a * 10 + b;

async function callArgAwaits(scheduler:TrampolineScheduler):Future<Int> {
	return combineInts(await deferredInt(scheduler, 4), await deferredInt(scheduler, 2));
}

async function greetAsync(scheduler:TrampolineScheduler, who:String):Future<String> {
	var prefix = await deferredString(scheduler, "hello ");
	var suffix = await deferredString(scheduler, who);
	return prefix + suffix;
}

var voidSideEffect = 0;

async function voidWorkflow(scheduler:TrampolineScheduler):Future<Void> {
	var x = await deferredInt(scheduler, 7);
	await resolvedVoid();
	voidSideEffect += x;
}

async function inferredReturn(scheduler:TrampolineScheduler) {
	var v = await deferredInt(scheduler, 21);
	return v * 2;
}

// if / else with await in branches.
async function branchWorkflow(scheduler:TrampolineScheduler, takeLeft:Bool):Future<Int> {
	var base = await deferredInt(scheduler, 10);
	var bonus = 0;
	if (takeLeft) {
		bonus = await deferredInt(scheduler, 5);
	} else {
		bonus = await deferredInt(scheduler, 20);
	}
	return base + bonus;
}

// while and for loops with await (including 200-iteration already-resolved loop for trampoline stack safety).
async function whileLoopSum(n:Int):Future<Int> {
	var total = 0;
	var i = 1;
	while (i <= n) {
		var v = await resolvedInt(i);
		total += v;
		i++;
	}
	return total;
}

async function forRangeSum(scheduler:TrampolineScheduler, n:Int):Future<Int> {
	var total = 0;
	for (i in 0...n) {
		if (i == 2)
			continue;
		total += await deferredInt(scheduler, i);
	}
	return total;
}

async function forArraySum(scheduler:TrampolineScheduler, items:Array<Int>):Future<Int> {
	var total = 0;
	for (item in items) {
		var v = await deferredInt(scheduler, item);
		total += v;
		if (v == 100)
			break;
	}
	return total;
}

// Class async method accessing `this` fields across `await`.
class Counter {
	public var value:Int;

	public function new(initial:Int) {
		this.value = initial;
	}

	public async function addTwice(scheduler:TrampolineScheduler, delta:Int):Future<Int> {
		var a = await deferredInt(scheduler, delta);
		this.value += a;
		var b = await deferredInt(scheduler, delta * 2);
		this.value += b;
		return this.value;
	}
}

// AsyncChannel producer/consumer interop.
async function channelSum(ch:AsyncChannel<Int>):Future<Int> {
	var total = 0;
	while (true) {
		var item = await ch.receive();
		if (item == null)
			break;
		total += item;
	}
	return total;
}

// Future.all interop.
async function parallelAll(scheduler:TrampolineScheduler):Future<Int> {
	var results = await Future.all([
		deferredInt(scheduler, 10),
		deferredInt(scheduler, 20),
		deferredInt(scheduler, 12)
	]);
	var sum = 0;
	for (v in results)
		sum += v;
	return sum;
}

// Cancellation & Stopped propagation.
async function awaitExternal(fut:Future<Int>):Future<Int> {
	var v = await fut;
	return v + 1;
}

// --- Stage 3 hardening tests ---

class CustomAsyncError extends Exception {
	public final code:Int;

	public function new(code:Int, message:String) {
		super(message);
		this.code = code;
	}
}

class TrackedResource implements Disposable {
	public final id:String;
	final log:Array<String>;

	public function new(id:String, log:Array<String>) {
		this.id = id;
		this.log = log;
		log.push('open:$id');
	}

	public function dispose():Void {
		log.push('close:$id');
	}
}

// 13. try / catch spanning await (throw before/after await, await in catch, nested try, rethrow).
async function tryCatchSpanningAwait(scheduler:TrampolineScheduler, mode:Int):Future<Int> {
	var acc = 0;
	try {
		acc += 1;
		if (mode == 1)
			throw new CustomAsyncError(10, "before");
		acc += await deferredInt(scheduler, 5);
		if (mode == 2)
			throw new CustomAsyncError(20, "after");
		if (mode == 3)
			throw new Exception("generic");
	} catch (e:CustomAsyncError) {
		var extra = await deferredInt(scheduler, e.code);
		return acc + extra;
	} catch (e:Exception) {
		var extra = await deferredInt(scheduler, 100);
		return acc + extra;
	}
	return acc;
}

async function nestedTryRethrow(scheduler:TrampolineScheduler):Future<Int> {
	var stage = 0;
	try {
		try {
			stage = await deferredInt(scheduler, 10);
			throw new CustomAsyncError(7, "inner");
		} catch (e:CustomAsyncError) {
			stage += await deferredInt(scheduler, e.code);
			throw e;
		}
	} catch (outer:CustomAsyncError) {
		var tail = await deferredInt(scheduler, 25);
		return stage + tail;
	}
	return -1;
}

async function unmatchedInnerTry(scheduler:TrampolineScheduler):Future<Int> {
	try {
		try {
			var v = await deferredInt(scheduler, 12);
			throw new Exception('boom:$v');
		} catch (e:CustomAsyncError) {
			return -999;
		}
	} catch (e:Exception) {
		var bonus = await deferredInt(scheduler, 30);
		return e.message == "boom:12" ? 12 + bonus : -1;
	}
	return -1;
}

// 14. defer & scoped var across await (LIFO order, mutated locals, loops, try/catch original-wins, cancel, stop).
async function cleanupNormalOrder(scheduler:TrampolineScheduler, log:Array<String>):Future<Int> {
	var x = 1;
	defer log.push('defer1:$x');
	scoped var r1 = new TrackedResource("r1", log);
	x = await deferredInt(scheduler, 10);
	scoped var r2 = new TrackedResource("r2", log);
	defer log.push('defer2:$x');
	x += await deferredInt(scheduler, 32);
	return x;
}

async function cleanupInLoop(scheduler:TrampolineScheduler, log:Array<String>):Future<Int> {
	var total = 0;
	for (i in 0...4) {
		scoped var r = new TrackedResource('i$i', log);
		defer log.push('d$i');
		var v = await deferredInt(scheduler, i);
		if (i == 1)
			continue;
		total += v;
		if (i == 2)
			break;
	}
	return total;
}

async function cleanupOriginalExceptionWins(scheduler:TrampolineScheduler, log:Array<String>):Future<String> {
	try {
		scoped var r = new TrackedResource("tryR", log);
		defer {
			log.push("deferThrow");
			throw new Exception("cleanup-fail");
		}
		await deferredInt(scheduler, 1);
		throw new Exception("original-fail");
	} catch (e:Exception) {
		log.push('caught:${e.message}');
		return e.message;
	}
	return "none";
}

async function cleanupOnExternalOutcome(fut:Future<Int>, log:Array<String>):Future<Int> {
	scoped var r = new TrackedResource("ext", log);
	defer log.push("extDefer");
	var v = await fut;
	return v + 1;
}

async function cleanupNullableScoped(scheduler:TrampolineScheduler, present:Bool, log:Array<String>):Future<Int> {
	scoped var maybe:Null<TrackedResource> = present ? new TrackedResource("opt", log) : null;
	var v = await deferredInt(scheduler, 42);
	return maybe != null ? v : v - 1;
}

// 15. try await Result<T, E> propagation (Ok, Err, Result<Void, E>, sync try, cleanup on Err, nested sync lambda).
function deferredResult(scheduler:TrampolineScheduler, res:Result<Int, String>):Future<Result<Int, String>> {
	final p = new Promise<Result<Int, String>>();
	scheduler.schedule(() -> p.complete(res));
	return p.future;
}

function deferredVoidResult(scheduler:TrampolineScheduler, ok:Bool):Future<Result<Void, String>> {
	final p = new Promise<Result<Void, String>>();
	scheduler.schedule(() -> p.complete(ok ? Ok() : Err("void-fail")));
	return p.future;
}

function syncResult(v:Int):Result<Int, String>
	return v >= 0 ? Ok(v) : Err("neg");

async function tryAwaitWorkflow(scheduler:TrampolineScheduler, failAt:Int,
		log:Array<String>):Future<Result<Int, String>> {
	var base = try syncResult(failAt == 0 ? -1 : 10);
	scoped var r = new TrackedResource("res", log);
	defer log.push("resDefer");
	try await deferredVoidResult(scheduler, failAt != 1);
	var a = try await deferredResult(scheduler, failAt == 2 ? Err("a-fail") : Ok(12));
	var b = try await deferredResult(scheduler, Ok(20));
	final syncHelper = (x:Int) -> {
		var s = try syncResult(x);
		return Ok(s);
	};
	var c = switch syncHelper(0) {
		case Ok(v): v;
		case Err(_): -100;
	};
	return Ok(base + a + b + c);
}

// 16. AsyncScope.launch + Timers.delay + Future.race integration.
async function scopeLaunchAndRace(scheduler:TrampolineScheduler):Future<Int> {
	final scope = new AsyncScope();
	final f1 = scope.launch(scheduler, _ -> 15);
	final f2 = scope.launch(scheduler, _ -> 27);
	var a = await f1;
	var b = await f2;
	await scope.awaitAll();
	final winner = await Future.race([deferredInt(scheduler, a + b), deferredInt(scheduler, 999)]);
	return winner;
}

async function awaitDelayWithCleanup(ms:Int, log:Array<String>):Future<Int> {
	defer log.push("timerDefer");
	await Timers.delay(ms);
	return 42;
}

// 17. Nested async lambdas, recursive local async function, switch with await, nested loops.
async function nestedLocalAndSwitch(scheduler:TrampolineScheduler, kind:Int):Future<Int> {
	var outerAcc = 2;
	final nestedLam = async (x: Int) -> {
		var v = await deferredInt(scheduler, x);
		outerAcc += v;
		return outerAcc;
	};
	await nestedLam(8);

	async function sumDown(n:Int):Future<Int> {
		if (n <= 0)
			return 0;
		var cur = await deferredInt(scheduler, n);
		return cur + await sumDown(n - 1);
	}
	var recSum = await sumDown(4); // 4+3+2+1 = 10

	var swRes = 0;
	final opt:Result<Int, String> = kind == 1 ? Ok(22) : Err("bad");
	switch opt {
		case Ok(v):
			swRes = await deferredInt(scheduler, v);
		case Err(msg):
			var len = await deferredInt(scheduler, msg.byteLength());
			swRes = len;
	}
	return outerAcc + recSum + swRes; // 10 + 10 + 22 = 42
}

async function nestedLoopsBreakContinue(scheduler:TrampolineScheduler):Future<Int> {
	var total = 0;
	for (i in 0...4) {
		if (i == 1)
			continue;
		var j = 0;
		while (j < 5) {
			j++;
			if (j == 2)
				continue;
			total += await deferredInt(scheduler, i + j);
			if (j == 3)
				break;
		}
	}
	// i=0: j=1 (1), j=3 (3) => 4
	// i=2: j=1 (3), j=3 (5) => 8
	// i=3: j=1 (4), j=3 (6) => 10
	// total = 22
	return total;
}

// --- Stage 4 synchronous fast-path & std.async ergonomics tests ---

// 18. Zero-await async functions (value, void, inferred, try/catch + defer/scoped var, Result try).
async function syncZeroAwaitValue(x:Int):Future<Int> {
	return x + 2;
}

async function syncZeroAwaitVoid(log:Array<String>):Future<Void> {
	log.push("syncVoid");
}

async function syncZeroAwaitInferred(x:Int) {
	return x * 2;
}

async function syncZeroAwaitTryDefer(shouldThrow:Bool, log:Array<String>):Future<Int> {
	scoped var r = new TrackedResource("sz", log);
	defer log.push("szDefer");
	try {
		if (shouldThrow)
			throw new CustomAsyncError(40, "sync-boom");
		return 42;
	} catch (e:CustomAsyncError) {
		log.push('szCatch:${e.code}');
		return e.code + 2;
	}
}

async function syncZeroAwaitResult(fail:Bool, log:Array<String>):Future<Result<Int, String>> {
	scoped var r = new TrackedResource("szr", log);
	defer log.push("szrDefer");
	var v = try syncResult(fail ? -1 : 42);
	return Ok(v);
}

// 19. Already-settled await fast-path (value, void, inferred, try/catch, defer, Result, Cancelled, Stopped).
async function fastPathResolvedAwaits(log:Array<String>):Future<Int> {
	var acc = 0;
	scoped var r = new TrackedResource("fp", log);
	defer log.push('fpDefer:$acc');
	try {
		await Future.resolvedVoid();
		acc += await Future.resolved(12);
		throw new CustomAsyncError(30, "fp-err");
	} catch (e:CustomAsyncError) {
		acc += await Future.resolved(e.code);
	}
	return acc;
}

async function fastPathInferred() {
	var v = await Future.resolved(21);
	return v * 2;
}

async function fastPathVoid(log:Array<String>):Future<Void> {
	var v = await Future.resolved(7);
	await Future.resolvedVoid();
	log.push('fpVoid:$v');
}

async function fastPathResult(fail:Bool, log:Array<String>):Future<Result<Int, String>> {
	scoped var r = new TrackedResource("fpr", log);
	defer log.push("fprDefer");
	try await Future.resolved((Ok():Result<Void, String>));
	var a = try await Future.resolved(fail ? (Err("fp-fail"):Result<Int, String>) : Ok(20));
	var b = try await Future.resolved((Ok(22):Result<Int, String>));
	return Ok(a + b);
}

async function fastPathExternal(fut:Future<Int>, log:Array<String>):Future<Int> {
	scoped var r = new TrackedResource("fpe", log);
	defer log.push("fpeDefer");
	var v = await fut;
	return v + 1;
}

async function fastPathVoidExternal(fut:Future<Int>, log:Array<String>):Future<Void> {
	defer log.push("fpveDefer");
	await fut;
	log.push("fpveAfter");
}

async function fastPathInferredExternal(fut:Future<Int>) {
	var v = await fut;
	return v + 1;
}

// 20. Mixed fast-path then pending await (lazy Promise allocation + cancellation on pending await).
async function mixedFastThenPending(pendingFut:Future<Int>, log:Array<String>):Future<Int> {
	scoped var r = new TrackedResource("mix", log);
	defer log.push("mixDefer");
	var a = await Future.resolved(10);
	var b = await pendingFut;
	return a + b;
}

function main():Int {
	final scheduler = new TrampolineScheduler();

	// 1. Sequential module async function.
	var seqResult = -1;
	addSequential(scheduler, 19, 23).onComplete(o -> switch o {
		case Success(v): seqResult = v;
		case _:
	});
	scheduler.drain();
	if (seqResult != 42)
		return 1;

	// 2. Sub-expression awaits `(await a()) + (await b())` and call-arg awaits.
	var subResult = -1;
	addSubExpressions(scheduler).onComplete(o -> switch o {
		case Success(v): subResult = v;
		case _:
	});
	var callResult = -1;
	callArgAwaits(scheduler).onComplete(o -> switch o {
		case Success(v): callResult = v;
		case _:
	});
	scheduler.drain();
	if (subResult != 42 || callResult != 42)
		return 2;

	// 3. Future<String> and Future<Void> and inferred return type.
	var greeting = "";
	greetAsync(scheduler, "haxeon").onComplete(o -> switch o {
		case Success(v): greeting = v;
		case _:
	});
	var voidDone = false;
	voidWorkflow(scheduler).onComplete(o -> switch o {
		case Success(): voidDone = true;
		case _:
	});
	var inferredVal = -1;
	inferredReturn(scheduler).onComplete(o -> switch o {
		case Success(v): inferredVal = v;
		case _:
	});
	scheduler.drain();
	if (greeting != "hello haxeon" || !voidDone || voidSideEffect != 7 || inferredVal != 42)
		return 3;

	// 4. Class async method accessing `this` across await.
	final counter = new Counter(12);
	var counterResult = -1;
	counter.addTwice(scheduler, 10).onComplete(o -> switch o {
		case Success(v): counterResult = v;
		case _:
	});
	scheduler.drain();
	if (counterResult != 42 || counter.value != 42)
		return 4;

	// 5. if / else branches with await.
	var leftRes = -1;
	var rightRes = -1;
	branchWorkflow(scheduler, true).onComplete(o -> switch o {
		case Success(v): leftRes = v;
		case _:
	});
	branchWorkflow(scheduler, false).onComplete(o -> switch o {
		case Success(v): rightRes = v;
		case _:
	});
	scheduler.drain();
	if (leftRes != 15 || rightRes != 30)
		return 5;

	// 6. 200-iteration while loop of already-resolved futures (trampoline stack safety).
	var loopRes = -1;
	whileLoopSum(200).onComplete(o -> switch o {
		case Success(v): loopRes = v;
		case _:
	});
	if (loopRes != 20100)
		return 6;

	// 7. for-range (with continue) and for-array (with break) with await.
	var rangeRes = -1;
	forRangeSum(scheduler, 6).onComplete(o -> switch o {
		case Success(v): rangeRes = v;
		case _:
	});
	var arrRes = -1;
	forArraySum(scheduler, [10, 100, 999]).onComplete(o -> switch o {
		case Success(v): arrRes = v;
		case _:
	});
	scheduler.drain();
	// 0 + 1 + 3 + 4 + 5 = 13; 10 + 100 = 110
	if (rangeRes != 13 || arrRes != 110)
		return 7;

	// 8. Future.all interop.
	var allRes = -1;
	parallelAll(scheduler).onComplete(o -> switch o {
		case Success(v): allRes = v;
		case _:
	});
	scheduler.drain();
	if (allRes != 42)
		return 8;

	// 9. AsyncChannel interop.
	final ch = new AsyncChannel<Int>(2);
	var chRes = -1;
	channelSum(ch).onComplete(o -> switch o {
		case Success(v): chRes = v;
		case _:
	});
	ch.trySend(10);
	ch.trySend(12);
	ch.trySend(20);
	ch.close();
	if (chRes != 42)
		return 9;

	// 10. Cancellation propagation (including through AsyncScope).
	final inner = new Promise<Int>();
	var innerCancelRequested = false;
	inner.setControls(() -> {
		innerCancelRequested = true;
		inner.cancel();
	});
	final scope = new AsyncScope();
	final outer = scope.track(awaitExternal(inner.future));
	var outerCancelled = false;
	outer.onComplete(o -> outerCancelled = o.match(Cancelled));
	scope.cancel();
	if (!innerCancelRequested || !outerCancelled || !outer.isComplete())
		return 10;

	// 11. Stopped propagation.
	final stoppedInner = new Promise<Int>();
	final stoppedOuter = awaitExternal(stoppedInner.future);
	var outerStopped = false;
	stoppedOuter.onComplete(o -> outerStopped = o.match(Stopped));
	stoppedInner.future.stopObserving();
	if (!outerStopped || !stoppedOuter.isComplete())
		return 11;

	// 12. Async lambda.
	final asyncDouble = async (n: Int) -> {
		var v = await deferredInt(scheduler, n);
		return v * 2;
	};
	var lamRes = -1;
	asyncDouble(21).onComplete(o -> switch o {
		case Success(v): lamRes = v;
		case _:
	});
	scheduler.drain();
	if (lamRes != 42)
		return 12;

	// 13. try / catch spanning await (before, after, generic, nested rethrow, unmatched inner).
	var tc0 = -1;
	var tc1 = -1;
	var tc2 = -1;
	var tc3 = -1;
	var tcRethrow = -1;
	var tcUnmatched = -1;
	tryCatchSpanningAwait(scheduler, 0).onComplete(o -> switch o {
		case Success(v): tc0 = v;
		case _:
	});
	tryCatchSpanningAwait(scheduler, 1).onComplete(o -> switch o {
		case Success(v): tc1 = v;
		case _:
	});
	tryCatchSpanningAwait(scheduler, 2).onComplete(o -> switch o {
		case Success(v): tc2 = v;
		case _:
	});
	tryCatchSpanningAwait(scheduler, 3).onComplete(o -> switch o {
		case Success(v): tc3 = v;
		case _:
	});
	nestedTryRethrow(scheduler).onComplete(o -> switch o {
		case Success(v): tcRethrow = v;
		case _:
	});
	unmatchedInnerTry(scheduler).onComplete(o -> switch o {
		case Success(v): tcUnmatched = v;
		case _:
	});
	scheduler.drain();
	if (tc0 != 6 || tc1 != 11 || tc2 != 26 || tc3 != 106 || tcRethrow != 42 || tcUnmatched != 42)
		return 13;

	// 14. defer & scoped var across await (LIFO, loops, original-exception-wins, Cancelled, Stopped, nullable).
	final normLog:Array<String> = [];
	var normRes = -1;
	cleanupNormalOrder(scheduler, normLog).onComplete(o -> switch o {
		case Success(v): normRes = v;
		case _:
	});
	scheduler.drain();
	// Reverse order: defer2 (sees x=42), close:r2, close:r1, defer1 (sees x=42)
	if (normRes != 42 || normLog.join(",") != "open:r1,open:r2,defer2:42,close:r2,close:r1,defer1:42")
		return 14;

	final loopLog:Array<String> = [];
	var loopCleanRes = -1;
	cleanupInLoop(scheduler, loopLog).onComplete(o -> switch o {
		case Success(v): loopCleanRes = v;
		case _:
	});
	scheduler.drain();
	if (loopCleanRes != 2
		|| loopLog.join(",") != "open:i0,d0,close:i0,open:i1,d1,close:i1,open:i2,d2,close:i2")
		return 15;

	final winLog:Array<String> = [];
	var winRes = "";
	cleanupOriginalExceptionWins(scheduler, winLog).onComplete(o -> switch o {
		case Success(v): winRes = v;
		case _:
	});
	scheduler.drain();
	if (winRes != "original-fail" || winLog.join(",") != "open:tryR,deferThrow,close:tryR,caught:original-fail")
		return 16;

	// Cleanup on Cancelled.
	final cancLog:Array<String> = [];
	final cancInner = new Promise<Int>();
	cancInner.setControls(() -> cancInner.cancel());
	final cancScope = new AsyncScope();
	final cancOuter = cancScope.track(cleanupOnExternalOutcome(cancInner.future, cancLog));
	var cancSettled = false;
	cancOuter.onComplete(o -> cancSettled = o.match(Cancelled));
	cancScope.cancel();
	if (!cancSettled || cancLog.join(",") != "open:ext,extDefer,close:ext")
		return 17;

	// Cleanup on Stopped.
	final stopLog:Array<String> = [];
	final stopInner = new Promise<Int>();
	final stopOuter = cleanupOnExternalOutcome(stopInner.future, stopLog);
	var stopSettled = false;
	stopOuter.onComplete(o -> stopSettled = o.match(Stopped));
	stopInner.future.stopObserving();
	if (!stopSettled || stopLog.join(",") != "open:ext,extDefer,close:ext")
		return 18;

	// Nullable scoped var across await.
	final nullScopedLog:Array<String> = [];
	var ns1 = -1;
	var ns2 = -1;
	cleanupNullableScoped(scheduler, true, nullScopedLog).onComplete(o -> switch o {
		case Success(v): ns1 = v;
		case _:
	});
	cleanupNullableScoped(scheduler, false, nullScopedLog).onComplete(o -> switch o {
		case Success(v): ns2 = v;
		case _:
	});
	scheduler.drain();
	if (ns1 != 42 || ns2 != 41 || nullScopedLog.join(",") != "open:opt,close:opt")
		return 19;

	// 15. try await Result<T, E> propagation.
	final rOkLog:Array<String> = [];
	var rOk:Null<Result<Int, String>> = null;
	tryAwaitWorkflow(scheduler, -1, rOkLog).onComplete(o -> switch o {
		case Success(v): rOk = v;
		case _:
	});
	final rErr0Log:Array<String> = [];
	var rErr0:Null<Result<Int, String>> = null;
	tryAwaitWorkflow(scheduler, 0, rErr0Log).onComplete(o -> switch o {
		case Success(v): rErr0 = v;
		case _:
	});
	final rErr1Log:Array<String> = [];
	var rErr1:Null<Result<Int, String>> = null;
	tryAwaitWorkflow(scheduler, 1, rErr1Log).onComplete(o -> switch o {
		case Success(v): rErr1 = v;
		case _:
	});
	final rErr2Log:Array<String> = [];
	var rErr2:Null<Result<Int, String>> = null;
	tryAwaitWorkflow(scheduler, 2, rErr2Log).onComplete(o -> switch o {
		case Success(v): rErr2 = v;
		case _:
	});
	scheduler.drain();
	if (rOk == null || !rOk.match(Ok(42)) || rOkLog.join(",") != "open:res,resDefer,close:res")
		return 20;
	if (rErr0 == null || !rErr0.match(Err("neg")) || rErr0Log.length != 0)
		return 21;
	if (rErr1 == null || !rErr1.match(Err("void-fail")) || rErr1Log.join(",") != "open:res,resDefer,close:res")
		return 22;
	if (rErr2 == null || !rErr2.match(Err("a-fail")) || rErr2Log.join(",") != "open:res,resDefer,close:res")
		return 23;

	// 16. AsyncScope.launch + Future.race + Timers.delay cancellation.
	var raceRes = -1;
	scopeLaunchAndRace(scheduler).onComplete(o -> switch o {
		case Success(v): raceRes = v;
		case _:
	});
	scheduler.drain();
	if (raceRes != 42)
		return 24;

	final timerLog:Array<String> = [];
	final timerScope = new AsyncScope();
	final timerFut = timerScope.track(awaitDelayWithCleanup(5000, timerLog));
	var timerCancelled = false;
	timerFut.onComplete(o -> timerCancelled = o.match(Cancelled));
	timerScope.cancel();
	if (!timerCancelled || timerLog.join(",") != "timerDefer")
		return 25;

	#if !wasm
	final shortDone = new Semaphore(0);
	final shortLog:Array<String> = [];
	var shortVal = -1;
	awaitDelayWithCleanup(5, shortLog).onComplete(o -> {
		switch o {
			case Success(v): shortVal = v;
			case _:
		}
		shortDone.release();
	});
	if (!shortDone.tryAcquire(2.0) || shortVal != 42 || shortLog.join(",") != "timerDefer")
		return 26;
	#end

	// 17. Nested async lambda, recursive local async function, switch with await, nested loops.
	var nestedRes = -1;
	nestedLocalAndSwitch(scheduler, 1).onComplete(o -> switch o {
		case Success(v): nestedRes = v;
		case _:
	});
	var nestedLoopRes = -1;
	nestedLoopsBreakContinue(scheduler).onComplete(o -> switch o {
		case Success(v): nestedLoopRes = v;
		case _:
	});
	scheduler.drain();
	if (nestedRes != 42 || nestedLoopRes != 22)
		return 27;

	// 18. Zero-await synchronous fast-path.
	final szVal = syncZeroAwaitValue(40);
	if (!szVal.isComplete() || szVal.outcome == null || !szVal.outcome.match(Success(42)))
		return 28;
	final szVoidLog:Array<String> = [];
	final szVoid = syncZeroAwaitVoid(szVoidLog);
	if (!szVoid.isComplete() || szVoid.outcome == null || !szVoid.outcome.match(Success())
		|| szVoidLog.join(",") != "syncVoid")
		return 29;
	final szInf = syncZeroAwaitInferred(21);
	if (!szInf.isComplete() || szInf.outcome == null || !szInf.outcome.match(Success(42)))
		return 30;
	final szLam = async (n: Int) -> n + 1;
	final szLamFut = szLam(41);
	if (!szLamFut.isComplete() || szLamFut.outcome == null || !szLamFut.outcome.match(Success(42)))
		return 31;
	final szTryLog:Array<String> = [];
	final szTryFut = syncZeroAwaitTryDefer(true, szTryLog);
	if (!szTryFut.isComplete() || szTryFut.outcome == null || !szTryFut.outcome.match(Success(42))
		|| szTryLog.join(",") != "open:sz,szCatch:40,szDefer,close:sz")
		return 32;
	final szResOkLog:Array<String> = [];
	final szResOk = syncZeroAwaitResult(false, szResOkLog);
	final szResErrLog:Array<String> = [];
	final szResErr = syncZeroAwaitResult(true, szResErrLog);
	var szOkMatch = switch szResOk.outcome {
		case Success(Ok(42)): true;
		default: false;
	};
	var szErrMatch = switch szResErr.outcome {
		case Success(Err("neg")): true;
		default: false;
	};
	if (!szResOk.isComplete() || !szOkMatch || szResOkLog.join(",") != "open:szr,szrDefer,close:szr"
		|| !szResErr.isComplete() || !szErrMatch || szResErrLog.join(",") != "open:szr,szrDefer,close:szr")
		return 33;

	// 19. Already-settled await synchronous fast-path (no scheduler drain needed).
	final fpLog:Array<String> = [];
	final fpFut = fastPathResolvedAwaits(fpLog);
	if (!fpFut.isComplete() || fpFut.outcome == null || !fpFut.outcome.match(Success(42))
		|| fpLog.join(",") != "open:fp,fpDefer:42,close:fp")
		return 34;

	final fpInfFut = fastPathInferred();
	if (!fpInfFut.isComplete() || fpInfFut.outcome == null || !fpInfFut.outcome.match(Success(42)))
		return 35;

	final fpVoidLog:Array<String> = [];
	final fpVoidFut = fastPathVoid(fpVoidLog);
	if (!fpVoidFut.isComplete() || fpVoidFut.outcome == null || !fpVoidFut.outcome.match(Success())
		|| fpVoidLog.join(",") != "fpVoid:7")
		return 36;

	final fpResOkLog:Array<String> = [];
	final fpResOk = fastPathResult(false, fpResOkLog);
	final fpResErrLog:Array<String> = [];
	final fpResErr = fastPathResult(true, fpResErrLog);
	var fpOkMatch = switch fpResOk.outcome {
		case Success(Ok(42)): true;
		default: false;
	};
	var fpErrMatch = switch fpResErr.outcome {
		case Success(Err("fp-fail")): true;
		default: false;
	};
	if (!fpResOk.isComplete() || !fpOkMatch || fpResOkLog.join(",") != "open:fpr,fprDefer,close:fpr"
		|| !fpResErr.isComplete() || !fpErrMatch || fpResErrLog.join(",") != "open:fpr,fprDefer,close:fpr")
		return 37;

	// Cancelled & Stopped fast paths (value, void, inferred).
	final fpCancLog:Array<String> = [];
	final fpCancFut = fastPathExternal(Future.cancelled(), fpCancLog);
	if (!fpCancFut.isComplete() || fpCancFut.outcome == null || !fpCancFut.outcome.match(Cancelled)
		|| fpCancLog.join(",") != "open:fpe,fpeDefer,close:fpe")
		return 38;

	final fpStopLog:Array<String> = [];
	final fpStopFut = fastPathExternal(Future.stopped(), fpStopLog);
	if (!fpStopFut.isComplete() || fpStopFut.outcome == null || !fpStopFut.outcome.match(Stopped)
		|| fpStopLog.join(",") != "open:fpe,fpeDefer,close:fpe")
		return 39;

	final fpvcLog:Array<String> = [];
	final fpvcFut = fastPathVoidExternal(Future.cancelled(), fpvcLog);
	final fpvsLog:Array<String> = [];
	final fpvsFut = fastPathVoidExternal(Future.stopped(), fpvsLog);
	final fpicFut = fastPathInferredExternal(Future.cancelled());
	final fpisFut = fastPathInferredExternal(Future.stopped());
	if (!fpvcFut.isComplete() || !fpvcFut.outcome.match(Cancelled) || fpvcLog.join(",") != "fpveDefer"
		|| !fpvsFut.isComplete() || !fpvsFut.outcome.match(Stopped) || fpvsLog.join(",") != "fpveDefer"
		|| !fpicFut.isComplete() || !fpicFut.outcome.match(Cancelled)
		|| !fpisFut.isComplete() || !fpisFut.outcome.match(Stopped))
		return 40;

	// 20. Mixed fast-path then pending await + lazy Promise cancellation + AsyncScope.spawn + Future.fromOutcome.
	final mixLog:Array<String> = [];
	final mixInner = new Promise<Int>();
	mixInner.setControls(() -> mixInner.cancel());
	final mixScope = new AsyncScope();
	final mixFut = mixScope.spawn<Int>(async (_) -> await mixedFastThenPending(mixInner.future, mixLog));
	if (mixFut.isComplete())
		return 41;
	mixScope.cancel();
	if (!mixFut.isComplete() || mixFut.outcome == null || !mixFut.outcome.match(Cancelled)
		|| mixLog.join(",") != "open:mix,mixDefer,close:mix")
		return 43;

	// AsyncScope.spawn on already-cancelled scope does not invoke work.
	var spawnedRan = false;
	final cancelledSpawn = mixScope.spawn(async (_) -> {
		spawnedRan = true;
		return 1;
	});
	if (spawnedRan || !cancelledSpawn.isComplete() || cancelledSpawn.outcome == null
		|| !cancelledSpawn.outcome.match(Cancelled))
		return 44;

	// AsyncScope.spawn with synchronously completing async lambda + Future.fromOutcome + AsyncChannel fast-path.
	final liveScope = new AsyncScope();
	final syncSpawn = liveScope.spawn<Int>(async (_) -> await Future.fromOutcome(Success(42)));
	if (!syncSpawn.isComplete() || syncSpawn.outcome == null || !syncSpawn.outcome.match(Success(42))
		|| liveScope.activeCount() != 0)
		return 45;

	final fastCh = new AsyncChannel<Int>(2);
	final sendFut = fastCh.send(42);
	final recvFut = fastCh.receive();
	if (!sendFut.isComplete() || !recvFut.isComplete() || recvFut.outcome == null
		|| !recvFut.outcome.match(Success(42)) || recvFut.outcome.match(Success(0))
		|| recvFut.outcome.match(Success(null)))
		return 46;

	// Outcome<Null<Int>>.match(...) with zero and null payloads.
	fastCh.send(0);
	final zeroRecv = fastCh.receive();
	fastCh.close();
	final closedRecv = fastCh.receive();
	if (zeroRecv.outcome == null || !zeroRecv.outcome.match(Success(0))
		|| zeroRecv.outcome.match(Success(null)) || zeroRecv.outcome.match(Success(42)))
		return 47;
	if (closedRecv.outcome == null || !closedRecv.outcome.match(Success(null))
		|| closedRecv.outcome.match(Success(0)))
		return 48;

	return 42;
}
