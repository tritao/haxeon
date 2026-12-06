/**
 * The standard library root a test program's compiler reads: the first argument when a script runs the program from another
 * directory (the GDB gates run from `out/`, where native libraries load), else `stdlib`, as the test driver runs from the
 * checkout's root.
 */
class TestStdlib {
	public static function root():String {
		var arguments = Sys.args();
		return arguments.length > 0 ? arguments[0] : "stdlib";
	}
}
