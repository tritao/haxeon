import cli.lint.LintCommand;
import cli.lint.TypedLint;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint --only discarded-result` reports `std.Result` (and `Null<std.Result>`) values dropped in statement position
 * or as a contextual-void lambda body, with zero false positives on assignments, returns, unwraps, switches, explicit
 * discards (`var _ = ...`, `_ = ...`), or block-tail values used by an enclosing expression.
 */
class LintDiscardedResultMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-discarded-result-" + Std.random(0x7fffffff)]);
		write(base, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n');
		write(base, "app/src/app/Main.hx", [
			'package app;',
			'',
			'import std.Result;',
			'',
			'enum SaveError {',
			'	Full;',
			'}',
			'',
			'function save():Result<Int, SaveError>',
			'	return Ok(1);',
			'',
			'function maybeSave():Null<Result<Int, SaveError>>',
			'	return Ok(2);',
			'',
			'function each(f:Int->Void):Void',
			'	f(1);',
			'',
			'function discardedNullable():Void {',
			'	maybeSave();', // line 19 — flagged via LintFact
			'}',
			'',
			'function discardedVoidLambda():Void {',
			'	each(_ -> maybeSave());', // line 23 — flagged via LintFact
			'}',
			'',
			'function discardedDirect():Void {',
			'	save();', // line 27 — flagged via E1033 conversion
			'}',
			'',
			'function allowed():Result<Int, SaveError> {',
			'	var r = save();',
			'	var _ = save();',
			'	_ = save();',
			'	_ = maybeSave();',
			'	trace(save().unwrap());',
			'	switch save() {',
			'		case Ok(v): trace(v);',
			'		case Err(_): trace(0);',
			'	}',
			'	var tail = {',
			'		var x = 1;',
			'		trace(x);',
			'		save();',
			'	};',
			'	trace(tail.isOk());',
			'	return r;',
			'}',
			'',
			'function main():Void {',
			'	discardedNullable();',
			'	discardedVoidLambda();',
			'	discardedDirect();',
			'	trace(allowed().unwrap());',
			'}',
			''
		].join("\n"));
		var mainPath = Path.join([base, "app/src/app/Main.hx"]);

		var report = TypedLint.find("discarded-result", [mainPath], "/");
		if (report.failed)
			throw 'Expected only discarded-result findings, got failed=true:\n${report.lines.join("\n")}';
		if (report.lines.length != 3)
			throw 'Expected 3 discarded-result findings, got ${report.lines.length}:\n${report.lines.join("\n")}';
		var expectedLines = [19, 23, 27];
		for (i in 0...expectedLines.length) {
			var line = report.lines[i];
			var prefix = '$mainPath:${expectedLines[i]}: discarded Result value';
			if (!StringTools.startsWith(line, prefix))
				throw 'Finding $i expected prefix "$prefix", got "$line"';
		}

		// Opt-in: NOT enabled by default, `--only style`, `--only correctness`, or `--all`.
		var ran:Array<String> = [];
		function typedRules(rule:String, files:Array<String>, fix:Bool):Int {
			ran.push(rule);
			return 1;
		}
		if (LintCommand.run([mainPath], null, typedRules) != 0 || ran.length != 0)
			throw 'default lint must not run opt-in discarded-result (ran $ran)';
		LintCommand.run(["--only", "style", mainPath], null, typedRules);
		if (ran.indexOf("discarded-result") >= 0)
			throw '--only style must not run opt-in discarded-result (ran $ran)';
		LintCommand.run(["--only", "correctness", mainPath], null, typedRules);
		if (ran.indexOf("discarded-result") >= 0)
			throw '--only correctness must not run opt-in discarded-result (ran $ran)';
		ran = [];
		LintCommand.run(["--all", mainPath], null, typedRules);
		if (ran.indexOf("discarded-result") >= 0)
			throw '--all must not run opt-in discarded-result (ran $ran)';
		ran = [];
		var status = LintCommand.run(["--only", "discarded-result", mainPath], null, typedRules);
		if (status != 1 || ran.join(",") != "discarded-result")
			throw '--only discarded-result did not run the rule (status $status, ran $ran)';
		expectThrows(() -> LintCommand.run(["--fix", "--only", "discarded-result", mainPath], null, typedRules),
			"has no fix");

		// Manifest opt-in via `[lint] enable = ["discarded-result"]`.
		write(base, "app/haxeon.toml", [
			'version = 1',
			'entry = "app.Main"',
			'sourceRoots = ["src"]',
			'',
			'[package]',
			'name = "app"',
			'',
			'[lint]',
			'preset = "default"',
			'enable = ["discarded-result"]',
			''
		].join("\n"));
		ran = [];
		status = LintCommand.run([mainPath], null, typedRules);
		if (status != 1 || ran.join(",") != "discarded-result")
			throw 'manifest enable=["discarded-result"] did not run the rule (status $status, ran $ran)';

		// Clean file with no discarded Results passes.
		write(base, "clean/haxeon.toml",
			'version = 1\nentry = "clean.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "clean"\n');
		write(base, "clean/src/clean/Main.hx", [
			'package clean;',
			'',
			'import std.Result;',
			'',
			'enum Err { Fail; }',
			'',
			'function make():Result<Int, Err> return Ok(42);',
			'',
			'function main():Void {',
			'	var r = make();',
			'	_ = make();',
			'	var _ = make();',
			'	trace(r.unwrap());',
			'}',
			''
		].join("\n"));
		var cleanReport = TypedLint.find("discarded-result", [Path.join([base, "clean/src/clean/Main.hx"])], "/");
		if (cleanReport.failed || cleanReport.lines.length != 0)
			throw 'Expected clean file to pass, got failed=${cleanReport.failed}:\n${cleanReport.lines.join("\n")}';

		removeTree(base);
		Sys.println("PASS: haxeon lint --only discarded-result flags dropped Results with zero false positives");
	}

	static function expectThrows(action:() -> Int, fragment:String):Void {
		var message:Null<String> = null;
		try
			action()
		catch (error:Dynamic)
			message = Std.string(error);
		if (message == null || message.indexOf(fragment) < 0)
			throw 'Expected an error mentioning "$fragment", got ${message == null ? "none" : message}';
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Path.join([base, path]);
		FileSystem.createDirectory(Path.directory(full));
		File.saveContent(full, content);
	}

	static function removeTree(path:String):Void {
		if (!FileSystem.exists(path))
			return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path))
				removeTree(Path.join([path, entry]));
			FileSystem.deleteDirectory(path);
		} else {
			FileSystem.deleteFile(path);
		}
	}
}
