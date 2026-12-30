import compiler.Compiler;
import compiler.core.Paths;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.formatter.Formatter;
import compiler.formatter.ProjectFormat;
import lint.LintCommand;
import lint.ResultTryLint;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.fs.FileTree;

/**
 * Verifies the opt-in `result-try` lint rule and its `--fix` auto-migrator:
 * detection, exact rewritten source text (both `Ok`/`Err` and `Err`/`Ok` arm orders, optional parens and braced arm
 * bodies, parenthesizing binary/ternary subjects while keeping generic calls unparenthesized), idempotency, opt-in
 * isolation under default `haxeon lint`, `// @lint:off result-try`, and safe skipping of non-trivial arms, guards, and
 * comments.
 */
class LintResultTryMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-result-try-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		try {
			testResultTry(base);
			testPlacement(base);
		} catch (e:Exception) {
			FileTree.removeAll(base).unwrap();
			throw e;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: result-try lint rule detects, auto-fixes idempotently, respects @lint:off, and skips unsafe cases");
	}

	/**
	 * A switch needs no `;` where the expression that replaces it does, and what follows it must not join its `?`. The result
	 * compiles, is formatted, and has no finding left, a switch in another's subject included.
	 */
	static function testPlacement(base:String):Void {
		var path = Paths.join([base, "Placement.hx"]);
		function propagating(indent:String, subject:String):String
			return 'switch $subject {\n$indent\tcase Ok(v): v;\n$indent\tcase Err(e): return Err(e);\n$indent}';
		function source(statement:(indent:String, subject:String) -> String,
				operand:(indent:String, subject:String) -> String, nested:String):String
			return [
				'import std.async.Future;',
				'',
				'function step(n:Int):Result<Int, String>',
				'\treturn n > 0 ? Ok(n) : Err("negative");',
				'',
				'function run(c:Bool, all:Result<Result<Int, String>, String>):Result<Int, String> {',
				'\t${statement("\t", "step(1)")}',
				'\tif (c)',
				'\t\t${statement("\t\t", "step(2)")}',
				'\telse',
				'\t\t${statement("\t\t", "step(3)")}',
				'\tfinal arm = switch c {',
				'\t\tcase true: ${statement("\t\t", "step(4)")}',
				'\t\tcase false: 1;',
				'\t};',
				'\tfinal called = ${operand("\t", "step(5)")}.abs();',
				'\tfinal less = ${operand("\t", "step(6)")} - 1;',
				'\tfinal nested = $nested;',
				'\treturn Ok(arm + called + less + nested);',
				'}',
				'',
				'async function later(f:Future<Result<Int, String>>):Future<Result<Int, String>> {',
				'\tfinal value = ${statement("\t", "await f")}',
				'\treturn Ok(value);',
				'}',
				'',
				'function main():Void {}',
				''
			].join("\n");
		HostFiles.writeText(path, source(propagating, propagating, propagating("\t", '(${propagating("\t", "all")})')));
		var wanted = source((_, subject) -> subject == "await f" ? "(await f)?;" : '$subject?;',
			(_, subject) -> '($subject?)', "(all?)?"),
			config = new ProjectFormat().forFile(path);
		var unformatted = HostFiles.readText(path), formatted = Formatter.format(unformatted, config);
		if (formatted == null)
			throw new Exception("the placement sample does not format");
		HostFiles.writeText(path, formatted);
		if (LintCommand.run(["--fix", "--only", "result-try", path]) != 0)
			throw new Exception("result-try --fix returned non-zero on the placement sample");
		var fixed = HostFiles.readText(path);
		if (fixed != wanted)
			throw new Exception('result-try --fix wrote:\n$fixed\nwanted:\n$wanted');
		if (Formatter.format(fixed, config) != fixed)
			throw new Exception('result-try --fix is not formatted:\n$fixed');
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", fixed);
		compiler.compile("Main");
		if (LintCommand.run(["--only", "result-try", path]) != 0)
			throw new Exception('result-try still reports after --fix:\n$fixed');
	}

	static function testResultTry(base:String):Void {
		var path = Paths.join([base, "ResultTry.hx"]);
		var source = [
			'function demo(cond:Bool, a:Result<Int, String>, b:Result<Int, String>):Result<Int, String> {',
			'\tfinal x = switch parse("42") {',
			'\t\tcase Ok(v): v;',
			'\t\tcase Err(e): return Err(e);',
			'\t};',
			'\tfinal y = switch (fetch("http://example.com")) {',
			'\t\tcase Err(err): return Err(err);',
			'\t\tcase Ok(val): val;',
			'\t};',
			'\tfinal braced = switch (step(x, y)) {',
			'\t\tcase Ok(v): {',
			'\t\t\tv;',
			'\t\t}',
			'\t\tcase Err(e): {',
			'\t\t\treturn Err(e);',
			'\t\t}',
			'\t};',
			'\tfinal qualified = switch decode<Int>(braced) {',
			'\t\tcase Result.Ok(v): v;',
			'\t\tcase Result.Err(e): return Result.Err(e);',
			'\t};',
			'\tfinal bin = switch a + b {',
			'\t\tcase Ok(v): v;',
			'\t\tcase Err(e): return Err(e);',
			'\t};',
			'\tfinal coalesced = switch (a ?? b) {',
			'\t\tcase Err(e): return Err(e);',
			'\t\tcase Ok(v): v;',
			'\t};',
			'\tfinal tern = switch cond ? a : b {',
			'\t\tcase Ok(v): v;',
			'\t\tcase Err(e): return Err(e);',
			'\t};',
			'\treturn Ok(qualified + bin + coalesced + tern);',
			'}',
			''
		].join("\n");
		HostFiles.writeText(path, source);

		// Opt-in isolation: default lint must not fire.
		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule result-try");

		if (LintCommand.run(["--only", "result-try", path]) != 1)
			throw new Exception("result-try reported nothing on Result propagation switches");

		var findings = ResultTryLint.find(path, source, FormatTokenTools.code(path, source));
		if (findings.length != 7)
			throw new Exception('expected 7 result-try findings, got ${findings.length}: $findings');

		if (LintCommand.run(["--fix", "--only", "result-try", path]) != 0)
			throw new Exception("result-try --fix returned non-zero");

		var fixed = HostFiles.readText(path);
		var expected = [
			'function demo(cond:Bool, a:Result<Int, String>, b:Result<Int, String>):Result<Int, String> {',
			'\tfinal x = parse("42")?;',
			'\tfinal y = fetch("http://example.com")?;',
			'\tfinal braced = step(x, y)?;',
			'\tfinal qualified = decode<Int>(braced)?;',
			'\tfinal bin = (a + b)?;',
			'\tfinal coalesced = (a ?? b)?;',
			'\tfinal tern = (cond ? a : b)?;',
			'\treturn Ok(qualified + bin + coalesced + tern);',
			'}',
			''
		].join("\n");
		if (fixed != expected)
			throw new Exception('unexpected result-try fixed output:\n--- expected ---\n$expected\n--- got ---\n$fixed');

		// Idempotency.
		if (LintCommand.run(["--only", "result-try", path]) != 0)
			throw new Exception('result-try still flagged fixed file:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "result-try", path]) != 0)
			throw new Exception("second result-try --fix returned non-zero");
		if (HostFiles.readText(path) != fixed)
			throw new Exception('result-try --fix was not idempotent:\n${HostFiles.readText(path)}');

		// @lint:off suppression.
		var offPath = Paths.join([base, "ResultTryOff.hx"]);
		HostFiles.writeText(offPath, "// @lint:off result-try: keep explicit switch\n" + source);
		if (LintCommand.run(["--only", "result-try", offPath]) != 0)
			throw new Exception("result-try ignored @lint:off");

		// Safe skips: wrapped Err, extra statements, transformed Ok, guards, comments, mismatched var, default arm, #if.
		var skipPath = Paths.join([base, "ResultTrySkip.hx"]);
		var skipSource = [
			'function skips(expr:Result<Int, String>, other:String):Result<Int, String> {',
			'\tfinal wrapped = switch expr {',
			'\t\tcase Ok(v): v;',
			'\t\tcase Err(e): return Err(wrap(e));',
			'\t};',
			'\tfinal extraOk = switch expr {',
			'\t\tcase Ok(v):',
			'\t\t\tlog(v);',
			'\t\t\tv;',
			'\t\tcase Err(e): return Err(e);',
			'\t};',
			'\tfinal extraErr = switch expr {',
			'\t\tcase Ok(v): v;',
			'\t\tcase Err(e):',
			'\t\t\tlog(e);',
			'\t\t\treturn Err(e);',
			'\t};',
			'\tfinal transformed = switch expr {',
			'\t\tcase Ok(v): v + 1;',
			'\t\tcase Err(e): return Err(e);',
			'\t};',
			'\tfinal guarded = switch expr {',
			'\t\tcase Ok(v) if (v > 0): v;',
			'\t\tcase Err(e): return Err(e);',
			'\t};',
			'\tfinal commented = switch expr {',
			'\t\t// keep this explanation',
			'\t\tcase Ok(v): v;',
			'\t\tcase Err(e): return Err(e);',
			'\t};',
			'\tfinal mismatched = switch expr {',
			'\t\tcase Ok(v): v;',
			'\t\tcase Err(e): return Err(other);',
			'\t};',
			'\tfinal withDefault = switch expr {',
			'\t\tcase Ok(v): v;',
			'\t\tdefault: return Err(other);',
			'\t};',
			'\tfinal conditional = switch expr {',
			'\t\t#if hl',
			'\t\tcase Ok(v): v;',
			'\t\t#end',
			'\t\tcase Err(e): return Err(e);',
			'\t};',
			'\treturn Ok(wrapped + extraOk + extraErr + transformed + guarded + commented + mismatched + withDefault + conditional);',
			'}',
			''
		].join("\n");
		HostFiles.writeText(skipPath, skipSource);
		var skipFindings = ResultTryLint.find(skipPath, skipSource, FormatTokenTools.code(skipPath, skipSource));
		if (skipFindings.length != 0)
			throw new Exception('expected 0 findings on result-try safe-skip file, got $skipFindings');
		if (LintCommand.run(["--only", "result-try", skipPath]) != 0)
			throw new Exception("result-try flagged safe-skip file");
		if (LintCommand.run(["--fix", "--only", "result-try", skipPath]) != 0)
			throw new Exception("result-try --fix returned non-zero on safe-skip file");
		if (HostFiles.readText(skipPath) != skipSource)
			throw new Exception('result-try --fix modified safe-skip file:\n${HostFiles.readText(skipPath)}');
	}
}
