package cli;

import compiler.driver.ResponseFile;
import lint.TypedLint;
import platform.Console;
import std.fs.Files;
import std.process.Environment;

/**
 * The lint rules that need the compiler's analysis, which the command line (`cli.Cli`) does not link the compiler for:
 * `haxeon lint --only RULE FILE...` runs this tool with the rule and the files (`lint.TypedLint`), and
 * `haxeon lint --fix` with `function-lambda` and the files whose lambdas only their types show an arrow writes the same.
 */
class LintMain {
	static function main():Void
		Environment.exit(run(Environment.arguments()));

	/**
	 * `haxeon lint` names its SDK's standard library first, then whether to fix or run over a workspace:
	 * `[--stdlib=PATH] [--fix | --projects] [--workspace=FILE [--layering=FILE]] RULE [FILE...]`.
	 * `--projects` says that the files are a workspace's, whose projects are typed together (`TypedLint.runFiles`).
	 */
	public static function run(arguments:Array<String>):Int {
		var stdlib = "stdlib",
			fix = false,
			projects = false,
			workspace:Null<String> = null,
			policy:Null<String> = null,
			rest:Array<String> = [];
		arguments = ResponseFile.expand(arguments);
		while (arguments.length > 0 && arguments[0].startsWith("--")) {
			var flag = arguments.shift();
			if (flag == null)
				break;
			if (flag.startsWith("--stdlib="))
				stdlib = flag.removePrefix("--stdlib=");
			else if (flag == "--fix")
				fix = true;
			else if (flag == "--projects")
				projects = true;
			else if (flag.startsWith("--workspace="))
				workspace = flag.removePrefix("--workspace=");
			else if (flag.startsWith("--layering="))
				policy = flag.removePrefix("--layering=");
			else {
				rest.push(flag);
				break;
			}
		}
		rest = rest.concat(arguments);
		if (rest.length == 0) {
			Console.writeError("Usage: haxeon lint [--stdlib=PATH] [--fix | --projects] [--workspace=FILE [--layering=FILE]] RULE [FILE...]\n");
			return 1;
		}
		if (workspace != null) {
			if (fix) {
				Console.writeError("haxeon lint: workspace lint rules have no fix\n");
				return 1;
			}
			return TypedLint.runWorkspace(rest[0], workspace, rest.slice(1), Files.workingDirectory().toString(),
				stdlib, policy);
		}
		if (projects && !fix && compiler.driver.CompilerServerProtocol.WORKSPACE_LINT_RULES.indexOf(rest[0]) >= 0)
			return TypedLint.runFiles(rest[0], rest.slice(1), Files.workingDirectory().toString(), stdlib);
		return TypedLint.run(rest[0], rest.slice(1), Files.workingDirectory().toString(), stdlib, fix);
	}
}
