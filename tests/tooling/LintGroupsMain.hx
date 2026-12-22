import cli.lint.LintCommand;
import cli.lint.TypedLint;
import compiler.core.InternalError;
import compiler.core.UsageError;
import haxe.Exception;
import haxe.io.Path;
import portable.io.FileTree;
import project.PackageManifest;
import project.PackageManifest.LintManifest;
import sys.FileSystem;
import sys.io.File;

/**
 * Verifies lint rule groups (`default`, `style`, `correctness`, `all`), CLI flags (`--all`, comma-separated and
 * repeatable `--only`, `--exclude`), multi-rule `--fix` without edit overlaps, multiple typed correctness rules in a
 * single invocation, and `[lint]` configuration in `haxeon.toml` (including validation and CLI override precedence).
 */
class LintGroupsMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-groups-" + Std.random(0x7fffffff)]);
		FileSystem.createDirectory(base);
		try {
			testStyleGroupAndMultiRuleFix(base);
			testCorrectnessGroupAndAll(base);
			testRepeatableAndExcludeFlags(base);
			testManifestLintSection(base);
			testCatchExceptionOptInRule(base);
			testValidationErrors(base);
		} catch (e:haxe.Exception) {
			FileTree.remove(base);
			throw e;
		}
		FileTree.remove(base);
		Sys.println("PASS: lint groups, --all, --only, --exclude, multi-rule --fix, and [lint] manifest config work");
	}

	static function testStyleGroupAndMultiRuleFix(base:String):Void {
		var dir = Path.join([base, "style"]);
		FileSystem.createDirectory(dir);
		var path = Path.join([dir, "StyleSample.hx"]);
		var source = [
			'class Box {',
			'\tpublic var value:Int;',
			'\tpublic function new(value:Int) {',
			'\t\tthis.value = value;',
			'\t}',
			'}',
			'function check(x:Result<Box, String>, flag:Bool, @:escaping cb:() -> Void):Int {',
			'\tvar b = flag ? true : false;',
			'\tswitch (x) {',
			'\t\tcase Ok(item):',
			'\t\t\tvar created = new Box(item.value);',
			'\t\t\tif (b) return created.value;',
			'\t\tdefault:',
			'\t}',
			'\treturn 0;',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		// Default lint (without [lint] manifest) runs only the 5 universal stock-Haxe-safe syntax rules.
		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint should not report style-only rules without [lint] manifest");

		// `prefer-final` remains opt-in under `style`, not in `default`.
		var finalOnlyPath = Path.join([dir, "FinalOnly.hx"]);
		File.saveContent(finalOnlyPath, 'function f():Int {\n\tvar x = 1;\n\treturn x;\n}\n');
		if (LintCommand.run([finalOnlyPath]) != 0)
			throw new Exception("default lint should not report opt-in prefer-final");
		if (LintCommand.run(["--only", "style", finalOnlyPath]) != 1)
			throw new Exception("--only style did not report prefer-final");

		// `--only style` reports style rules.
		if (LintCommand.run(["--only", "style", path]) != 1)
			throw new Exception("--only style did not report style findings");

		// `--fix --only style` applies multiple overlapping/nested style fixes cleanly without crashing.
		if (LintCommand.run(["--fix", "--only", "style", path]) != 0)
			throw new Exception("--fix --only style returned non-zero");

		var fixed = File.getContent(path);
		if (fixed.indexOf("escaping cb") < 0)
			throw new Exception('expected escaping-metadata fix:\n$fixed');
		if (fixed.indexOf("final b = flag;") < 0)
			throw new Exception('expected prefer-final + redundant-boolean fix:\n$fixed');
		if (fixed.indexOf("if (x is Ok(item))") < 0)
			throw new Exception('expected single-arm-switch fix:\n$fixed');
		if (fixed.indexOf("new Box(") >= 0)
			throw new Exception('expected redundant-new fix inside rewritten switch:\n$fixed');
		if (fixed.indexOf("final created = Box(") < 0)
			throw new Exception('expected prefer-final + redundant-new fix:\n$fixed');

		// Idempotent after `--fix`.
		if (LintCommand.run(["--only", "style", path]) != 0)
			throw new Exception('--only style still reported findings after --fix:\n$fixed');
	}

	static function testCorrectnessGroupAndAll(base:String):Void {
		var projDir = Path.join([base, "correctness-proj"]);
		var srcDir = Path.join([projDir, "src"]);
		FileSystem.createDirectory(projDir);
		FileSystem.createDirectory(srcDir);
		File.saveContent(Path.join([projDir, "haxeon.toml"]), 'version = 1\nentry = "Main"\n');
		var mainPath = Path.join([srcDir, "Main.hx"]);
		File.saveContent(mainPath, [
			'class Main {',
			'\tstatic var sharedState:Array<Int> = [];',
			'\tstatic function helper():Void {',
			'\t\tvar x = 1;',
			'\t\t{',
			'\t\t\tvar x = 2;',
			'\t\t\tvar loose;',
			'\t\t\tthrow "boom";',
			'\t\t}',
			'\t}',
			'\tstatic function main():Void {',
			'\t\thelper();',
			'\t}',
			'}',
			''
		].join("\n"));

		var seenTyped:Array<String> = [];
		var recordTyped = (rule:String, files:Array<String>, fix:Bool) -> {
			seenTyped.push(rule);
			return TypedLint.run(rule, files, Sys.getCwd(), "stdlib", fix);
		};

		// `--only correctness` runs shadowed-local + all 5 typed correctness rules.
		var status = LintCommand.run(["--only", "correctness", mainPath], null, recordTyped);
		if (status != 1)
			throw new Exception("expected --only correctness to report findings");
		for (expected in [
			"unbound-local",
			"unreachable",
			"throw-non-exception",
			"integer-text",
			"missing-import"
		])
			if (seenTyped.indexOf(expected) < 0)
				throw new Exception('expected --only correctness to run typed rule "$expected", ran: $seenTyped');

		// `--all` runs default + style + correctness, NOT layering or shared-mutable-static.
		var allTyped:Array<String> = [];
		var mockTyped = (rule:String, files:Array<String>, fix:Bool) -> {
			allTyped.push(rule);
			return 0;
		};
		var cleanStaticPath = Path.join([srcDir, "OnlyStatic.hx"]);
		File.saveContent(cleanStaticPath, [
			'class OnlyStatic {',
			'\tstatic var cache:Array<Int> = [];',
			'}',
			''
		].join("\n"));
		if (LintCommand.run(["--all", cleanStaticPath], null, mockTyped) != 0)
			throw new Exception("--all should not run opt-in shared-mutable-static");
		if (allTyped.length != 5)
			throw new Exception('expected --all to invoke 5 typed rules, got ${allTyped.length}: $allTyped');
		if (LintCommand.run(["--only", "shared-mutable-static", cleanStaticPath], null, mockTyped) != 1)
			throw new Exception("--only shared-mutable-static should still run when explicitly requested");

		// `--all --exclude correctness` runs no typed rules at all.
		var afterExcludeTyped:Array<String> = [];
		LintCommand.run(["--all", "--exclude", "correctness", cleanStaticPath], null, (rule, files, fix) -> {
			afterExcludeTyped.push(rule);
			return 0;
		});
		if (afterExcludeTyped.length != 0)
			throw new Exception('--all --exclude correctness should run 0 typed rules, got: $afterExcludeTyped');
	}

	static function testRepeatableAndExcludeFlags(base:String):Void {
		var dir = Path.join([base, "flags"]);
		FileSystem.createDirectory(dir);
		var path = Path.join([dir, "Flags.hx"]);
		File.saveContent(path, [
			'class Foo {',
			'\tpublic function new() {}',
			'}',
			'function f(a:Bool):Foo {',
			'\tvar x = a ? true : false;',
			'\treturn new Foo();',
			'}',
			''
		].join("\n"));

		// Comma-separated `--only`.
		if (LintCommand.run(["--only", "prefer-final,redundant-new", path]) != 1)
			throw new Exception("comma-separated --only did not report findings");

		// Repeatable `--only`.
		if (LintCommand.run(["--only", "prefer-final", "--only", "redundant-new", path]) != 1)
			throw new Exception("repeatable --only did not report findings");

		// Comma-separated `--exclude` removes all triggered rules -> clean exit 0.
		if (LintCommand.run([
			"--only",
			"style",
			"--exclude",
			"prefer-final,redundant-new,redundant-boolean",
			path
		]) != 0)
			throw new Exception("comma-separated --exclude did not silence excluded rules");

		// Repeatable `--exclude`.
		if (LintCommand.run([
			"--only",
			"prefer-final,redundant-new",
			"--exclude",
			"prefer-final",
			"--exclude",
			"redundant-new",
			path
		]) != 0)
			throw new Exception("repeatable --exclude did not silence excluded rules");
	}

	static function testManifestLintSection(base:String):Void {
		// Backwards compatibility: manifest without [lint] has lint == null.
		var minimal = PackageManifest.parse("demo/haxeon.toml", 'version = 1\nentry = "Main"\n');
		if (minimal.lint != null)
			throw new Exception("expected null lint manifest when [lint] is absent");

		// Valid [lint] section parses into LintManifest.
		var parsed = PackageManifest.parse("demo/haxeon.toml", [
			'version = 1',
			'entry = "Main"',
			'[lint]',
			'preset = "all"',
			'enable = ["shared-mutable-static"]',
			'disable = ["integer-text", "prefer-final"]',
			''
		].join("\n"));
		if (parsed.lint == null)
			throw new Exception("expected non-null lint manifest");
		if (parsed.lint.preset != "all")
			throw new Exception('expected preset "all", got "${parsed.lint.preset}"');
		var resolved = parsed.lint.resolveRules();
		if (!resolved.exists("shared-mutable-static") || !resolved.exists("redundant-new"))
			throw new Exception("expected enabled and preset rules in resolved set");
		if (resolved.exists("integer-text") || resolved.exists("prefer-final"))
			throw new Exception("expected disabled rules removed from resolved set");

		// End-to-end: LintCommand loads `[lint]` from nearest `haxeon.toml` when CLI has no `--only`/`--all`.
		var projDir = Path.join([base, "manifest-proj"]);
		var srcDir = Path.join([projDir, "src"]);
		FileSystem.createDirectory(projDir);
		FileSystem.createDirectory(srcDir);
		File.saveContent(Path.join([projDir, "haxeon.toml"]), [
			'version = 1',
			'[lint]',
			'preset = "style"',
			'enable = ["shared-mutable-static"]',
			'disable = ["prefer-final"]',
			''
		].join("\n"));

		var preferFinalOnly = Path.join([srcDir, "PreferFinalOnly.hx"]);
		File.saveContent(preferFinalOnly, 'function f():Int {\n\tvar x = 1;\n\treturn x;\n}\n');
		// Disabled by manifest `[lint]` -> passes with plain `haxeon lint`.
		if (LintCommand.run([preferFinalOnly]) != 0)
			throw new Exception("manifest [lint] disable did not disable prefer-final");
		// CLI `--only` overrides manifest `disable`.
		if (LintCommand.run(["--only", "prefer-final", preferFinalOnly]) != 1)
			throw new Exception("CLI --only prefer-final did not override manifest disable");

		var staticAndNew = Path.join([srcDir, "StaticAndNew.hx"]);
		File.saveContent(staticAndNew, [
			'class A {',
			'\tstatic var s:Array<Int> = [];',
			'\tpublic function new() {}',
			'\tpublic static function make():A return new A();',
			'}',
			''
		].join("\n"));
		// Manifest enables `style` + `shared-mutable-static` -> reports both.
		if (LintCommand.run([staticAndNew]) != 1)
			throw new Exception("manifest [lint] did not enable style + shared-mutable-static");
		// CLI `--exclude` adds to manifest exclusions -> silences both -> exit 0.
		if (LintCommand.run(["--exclude", "shared-mutable-static,redundant-new", staticAndNew]) != 0)
			throw new Exception("CLI --exclude did not add to manifest [lint] exclusions");
	}

	static function testCatchExceptionOptInRule(base:String):Void {
		var dir = Path.join([base, "catch-exception"]);
		FileSystem.createDirectory(dir);
		var sample = Path.join([dir, "Sample.hx"]);
		File.saveContent(sample, [
			'function handle(work:() -> Void):String {',
			'\ttry {',
			'\t\twork();',
			'\t} catch (e:Dynamic) {',
			'\t\tif (e.message == "rethrow") throw e;',
			"\t\treturn Std.string(e) + '$e';",
			'\t}',
			'\ttry {',
			'\t\twork();',
			'\t} catch (_:Dynamic) {}',
			"\ttry work() catch ( err : Dynamic ) return '$err';",
			'\t// Already catches Exception -> sibling catch (d:Dynamic) must be skipped to avoid duplicate arms.',
			'\ttry {',
			'\t\twork();',
			'\t} catch (ex:Exception) {',
			'\t\treturn ex.message;',
			'\t} catch (d:Dynamic) {',
			'\t\treturn Std.string(d);',
			'\t}',
			'\t// Non-Dynamic catches stay untouched.',
			'\ttry {',
			'\t\twork();',
			'\t} catch (s:String) {',
			'\t\treturn s;',
			'\t} catch (e) {',
			'\t\treturn e.message;',
			'\t}',
			'\treturn "ok";',
			'}',
			''
		].join("\n"));

		// Opt-in: NOT enabled by default, `--only style`, or `--all`.
		var mockTyped = (_:String, _:Array<String>, _:Bool) -> 0;
		if (LintCommand.run([sample]) != 0)
			throw new Exception("default lint must not run opt-in catch-exception");
		if (LintCommand.run(["--only", "style", sample]) != 0)
			throw new Exception("--only style must not run opt-in catch-exception");
		if (LintCommand.run(["--all", sample], null, mockTyped) != 0)
			throw new Exception("--all must not run opt-in catch-exception");

		// Explicit `--only catch-exception` reports the 3 eligible `catch (*:Dynamic)` clauses.
		if (LintCommand.run(["--only", "catch-exception", sample]) != 1)
			throw new Exception("--only catch-exception did not report catch (e:Dynamic)");

		// `--fix --only catch-exception` rewrites eligible catches and skips the sibling-Exception catch.
		if (LintCommand.run(["--fix", "--only", "catch-exception", sample]) != 0)
			throw new Exception("--fix --only catch-exception returned non-zero");
		var fixed = File.getContent(sample);
		if (fixed.indexOf("catch (e:Exception)") < 0)
			throw new Exception('expected catch (e:Exception):\n$fixed');
		if (fixed.indexOf("catch (_:Exception)") < 0)
			throw new Exception('expected catch (_:Exception):\n$fixed');
		if (fixed.indexOf("catch ( err : Exception )") < 0 && fixed.indexOf("catch (err:Exception)") < 0)
			throw new Exception('expected whitespace-preserving or formatted catch (err:Exception):\n$fixed');
		if (fixed.indexOf("catch (d:Dynamic)") < 0)
			throw new Exception('expected sibling catch (d:Dynamic) after catch (ex:Exception) to be left alone:\n$fixed');
		if (fixed.indexOf("catch (s:String)") < 0)
			throw new Exception('expected catch (s:String) to remain untouched:\n$fixed');

		// Idempotent after `--fix`.
		if (LintCommand.run(["--only", "catch-exception", sample]) != 0)
			throw new Exception('--only catch-exception still reported findings after --fix:\n$fixed');

		// When a file shadows `Exception`, `--fix` qualifies the replacement as `std.Exception`.
		var shadowed = Path.join([dir, "Shadowed.hx"]);
		File.saveContent(shadowed, [
			'class Exception {}',
			'function run(work:() -> Void):Void {',
			'\ttry work() catch (e:Dynamic) {}',
			'}',
			''
		].join("\n"));
		if (LintCommand.run(["--fix", "--only", "catch-exception", shadowed]) != 0)
			throw new Exception("--fix --only catch-exception failed on shadowed Exception");
		var shadowedFixed = File.getContent(shadowed);
		if (shadowedFixed.indexOf("catch (e:std.Exception)") < 0)
			throw new Exception('expected std.Exception when Exception is shadowed:\n$shadowedFixed');
		if (LintCommand.run(["--only", "catch-exception", shadowed]) != 0)
			throw new Exception("expected idempotency on shadowed Exception file");

		// Respects `// @lint:off catch-exception`.
		var suppressed = Path.join([dir, "Suppressed.hx"]);
		File.saveContent(suppressed,
			'// @lint:off catch-exception\nfunction f():Void { try {} catch (e:Dynamic) {} }\n');
		if (LintCommand.run(["--only", "catch-exception", suppressed]) != 0)
			throw new Exception("expected @lint:off catch-exception to suppress rule");
	}

	static function testValidationErrors(base:String):Void {
		var path = Path.join([base, "Empty.hx"]);
		File.saveContent(path, "function ok():Void {}\n");

		expectUsageError(() -> LintCommand.run(["--all", "--only", "style", path]), "Cannot combine");
		expectUsageError(() -> LintCommand.run(["--only", "not-a-rule", path]), "Unknown lint rule");
		expectUsageError(() -> LintCommand.run(["--exclude", "not-a-rule", path]), "Unknown lint rule");
		expectUsageError(() -> PackageManifest.parse("demo/haxeon.toml", 'version = 1\n[lint]\npreset = "bogus"\n'),
			"lint.preset");
		expectUsageError(() -> PackageManifest.parse("demo/haxeon.toml", 'version = 1\n[lint]\nenable = ["bogus"]\n'),
			"lint.enable");
		expectUsageError(() -> PackageManifest.parse("demo/haxeon.toml", 'version = 1\n[lint]\ndisable = ["bogus"]\n'),
			"lint.disable");
		expectUsageError(() -> PackageManifest.parse("demo/haxeon.toml", 'version = 1\n[lint]\nextra = true\n'),
			"unknown setting");

		// Single unfixable rule with `--fix` still throws InternalError.
		var threw = false;
		try {
			LintCommand.run(["--fix", "--only", "shadowed-local", path]);
		} catch (e:InternalError) {
			threw = e.message.indexOf("has no fix") >= 0;
		}
		if (!threw)
			throw new Exception("expected --fix --only shadowed-local to throw InternalError");
	}

	static function expectUsageError(fn:() -> Void, expectedFragment:String):Void {
		try {
			fn();
		} catch (e:UsageError) {
			if (e.message.indexOf(expectedFragment) < 0)
				throw new Exception('expected UsageError containing "$expectedFragment", got: ${e.message}');
			return;
		}
		throw new Exception('expected UsageError containing "$expectedFragment", but call succeeded');
	}
}
