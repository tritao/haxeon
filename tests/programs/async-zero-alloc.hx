import std.Exception;
import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import std.async.Supervisor;
#if hl
import std.memory.Collector;
#end

/**
 * What a call of an async function allocates (docs/reference/ASYNC.md, "What a call allocates"), and that its frame, which is the
 * future it answers, keeps what the function needs on every target.
 */
struct Pair {
	public final left:Int;
	public final right:Int;

	public function new(left:Int, right:Int) {
		this.left = left;
		this.right = right;
	}
}

class Request {
	public final id:Int;
	public var answered = 0;

	public function new(id:Int) this.id = id;
}

final log:Array<String> = [];
var gate = new Promise<Int>();
var keptVoid:Null<Future<Void>> = null;
var keptInt:Null<Future<Int>> = null;
var keptRequest:Null<Future<Request>> = null;

async function nothing():Future<Void> {}

async function add(left:Int, right:Int):Future<Int> return left + right;

async function awaitsReady():Future<Void> {
	await nothing();
	await nothing();
}

async function waits():Future<Void> {
	await gate.future;
}

async function waitsWithLocals(start:Int):Future<Int> {
	var total = start;
	for (round in 0...3) total += round;
	total += await gate.future;
	return total;
}

/** Ends before its `await` for most calls. */
async function lookup(key:Int, found:Null<Int>):Future<Void> {
	if (key < 0) throw new Exception("negative");
	final known = found;
	if (known != null && known > key) return;
	_ = await gate.future;
	log.push('looked up $key after ${known ?? -1}');
}

/** Its locals have the names of a future's own fields. */
async function named(state:Int, callback:Int):Future<Int> {
	var outcome = state, waiter = callback, cancelled = 1;
	outcome += await gate.future;
	waiter += await gate.future;
	return outcome + waiter + cancelled + state + callback;
}

/** The frame of a generic function is no larger for it. */
async function genericReady<T>(value:T, uses:T->Void):Future<Void> {
	uses(value);
}

async function genericEarly<T>(value:Null<T>):Future<Void> {
	if (value != null) return;
	_ = await gate.future;
}

async function genericWaits<T>(value:T):Future<T> {
	final kept = value;
	_ = await gate.future;
	return kept;
}

/** Locals that closures share, a struct and a cleanup live across an `await`. */
async function shares(pair:Pair):Future<Int> {
	var count = 1, moved = pair;
	defer log.push('left at $count');
	final grow = () -> count += moved.left;
	grow();
	count += await gate.future;
	moved = new Pair(moved.right, moved.left);
	grow();
	return count;
}

async function laterText(value:String):Future<String> {
	final kept = value;
	_ = await gate.future;
	return kept;
}

async function laterFloat(value:Float):Future<Float> {
	final kept = value;
	_ = await gate.future;
	return kept;
}

async function laterPair(value:Pair):Future<Pair> {
	final kept = value;
	_ = await gate.future;
	return kept;
}

abstract class Source {
	public abstract function next():Future<Bool>;
}

class Even extends Source {
	final of:Int;

	public function new(of:Int) this.of = of;

	public override async function next():Future<Bool> {
		final own = of;
		return (own + of + await gate.future) % 2 == 0;
	}
}

function valueOf(future:Future<Int>):Int
	return switch future.outcome {
		case Success(value): value;
		case _: -1;
	};

/** Runs `start`, which waits for `gate`, and then settles that with `value`. */
function settled(start:() -> Future<Int>, value:Int):Int {
	gate = new Promise<Int>();
	final future = start();
	if (future.isComplete()) return -2;
	gate.complete(value);
	return valueOf(future);
}

function keeps():Int {
	if (settled(() -> waitsWithLocals(4), 10) != 17) return 1;
	if (settled(() -> named(3, 5), 10) != 37) return 2;
	if (settled(() -> shares(new Pair(2, 7)), 10) != 20 || log.join(",") != "left at 20") return 3;
	log.truncate(0);

	// A call that ended is a future of its own, whatever others share one.
	if (nothing() != nothing() || nothing() != Future.resolvedVoid() || Future.resolvedVoid() != Future.COMPLETED_VOID)
		return 4;
	if (Future.COMPLETED_VOID.cancel() || Future.COMPLETED_VOID.stopObserving()) return 5;
	var seen = 0;
	for (_ in 0...3)
		Future.COMPLETED_VOID.onComplete(outcome -> {
			if (outcome.match(Success(_))) seen++;
		});
	if (seen != 3) return 6;

	gate = new Promise<Int>();
	final early = lookup(1, 2), failed = lookup(-1, null), late = lookup(3, 2);
	if (early != Future.COMPLETED_VOID || !failed.observe().match(Failed(_)) || late.isComplete()) return 7;
	gate.complete(0);
	if (!late.outcome.match(Success(_)) || log.join(",") != "looked up 3 after 2") return 8;
	log.truncate(0);

	// Values of each layout.
	gate = new Promise<Int>();
	final source:Source = new Even(3);
	final text = laterText("kept"), float = laterFloat(2.5), pair = laterPair(new Pair(3, 4)), even = source.next();
	gate.complete(2);
	if (!text.outcome.match(Success("kept"))) return 10;
	switch float.outcome {
		case Success(value) if (value == 2.5):
		case _: return 11;
	}
	switch pair.outcome {
		case Success(value) if (value.left == 3 && value.right == 4):
		case _: return 12;
	}
	if (!even.outcome.match(Success(true))) return 13;

	// Cancelling a call reaches what it waits for.
	gate = new Promise<Int>();
	var asked = false;
	gate.setControls(() -> {
		asked = true;
		gate.cancel();
	});
	final cancelled = waits();
	if (!cancelled.cancel() || !asked || !cancelled.outcome.match(Cancelled)) return 9;
	return 0;
}

/** `Supervisor.each` tells the calls apart, also when one goes on while another begins. */
function supervises():Int {
	final failures:Array<String> = [];
	final serve = Supervisor.each(async (request: Request) -> {
		if (request.id == 1) throw new Exception("at once");
		if (request.id > 1) await gate.future;
		if (request.id == 3) throw new Exception("later");
		if (request.id == 4) gate.future.onComplete(_ -> {
			throw new Exception("observer");
		});
		if (request.id == 5) _ = Future.failed<Int>(new Exception("unobserved"));
		request.answered++;
		return;
	}, (request, error) -> failures.push('${request.id}:${error?.message ?? "ended"}'));
	final requests = [for (id in 0...7) new Request(id)];
	gate = new Promise<Int>();
	for (request in requests) serve(request);
	serve(requests[0]);
	if (failures.join(",") != "1:at once") return 20;
	gate.complete(1);
	if (failures.join(",") != "1:at once,3:later,4:observer,5:unobserved") return 21;
	if ([for (request in requests) request.answered].join(",") != "2,0,1,0,0,1,1") return 22;
	gate = new Promise<Int>();
	serve(requests[2]);
	gate.cancel();
	return failures.pop() == "2:ended" ? 0 : 23;
}

#if hl
/** The objects and bytes that a thousand calls of `call` allocate, with those of the measuring. */
function measured(call:() -> Void):{objects:Int64, bytes:Int64} {
	// What only a first call makes.
	for (_ in 0...10) call();
	final objects = Collector.allocations(), bytes = Collector.allocatedBytes();
	for (_ in 0...1000) call();
	return {objects: Collector.allocations() - objects, bytes: Collector.allocatedBytes() - bytes};
}

/** Whether each call of `call` allocates `objects` objects, and no bytes when that is none. */
function allocates(name:String, call:() -> Void, objects:Int):Bool {
	final own = measured(() -> {}),
		found = measured(call),
		made = found.objects - own.objects,
		bytes = found.bytes - own.bytes;
	final right = made == objects * 1000 && (objects > 0 || bytes == 0);
	if (!right) println('$name: $made objects and $bytes bytes in 1000 calls, not $objects objects in each');
	return right;
}

function allocations():Int {
	if (!allocates("an async function without a value", () -> keptVoid = nothing(), 0)) return 30;
	if (!allocates("one that ends before its await", () -> keptVoid = lookup(1, 2), 0)) return 31;
	if (!allocates("Future.resolvedBool", () -> _ = Future.resolvedBool(true), 0)) return 32;
	// The future, and the outcome that holds the value.
	if (!allocates("an async function with a value", () -> keptInt = add(1, 2), 2)) return 33;
	// The frame, which is the future.
	if (!allocates("awaits of settled futures", () -> keptVoid = awaitsReady(), 1)) return 34;

	// Of a wait, the promise takes three objects: it, its future and the outcome.
	final promise = () -> {
		gate = new Promise<Int>();
		gate.complete(1);
	};
	if (!allocates("a promise", promise, 3)) return 35;
	if (!allocates("a wait", () -> {
		gate = new Promise<Int>();
		keptVoid = waits();
		gate.complete(1);
	}, 3 + 1)) return 36;
	if (!allocates("a wait with locals and a value", () -> {
		gate = new Promise<Int>();
		keptInt = waitsWithLocals(1);
		gate.complete(1);
	}, 3 + 2)) return 37;

	final subject = new Request(1), uses = (request:Request) -> {
		request.answered++;
		return;
	};
	if (!allocates("a generic function without a value", () -> keptVoid = genericReady(subject, uses), 0)) return 39;
	if (!allocates("one that ends before its await", () -> keptVoid = genericEarly(subject), 0)) return 40;
	if (!allocates("a wait of a generic function with a value", () -> {
		gate = new Promise<Int>();
		keptRequest = genericWaits(subject);
		gate.complete(1);
	}, 3 + 2)) return 41;

	final request = new Request(0), serve = Supervisor.each(async (request: Request) -> {
		request.answered++;
		return;
	}, (_, _) -> {});
	return allocates("a supervised call", () -> serve(request), 0) ? 0 : 38;
}
#end

function main():Int {
	final kept = keeps();
	if (kept != 0) return kept;
	final supervised = supervises();
	if (supervised != 0) return supervised;
	#if hl
	final allocated = allocations();
	if (allocated != 0) return allocated;
	#end
	return 42;
}
