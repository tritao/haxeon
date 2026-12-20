package std.test;

/** A test to run: its name, `module.function` for one `haxeon test` finds, and the function. */
struct TestCase {
	/** The name a report and `--filter` use. */
	public final name:String;

	/** Runs the test; its expectations record what failed. */
	public final run:Void->Void;

	/** When non-null, the test is skipped with this reason (empty string when no reason was given). */
	public final skipReason:Null<String>;

	/** Optional per-test timeout in milliseconds; when non-null, overrides the run's default timeout on host targets. */
	public final timeoutMs:Null<Int>;

	/** The test `name`, which `run` runs. */
	public function new(name:String, escaping run:Void->Void, ?skipReason:String, ?timeoutMs:Int) {
		this.name = name;
		this.run = run;
		this.skipReason = skipReason;
		this.timeoutMs = timeoutMs;
	}
}
