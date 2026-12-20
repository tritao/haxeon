import cli.lint.LintCommand;
import cli.lint.ResultTryLint;
import compiler.formatter.FormatToken.FormatTokenTools;
import haxe.Exception;
import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * Verifies the opt-in `result-try` lint rule and its `--fix` auto-migrator:
 * detection, exact rewritten source text (both `Ok`/`Err` and `Err`/`Ok` arm orders, optional parens and braced arm
 * bodies, parenthesizing binary/ternary subjects while keeping generic calls unparenthesized), idempotency, opt-in
 * isolation under default `haxeon lint`, `// @lint:off result-try`, and safe skipping of non-trivial arms, guards, and
 * comments.
 */
class LintResultTryMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-result-try-" + Std.random(0x7fffffff)]);
		FileSystem.createDirectory(base);
		try {
			testResultTry(base);
		} catch (e:haxe.Exception) {
			FileTree.remove(base);
			throw e;
		}
		FileTree.remove(base);
		Sys.println("PASS: result-try lint rule detects, auto-fixes idempotently, respects @lint:off, and skips unsafe cases");
	}

	static function testResultTry(base:String):Void {
		var path = Path.join([base, "ResultTry.hx"]);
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
		File.saveContent(path, source);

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

		var fixed = File.getContent(path);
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
		if (File.getContent(path) != fixed)
			throw new Exception('result-try --fix was not idempotent:\n${File.getContent(path)}');

		// @lint:off suppression.
		var offPath = Path.join([base, "ResultTryOff.hx"]);
		File.saveContent(offPath, "// @lint:off result-try: keep explicit switch\n" + source);
		if (LintCommand.run(["--only", "result-try", offPath]) != 0)
			throw new Exception("result-try ignored @lint:off");

		// Safe skips: wrapped Err, extra statements, transformed Ok, guards, comments, mismatched var, default arm, #if.
		var skipPath = Path.join([base, "ResultTrySkip.hx"]);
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
		File.saveContent(skipPath, skipSource);
		var skipFindings = ResultTryLint.find(skipPath, skipSource, FormatTokenTools.code(skipPath, skipSource));
		if (skipFindings.length != 0)
			throw new Exception('expected 0 findings on result-try safe-skip file, got $skipFindings');
		if (LintCommand.run(["--only", "result-try", skipPath]) != 0)
			throw new Exception("result-try flagged safe-skip file");
		if (LintCommand.run(["--fix", "--only", "result-try", skipPath]) != 0)
			throw new Exception("result-try --fix returned non-zero on safe-skip file");
		if (File.getContent(skipPath) != skipSource)
			throw new Exception('result-try --fix modified safe-skip file:\n${File.getContent(skipPath)}');
	}
}
