package std.test;

/**
 * What a test expects, called as `Expect.equal(actual, expected)` after `import std.test.Expect;`. An expectation that does not
 * hold records a failure, at the place it was written, on the test running, and the test goes on: one run shows every
 * failure in it. A test fails when one of its expectations does, or when it throws.
 */
class Expect {
	/** Expects `condition` to hold; `message` says what it means when it does not. */
	public static function that(condition:Bool, message:String = "expected true", ?location:SourceLocation):Void
		if (!condition)
			TestRun.record(message, location);

	/** Expects `actual` to equal `expected`, as `==` compares them; a failure writes both. */
	public static function equal<T:Equatable>(actual:T, expected:T, ?location:SourceLocation):Void
		if (actual != expected)
			TestRun.record('expected $expected, got $actual', location);

	/**
	 * Expects `actual` to be within `tolerance` of `expected` (`Math.abs(actual - expected) <= tolerance`).
	 * Non-finite values match only when equal (so matching infinities pass); `NaN` and negative tolerances always fail.
	 */
	public static function near(actual:Float, expected:Float, tolerance:Float = 1e-6, ?message:String,
			?location:SourceLocation):Void {
		var valid = !Math.isNaN(tolerance) && tolerance >= 0
			&& !Math.isNaN(actual) && !Math.isNaN(expected)
			&& (actual == expected || (Math.isFinite(actual) && Math.isFinite(expected)
			&& Math.abs(actual - expected) <= tolerance));
		if (!valid) {
			var detail = 'expected $expected (±$tolerance), got $actual';
			TestRun.record(message != null ? '$message: $detail' : detail, location);
		}
	}

	/** Expects `result` to be `Ok`, and answers its value; a failure writes the error, and answers null. */
	public static function ok<T, E>(result:Result<T, E>, ?location:SourceLocation):Null<T>
		return switch result {
			case Ok(value): value;
			case Err(error):
				TestRun.record('expected Ok, got Err($error)', location);
				null;
		};

	/** Expects `result` to be `Err`, and answers its error; a failure writes the value, and answers null. */
	public static function err<T, E>(result:Result<T, E>, ?location:SourceLocation):Null<E>
		return switch result {
			case Err(error): error;
			case Ok(value):
				TestRun.record('expected Err, got Ok($value)', location);
				null;
		};

	/** Expects `action` to throw, and answers what it threw; a failure answers null. */
	public static function throws(action:Void->Void, ?location:SourceLocation):Null<Exception> {
		try {
			action();
		} catch (thrown:Exception) {
			return thrown;
		}
		TestRun.record("expected a throw, and nothing was thrown", location);
		return null;
	}

	/**
	 * Expects `action` to allocate nothing. When it does, the census of what it allocated, by type, is written to
	 * `build/NAME-census.json`, which the failure names. Where the runtime keeps no count (Wasm), `action` runs and
	 * nothing is measured: the host run checks the allocations, every run the behaviour.
	 */
	public static function noAllocations(name:String, action:Void->Void, ?location:SourceLocation):Void {
		#if wasm
		action();
		#else
		std.memory.Collector.startCensus(0);
		var stopped = false;
		defer {
			if (!stopped)
				std.memory.Collector.stopCensus();
			std.memory.Collector.resetCensus();
		}
		var before = std.memory.Collector.allocatedBytes();
		action();
		var allocated = std.memory.Collector.allocatedBytes() - before;
		std.memory.Collector.stopCensus();
		stopped = true;
		if (allocated != 0) {
			var census = 'build/$name-census.json';
			std.memory.Collector.writeCensus(census);
			TestRun.record('$name allocated $allocated bytes; what it allocated, by type, is in $census', location);
		}
		#end
	}

	/** Records a failure of `message` here, as an expectation that does not hold does. */
	public static function fail(message:String, ?location:SourceLocation):Void
		TestRun.record(message, location);
}
