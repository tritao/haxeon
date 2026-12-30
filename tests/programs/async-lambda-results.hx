import std.Exception;
import std.async.Future;
import std.async.Promise;

/** What an async lambda's result is where a call expects one: a value of any type, or nothing. */
function value<T>(work:() -> Future<T>):T
	return switch work().outcome {
		case Success(value): value;
		case _: throw new Exception("not done");
	};

function finish(work:() -> Future<Void>):Bool
	return work().outcome.match(Success(_));

var calls = 0;

function call():Int
	return ++calls;

async function two():Future<Int>
	return await Future.resolved(2);

function answer(ok:Bool):Future<Result<Int, String>>
	return Future.resolved(ok ? Ok(3) : Err("no"));

/** Futures `later` made, which `run` settles one at a time: what awaits them suspends. */
final waiting:Array<() -> Void> = [];

function later<T>(value:T):Future<T> {
	final promise = new Promise<T>();
	waiting.push(() -> promise.complete(value));
	return promise.future;
}

function laterVoid():Future<Void> {
	final promise = new Promise<Void>();
	waiting.push(() -> promise.complete());
	return promise.future;
}

/** `value`, for work that suspends. */
function run<T>(work:() -> Future<T>):T {
	final future = work();
	while (!future.isComplete()) {
		final next = waiting.shift();
		if (next == null)
			throw new Exception("nothing will come");
		next();
	}
	return value(() -> future);
}

struct Point {
	public final x:Int;
	public final y:Int;
}

function bump():Void
	calls++;

function save(ok:Bool):Future<Result<Void, String>>
	return later(ok ? (Ok():Result<Void, String>) : Err("full"));

/** `T` is Void where the body ends without a value, whatever it ends in. */
function voids():Int {
	calls = 0;
	final settled = Future.resolvedVoid();
	run(() -> settled);
	run(async () -> {});
	run(async () -> {
		bump();
	});
	run(async () -> bump());
	if (calls != 2)
		return 10;
	run(async () -> {
		await settled;
	});
	run(async () -> {
		await laterVoid();
	});
	run(async () -> await laterVoid());
	run(async () -> {
		await laterVoid();
		bump();
	});
	if (calls != 3)
		return 11;

	// Each value a last expression chooses may be one that is awaited.
	for (awaits in [true, false])
		run(async () -> {
			if (awaits) {
				bump();
				await laterVoid();
			} else {
				bump();
			}
		});
	for (which in 0...3)
		run(async () -> switch which {
			case 0: await settled;
			case 1: await laterVoid();
			case _: bump();
		});
	if (calls != 6)
		return 12;

	// As in a body that is not async, a `return;` or an end without a value makes it Void too.
	for (early in [true, false])
		run(async () -> {
			await laterVoid();
			if (early)
				return;
			call();
		});
	run(async () -> {
		await laterVoid();
		try {
			throw new Exception("dropped");
		} catch (_:Exception) {}
	});
	run(async () -> {
		defer bump();
		await laterVoid();
	});
	run(async () -> {
		run(async () -> {
			await laterVoid();
			bump();
		});
	});
	return calls == 9 ? 0 : 13;
}

function values():Bool {
	final number = run(async () -> 42);
	final awaited = run(async () -> await later(7));
	final sum = run(async () -> {
		await laterVoid();
		return await later(1.5) + 1;
	});
	final text = run(async () -> {
		await laterVoid();
		"text";
	});
	final point = run(async () -> {
		await laterVoid();
		new Point(3, 4);
	});
	final saved = run(async () -> await save(true));
	final refused = run(async () -> {
		try await save(false);
		return Ok(5);
	});
	// The values of several returns meet: the Int becomes a Float.
	final mixed = run(async () -> {
		if (number == 0)
			return 0.5;
		return await later(2);
	});
	return number == 42 && awaited == 7 && sum == 2.5 && text == "text" && point.x == 3 && point.y == 4
		&& saved.match(Ok()) && refused.match(Err("full")) && mixed == 2.0;
}

function main():Int {
	// Each lambda has its own `T`, after an `await` too.
	if (value(async () -> {
		return await two();
	}) != 2)
		return 1;
	if (!value(async () -> {
		return await Future.resolved(true);
	}))
		return 2;
	if (value(async () -> await Future.resolved(2.5)) != 2.5)
		return 3;
	final passed = value(async () -> {
		final number = try await answer(true);
		return Ok(number + 1);
	});
	final failed = value(async () -> {
		final number = try await answer(false);
		return Ok(number + 1);
	});
	if (!passed.match(Ok(4)) || !failed.match(Err("no")))
		return 4;

	// The last expression of a block is a statement where nothing is expected of it.
	if (!finish(async () -> {
		await Future.resolvedVoid();
		call();
	}))
		return 5;
	if (!finish(async () -> {
		call();
	}) || !finish(async () -> call()))
		return 6;
	if (!finish(async () -> {
		try {
			await Future.resolvedVoid();
			call();
		} catch (_:Exception) {
			call();
		}
	}))
		return 7;
	if (calls != 4)
		return 8;

	// A body without a value makes `T` Void.
	value(async () -> {
		await Future.resolvedVoid();
		if (calls == 4)
			call();
	});
	if (calls != 5)
		return 9;
	final failed = voids();
	if (failed != 0)
		return failed;
	return values() ? 42 : 30;
}
