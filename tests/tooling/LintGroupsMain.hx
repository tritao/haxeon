import cli.CliHelp;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import compiler.driver.CompilerServerProtocol;
import lint.CatchCleanupDeferLint;
import lint.CatchStringLint;
import lint.LintCommand;
import lint.LintRegistry;
import lint.SilentCatchLint;
import lint.TypedLint;
import lint.UnwrapInTryLint;
import platform.HostFiles;
import project.PackageManifest;
import project.PackageManifest.LintManifest;
import runtime.SystemRandom;
import std.fs.FileTree;
import std.fs.Files;

/**
 * Verifies lint rule groups (`default`, `style`, `correctness`, `all`), CLI flags (`--all`, comma-separated and
 * repeatable `--only`, `--exclude`), multi-rule `--fix` without edit overlaps, multiple typed correctness rules in a
 * single invocation, and `[lint]` configuration in `haxeon.toml` (including validation and CLI override precedence).
 */
class LintGroupsMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-groups-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		try {
			testStyleGroupAndMultiRuleFix(base);
			testCorrectnessGroupAndAll(base);
			testRepeatableAndExcludeFlags(base);
			testManifestLintSection(base);
			testCatchExceptionOptInRule(base);
			testCatchStringOptInRule(base);
			testUnwrapInTryOptInRule(base);
			testSilentCatchOptInRule(base);
			testCatchCleanupDeferOptInRule(base);
			testRuleRegistryAndCliHelpSync(base);
			testValidationErrors(base);
		} catch (e:Exception) {
			FileTree.removeAll(base).unwrap();
			throw e;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: lint groups, --all, --only, --exclude, multi-rule --fix, and [lint] manifest config work");
	}

	static function testStyleGroupAndMultiRuleFix(base:String):Void {
		var dir = Paths.join([base, "style"]);
		HostFiles.createDirectory(dir);
		var path = Paths.join([dir, "StyleSample.hx"]);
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
		HostFiles.writeText(path, source);

		// Default lint (without [lint] manifest) runs only the 5 universal stock-Haxe-safe syntax rules.
		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint should not report style-only rules without [lint] manifest");

		// `prefer-final` remains opt-in under `style`, not in `default`.
		var finalOnlyPath = Paths.join([dir, "FinalOnly.hx"]);
		HostFiles.writeText(finalOnlyPath, 'function f():Int {\n\tvar x = 1;\n\treturn x;\n}\n');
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

		var fixed = HostFiles.readText(path);
		if (!fixed.contains("escaping cb"))
			throw new Exception('expected escaping-metadata fix:\n$fixed');
		if (!fixed.contains("final b = flag;"))
			throw new Exception('expected prefer-final + redundant-boolean fix:\n$fixed');
		if (!fixed.contains("if (x is Ok(item))"))
			throw new Exception('expected single-arm-switch fix:\n$fixed');
		if (fixed.contains("new Box("))
			throw new Exception('expected redundant-new fix inside rewritten switch:\n$fixed');
		if (!fixed.contains("final created = Box("))
			throw new Exception('expected prefer-final + redundant-new fix:\n$fixed');

		// Idempotent after `--fix`.
		if (LintCommand.run(["--only", "style", path]) != 0)
			throw new Exception('--only style still reported findings after --fix:\n$fixed');
	}

	static function testCorrectnessGroupAndAll(base:String):Void {
		var projDir = Paths.join([base, "correctness-proj"]);
		var srcDir = Paths.join([projDir, "src"]);
		HostFiles.createDirectory(projDir);
		HostFiles.createDirectory(srcDir);
		HostFiles.writeText(Paths.join([projDir, "haxeon.toml"]), 'version = 1\nentry = "Main"\n');
		var mainPath = Paths.join([srcDir, "Main.hx"]);
		HostFiles.writeText(mainPath, [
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
			return TypedLint.run(rule, files, Files.workingDirectory().toString(), "stdlib", fix);
		};

		// `--only correctness` runs shadowed-local + all 4 typed correctness rules.
		var status = LintCommand.run(["--only", "correctness", mainPath], null, recordTyped);
		if (status != 1)
			throw new Exception("expected --only correctness to report findings");
		for (expected in [
			"unbound-local",
			"unreachable",
			"throw-non-exception",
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
		var cleanStaticPath = Paths.join([srcDir, "OnlyStatic.hx"]);
		HostFiles.writeText(cleanStaticPath, [
			'class OnlyStatic {',
			'\tstatic var cache:Array<Int> = [];',
			'}',
			''
		].join("\n"));
		if (LintCommand.run(["--all", cleanStaticPath], null, mockTyped) != 0)
			throw new Exception("--all should not run opt-in shared-mutable-static");
		if (allTyped.length != 4)
			throw new Exception('expected --all to invoke 4 typed rules, got ${allTyped.length}: $allTyped');
		if (LintCommand.run(["--only", "shared-mutable-static", cleanStaticPath]) != 1)
			throw new Exception("--only shared-mutable-static should still run when explicitly requested");
		allTyped = [];
		LintCommand.run(["--only", "shared-mutable-static", cleanStaticPath], null, mockTyped);
		if (allTyped.join(",") != "shared-mutable-static")
			throw new Exception('--only shared-mutable-static should invoke typed rule when available, got: $allTyped');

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
		var dir = Paths.join([base, "flags"]);
		HostFiles.createDirectory(dir);
		var path = Paths.join([dir, "Flags.hx"]);
		HostFiles.writeText(path, [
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
			'disable = ["throw-non-exception", "prefer-final"]',
			''
		].join("\n"));
		if (parsed.lint == null)
			throw new Exception("expected non-null lint manifest");
		if (parsed.lint.preset != "all")
			throw new Exception('expected preset "all", got "${parsed.lint.preset}"');
		var resolved = parsed.lint.resolveRules();
		if (!resolved.exists("shared-mutable-static") || !resolved.exists("redundant-new"))
			throw new Exception("expected enabled and preset rules in resolved set");
		if (resolved.exists("throw-non-exception") || resolved.exists("prefer-final"))
			throw new Exception("expected disabled rules removed from resolved set");

		// End-to-end: LintCommand loads `[lint]` from nearest `haxeon.toml` when CLI has no `--only`/`--all`.
		var projDir = Paths.join([base, "manifest-proj"]);
		var srcDir = Paths.join([projDir, "src"]);
		HostFiles.createDirectory(projDir);
		HostFiles.createDirectory(srcDir);
		HostFiles.writeText(Paths.join([projDir, "haxeon.toml"]), [
			'version = 1',
			'[lint]',
			'preset = "style"',
			'enable = ["shared-mutable-static"]',
			'disable = ["prefer-final"]',
			''
		].join("\n"));

		var preferFinalOnly = Paths.join([srcDir, "PreferFinalOnly.hx"]);
		HostFiles.writeText(preferFinalOnly, 'function f():Int {\n\tvar x = 1;\n\treturn x;\n}\n');
		// Disabled by manifest `[lint]` -> passes with plain `haxeon lint`.
		if (LintCommand.run([preferFinalOnly]) != 0)
			throw new Exception("manifest [lint] disable did not disable prefer-final");
		// CLI `--only` overrides manifest `disable`.
		if (LintCommand.run(["--only", "prefer-final", preferFinalOnly]) != 1)
			throw new Exception("CLI --only prefer-final did not override manifest disable");

		var staticAndNew = Paths.join([srcDir, "StaticAndNew.hx"]);
		HostFiles.writeText(staticAndNew, [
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
		var dir = Paths.join([base, "catch-exception"]);
		HostFiles.createDirectory(dir);
		var sample = Paths.join([dir, "Sample.hx"]);
		HostFiles.writeText(sample, [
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
		var fixed = HostFiles.readText(sample);
		if (!fixed.contains("catch (e:Exception)"))
			throw new Exception('expected catch (e:Exception):\n$fixed');
		if (!fixed.contains("catch (_:Exception)"))
			throw new Exception('expected catch (_:Exception):\n$fixed');
		if (!fixed.contains("catch ( err : Exception )") && !fixed.contains("catch (err:Exception)"))
			throw new Exception('expected whitespace-preserving or formatted catch (err:Exception):\n$fixed');
		if (!fixed.contains("catch (d:Dynamic)"))
			throw new Exception('expected sibling catch (d:Dynamic) after catch (ex:Exception) to be left alone:\n$fixed');
		if (!fixed.contains("catch (s:String)"))
			throw new Exception('expected catch (s:String) to remain untouched:\n$fixed');

		// Idempotent after `--fix`.
		if (LintCommand.run(["--only", "catch-exception", sample]) != 0)
			throw new Exception('--only catch-exception still reported findings after --fix:\n$fixed');

		// When a file shadows `Exception`, `--fix` qualifies the replacement as `std.Exception`.
		var shadowed = Paths.join([dir, "Shadowed.hx"]);
		HostFiles.writeText(shadowed, [
			'class Exception {}',
			'function run(work:() -> Void):Void {',
			'\ttry work() catch (e:Dynamic) {}',
			'}',
			''
		].join("\n"));
		if (LintCommand.run(["--fix", "--only", "catch-exception", shadowed]) != 0)
			throw new Exception("--fix --only catch-exception failed on shadowed Exception");
		var shadowedFixed = HostFiles.readText(shadowed);
		if (!shadowedFixed.contains("catch (e:std.Exception)"))
			throw new Exception('expected std.Exception when Exception is shadowed:\n$shadowedFixed');
		if (LintCommand.run(["--only", "catch-exception", shadowed]) != 0)
			throw new Exception("expected idempotency on shadowed Exception file");

		// Respects `// @lint:off catch-exception`.
		var suppressed = Paths.join([dir, "Suppressed.hx"]);
		HostFiles.writeText(suppressed,
			'// @lint:off catch-exception\nfunction f():Void { try {} catch (e:Dynamic) {} }\n');
		if (LintCommand.run(["--only", "catch-exception", suppressed]) != 0)
			throw new Exception("expected @lint:off catch-exception to suppress rule");
	}

	static function testCatchStringOptInRule(base:String):Void {
		var dir = Paths.join([base, "catch-string"]);
		HostFiles.createDirectory(dir);
		var sample = Paths.join([dir, "Sample.hx"]);
		HostFiles.writeText(sample, [
			'function report(code:String, msg:String):Void {}',
			'function named(err:String):Void {}',
			'function handle(work:() -> Void, obj:{err:String}):Bool {',
			'\ttry {',
			'\t\twork();',
			'\t} catch (_:String) {}',
			'\ttry work() catch (err:String) report("cycle", err);',
			'\ttry work() catch (err:String) return err.indexOf("boom") >= 0;',
			'\ttry {',
			'\t\twork();',
			'\t} catch (err:String) {',
			'\t\tfinal copy = obj.err;',
			'\t\tfinal record = {err: copy};',
			'\t\tnamed(err: copy);',
			"\t\treport('bad: $err / ${err}', record.err);",
			'\t\tif (err.length > 10) throw err;',
			'\t}',
			'\treturn false;',
			'}',
			''
		].join("\n"));

		// Opt-in: NOT enabled by default, `--only style`, or `--all`.
		var mockTyped = (_:String, _:Array<String>, _:Bool) -> 0;
		if (LintCommand.run([sample]) != 0)
			throw new Exception("default lint must not run opt-in catch-string");
		if (LintCommand.run(["--only", "style", sample]) != 0)
			throw new Exception("--only style must not run opt-in catch-string");
		if (LintCommand.run(["--all", sample], null, mockTyped) != 0)
			throw new Exception("--all must not run opt-in catch-string");

		// Explicit `--only catch-string` reports all 4 catches.
		if (LintCommand.run(["--only", "catch-string", sample]) != 1)
			throw new Exception("--only catch-string did not report catch (*:String)");

		// `--fix --only catch-string` safely rewrites header + simple body references.
		if (LintCommand.run(["--fix", "--only", "catch-string", sample]) != 0)
			throw new Exception("--fix --only catch-string returned non-zero on safe file");
		var fixed = HostFiles.readText(sample);
		if (!fixed.contains("catch (_:Exception)"))
			throw new Exception('expected catch (_:Exception):\n$fixed');
		if (!fixed.contains('catch (err:Exception) report("cycle", err.message);'))
			throw new Exception('expected report(..., err.message):\n$fixed');
		if (!fixed.contains('catch (err:Exception) return err.message.indexOf("boom") >= 0;'))
			throw new Exception('expected err.message.indexOf(...):\n$fixed');
		if (!fixed.contains("final copy = obj.err;"))
			throw new Exception('expected obj.err property access untouched:\n$fixed');
		if (!fixed.contains("final record = {err: copy};"))
			throw new Exception('expected object literal key untouched:\n$fixed');
		if (!fixed.contains("named(err: copy);"))
			throw new Exception('expected named argument untouched:\n$fixed');
		if (!fixed.contains("'bad: ${err.message} / ${err.message}'"))
			throw new Exception("expected interpolated $err / ${err} rewritten to ${err.message}:\n" + fixed);
		if (!fixed.contains("if (err.message.length > 10) throw err;"))
			throw new Exception('expected err.message.length and bare throw err preserved:\n$fixed');

		// Idempotent after `--fix`.
		if (LintCommand.run(["--only", "catch-string", sample]) != 0)
			throw new Exception('--only catch-string still reported findings after --fix:\n$fixed');

		// Unsafe cases: sibling Exception catch, reassignment, and shadowing are reported but NOT corrupted by `--fix`.
		var unsafePath = Paths.join([dir, "Unsafe.hx"]);
		var unsafeSource = [
			'function tricky(work:() -> Void):String {',
			'\ttry {',
			'\t\twork();',
			'\t} catch (e:Exception) {',
			'\t\treturn e.message;',
			'\t} catch (s:String) {',
			'\t\treturn s;',
			'\t}',
			'\ttry {',
			'\t\twork();',
			'\t} catch (err:String) {',
			'\t\terr = "mutated";',
			'\t\treturn err;',
			'\t}',
			'\ttry {',
			'\t\twork();',
			'\t} catch (msg:String) {',
			'\t\tvar msg = "shadowed";',
			'\t\treturn msg;',
			'\t}',
			'\treturn "";',
			'}',
			''
		].join("\n");
		HostFiles.writeText(unsafePath, unsafeSource);
		if (LintCommand.run(["--fix", "--only", "catch-string", unsafePath]) != 1)
			throw new Exception("--fix --only catch-string should return 1 when unsafe catches remain");
		if (HostFiles.readText(unsafePath) != unsafeSource)
			throw new Exception("unsafe catch-string cases must not be modified by --fix");

		// Shadowed `Exception` uses `std.Exception`.
		var shadowed = Paths.join([dir, "Shadowed.hx"]);
		HostFiles.writeText(shadowed,
			'class Exception {}\nfunction f(w:() -> Void):Void { try w() catch (_:String) {} }\n');
		if (LintCommand.run(["--fix", "--only", "catch-string", shadowed]) != 0)
			throw new Exception("--fix --only catch-string failed on shadowed Exception");
		if (!HostFiles.readText(shadowed).contains("catch (_:std.Exception)"))
			throw new Exception("expected std.Exception when Exception is shadowed");

		// `compat = ["haxe"]` project is exempt from `catch-string`.
		var compatDir = Paths.join([dir, "compat-proj"]);
		var compatSrc = Paths.join([compatDir, "src"]);
		HostFiles.createDirectory(compatDir);
		HostFiles.createDirectory(compatSrc);
		HostFiles.writeText(Paths.join([compatDir, "haxeon.toml"]), 'version = 1\ncompat = ["haxe"]\n');
		var compatFile = Paths.join([compatSrc, "Legacy.hx"]);
		HostFiles.writeText(compatFile, 'function f(w:() -> Void):Void { try w() catch (s:String) {} }\n');
		if (LintCommand.run(["--only", "catch-string", compatFile]) != 0)
			throw new Exception('expected compat = ["haxe"] project to be exempt from catch-string');

		// Respects `// @lint:off catch-string`.
		var suppressed = Paths.join([dir, "Suppressed.hx"]);
		HostFiles.writeText(suppressed,
			'// @lint:off catch-string\nfunction f(w:() -> Void):Void { try w() catch (s:String) {} }\n');
		if (LintCommand.run(["--only", "catch-string", suppressed]) != 0)
			throw new Exception("expected @lint:off catch-string to suppress rule");
	}

	static function testUnwrapInTryOptInRule(base:String):Void {
		var dir = Paths.join([base, "unwrap-in-try"]);
		HostFiles.createDirectory(dir);
		var sample = Paths.join([dir, "Sample.hx"]);
		var source = [
			'function bad(r:Result<Int, String>):Int {',
			'\ttry {',
			'\t\treturn r.unwrap();',
			'\t} catch (_:Exception) {',
			'\t\treturn 0;',
			'\t}',
			'}',
			'function badExpr(r:Result<Int, String>):Int {',
			'\treturn try r.unwrap() catch (_:Exception) 0;',
			'}',
			'function okCases(r:Result<Int, String>):Result<Int, String> {',
			'\t// Result propagation `try expr` (no catch) is NOT a try/catch.',
			'\tfinal v = try r;',
			'\t// Nested closure inside try is not caught by the outer try.',
			'\ttry {',
			'\t\tfinal lazy = () -> r.unwrap();',
			'\t\tfunction named() return r.unwrap();',
			'\t} catch (_:Exception) {',
			'\t\t// Unwrap inside catch handler (not inside try) is not flagged.',
			'\t\tfinal fallback = r.unwrap();',
			'\t}',
			'\t// Unwrap inside manual cleanup-and-rethrow try (rethrows caught e untouched) is not flagged.',
			'\ttry {',
			'\t\tfinal used = r.unwrap();',
			'\t} catch (e:Exception) {',
			'\t\tthrow e;',
			'\t}',
			'\treturn Ok(v);',
			'}',
			''
		].join("\n");
		HostFiles.writeText(sample, source);

		// Opt-in: NOT enabled by default, `--only style`, or `--all`.
		var mockTyped = (_:String, _:Array<String>, _:Bool) -> 0;
		if (LintCommand.run([sample]) != 0)
			throw new Exception("default lint must not run opt-in unwrap-in-try");
		if (LintCommand.run(["--only", "style", sample]) != 0)
			throw new Exception("--only style must not run opt-in unwrap-in-try");
		if (LintCommand.run(["--all", sample], null, mockTyped) != 0)
			throw new Exception("--all must not run opt-in unwrap-in-try");

		var findings = UnwrapInTryLint.find(sample, source);
		if (findings.length != 2)
			throw new Exception('expected exactly 2 unwrap-in-try findings, got ${findings.length}');
		if (LintCommand.run(["--only", "unwrap-in-try", sample]) != 1)
			throw new Exception("--only unwrap-in-try did not report findings");

		// Clean file with only safe patterns passes.
		var clean = Paths.join([dir, "Clean.hx"]);
		HostFiles.writeText(clean, [
			'function ok(r:Result<Int, String>):Result<Int, String> {',
			'\tvar v = try r;',
			'\ttry {',
			'\t\tvar cb = () -> r.unwrap();',
			'\t} catch (_:Exception) {}',
			'\t// Unwrap inside manual cleanup-and-rethrow try (rethrows caught e untouched) is not flagged.',
			'\ttry {',
			'\t\tfinal used = r.unwrap();',
			'\t} catch (e:Exception) {',
			'\t\tthrow e;',
			'\t}',
			'\treturn Ok(v);',
			'}',
			''
		].join("\n"));
		if (LintCommand.run(["--only", "unwrap-in-try", clean]) != 0)
			throw new Exception("expected clean file to pass unwrap-in-try");

		// Respects `// @lint:off unwrap-in-try`.
		var suppressed = Paths.join([dir, "Suppressed.hx"]);
		HostFiles.writeText(suppressed,
			'// @lint:off unwrap-in-try\nfunction f(r:Result<Int, String>):Int { try return r.unwrap() catch (_:Exception) return 0; }\n');
		if (LintCommand.run(["--only", "unwrap-in-try", suppressed]) != 0)
			throw new Exception("expected @lint:off unwrap-in-try to suppress rule");

		expectUnfixable("unwrap-in-try", clean);
	}

	static function testSilentCatchOptInRule(base:String):Void {
		var dir = Paths.join([base, "silent-catch"]);
		HostFiles.createDirectory(dir);
		var sample = Paths.join([dir, "Sample.hx"]);
		var source = [
			'function makeObj():Dynamic return { a: 1 };',
			'function f(work:() -> Void, h:{close:() -> Void, dispose:() -> Void, cancel:() -> Void, stop:() -> Void}):Void {',
			'\t// Flagged: real silent swallow.',
			'\ttry {',
			'\t\twork();',
			'\t} catch (_:Exception) {}',
			'\t// Flagged: multiple statements in try, not a single cleanup call.',
			'\ttry {',
			'\t\twork();',
			'\t\th.close();',
			'\t} catch (e:Exception) {}',
			'\t// Excluded: single cleanup calls.',
			'\ttry h.close() catch (_:Exception) {}',
			'\ttry { h.dispose(); } catch (_:Exception) {}',
			'\ttry h.cancel() catch (_:Exception) {}',
			'\ttry h.stop() catch (_:Exception) {}',
			'\ttry h?.close() catch (_:Exception) {}',
			'\t// Excluded: explanatory comments.',
			'\ttry {',
			'\t\twork();',
			'\t} catch (_:Exception) {',
			'\t\t// Best-effort probe on unsupported platform.',
			'\t}',
			'\ttry work() catch (_:Exception) { /* intentionally ignored */ }',
			'\t// Excluded: non-empty catch handler.',
			'\ttry {',
			'\t\twork();',
			'\t} catch (e:Exception) {',
			'\t\tthrow e;',
			'\t}',
			'\t// Excluded: expression-position empty object literal.',
			'\tfinal obj = try makeObj() catch (_:Exception) ({});',
			'}',
			''
		].join("\n");
		HostFiles.writeText(sample, source);

		// Opt-in: NOT enabled by default, `--only style`, or `--all`.
		var mockTyped = (_:String, _:Array<String>, _:Bool) -> 0;
		if (LintCommand.run([sample]) != 0)
			throw new Exception("default lint must not run opt-in silent-catch");
		if (LintCommand.run(["--only", "style", sample]) != 0)
			throw new Exception("--only style must not run opt-in silent-catch");
		if (LintCommand.run(["--all", sample], null, mockTyped) != 0)
			throw new Exception("--all must not run opt-in silent-catch");

		var findings = SilentCatchLint.find(sample, source);
		if (findings.length != 2)
			throw new Exception('expected exactly 2 silent-catch findings, got ${findings.length}');
		if (LintCommand.run(["--only", "silent-catch", sample]) != 1)
			throw new Exception("--only silent-catch did not report findings");

		// Respects `// @lint:off silent-catch`.
		var suppressed = Paths.join([dir, "Suppressed.hx"]);
		HostFiles.writeText(suppressed,
			'// @lint:off silent-catch\nfunction f(w:() -> Void):Void { try w() catch (_:Exception) {} }\n');
		if (LintCommand.run(["--only", "silent-catch", suppressed]) != 0)
			throw new Exception("expected @lint:off silent-catch to suppress rule");

		expectUnfixable("silent-catch", suppressed);
	}

	static function testCatchCleanupDeferOptInRule(base:String):Void {
		var dir = Paths.join([base, "catch-cleanup-defer"]);
		HostFiles.createDirectory(dir);
		var sample = Paths.join([dir, "Sample.hx"]);
		var source = [
			'function patterns(work:() -> Int, h:{close:() -> Void}, lock:{release:() -> Void}, a:{dispose:() -> Void}, b:{dispose:() -> Void}):Int {',
			'\t// Pattern A: duplicated cleanup immediately after try/catch.',
			'\ttry {',
			'\t\twork();',
			'\t} catch (e:Exception) {',
			'\t\th.close();',
			'\t\tthrow e;',
			'\t}',
			'\th.close();',
			'\t// Pattern B1: duplicated cleanup right before return inside try.',
			'\tfinal x = (() -> {',
			'\t\ttry {',
			'\t\t\tfinal result = work();',
			'\t\t\tlock.release();',
			'\t\t\treturn result;',
			'\t\t} catch (err:Exception) {',
			'\t\t\tlock.release();',
			'\t\t\tthrow err;',
			'\t\t}',
			'\t})();',
			'\t// Pattern B2: duplicated multi-statement cleanup at end of try.',
			'\ttry {',
			'\t\twork();',
			'\t\ta.dispose();',
			'\t\tb.dispose();',
			'\t} catch (err:Exception) {',
			'\t\ta.dispose();',
			'\t\tb.dispose();',
			'\t\tthrow err;',
			'\t}',
			'\t// NOT flagged: error-only rollback (resource returned on success, NOT closed on success).',
			'\tfinal kept = (() -> {',
			'\t\tfinal res = h;',
			'\t\ttry {',
			'\t\t\twork();',
			'\t\t\treturn res;',
			'\t\t} catch (err:Exception) {',
			'\t\t\tres.close();',
			'\t\t\tthrow err;',
			'\t\t}',
			'\t})();',
			'\t// NOT flagged: catch inspects e before rethrowing.',
			'\ttry {',
			'\t\twork();',
			'\t} catch (err:Exception) {',
			'\t\tfinal msg = err.message;',
			'\t\th.close();',
			'\t\tthrow err;',
			'\t}',
			'\th.close();',
			'\t// NOT flagged: early return skips post-try cleanup.',
			'\ttry {',
			'\t\tif (x == 0) return 0;',
			'\t\twork();',
			'\t} catch (err:Exception) {',
			'\t\th.close();',
			'\t\tthrow err;',
			'\t}',
			'\th.close();',
			'\treturn x;',
			'}',
			''
		].join("\n");
		HostFiles.writeText(sample, source);

		// Opt-in: NOT enabled by default, `--only style`, or `--all`.
		var mockTyped = (_:String, _:Array<String>, _:Bool) -> 0;
		if (LintCommand.run([sample]) != 0)
			throw new Exception("default lint must not run opt-in catch-cleanup-defer");
		if (LintCommand.run(["--only", "style", sample]) != 0)
			throw new Exception("--only style must not run opt-in catch-cleanup-defer");
		if (LintCommand.run(["--all", sample], null, mockTyped) != 0)
			throw new Exception("--all must not run opt-in catch-cleanup-defer");

		var findings = CatchCleanupDeferLint.find(sample, source);
		if (findings.length != 3)
			throw new Exception('expected exactly 3 catch-cleanup-defer findings, got ${findings.length}');
		if (LintCommand.run(["--only", "catch-cleanup-defer", sample]) != 1)
			throw new Exception("--only catch-cleanup-defer did not report findings");

		// Respects `// @lint:off catch-cleanup-defer`.
		var suppressed = Paths.join([dir, "Suppressed.hx"]);
		HostFiles.writeText(suppressed, [
			'// @lint:off catch-cleanup-defer',
			'function f(w:() -> Void, h:{close:() -> Void}):Void {',
			'\ttry { w(); } catch (e:Exception) { h.close(); throw e; }',
			'\th.close();',
			'}',
			''
		].join("\n"));
		if (LintCommand.run(["--only", "catch-cleanup-defer", suppressed]) != 0)
			throw new Exception("expected @lint:off catch-cleanup-defer to suppress rule");

		expectUnfixable("catch-cleanup-defer", suppressed);
	}

	static function expectUnfixable(rule:String, path:String):Void {
		var threw = false;
		try {
			LintCommand.run(["--fix", "--only", rule, path]);
		} catch (e:InternalError) {
			threw = e.message.contains("has no fix");
		}
		if (!threw)
			throw new Exception('expected --fix --only $rule to throw InternalError');
	}

	static function testRuleRegistryAndCliHelpSync(base:String):Void {
		var emptyPath = Paths.join([base, "SyncEmpty.hx"]);
		HostFiles.writeText(emptyPath, "function ok():Void {}\n");

		// Partition check: FILE_RULES must equal the disjoint union of DEFAULT, STYLE, CORRECTNESS, and OPT_IN.
		var grouped:Map<String, String> = [];
		function addGroup(name:String, rules:Array<String>):Void {
			for (rule in rules) {
				if (grouped.exists(rule))
					throw new Exception('rule "$rule" appears in both ${grouped.get(rule)} and $name');
				grouped.set(rule, name);
				if (LintManifest.FILE_RULES.indexOf(rule) < 0)
					throw new Exception('rule "$rule" in $name is missing from LintManifest.FILE_RULES');
			}
		}
		addGroup("default", LintManifest.DEFAULT_RULES);
		addGroup("style", LintManifest.STYLE_RULES);
		addGroup("correctness", LintManifest.CORRECTNESS_RULES);
		addGroup("opt-in", LintManifest.OPT_IN_RULES);
		for (rule in LintManifest.FILE_RULES)
			if (!grouped.exists(rule))
				throw new Exception('rule "$rule" in LintManifest.FILE_RULES is missing from rule group arrays');

		// Registry check: `LintRegistry` implements each rule of FILE_RULES, once in each of its lists, with the fix FIXABLE_RULES says.
		var registered:Map<String, Bool> = [], typed:Map<String, Bool> = [], steps:Map<Int, String> = [];
		for (rule in LintRegistry.RULES) {
			if (registered.exists(rule.name))
				throw new Exception('rule "${rule.name}" is registered twice');
			registered.set(rule.name, rule.guidance == null);
			var fix = rule.fix;
			if (fix != null) {
				if (steps.exists(fix.step))
					throw new Exception('rules "${rule.name}" and "${steps.get(fix.step)}" have one step in the order of fixes');
				steps.set(fix.step, rule.name);
			}
			// `import-order` alone is fixed without a step, after every other rule.
			if ((fix != null || rule.name == "import-order") != (rule.guidance == null))
				throw new Exception('rule "${rule.name}" must have either a fix or guidance');
		}
		for (rule in LintRegistry.TYPED) {
			if (typed.exists(rule.name))
				throw new Exception('typed rule "${rule.name}" is registered twice');
			typed.set(rule.name, rule.guidance == null);
		}
		for (rule in LintManifest.FILE_RULES) {
			if (!registered.exists(rule) && !typed.exists(rule))
				throw new Exception('rule "$rule" in LintManifest.FILE_RULES is not in LintRegistry');
			var fixable = registered.get(rule) == true || typed.get(rule) == true;
			if (fixable != (LintManifest.FIXABLE_RULES.indexOf(rule) >= 0))
				throw new Exception('LintRegistry and LintManifest.FIXABLE_RULES disagree about rule "$rule"');
		}
		for (rules in [registered, typed])
			for (rule in rules.keys())
				if (LintManifest.FILE_RULES.indexOf(rule) < 0)
					throw new Exception('rule "$rule" in LintRegistry is missing from LintManifest.FILE_RULES');

		// Fixability check: every rule in FILE_RULES must agree between LintManifest.FIXABLE_RULES and LintCommand --fix.
		var mockTyped = (_:String, _:Array<String>, _:Bool) -> 0;
		for (rule in LintManifest.FIXABLE_RULES)
			if (LintManifest.FILE_RULES.indexOf(rule) < 0)
				throw new Exception('rule "$rule" in LintManifest.FIXABLE_RULES is missing from LintManifest.FILE_RULES');
		for (rule in LintManifest.FILE_RULES) {
			var expectedFixable = LintManifest.FIXABLE_RULES.indexOf(rule) >= 0;
			if (expectedFixable) {
				if (LintCommand.run(["--fix", "--only", rule, emptyPath], null, mockTyped) != 0)
					throw new Exception('expected fixable rule "$rule" to succeed on empty file with --fix');
			} else {
				expectUnfixable(rule, emptyPath);
			}
		}

		// CliHelp check: `CliHelp.command("lint")` must document every rule, --fix capability, and --no-server rule.
		var lintHelp = CliHelp.command("lint");
		if (lintHelp == null)
			throw new Exception('CliHelp.command("lint") returned null');
		var fixStart = lintHelp.utf8Bytes().indexOf("  --fix ");
		var allStart = lintHelp.utf8Bytes().indexOf("  --all ");
		var onlyStart = lintHelp.utf8Bytes().indexOf("  --only ");
		var excludeStart = lintHelp.utf8Bytes().indexOf("  --exclude ");
		var noServerStart = lintHelp.utf8Bytes().indexOf("  --no-server ");
		var manifestStart = lintHelp.utf8Bytes().indexOf("  --manifest ");
		var fixSection = lintHelp.utf8Bytes().slice(fixStart, allStart);
		var onlySection = lintHelp.utf8Bytes().slice(onlyStart, excludeStart);
		var noServerSection = lintHelp.utf8Bytes().slice(noServerStart, manifestStart);
		for (rule in LintManifest.FILE_RULES.concat(LintManifest.WORKSPACE_RULES))
			if (!onlySection.contains(rule))
				throw new Exception('CliHelp lint --only is missing rule "$rule"');
		for (rule in LintManifest.FIXABLE_RULES)
			if (!fixSection.contains(rule))
				throw new Exception('CliHelp lint --fix is missing fixable rule "$rule"');
		for (rule in CompilerServerProtocol.LINT_RULES)
			if (!noServerSection.contains(rule))
				throw new Exception('CliHelp lint --no-server is missing server rule "$rule"');
	}

	static function testValidationErrors(base:String):Void {
		var path = Paths.join([base, "Empty.hx"]);
		HostFiles.writeText(path, "function ok():Void {}\n");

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
			LintCommand.run(["--fix", "--only", "class-view", path]);
		} catch (e:InternalError) {
			threw = e.message.contains("has no fix");
		}
		if (!threw)
			throw new Exception("expected --fix --only class-view to throw InternalError");
	}

	static function expectUsageError(fn:() -> Void, expectedFragment:String):Void {
		try {
			fn();
		} catch (e:UsageError) {
			if (!e.message.contains(expectedFragment))
				throw new Exception('expected UsageError containing "$expectedFragment", got: ${e.message}');
			return;
		}
		throw new Exception('expected UsageError containing "$expectedFragment", but call succeeded');
	}
}
