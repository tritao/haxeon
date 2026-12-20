package std.test;

#if !wasm
import std.process.Environment;
import std.thread.Condition;
import std.thread.Thread;
import std.time.Instant;
#end

/**
 * Runs tests one after another and reports them on the standard output: each failed test by name with its failures, then
 * how many passed and failed, on every target. `haxeon test` runs the tests it finds through `TestCommand`, which reads the
 * command line; a program may call `run` with tests of its own.
 */
class TestRun {
	static var failures:Null<Array<Failure>>;

	/**
	 * Runs each test in `tests` whose name holds `filter` (every one when it is empty), and answers the exit status: 0 when
	 * every test run passed, 1 when one failed. A test still running `timeoutSeconds` after it started (0: without limit)
	 * ends the process with status 1, reported as timed out, since nothing can stop it otherwise. The tests run on the
	 * calling thread, one at a time, so a test may measure what the process does while it runs, such as what it allocates.
	 * A Wasm module, which has one thread, cannot watch the time: it takes no limit.
	 */
	public static function run(tests:Array<TestCase>, filter:String = "", timeoutSeconds:Float = 0.0):Int {
		var passed = 0, failed = 0, skipped = 0;
		#if wasm
		if (timeoutSeconds != 0.0)
			throw Exception("a Wasm module has one thread, which cannot watch a test's time");
		#else
		var needsWatchdog = timeoutSeconds > 0.0;
		if (!needsWatchdog)
			for (test in tests) {
				var limitMs = test.timeoutMs;
				if (limitMs != null && limitMs > 0) {
					needsWatchdog = true;
					break;
				}
			}
		var watchdog = needsWatchdog ? Watchdog() : null;
		defer {
			failures = null;
			if (watchdog != null)
				watchdog.stop();
		}
		#end
		for (test in tests) {
			if (!filter.isEmpty() && test.name.find(filter) == null)
				continue;
			var skipReason = test.skipReason;
			if (skipReason != null) {
				skipped++;
				print(skipReason.isEmpty() ? 'SKIP ${test.name}\n' : 'SKIP ${test.name}: $skipReason\n');
				continue;
			}
			var recorded:Array<Failure> = [];
			failures = recorded;
			#if !wasm
			var limitMs = test.timeoutMs;
			var testTimeout = limitMs != null ? limitMs / 1000.0 : timeoutSeconds;
			if (watchdog != null && testTimeout > 0.0)
				watchdog.begin(test.name, passed, failed, skipped, testTimeout);
			#end
			try {
				test.run();
			} catch (thrown:Exception) {
				recorded.push(Failure('threw ${thrown.details()}', null));
			} catch (thrown:Exception) {
				recorded.push(Failure('threw $thrown', null));
			}
			#if !wasm
			if (watchdog != null && testTimeout > 0.0)
				watchdog.end();
			#end
			failures = null;
			if (recorded.length == 0) {
				passed++;
				continue;
			}
			failed++;
			var text = 'FAIL ${test.name}\n';
			for (failure in recorded) {
				var at = failure.location;
				text += at == null
					? '  ${failure.message}\n' : '  ${at.fileName}:${at.lineNumber}: ${failure.message}\n';
			}
			print(text);
		}
		println(skipped > 0 ? '$passed passed, $failed failed, $skipped skipped' : '$passed passed, $failed failed');
		return failed == 0 ? 0 : 1;
	}

	/** Records a failure on the test running; outside a test run it throws, as a check that could not be reported. */
	@:allow(std.test.Expect) static function record(message:String, location:Null<SourceLocation>):Void {
		var current = failures;
		if (current == null)
			throw Exception(location == null ? message : '${location.fileName}:${location.lineNumber}: $message');
		current.push(Failure(message, location));
	}
}

#if !wasm
/**
 * A thread that waits while a test runs, and ends the process when the test outlives its time. It sleeps on a condition
 * from a test's start to its end, so it does nothing the test could measure.
 */
private class Watchdog {
	final condition = Condition();
	final thread:Thread<Bool>;
	/** The test running, null between tests; and the counts before it, for the report. */
	var running:Null<String> = null;
	var passed = 0;
	var failed = 0;
	var skipped = 0;
	var testTimeoutSeconds = 0.0;
	/** The tests begun, so a wait tells its test ended even when the next one has begun. */
	var begun = 0;
	var stopped = false;

	/** A watchdog on a thread of its own that times each test up to the limit given to `begin`. */
	public function new() {
		thread = Thread.spawn("std.test.watchdog", watch);
	}

	/** Starts timing the test `name` for `timeoutSeconds`, run after `passed`, `failed`, and `skipped`. */
	public function begin(name:String, passed:Int, failed:Int, skipped:Int, timeoutSeconds:Float):Void {
		condition.acquire();
		running = name;
		this.passed = passed;
		this.failed = failed;
		this.skipped = skipped;
		this.testTimeoutSeconds = timeoutSeconds;
		begun++;
		condition.signal();
		condition.release();
	}

	/** Stops timing the test that began. */
	public function end():Void {
		condition.acquire();
		running = null;
		condition.signal();
		condition.release();
	}

	/** Ends the watchdog's thread, once the last test has ended. */
	public function stop():Void {
		condition.acquire();
		stopped = true;
		condition.signal();
		condition.release();
		_ = thread.join();
	}

	function watch():Bool {
		condition.acquire();
		while (!stopped) {
			var name = running;
			if (name == null) {
				_ = condition.wait();
				continue;
			}
			var test = begun, limit = testTimeoutSeconds, deadline = Instant.now().after(limit);
			while (!stopped && running != null && begun == test) {
				var remaining = deadline.secondsSince(Instant.now());
				if (remaining <= 0) {
					print('FAIL $name\n  timed out after $limit s; the run stops here\n');
					println(skipped > 0
						? '$passed passed, ${failed + 1} failed, $skipped skipped'
						: '$passed passed, ${failed + 1} failed');
					Environment.exit(1);
				}
				_ = condition.wait(remaining);
			}
		}
		condition.release();
		return true;
	}
}
#end
