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
		var passed = 0, failed = 0;
		#if wasm
		if (timeoutSeconds != 0.0)
			throw new Exception("a Wasm module has one thread, which cannot watch a test's time");
		#else
		var watchdog = timeoutSeconds > 0.0 ? new Watchdog(timeoutSeconds) : null;
		defer {
			failures = null;
			if (watchdog != null)
				watchdog.stop();
		}
		#end
		for (test in tests) {
			if (!filter.isEmpty() && test.name.find(filter) == null)
				continue;
			var recorded:Array<Failure> = [];
			failures = recorded;
			#if !wasm
			if (watchdog != null)
				watchdog.begin(test.name, passed, failed);
			#end
			try {
				test.run();
			} catch (thrown:Exception) {
				recorded.push(new Failure('threw ${thrown.details()}', null));
			} catch (thrown:Exception) {
				recorded.push(new Failure('threw $thrown', null));
			}
			#if !wasm
			if (watchdog != null)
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
		println('$passed passed, $failed failed');
		return failed == 0 ? 0 : 1;
	}

	/** Records a failure on the test running; outside a test run it throws, as a check that could not be reported. */
	@:allow(std.test.Expect) static function record(message:String, location:Null<SourceLocation>):Void {
		var current = failures;
		if (current == null)
			throw new Exception(location == null ? message : '${location.fileName}:${location.lineNumber}: $message');
		current.push(new Failure(message, location));
	}
}

#if !wasm
/**
 * A thread that waits while a test runs, and ends the process when the test outlives its time. It sleeps on a condition
 * from a test's start to its end, so it does nothing the test could measure.
 */
private class Watchdog {
	final timeoutSeconds:Float;
	final condition = new Condition();
	final thread:Thread<Bool>;
	/** The test running, null between tests; and the counts before it, for the report. */
	var running:Null<String> = null;
	var passed = 0;
	var failed = 0;
	/** The tests begun, so a wait tells its test ended even when the next one has begun. */
	var begun = 0;
	var stopped = false;

	/** A watchdog allowing each test `timeoutSeconds`, on a thread of its own. */
	public function new(timeoutSeconds:Float) {
		this.timeoutSeconds = timeoutSeconds;
		thread = Thread.spawn("std.test.watchdog", watch);
	}

	/** Starts timing the test `name`, run after `passed` passed and `failed` failed. */
	public function begin(name:String, passed:Int, failed:Int):Void {
		condition.acquire();
		running = name;
		this.passed = passed;
		this.failed = failed;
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
			var test = begun, deadline = Instant.now().after(timeoutSeconds);
			while (!stopped && running != null && begun == test) {
				var remaining = deadline.secondsSince(Instant.now());
				if (remaining <= 0) {
					print('FAIL $name\n  timed out after $timeoutSeconds s; the run stops here\n');
					println('$passed passed, ${failed + 1} failed');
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
