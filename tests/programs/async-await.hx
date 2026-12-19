import std.async.AsyncChannel;
import std.async.AsyncScope;
import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import std.async.Scheduler.TrampolineScheduler;

function resolvedInt(value:Int):Future<Int> {
	final p = new Promise<Int>();
	p.complete(value);
	return p.future;
}

function resolvedString(value:String):Future<String> {
	final p = new Promise<String>();
	p.complete(value);
	return p.future;
}

function resolvedVoid():Future<Void> {
	final p = new Promise<Void>();
	p.complete();
	return p.future;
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

	return 42;
}
