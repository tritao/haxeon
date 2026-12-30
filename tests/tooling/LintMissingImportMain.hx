import compiler.core.Paths;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import runtime.SystemRandom;

/**
 * `haxeon lint --only missing-import` names each name that does not resolve and that an import would bring in: a type declared
 * beside its module's own type, which a module of the same package sees only through an import or its module's name. `--fix` adds
 * the import a name needs when one import brings it in, in order among the file's imports, and types the file again until none is
 * added, as an analysis stops at the first errors it meets; a name several imports could bring in is left for the author. The editor
 * offers the same imports as code actions, preferred only when there is one. An import goes outside any `#if` block, and one that
 * is added and still wanted is not added again.
 */
class LintMissingImportMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-missing-import-" + SystemRandom.next(0x7fffffff)]);
		write(base, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n');
		write(base, "app/src/app/Controls.hx", [
			'package app;',
			'',
			'class Controls {}',
			'',
			'class Widget {',
			'	public static final size = 1;',
			'}',
			'',
			'class Knob {',
			'	public static final size = 2;',
			'}',
			''
		].join("\n"));
		write(base, "app/src/app/Parts.hx", [
			'package app;',
			'',
			'class Parts {}',
			'',
			'enum Gadget {',
			'	Small;',
			'}',
			''
		].join("\n"));
		write(base, "app/src/util/Other.hx", [
			'package util;',
			'',
			'class Other {',
			'	public static final size = 3;',
			'}',
			'',
			'class Knob {',
			'	public static final size = 4;',
			'}',
			''
		].join("\n"));
		var panel = [
			'package app;',
			'',
			'import util.Other;',
			'',
			'class Panel {',
			'	public static function make():Int {',
			'		var gadget:Gadget = Small;',
			'		return Widget.size + Other.size;',
			'	}',
			'}',
			''
		].join("\n");
		write(base, "app/src/app/Panel.hx", panel);
		write(base, "app/src/app/Main.hx",
			['package app;', '', 'function main():Int', '	return Panel.make();', ''].join("\n"));
		var panelPath = Paths.join([base, "app/src/app/Panel.hx"]);

		var report = TypedLint.find("missing-import", [panelPath], "/");
		if (report.lines.length == 0 || !report.lines[0].contains('needs an import: import app.') || report.failed)
			throw 'The rule did not name the missing import: ${report.lines.join("\n")}';

		// Each name one import brings in gets it, in order, over as many analyses as the errors take.
		if (TypedLint.run("missing-import", [panelPath], "/", "stdlib", true) != 0)
			throw "--fix left something unresolved";
		var fixed = HostFiles.readText(panelPath),
			expected = panel.replace('import util.Other;',
				'import app.Controls.Widget;\nimport app.Parts.Gadget;\nimport util.Other;');
		if (fixed != expected)
			throw 'Unexpected imports after --fix:\n$fixed';
		if (TypedLint.find("missing-import", [panelPath], "/").lines.length != 0)
			throw "The fixed file still needs an import";

		// Two modules declare a Knob: the author chooses, so nothing is added.
		var ambiguous = ['package app;', '', 'function knob():Int', '	return Knob.size;', ''].join("\n");
		write(base, "app/src/app/Dial.hx", ambiguous);
		var dialPath = Paths.join([base, "app/src/app/Dial.hx"]);
		if (TypedLint.run("missing-import", [dialPath], "/", "stdlib", true) != 1
			|| HostFiles.readText(dialPath) != ambiguous)
			throw "--fix chose between two imports";

		// The import goes outside any conditional block, whose imports exist only under its condition, at a byte offset that
		// text before it in any script does not shift.
		var gauge = [
			'// © héllo — ünïcode ✓',
			'package app;',
			'',
			'#if !lint_never_defined',
			'import util.Other;',
			'#else',
			'import util.Missing;',
			'#end',
			'',
			'class Gauge {',
			'	public static function make():Int',
			'		return Widget.size + Other.size;',
			'}',
			''
		].join("\n");
		write(base, "app/src/app/Gauge.hx", gauge);
		var gaugePath = Paths.join([base, "app/src/app/Gauge.hx"]);
		if (TypedLint.run("missing-import", [gaugePath], "/", "stdlib", true) != 0)
			throw "--fix left something unresolved beside a conditional block";
		var expectedGauge = gauge.replace('package app;\n', 'package app;\n\nimport app.Controls.Widget;\n');
		if (HostFiles.readText(gaugePath) != expectedGauge)
			throw 'Unexpected imports beside a conditional block:\n${HostFiles.readText(gaugePath)}';

		// The editor offers each candidate as a code action, preferred only when it is the only one.
		var service = new compiler.service.LanguageService("stdlib");
		service.update("app/Controls.hx", HostFiles.readText(Paths.join([base, "app/src/app/Controls.hx"])));
		service.update("util/Other.hx", HostFiles.readText(Paths.join([base, "app/src/util/Other.hx"])));
		service.update("app/Dial.hx", ambiguous);
		try
			service.analyze("app.Dial")
		catch (_:compiler.core.Diagnostic.CompileError) {}
		var actions = service.codeActions("app/Dial.hx", 0, ambiguous.byteLength());
		var titles = [for (action in actions) action.title];
		if (titles.join(", ") != "Import app.Controls.Knob, Import util.Other.Knob"
			|| actions.exists(action -> action.preferred))
			throw 'Unexpected code actions for an ambiguous name: $titles';
		var insertion = actions[0].edits[0];
		if (insertion.replacement != "\n\nimport app.Controls.Knob;"
			|| insertion.span.start != 'package app;'.byteLength())
			throw 'The import goes after the package declaration, got ${insertion.span.start}: "${insertion.replacement}"';

		// The option: `--fix` reaches the typed tool for this rule only.
		var ran:Null<String> = null, fixRequested = false;
		function typedRules(rule:String, files:Array<String>, fix:Bool):Int {
			ran = rule;
			fixRequested = fix;
			return 0;
		}
		if (LintCommand.run(["--fix", "--only", "missing-import", panelPath], null, typedRules) != 0
			|| ran != "missing-import"
			|| !fixRequested)
			throw '--fix --only missing-import did not run the fix (ran $ran, fix $fixRequested)';
		println("PASS: haxeon lint --only missing-import names and adds the imports unresolved names need");
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, content);
	}
}
