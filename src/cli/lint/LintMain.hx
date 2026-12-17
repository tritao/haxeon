package cli.lint;

/**
 * The lint rules that need the compiler's analysis, which the command line (`cli.Cli`) does not link the compiler for:
 * `haxeon lint --only RULE FILE...` runs this tool with the rule and the files (`cli.lint.TypedLint`), and
 * `haxeon lint --fix` with `function-lambda` and the files whose lambdas only their types show an arrow writes the same.
 */
@:nullSafety(Strict)
class LintMain {
	static function main():Void
		Sys.exit(run(Sys.args()));

	/** `haxeon lint` names its SDK's standard library first, then whether to fix: `--stdlib=PATH [--fix] RULE FILE...`. */
	public static function run(arguments:Array<String>):Int {
		var stdlib = "stdlib";
		arguments = arguments.copy();
		if (arguments.length > 0 && StringTools.startsWith(arguments[0], "--stdlib=")) {
			var first = arguments.shift();
			if (first != null)
				stdlib = first.substr("--stdlib=".length);
		}
		var fix = arguments.length > 0 && arguments[0] == "--fix";
		if (fix)
			arguments.shift();
		if (arguments.length == 0) {
			Sys.stderr().writeString("Usage: haxeon lint [--stdlib=PATH] [--fix] RULE FILE...\n");
			return 1;
		}
		return TypedLint.run(arguments[0], arguments.slice(1), Sys.getCwd(), stdlib, fix);
	}
}
