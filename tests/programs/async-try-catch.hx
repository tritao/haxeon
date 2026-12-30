import std.Exception;
import std.async.AsyncLoop;
import std.async.AsyncScope;
import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import std.async.Supervisor;

/** What an async function throws reaches the `try` of the one that awaits it, before or after either waited. */
class CodeError extends Exception {
	public final code:Int;

	public function new(code:Int) {
		super('code $code');
		this.code = code;
	}
}

/** Thrown as it is, not as an exception. */
enum Signal {
	Halt(name:String);
}

class Resource implements Disposable {
	final name:String;

	public function new(name:String) {
		this.name = name;
		log.push('open $name');
	}

	public function dispose():Void
		log.push('close $name');
}

final log:Array<String> = [];

/** Whether `log` held `expected`; empties it. */
function logged(expected:String):Bool {
	final found = log.join(",");
	log.truncate(0);
	#if !wasmgc
	// On Wasm GC printing takes linear memory, which nothing else here does.
	if (found != expected)
		println('expected $expected, got $found');
	#end
	return found == expected;
}

/** Settles in a later turn of the loop, as a timer does. */
function tick():Future<Void> {
	final promise = new Promise<Void>(), driver = AsyncLoop.current();
	if (driver == null)
		throw new Exception("no loop");
	driver.schedule(() -> promise.complete());
	return promise.future;
}

/** Throws at once without an `await` of its own, before its first one, or after it. */
async function immediate(code:Int):Future<Int> {
	if (code > 0)
		throw new CodeError(code);
	return code;
}

async function before(code:Int):Future<Int> {
	if (code > 0)
		throw new CodeError(code);
	await tick();
	return code;
}

async function after(code:Int):Future<Int> {
	await tick();
	if (code > 0)
		throw new CodeError(code);
	return code;
}

@:noWarning("throw-non-exception")
async function halts(waits:Bool):Future<Void> {
	if (waits)
		await tick();
	throw Halt("text");
}

async function caught(escaping work:Int->Future<Int>):Future<Int> {
	try {
		return await work(7);
	} catch (error:CodeError) {
		return error.code * 6;
	}
}

async function middle(code:Int):Future<Int> {
	defer log.push("left middle");
	return 1 + await after(code);
}

async function outer(code:Int):Future<String> {
	try {
		return 'value ${await middle(code)}';
	} catch (error:Exception) {
		await tick();
		return 'caught ${error.message}';
	}
}

async function cleans(escaping work:Int->Future<Int>):Future<Int> {
	scoped var first = new Resource("first");
	defer log.push("deferred");
	for (round in 0...3) {
		scoped var each = new Resource('round$round');
		await work(round);
	}
	return 0;
}

/** Only the `catch` of the thrown type takes it, and a cleanup of the `try` body runs before it. */
async function typed(escaping work:Int->Future<Int>):Future<String> {
	try {
		try {
			defer log.push("inner");
			await work(3);
		} catch (error:Signal) {
			return "wrong type";
		}
	} catch (error:CodeError) {
		log.push("outer");
		if (error.code == 3)
			throw new Exception("rethrown", error);
	}
	return "not thrown";
}

async function values(waits:Bool):Future<String> {
	try {
		await halts(waits);
	} catch (error:CodeError) {
		return "wrong type";
	} catch (signal:Signal) {
		return switch signal {
			case Halt(name): name;
		};
	}
	return "not thrown";
}

/** A loop goes on after an exception that its body caught. */
async function retries():Future<Int> {
	var tries = 0;
	while (true) {
		tries++;
		try {
			return tries * 10 + await after(3 - tries);
		} catch (_:CodeError) {
			continue;
		}
	}
}

function thrown(call:() -> Void):Null<Exception> {
	try call() catch (error:Exception) {
		return error;
	}
	return null;
}

function catches():Int {
	for (work in [immediate, before, after]) {
		if (AsyncLoop.run(() -> caught(work)) != 42)
			return 1;
		final error = thrown(() -> _ = AsyncLoop.run(() -> cleans(work)));
		if (!(error is CodeError) || error?.message != "code 1")
			return 2;
		if (!logged("open first,open round0,close round0,open round1,close round1,deferred,close first"))
			return 3;
		final again = thrown(() -> _ = AsyncLoop.run(() -> typed(work)));
		if (again?.message != "rethrown" || again?.previous?.message != "code 3" || !logged("inner,outer"))
			return 4;
	}
	if (AsyncLoop.run(() -> outer(5)) != "caught code 5" || !logged("left middle"))
		return 5;
	if (AsyncLoop.run(() -> outer(0)) != "value 1" || !logged("left middle"))
		return 6;
	if (AsyncLoop.run(() -> values(false)) != "text" || AsyncLoop.run(() -> values(true)) != "text")
		return 7;
	if (AsyncLoop.run(retries) != 30)
		return 8;

	// Lambdas, whose result is inferred, do as functions.
	final fromLambda = thrown(() -> _ = AsyncLoop.run(async () -> {
		final value = await after(0);
		if (value == 0)
			throw new CodeError(9);
		return value;
	}));
	final atOnce = async (code: Int) -> {
		if (code > 0)
			throw new CodeError(code);
		return code;
	};
	if (fromLambda?.message != "code 9" || AsyncLoop.run(() -> caught(atOnce)) != 42)
		return 9;
	return 0;
}

function outcomes():Int {
	if (!AsyncLoop.runUntil(Future.failed<Int>(new CodeError(1))).match(Failed(_)))
		return 20;

	// The combinators pass a failure on, and a later one is not reported.
	if (thrown(() -> _ = AsyncLoop.run(() -> Future.all([after(0), after(2), before(3)])))?.message != "code 3")
		return 21;
	if (thrown(() -> _ = AsyncLoop.run(() -> Future.race([after(4), after(5)])))?.message != "code 4")
		return 22;
	if (AsyncLoop.run(() -> Future.any([before(1), after(2), after(0)])) != 0)
		return 23;
	if (thrown(() -> _ = AsyncLoop.run(() -> Future.any([Future.cancelled<Int>(), after(6)])))?.message != "code 6")
		return 24;

	// What an observer of the future throws is not the body's to catch.
	var caughtOwn = false;
	final gate = new Promise<Void>();
	final body = async () -> {
		try {
			await gate.future;
			return 1;
		} catch (_:Exception) {
			caughtOwn = true;
			return 2;
		}
	};
	var seen = 0;
	body().onComplete(outcome -> {
		if (outcome.match(Success(1)))
			seen++;
		throw new Exception("observer");
	});
	if (thrown(() -> gate.complete())?.message != "observer" || seen != 1 || caughtOwn)
		return 25;

	// A cleanup that throws as the function is cancelled fails its future, which settles all the same.
	final stuck = new Promise<Void>();
	stuck.setControls(() -> stuck.cancel());
	final cancelled = (async () -> {
		defer throw new Exception("cleanup");
		await stuck.future;
	})();
	var ended:Null<Outcome<Void>> = null;
	cancelled.onComplete(outcome -> ended = outcome);
	if (!cancelled.cancel() || ended == null || !ended.match(Failed(_)))
		return 26;

	// Work on a scope's scheduler fails its future too.
	final launched = thrown(() -> _ = AsyncLoop.run(() -> {
		final driver = AsyncLoop.current();
		if (driver == null)
			throw new Exception("no loop");
		return new AsyncScope().launch(driver, _ -> failing(8));
	}));
	return launched?.message == "code 8" ? 0 : 27;
}

function failing(code:Int):Int
	throw new CodeError(code);

/** A failure that nobody observes is reported, once. */
function unobserved():Int {
	for (work in [immediate, before, after]) {
		var reached = 0;
		final error = thrown(() -> AsyncLoop.run(async () -> {
			_ = work(7);
			for (_ in 0...3) {
				await tick();
				reached++;
			}
		}));
		if (error?.message != "code 7" || reached == 3)
			return 40;
		// The rest of that work is still in the queue, and has nothing more to report.
		AsyncLoop.run(async () -> for (_ in 0...5) await tick());
	}
	// As late as the end of the run, but not when the work awaits it in the same turn.
	if (thrown(() -> AsyncLoop.run(async () -> _ = before(7)))?.message != "code 7")
		return 41;
	AsyncLoop.run(async () -> {
		final started = before(7);
		try {
			_ = await started;
		} catch (_:CodeError) {}
		await tick();
	});

	// The supervisor of the work takes it before the loop does.
	for (work in [immediate, before, after]) {
		AsyncLoop.run(async () -> {
			final done = Supervisor.run(async () -> {
				_ = work(7);
				await tick();
				await tick();
			}, error -> log.push(error.message));
			final settled = new Promise<Void>();
			done.onComplete(_ -> settled.complete());
			await settled.future;
			await tick();
		});
		if (!logged("code 7"))
			return 42;
	}

	// Without a loop, it goes to who settled what was awaited.
	final gate = new Promise<Void>();
	final waits = async () -> {
		await gate.future;
		throw new CodeError(11);
	};
	_ = waits();
	return thrown(() -> gate.complete())?.message == "code 11" ? 0 : 43;
}

function main():Int {
	for (part in [catches, outcomes, unobserved]) {
		final failed = part();
		if (failed != 0)
			return failed;
	}
	return 42;
}
