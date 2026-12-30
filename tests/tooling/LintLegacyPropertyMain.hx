import compiler.Frontend;
import compiler.core.Paths;
import compiler.formatter.FormatToken.FormatTokenTools;
import lint.LegacyPropertyLint;
import lint.LintCommand;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.fs.FileTree;

/**
 * Verifies the opt-in `legacy-property` lint rule flags legacy Haxe 4 property syntax (`(default, null)`, `(get, never)`,
 * `(get, set)`) with modern suggestions, stays silent on modern `private(set) var` and `{ get ...; set(v) ... }`, does not
 * fire under default `haxeon lint`, respects `// @lint:off legacy-property`, auto-fixes the 3 common forms with `--fix`
 * idempotently, and safely skips non-trivial / ambiguous cases.
 */
class LintLegacyPropertyMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-legacy-property-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		try {
			testLegacyFlagged(base);
			testAutoFixAllFourForms(base);
			testSafeSkips(base);
			testModernSilent(base);
		} catch (e:Exception) {
			FileTree.removeAll(base).unwrap();
			throw e;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: legacy-property lint flags, auto-fixes all 4 forms idempotently, and safely skips non-trivial cases");
	}

	static function testLegacyFlagged(base:String):Void {
		var path = Paths.join([base, "Legacy.hx"]);
		var source = [
			'class Legacy {',
			'\tpublic var x(default, null):Int = 0;',
			'\tpublic var y(get, never):Int;',
			'\tpublic var z(get, set):Int;',
			'\tpublic var w(default, set):Int = 1;',
			'\tvar _z:Int = 0;',
			'\tpublic function new() {}',
			'\tfunction get_y():Int return x;',
			'\tfunction get_z():Int return _z;',
			'\tfunction set_z(v:Int):Int return _z = v;',
			'\tfunction set_w(v:Int):Int return w = v;',
			'}',
			''
		].join("\n");
		HostFiles.writeText(path, source);

		// Opt-in rule must NOT fire on default lint (keeps pre-push clean on existing codebases).
		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule legacy-property");

		// Opt-in rule MUST fire when explicitly requested via --only legacy-property.
		if (LintCommand.run(["--only", "legacy-property", path]) != 1)
			throw new Exception("legacy-property reported nothing on legacy properties");

		var findings = LegacyPropertyLint.find(FormatTokenTools.code(path, source));
		if (findings.length != 4)
			throw new Exception('expected 4 legacy property findings, got ${findings.length}');
		if (findings[0].name != "x" || !findings[0].suggestion.contains("private(set)"))
			throw new Exception('unexpected finding[0]: ${findings[0]}');
		if (findings[1].name != "y" || !findings[1].suggestion.contains("{ get ... }"))
			throw new Exception('unexpected finding[1]: ${findings[1]}');
		if (findings[2].name != "z" || !findings[2].suggestion.contains("{ get ...; set(v) ... }"))
			throw new Exception('unexpected finding[2]: ${findings[2]}');
		if (findings[3].name != "w" || !findings[3].suggestion.contains("{ get; set(v) ... }"))
			throw new Exception('unexpected finding[3]: ${findings[3]}');

		// Respects @lint:off legacy-property.
		HostFiles.writeText(path, "// @lint:off legacy-property: kept for compat\n" + source);
		if (LintCommand.run(["--only", "legacy-property", path]) != 0)
			throw new Exception("legacy-property ignored @lint:off");
	}

	static function testAutoFixAllFourForms(base:String):Void {
		var path = Paths.join([base, "Fixable.hx"]);
		var source = [
			'class Fixable {',
			'\t/** Current count. */',
			'\tpublic var count(default, null):Int = 1;',
			'\tpublic static var total(default, null):Int = 2;',
			'\tinternal var tag(default, null):String = "ok";',
			'\t/** Current width. */',
			'\tpublic var width(default, set):Int = 10;',
			'\tpublic var label(default, set):Null<String>;',
			'\tpublic static var global(default, set):Int = 3;',
			'\tpublic var doubled(get, never):Int;',
			'\tpublic var fast(get, never):Int;',
			'\tpublic var value(get, set):Int;',
			'\tvar _value:Int = 0;',
			'\tpublic function new() {',
			'\t\tlabel = null;',
			'\t}',
			'\tinline function set_width(v:Int):Int {',
			'\t\treturn width = v;',
			'\t}',
			'\tfunction set_label(v:Null<String>):Null<String> {',
			'\t\treturn label = v;',
			'\t}',
			'\tstatic function set_global(v:Int):Int {',
			'\t\treturn global = v;',
			'\t}',
			'\tfunction get_doubled():Int return count * 2;',
			'\tinline function get_fast():Int return count * 3;',
			'\tinline function get_value():Int return _value;',
			'\tfunction set_value(v:Int):Int {',
			'\t\t_value = v;',
			'\t\treturn _value;',
			'\t}',
			'}',
			''
		].join("\n");
		HostFiles.writeText(path, source);

		if (LintCommand.run(["--fix", "--only", "legacy-property", path]) != 0)
			throw new Exception("legacy-property --fix returned non-zero");

		var fixed = HostFiles.readText(path);
		for (expected in [
			'/** Current count. */',
			'public private(set) var count:Int = 1;',
			'public static private(set) var total:Int = 2;',
			'internal private(set) var tag:String = "ok";',
			'/** Current width. */',
			'public var width:Int = 10 {',
			'get;',
			'inline set(v) {',
			'public var label:Null<String> {',
			'public static var global:Int = 3 {',
			'public var doubled:Int {',
			'get return count * 2;',
			'public var fast:Int {',
			'inline get return count * 3;',
			'public var value:Int {',
			'inline get return _value;',
			'set(v) {',
			'_value = v;'
		])
			if (!fixed.contains(expected))
				throw new Exception('expected "$expected" in fixed output:\n$fixed');

		for (removed in [
			'set_width',
			'set_label',
			'set_global',
			'get_doubled',
			'get_fast',
			'get_value',
			'set_value',
			'(default, null)',
			'(default, set)',
			'(get, never)',
			'(get, set)'
		])
			if (fixed.contains(removed))
				throw new Exception('expected "$removed" to be removed in fixed output:\n$fixed');

		// Fixed code must compile cleanly as valid Haxeon.
		Frontend.compile(fixed
			+ '\nfunction main():Int { var f = new Fixable(); f.value = 5; f.width = 20; Fixable.global = 9; return f.count + Fixable.total + f.width + Fixable.global + f.doubled + f.fast + f.value; }\n');

		// Idempotency: re-running check finds 0 issues, re-running --fix changes nothing.
		if (LintCommand.run(["--only", "legacy-property", path]) != 0)
			throw new Exception('legacy-property still flagged fixed file:\n$fixed');
		if (LintCommand.run(["--fix", "--only", "legacy-property", path]) != 0)
			throw new Exception("second legacy-property --fix returned non-zero");
		if (HostFiles.readText(path) != fixed)
			throw new Exception('legacy-property --fix was not idempotent:\n${HostFiles.readText(path)}');
	}

	static function testSafeSkips(base:String):Void {
		var path = Paths.join([base, "Tricky.hx"]);
		var source = [
			'extern class ExternThing {',
			'\tpublic var len(default, null):Int;',
			'}',
			'class Base {',
			'\tfunction get_inherited():Int return 1;',
			'\tfunction get_overridden():Int return 2;',
			'}',
			'class Tricky extends Base {',
			'\tpublic var dyn(dynamic, dynamic):Int;',
			'\tpublic var inherited(get, never):Int;',
			'\tpublic var overridden(get, never):Int;',
			'\tpublic var withMeta(get, never):Int;',
			'\tpublic var pubGetter(get, never):Int;',
			'\tpublic var ok(default, null):Int = 7;',
			'\tpublic function new() {}',
			'\toverride function get_overridden():Int return 3;',
			'\t@:noCompletion function get_withMeta():Int return 4;',
			'\tpublic function get_pubGetter():Int return 5;',
			'}',
			''
		].join("\n");
		HostFiles.writeText(path, source);

		// Should report all 7 legacy properties before --fix.
		var before = LegacyPropertyLint.find(FormatTokenTools.code(path, source));
		if (before.length != 7)
			throw new Exception('expected 7 legacy properties before --fix, got ${before.length}');

		// --fix must rewrite ONLY `ok` and leave the 6 non-trivial properties untouched.
		if (LintCommand.run(["--fix", "--only", "legacy-property", path]) != 0)
			throw new Exception("legacy-property --fix returned non-zero on tricky file");

		var afterText = HostFiles.readText(path);
		if (!afterText.contains("public private(set) var ok:Int = 7;"))
			throw new Exception('expected safe property "ok" to be fixed:\n$afterText');
		for (kept in [
			'public var len(default, null):Int;',
			'public var dyn(dynamic, dynamic):Int;',
			'public var inherited(get, never):Int;',
			'public var overridden(get, never):Int;',
			'public var withMeta(get, never):Int;',
			'public var pubGetter(get, never):Int;',
			'override function get_overridden():Int return 3;',
			'@:noCompletion function get_withMeta():Int return 4;',
			'public function get_pubGetter():Int return 5;'
		])
			if (!afterText.contains(kept))
				throw new Exception('expected non-trivial declaration "$kept" to be preserved:\n$afterText');

		var remaining = LegacyPropertyLint.find(FormatTokenTools.code(path, afterText));
		if (remaining.length != 6)
			throw new Exception('expected 6 remaining non-trivial legacy properties, got ${remaining.length}');
		if (LintCommand.run(["--only", "legacy-property", path]) != 1)
			throw new Exception("legacy-property stopped reporting skipped non-trivial properties");
	}

	static function testModernSilent(base:String):Void {
		var path = Paths.join([base, "Modern.hx"]);
		var source = [
			'interface Sized {',
			'\tvar length:Int {',
			'\t\tget;',
			'\t}',
			'}',
			'class Modern implements Sized {',
			'\tpublic private(set) var count:Int = 0;',
			'\tvar current:Int = 0;',
			'\tpublic function new() {}',
			'\tpublic var length:Int {',
			'\t\tget return count;',
			'\t}',
			'\tpublic var value:Int {',
			'\t\tinline get return current;',
			'\t\tset(v) {',
			'\t\t\tcurrent = v;',
			'\t\t\tcount++;',
			'\t\t}',
			'\t}',
			'\tpublic var width:Int = 10 {',
			'\t\tget;',
			'\t\tset(v) {',
			'\t\t\tthis.width = v;',
			'\t\t\tcount++;',
			'\t\t}',
			'\t}',
			'}',
			''
		].join("\n");
		HostFiles.writeText(path, source);

		if (LintCommand.run(["--only", "legacy-property", path]) != 0)
			throw new Exception("legacy-property flagged modern property syntax");
		var findings = LegacyPropertyLint.find(FormatTokenTools.code(path, source));
		if (findings.length != 0)
			throw new Exception('expected 0 findings on modern properties, got ${findings.length}');
	}
}
