import std.Exception;
import std.async.AsyncLoop;
import std.async.EventDriver;
import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import std.async.Timers;
#if !wasm
import std.thread.Thread;
import std.thread.ThreadLocal;
import std.time.Instant;
#end

/** A driver that counts what is asked of it, and fails rather than wait. */
class CountingDriver implements EventDriver {
	public final tasks:Array<() -> Void> = [];
	public var pumped = 0;

	public function new() {}

	public function schedule(escaping task:() -> Void):Void
		tasks.push(task);

	public function pumpOnce():Bool {
		final task = tasks.shift();
		if (task == null)
			return false;
		pumped++;
		task();
		return true;
	}

	public function wait(timeoutSeconds:Float):Void
		throw new Exception("nothing will come");
}

function later(driver:EventDriver, value:Int):Future<Int> {
	final promise = new Promise<Int>();
	driver.schedule(() -> promise.complete(value));
	return promise.future;
}

async function sum(driver:EventDriver):Future<Int> {
	final first = await later(driver, 20);
	return first + await later(driver, 22);
}

function throws(call:() -> Void):String {
	try call() catch (error:Exception) {
		return error.message;
	}
	return "";
}

/** What works on every target: a driver turned until the work ends. */
function driven():Int {
	final driver = new CountingDriver();
	if (AsyncLoop.current() != null || AsyncLoop.running() != null)
		return 1;
	var seen = false;
	final total = AsyncLoop.run(async () -> {
		seen = AsyncLoop.current() == driver && AsyncLoop.running() == driver;
		return await sum(driver);
	}, driver);
	if (total != 42 || !seen || driver.pumped != 2)
		return 2;
	if (AsyncLoop.current() != null || AsyncLoop.running() != null)
		return 3;

	// Installed drivers nest, and leave in any order.
	final outer = AsyncLoop.install(driver);
	final other = new CountingDriver();
	final inner = AsyncLoop.install(other);
	final again = AsyncLoop.install(driver);
	again.dispose();
	if (AsyncLoop.current() != other)
		return 4;
	outer.dispose();
	if (AsyncLoop.current() != other || AsyncLoop.running() != null)
		return 5;
	if (!AsyncLoop.runUntil(later(other, 7)).match(Success(7)))
		return 6;
	inner.dispose();
	inner.dispose();
	if (AsyncLoop.current() != null)
		return 7;

	// Without a driver there is a queue for the time of the run.
	var ran = false;
	AsyncLoop.run(async () -> {
		final own = AsyncLoop.current();
		if (own != null)
			ran = await sum(own) == 42;
	});
	if (!ran)
		return 8;

	// `run` answers what the work does, which may be nothing.
	AsyncLoop.run(async () -> {});
	final calls:Array<String> = [], note = () -> {
		calls.push("ran");
		return;
	};
	AsyncLoop.run(async () -> note());
	if (calls.length != 1)
		return 13;
	AsyncLoop.run(async () -> {
		await Future.resolvedVoid();
	});
	var seenLast = 0;
	AsyncLoop.run(async () -> {
		seenLast = await later(driver, 5);
		_ = driver.pumpOnce();
	}, driver);
	final half = AsyncLoop.run(async () -> await later(driver, 5) / 2, driver);
	final outcome:Result<Int, String> = AsyncLoop.run(async () -> {
		final value = await later(driver, 6);
		return value > 5 ? Ok(value) : Err("small");
	}, driver);
	if (seenLast != 5 || half != 2.5 || !outcome.match(Ok(6)))
		return 12;

	if (!AsyncLoop.runUntil(Future.cancelled<Int>()).match(Cancelled))
		return 9;
	if (throws(() -> _ = AsyncLoop.run(() -> Future.cancelled<Int>())) == "")
		return 10;

	// A failure of the work ends the run, which leaves nothing behind.
	final message = throws(() -> {
		AsyncLoop.run(async () -> {
			_ = await later(driver, 1);
			throw new Exception("broken");
		}, driver);
	});
	if (message != "broken" || AsyncLoop.current() != null || AsyncLoop.running() != null)
		return 11;
	return 0;
}

#if !wasm
/** Timers and workers settle on the thread that runs, and wake it. */
function waits():Int {
	final here = new ThreadLocal<Bool>();
	here.value = true;
	final start = Instant.now();
	final right = AsyncLoop.run(async () -> {
		var right = true;
		for (_ in 0...20) {
			await Timers.delay(1);
			right = right && here.value == true;
		}
		final worked = await Future.offThread(_ -> here.value == null);
		right = right && worked.match(Ok(true)) && here.value == true;
		final both = Timers.delay(5000);
		await Future.race([both, Timers.delay(5)]);
		_ = both.cancel();
		return right && here.value == true;
	});
	if (!right)
		return 20;
	if (start.elapsed() > 0.9)
		return 21;

	// Started before there was a loop, so settled by the timer's thread.
	for (_ in 0...20) {
		if (!AsyncLoop.runUntil(Timers.delay(1)).match(Success(_)))
			return 22;
	}

	// Every thread has its own.
	final driver = new CountingDriver();
	final installed = AsyncLoop.install(driver);
	defer installed.dispose();
	final other = Thread.spawn("loop", () -> {
		if (AsyncLoop.current() != null)
			return 0;
		return AsyncLoop.run(async () -> {
			await Timers.delay(1);
			return 5;
		});
	});
	if (other.join() != 5 || driver.pumped != 0)
		return 23;
	return 0;
}
#else
/** The host's timer cannot fire before the program returns, and waiting for it says so. */
function waits():Int
	return throws(() -> AsyncLoop.run(() -> Timers.delay(1))) == "" ? 20 : 0;
#end

function main():Int {
	final failed = driven();
	if (failed != 0)
		return failed;
	final waited = waits();
	return waited != 0 ? waited : 42;
}
