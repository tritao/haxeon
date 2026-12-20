import cli.lint.LegacyPropertyLint;
import cli.lint.LintCommand;
import compiler.formatter.FormatToken.FormatTokenTools;
import haxe.Exception;
import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * Verifies the opt-in `legacy-property` lint rule flags legacy Haxe 4 property syntax (`(default, null)`, `(get, never)`,
 * `(get, set)`) with modern suggestions, stays silent on modern `private(set) var` and `{ get ...; set(v) ... }`, does not
 * fire under default `haxeon lint`, and respects `// @lint:off legacy-property`.
 */
class LintLegacyPropertyMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-legacy-property-" + Std.random(0x7fffffff)]);
		FileSystem.createDirectory(base);
		try {
			testLegacyFlagged(base);
			testModernSilent(base);
		} catch (e:haxe.Exception) {
			FileTree.remove(base);
			throw e;
		}
		FileTree.remove(base);
		Sys.println("PASS: legacy-property lint flags legacy properties and stays silent on modern syntax");
	}

	static function testLegacyFlagged(base:String):Void {
		var path = Path.join([base, "Legacy.hx"]);
		var source = [
			'class Legacy {',
			'\tpublic var x(default, null):Int = 0;',
			'\tpublic var y(get, never):Int;',
			'\tpublic var z(get, set):Int;',
			'\tvar _z:Int = 0;',
			'\tpublic function new() {}',
			'\tfunction get_y():Int return x;',
			'\tfunction get_z():Int return _z;',
			'\tfunction set_z(v:Int):Int return _z = v;',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		// Opt-in rule must NOT fire on default lint (keeps pre-push clean on existing codebases).
		if (LintCommand.run([path]) != 0)
			throw new Exception("default lint reported opt-in rule legacy-property");

		// Opt-in rule MUST fire when explicitly requested via --only legacy-property.
		if (LintCommand.run(["--only", "legacy-property", path]) != 1)
			throw new Exception("legacy-property reported nothing on legacy properties");

		var findings = LegacyPropertyLint.find(FormatTokenTools.code(path, source));
		if (findings.length != 3)
			throw new Exception('expected 3 legacy property findings, got ${findings.length}');
		if (findings[0].name != "x" || findings[0].suggestion.indexOf("private(set)") < 0)
			throw new Exception('unexpected finding[0]: ${findings[0]}');
		if (findings[1].name != "y" || findings[1].suggestion.indexOf("{ get ... }") < 0)
			throw new Exception('unexpected finding[1]: ${findings[1]}');
		if (findings[2].name != "z" || findings[2].suggestion.indexOf("{ get ...; set(v) ... }") < 0)
			throw new Exception('unexpected finding[2]: ${findings[2]}');

		// Respects @lint:off legacy-property.
		File.saveContent(path, "// @lint:off legacy-property: kept for compat\n" + source);
		if (LintCommand.run(["--only", "legacy-property", path]) != 0)
			throw new Exception("legacy-property ignored @lint:off");

		// Refuses --fix cleanly.
		var refused = false;
		try
			LintCommand.run(["--fix", "--only", "legacy-property", path])
		catch (_:compiler.core.InternalError)
			refused = true;
		if (!refused)
			throw new Exception("legacy-property accepted --fix, which it does not have");
	}

	static function testModernSilent(base:String):Void {
		var path = Path.join([base, "Modern.hx"]);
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
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		if (LintCommand.run(["--only", "legacy-property", path]) != 0)
			throw new Exception("legacy-property flagged modern property syntax");
		var findings = LegacyPropertyLint.find(FormatTokenTools.code(path, source));
		if (findings.length != 0)
			throw new Exception('expected 0 findings on modern properties, got ${findings.length}');
	}
}
