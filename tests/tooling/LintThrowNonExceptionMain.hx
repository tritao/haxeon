import compiler.core.Paths;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;

/**
 * `haxeon lint --only throw-non-exception` names each `throw` whose value is not statically an Exception (a String, Dynamic, an
 * enum), through the typed facts the language service's analysis records, and not a throw of an exception or a subclass. The rule is
 * opt-in, like `unbound-local`, and has no fix.
 */
class LintThrowNonExceptionMain {
	static function main():Void {
		var base = Paths.join([
			HostFiles.absolutePath("out"),
			"lint-throw-non-exception-" + SystemRandom.next(0x7fffffff)
		]);
		HostFiles.createDirectory(Paths.join([base, "app/src/app"]));
		write(base, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n');
		write(base, "app/src/app/Main.hx", [
			'package app;',
			'',
			'class Failure extends Exception {}',
			'',
			'function main() {',
			'	try {',
			'		if (std.process.Environment.arguments().length > 3)',
			'			throw "text";',
			'		if (std.process.Environment.arguments().length > 2)',
			'			throw new Failure("failure");',
			'		var n = std.process.Environment.arguments().length > 1 ? 1 : throw 7;',
			'	} catch (e:Dynamic) {',
			'		throw e;',
			'	}',
			'	throw new Exception("done");',
			'}',
			''
		].join("\n"));
		var mainPath = Paths.join([base, "app/src/app/Main.hx"]);

		var report = TypedLint.find("throw-non-exception", [mainPath], "/");
		function thrown(line:Int, type:String):String
			return '$mainPath:$line: throw of $type, not an Exception: throw an Exception';
		// In pure Haxeon (no compat=["haxe"]), `throw "text"` lowers directly to `new Exception("text")`, so only
		// non-String, non-Exception throws (`Int`, `Dynamic`) are reported.
		expect("Main.hx", report.lines, [thrown(11, "Int"), thrown(13, "Dynamic")]);
		if (report.failed)
			throw "Main.hx types, but the rule says it failed";

		// Under compat = ["haxe"], raw String throws are preserved and still reported.
		var compatBase = Paths.join([base, "compat-app"]);
		write(compatBase, "haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\ncompat = ["haxe"]\n\n[package]\nname = "compat_app"\n');
		var compatMainPath = Paths.join([compatBase, "src/app/Main.hx"]);
		write(compatBase, "src/app/Main.hx", [
			'package app;',
			'function main() {',
			'	if (std.process.Environment.arguments().length > 3)',
			'		throw "legacy";',
			'}',
			''
		].join("\n"));
		var compatReport = TypedLint.find("throw-non-exception", [compatMainPath], "/");
		expect("compat Main.hx", compatReport.lines,
			['$compatMainPath:4: throw of String, not an Exception: throw an Exception']);

		// The option: off by default, run through the typed-rule tool only when `--only throw-non-exception` names it.
		var ran:Null<String> = null;
		function typedRules(rule:String, files:Array<String>, fix:Bool):Int {
			ran = rule;
			return 1;
		}
		var status = LintCommand.run(["--exclude", "redundant-new", mainPath], null, typedRules);
		if (ran != null || status != 0)
			throw 'A plain lint ran the opt-in rule (status $status)';
		status = LintCommand.run(["--only", "throw-non-exception", mainPath], null, typedRules);
		if (status != 1 || ran != "throw-non-exception")
			throw '--only throw-non-exception did not run the rule (status $status, ran $ran)';
		expectThrows(() -> LintCommand.run(["--fix", "--only", "throw-non-exception", mainPath], null, typedRules),
			"has no fix");
		println("PASS: haxeon lint --only throw-non-exception names the throws of a value that is not an Exception");
	}

	static function expect(label:String, actual:Array<String>, expected:Array<String>):Void
		if (actual.join("\n") != expected.join("\n"))
			throw '$label: expected\n${expected.join("\n")}\ngot\n${actual.join("\n")}';

	static function expectThrows(action:() -> Int, fragment:String):Void {
		var message:Null<String> = null;
		try
			action()
		catch (error:Dynamic)
			message = ValueText.of(error);
		if (message == null || !message.contains(fragment))
			throw 'Expected an error mentioning "$fragment", got ${message == null ? "none" : message}';
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, content);
	}
}
