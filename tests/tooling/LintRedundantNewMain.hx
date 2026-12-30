import compiler.Frontend;
import compiler.core.Paths;
import compiler.formatter.FormatToken.FormatTokenTools;
import lint.LintCommand;
import lint.RedundantNewLint;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.fs.FileTree;

/**
 * Verifies the opt-in `redundant-new` lint rule detects `new Type(...)`, `new pack.Type(...)`, `new Type<T>(...)`, and
 * `new Type { ... }`, strips `new ` cleanly with `--fix`, does not fire under default `haxeon lint`, respects
 * `// @lint:off redundant-new`, and safely skips `function new`, `override function new`, comments/strings, and
 * `switch new Foo { ... }` where omitting `new` would be ambiguous.
 */
class LintRedundantNewMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-redundant-new-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		try {
			testDetectAndFix(base);
			testLintOff(base);
			testSafeSkips(base);
		} catch (e:Exception) {
			FileTree.removeAll(base).unwrap();
			throw e;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: redundant-new lint detects, auto-fixes idempotently, respects @lint:off, and skips unsafe cases");
	}

	static function testDetectAndFix(base:String):Void {
		var path = Paths.join([base, "Sample.hx"]);
		var source = [
			'class Point {',
			'\tpublic final x:Int;',
			'\tpublic final y:Int;',
			'\tpublic function new(x:Int, y:Int) {',
			'\t\tthis.x = x;',
			'\t\tthis.y = y;',
			'\t}',
			'}',
			'class Box<T> {',
			'\tpublic var value:T;',
			'\tpublic function new(?value:T) {',
			'\t\tif (value != null)',
			'\t\t\tthis.value = value;',
			'\t}',
			'}',
			'struct LayoutStyle {',
			'\tpublic var width:Int = 0;',
			'}',
			'function demo():Int {',
			'\t// new Point(0, 0) in comment',
			'\tvar msg = "new Point(0, 0) in string";',
			'\tvar p = new Point(1, 2);',
			'\tvar b = new Box<Int>(3);',
			'\tvar s = new LayoutStyle {width = 4};',
			'\tvar g = new Box<Int> {value = 5};',
			'\tvar sw = switch (new LayoutStyle {width = 6}.width) {',
			'\t\tcase 6: 6;',
			'\t\tdefault: 0;',
			'\t};',
			'\treturn p.x + p.y + b.value + s.width + g.value + sw + msg.byteLength();',
			'}',
			''
		].join("\n");
		HostFiles.writeText(path, source);

		// Opt-in rule must NOT fire under default lint.
		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule redundant-new");

		// Explicit --only redundant-new must flag the 5 redundant `new` sites.
		if (LintCommand.run(["--only", "redundant-new", path]) != 1)
			throw new Exception("redundant-new reported nothing on redundant new sites");

		var findings = RedundantNewLint.find(FormatTokenTools.code(path, source), source);
		if (findings.length != 5)
			throw new Exception('expected 5 redundant-new findings, got ${findings.length}');

		// --fix strips `new ` cleanly and preserves `function new`, comments, and strings.
		if (LintCommand.run(["--fix", "--only", "redundant-new", path]) != 0)
			throw new Exception("redundant-new --fix returned non-zero");

		var fixed = HostFiles.readText(path);
		for (expected in [
			'public function new(x:Int, y:Int)',
			'// new Point(0, 0) in comment',
			'"new Point(0, 0) in string"',
			'var p = Point(1, 2);',
			'var b = Box<Int>(3);',
			'var s = LayoutStyle {width = 4};',
			'var g = Box<Int> {value = 5};',
			'switch (LayoutStyle {width = 6}.width)'
		])
			if (!fixed.contains(expected))
				throw new Exception('expected "$expected" in fixed output:\n$fixed');

		// Fixed code compiles cleanly as valid Haxeon.
		Frontend.compile(fixed + '\nfunction main():Int return demo();\n');

		// Idempotency: re-running check finds 0 issues, re-running --fix makes no changes.
		if (LintCommand.run(["--only", "redundant-new", path]) != 0)
			throw new Exception('redundant-new still flagged fixed file:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "redundant-new", path]) != 0)
			throw new Exception("second redundant-new --fix returned non-zero");
		if (HostFiles.readText(path) != fixed)
			throw new Exception('redundant-new --fix was not idempotent:\n${HostFiles.readText(path)}');
	}

	static function testLintOff(base:String):Void {
		var path = Paths.join([base, "Suppressed.hx"]);
		var source = [
			'// @lint:off redundant-new: kept for stock Haxe compatibility',
			'function make():Array<Int> {',
			'\treturn new pack.Foo(1);',
			'}',
			''
		].join("\n");
		HostFiles.writeText(path, source);

		// Raw finder sees `new pack.Foo(1)`.
		var findings = RedundantNewLint.find(FormatTokenTools.code(path, source), source);
		if (findings.length != 1 || findings[0].typeName != "pack.Foo")
			throw new Exception('expected 1 finding for pack.Foo, got $findings');

		// LintCommand respects `@lint:off redundant-new`.
		if (LintCommand.run(["--only", "redundant-new", path]) != 0)
			throw new Exception("redundant-new ignored @lint:off");
	}

	static function testSafeSkips(base:String):Void {
		var path = Paths.join([base, "SafeSkips.hx"]);
		var source = [
			'class Base {',
			'\tpublic function new() {}',
			'}',
			'class Child extends Base {',
			'\toverride function new() {',
			'\t\tsuper();',
			'\t}',
			'}',
			'struct Foo {',
			'\tpublic var a:Int = 0;',
			'}',
			'function check():Int {',
			'\tvar x = switch new Foo {a = 1} {',
			'\t\tcase _: 1;',
			'\t};',
			'\tvar y = switch new Foo {a = 2}.a {',
			'\t\tcase 2: 2;',
			'\t\tdefault: 0;',
			'\t};',
			'\treturn x + y;',
			'}',
			''
		].join("\n");
		HostFiles.writeText(path, source);

		var findings = RedundantNewLint.find(FormatTokenTools.code(path, source), source);
		if (findings.length != 0)
			throw new Exception('expected 0 findings on constructor declarations and ambiguous switch subjects, got $findings');
		if (LintCommand.run(["--only", "redundant-new", path]) != 0)
			throw new Exception("redundant-new flagged safe-skip file");
		if (LintCommand.run(["--fix", "--only", "redundant-new", path]) != 0)
			throw new Exception("redundant-new --fix returned non-zero on safe-skip file");
		if (HostFiles.readText(path) != source)
			throw new Exception('redundant-new --fix modified safe-skip file:\n${HostFiles.readText(path)}');
	}
}
