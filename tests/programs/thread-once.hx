import std.collections.ReadonlyArray;
import std.thread.AtomicInt;
import std.thread.Once;
#if !wasm
import std.thread.Semaphore;
import std.thread.Thread;
#end

// std.thread.Once: a value is made once and shared, a make that throws or answers Err leaves none, and racing threads get the
// one value a single make made. The value may be of any type: scalars, structs, enums, nullable types, functions, interfaces.

struct Size {
	public final width:Int;
	public final height:Float;
}

enum Shape {
	Dot;
	Circle(radius:Float);
}

interface Named {
	function name():String;
}

class Config implements Named {
	public final id:Int;

	public function new(id:Int)
		this.id = id;

	public function name():String
		return 'config-$id';
}

class Shared {
	public static final names = Once<ReadonlyArray<String>>();
	public static var made = 0;

	public static function load():ReadonlyArray<String>
		return names.get(() -> {
			made++;
			return ["a", "b"];
		});
}

function single():Int {
	final once = Once<Config>();
	if (once.isInitialized() || once.getOrNull() != null)
		return 1;
	var runs = 0;
	final first = once.get(() -> {
		runs++;
		return Config(7);
	});
	final second = once.get(() -> {
		runs++;
		return Config(8);
	});
	if (runs != 1 || first != second || first.id != 7)
		return 2;
	if (!once.isInitialized() || once.getOrNull() != first)
		return 3;
	if (Shared.made != 0 || Shared.load().length != 2 || Shared.load()[1] != "b" || Shared.made != 1)
		return 4;
	return 0;
}

function retries():Int {
	final once = Once<Int>();
	var runs = 0;
	for (_ in 0...2) {
		var caught = "";
		try {
			once.get(() -> {
				runs++;
				throw Exception("not yet");
			});
		} catch (error:Exception) {
			caught = error.message;
		}
		if (caught != "not yet" || once.isInitialized() || once.getOrNull() != null)
			return 10;
	}
	if (once.get(() -> ++runs) != 3 || once.get(() -> ++runs) != 3 || runs != 3)
		return 11;

	final fallible = Once<Int>();
	switch fallible.getOrTry(() -> (Err("missing"):Result<Int, String>)) {
		case Err("missing"):
		default:
			return 12;
	}
	if (fallible.isInitialized())
		return 13;
	if (fallible.getOrTry(() -> (Ok(5):Result<Int, String>)).unwrap() != 5)
		return 14;
	// Made: neither form runs its make again.
	if (fallible.getOrTry(() -> (Err("again"):Result<Int, String>)).unwrap() != 5 || fallible.get(() -> 6) != 5)
		return 15;
	return 0;
}

// A make that asks for its own value throws rather than running without end or replacing the value it made.
function reentry():Int {
	final once = Once<Int>();
	var caught = false;
	try {
		once.get(() -> once.get(() -> 1) + 1);
	} catch (_:Exception) {
		caught = true;
	}
	if (!caught || once.isInitialized())
		return 20;
	// Caught inside make, the value is the outer one's.
	final value = once.get(() -> {
		try {
			return once.get(() -> 1);
		} catch (_:Exception) {
			return 2;
		}
	});
	if (value != 2 || once.get(() -> 3) != 2)
		return 21;
	// One Once may be made from another.
	final base = Once<Int>(), derived = Once<Int>();
	return derived.get(() -> base.get(() -> 20) + 1) == 21 && base.getOrNull() == 20 ? 0 : 22;
}

function valueTypes():Int {
	final zero = Once<Int>();
	if (zero.get(() -> 0) != 0 || !zero.isInitialized() || zero.getOrNull() != 0)
		return 30;
	final ratio = Once<Float>();
	if (ratio.get(() -> 0.5) != 0.5 || ratio.getOrNull() != 0.5)
		return 31;
	final flag = Once<Bool>();
	if (flag.get(() -> false) || !flag.isInitialized() || flag.getOrNull() != false || flag.get(() -> true))
		return 32;
	final wide = Once<Int64>();
	if (wide.get(() -> 5000000000) != 5000000000 || wide.getOrNull() != 5000000000)
		return 33;
	final size = Once<Size>();
	if (size.getOrNull() != null)
		return 34;
	final made = size.get(() -> Size(3, 4.5)), again = size.getOrNull();
	if (made.width != 3 || made.height != 4.5 || again == null || again.width != 3 || again.height != 4.5)
		return 35;
	return 0;
}

function nullableTypes():Int {
	// A null that was made is not an absent value.
	var runs = 0;
	final text = Once<Null<String>>();
	for (_ in 0...2)
		if (text.get(() -> {
			runs++;
			return null;
		}) != null)
			return 40;
	if (runs != 1 || !text.isInitialized() || text.getOrNull() != null || text.get(() -> "late") != null)
		return 41;
	final number = Once<Null<Int>>();
	if (number.get(() -> null) != null || !number.isInitialized() || number.get(() -> 9) != null)
		return 42;
	final present = Once<Null<Int>>();
	if (present.get(() -> 9) != 9 || present.getOrNull() != 9)
		return 43;
	final size = Once<Null<Size>>();
	if (size.get(() -> null) != null || !size.isInitialized() || size.get(() -> Size(1, 1)) != null)
		return 44;
	return 0;
}

function referenceTypes():Int {
	final named = Once<Named>();
	if (named.get(() -> Config(1)).name() != "config-1" || named.getOrNull()?.name() != "config-1")
		return 50;
	final shape = Once<Shape>();
	if (!shape.get(() -> Circle(2.5)).match(Circle(2.5)) || !shape.get(() -> Dot).match(Circle(_)))
		return 51;
	final text = Once<String>();
	if (text.get(() -> "x" + "y") != "xy" || text.getOrNull() != "xy")
		return 52;
	final step = Once<Int->Int>();
	if (step.get(() -> x -> x + 1)(41) != 42)
		return 53;
	return 0;
}

#if !wasm
// Threads let go at once on a fresh Once, many times over: one make runs, and each thread reads the whole value it made.
function races():Int {
	final threads = 8, rounds = 60;
	for (round in 0...rounds) {
		final once = Once<Config>(), number = Once<Int>(), runs = AtomicInt(0), gate = Semaphore();
		final workers = [for (index in 0...threads)
			Thread.spawn('once.$index', () -> {
				gate.acquire();
				// Half look without waiting first: null, or the finished value.
				if (index % 2 == 0) {
					final seen = once.getOrNull();
					if (seen != null && seen.id != round)
						return null;
				}
				final config = once.get(() -> {
					runs.fetchAdd(1);
					return Config(round);
				});
				return config.id == round && number.get(() -> round + 1) == round + 1 ? config : null;
			})];
		for (_ in 0...threads)
			gate.release();
		final results = [for (worker in workers) worker.join()];
		if (runs.load() != 1)
			return 60;
		final value = once.getOrNull();
		for (result in results)
			if (result == null || result != value)
				return 61;
	}
	return 0;
}

// Threads that wait for a make that throws try their own: as many fail as throw, and the rest share the next value.
function racingRetries():Int {
	final once = Once<Int>(), runs = AtomicInt(0);
	final workers = [for (index in 0...8)
		Thread.spawn('once.retry.$index', () -> {
			try {
				return once.get(() -> {
					final run = runs.fetchAdd(1);
					if (run < 3)
						throw Exception("not yet");
					return run;
				});
			} catch (_:Exception) {
				return -1;
			}
		})];
	var failed = 0;
	for (worker in workers) {
		final value = worker.join();
		if (value == -1)
			failed++;
		else if (value != 3)
			return 70;
	}
	return failed == 3 && runs.load() == 4 && once.getOrNull() == 3 ? 0 : 71;
}
#end

function main():Int {
	final checks = [single, retries, reentry, valueTypes, nullableTypes, referenceTypes];
	#if !wasm
	checks.push(races);
	checks.push(racingRetries);
	#end
	for (check in checks) {
		final failure = check();
		if (failure != 0)
			return failure;
	}
	return 42;
}
