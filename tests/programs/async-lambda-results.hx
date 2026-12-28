import std.async.Future;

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
	return calls == 5 ? 42 : 9;
}
