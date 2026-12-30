import compiler.core.Paths;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import runtime.SystemRandom;
import std.fs.FileTree;

/**
 * `haxeon lint` reports a lambda written `function(...)` that an arrow can write (rule `function-lambda`), and `--fix` writes it
 * as one where the two mean the same. Syntax shows that for an expression body (an opening `return` dropped) and for a block that
 * does not end in an expression. A block that does is converted only when the typer saw that changes nothing in every typing of
 * it, since an arrow returns the value a `function` drops: its type returns Void, or the value is Void. A lambda stored with no type,
 * or passed for a type variable, whose last value is not Void keeps its form and stays reported. A return type, a named local function, an `@:overload` form and a file's `// @lint:off function-lambda` are left alone.
 */
class LintFunctionLambdaMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-function-lambda-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(Paths.join([base, "app/src/app"]));
		HostFiles.writeText(Paths.join([base, "app/haxeon.toml"]),
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n');
		var path = Paths.join([base, "app/src/app/Main.hx"]);
		function source(lines:Array<String>):String
			return [
				"package app;",
				"",
				"function apply(f:Int->Int):Int return f(1);",
				"function each(f:Int->Void):Void f(2);",
				"function keep<T>(f:Void->T):Void f();",
				"",
				"function main() {",
				"\tvar list = [0];"
			].concat(lines)
				.concat(["\tstored(); named(5);", "}", ""]).join("\n");
		var kept = [
			"\tvar stored = function() { list.push(3); };",
			"\tkeep(function() { list.push(4); });",
			"\tapply(function(x):Int return x);",
			"\tfunction named(x:Int) { list.push(x); }"
		];
		HostFiles.writeText(path, source([
			"\tapply(function(x) return x + 1);",
			"\tapply(function(x:Int) { return x; });",
			"\teach(function(x) { list.push(x); });",
			"\teach(function(_) {});",
			"\tvar quiet = function() { each(_ -> {}); };"
		].concat(kept)));
		if (LintCommand.run(["--only", "function-lambda", path]) != 1)
			throw "lint did not report the function lambdas";
		var typedRules = (rule:String, files:Array<String>, fix:Bool) -> TypedLint.run(rule, files, "/", "stdlib", fix);
		if (LintCommand.run(["--fix", path], null, typedRules) != 0)
			throw "lint --fix failed";
		var wanted = source([
			"\tapply(x -> x + 1);",
			"\tapply((x:Int) -> { return x; });",
			"\teach(x -> { list.push(x); });",
			"\teach(_ -> {});",
			"\tvar quiet = () -> { each(_ -> {}); };"
		].concat(kept));
		var fixed = HostFiles.readText(path);
		if (fixed != wanted)
			throw 'lint --fix wrote:\n$fixed';
		// The two whose type does not return Void stay reported.
		if (LintCommand.run(["--only", "function-lambda", path]) != 1)
			throw "lint no longer reports the lambdas an arrow would change";
		HostFiles.writeText(path, fixed + "// @lint:off function-lambda\n");
		if (LintCommand.run(["--only", "function-lambda", path]) != 0)
			throw "@lint:off function-lambda did not turn the rule off";
		// A file with conditional compilation, which the raw lexer rejects, is still read for its lambdas.
		var conditional = Paths.join([base, "app/src/app/Conditional.hx"]);
		HostFiles.writeText(conditional,
			"package app;\n\n#if debug\nfunction debugOnly() {}\n#end\nfunction run(f:Void->Void) f();\n"
			+ "function main() run(function() trace(1));\n");
		if (LintCommand.run(["--only", "function-lambda", conditional]) != 1)
			throw "--only function-lambda skipped a file with conditional compilation";
		// An `@:overload` form is a signature written with `function`, not a lambda.
		var overload = Paths.join([base, "app/src/app/Forms.hx"]);
		HostFiles.writeText(overload, "package app;\n\nclass Forms {\n\t@:overload(function(x:Int, y:Int) {})\n"
			+ "\tpublic static extern function shown(x:Int):Void;\n}\n");
		if (LintCommand.run(["--only", "function-lambda", overload]) != 0)
			throw "lint reported an @:overload form as a function lambda";
		FileTree.removeAll(base).unwrap();
		println("PASS: lint writes a function lambda as an arrow where the two mean the same, and reports the rest");
	}
}
