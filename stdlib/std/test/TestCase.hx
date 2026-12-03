package std.test;

/** A test to run: its name, `module.function` for one `haxeon test` finds, and the function. */
struct TestCase {
	/** The name a report and `--filter` use. */
	public final name:String;

	/** Runs the test; its expectations record what failed. */
	public final run:Void->Void;

	/** The test `name`, which `run` runs. */
	public function new(name:String, @:escaping run:Void->Void) {
		this.name = name;
		this.run = run;
	}
}
