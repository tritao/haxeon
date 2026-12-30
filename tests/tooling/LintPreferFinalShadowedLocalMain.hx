import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import lint.LintCommand;
import lint.LocalBindingLint;
import platform.HostFiles;
import runtime.SystemRandom;
import std.fs.FileTree;

/**
 * Tests the opt-in `prefer-final` and `shadowed-local` lint rules. `prefer-final --fix` must declare `final` exactly the `var`
 * statements whose locals are never rebound, cutting at the right byte after non-ASCII text, and the parser, which rejects a
 * write to a final local, must accept what it wrote. `shadowed-local` must name each local hiding another, but not the
 * alternatives of one case pattern; its `--fix` is tested in LintShadowedLocalFixMain.
 */
class LintPreferFinalShadowedLocalMain {
	static final SOURCE = [
		'// Größe → ü',
		'enum Shape {',
		'\tCircle(r:Int);',
		'\tSquare(r:Int);',
		'}',
		'class Point {',
		'\tpublic var x = 0;',
		'\tpublic function new() {}',
		'}',
		'function main():Int {',
		'\tvar text = "é";',
		'\tvar a = 1, b = 2;',
		'\tvar c = 1, d = 2;',
		'\td += 1;',
		'\tvar added = 0;',
		'\tadded += 2;',
		'\tvar counted = 0;',
		'\tcounted++;',
		'\tvar captured = 0;',
		'\tvar bump = () -> captured = captured + 1;',
		'\tvar read = 0;',
		'\tvar reader = () -> read;',
		'\tvar later:Int;',
		'\tlater = 1;',
		'\tvar point = Point();',
		'\tpoint.x = 3;',
		'\tvar list = [0];',
		'\tlist[0] = 4;',
		'\tvar total = 0;',
		'\tfor (i in 0...2) {',
		'\t\tvar doubled = i * 2;',
		'\t\ttotal += doubled;',
		'\t}',
		'\t#if never_defined',
		'\tvar other = elsewhere = 1;',
		'\t#end',
		'\tvar elsewhere = 0;',
		'\tswitch Circle(1) {',
		'\t\tcase Circle(v) | Square(v): total += v;',
		'\t}',
		'\tbump();',
		'\treturn a + b + c + d + added + counted + reader() + later + point.x + list[0] + total + elsewhere + text.length;',
		'}',
		''
	].join("\n");

	static final FINAL = ["text", "a", "b", "bump", "read", "reader", "point", "list", "doubled"];

	static final KEPT = ["c", "d", "added", "counted", "captured", "later", "total", "elsewhere"];

	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-prefer-final-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		preferFinal(base);
		shadowedLocal(base);
		FileTree.removeAll(base).unwrap();
		println("PASS: prefer-final declares final exactly the locals never rebound; shadowed-local names hidden locals");
	}

	static function bindings(path:String, source:String) {
		var found = LocalBindingLint.find(path, source);
		if (found == null)
			throw '$path does not parse';
		return found;
	}

	static function preferFinal(base:String):Void {
		var path = Paths.join([base, "Locals.hx"]);
		HostFiles.writeText(path, SOURCE);
		if (LintCommand.run([path]) != 0)
			throw "default lint reported the opt-in prefer-final";
		if (LintCommand.run(["--only", "prefer-final", path]) != 1)
			throw "prefer-final reported nothing";
		var found = bindings(path, SOURCE).finals, named:Array<String> = [];
		for (candidate in found)
			named = named.concat(candidate.names);
		if (named.join(",") != FINAL.join(","))
			throw 'prefer-final named ${named.join(",")}, wanted ${FINAL.join(",")}';
		if (LintCommand.run(["--fix", "--only", "prefer-final", path]) != 0)
			throw "lint --fix --only prefer-final failed";
		var fixed = HostFiles.readText(path);
		for (line in [
			'\tfinal text = "é";',
			'\tfinal a = 1, b = 2;',
			'\tfinal reader = () -> read;',
			'\t\tfinal doubled = i * 2;',
			'\tvar c = 1, d = 2;'
		])
			if (!fixed.contains(line + "\n"))
				throw 'prefer-final --fix did not write "$line":\n$fixed';
		for (name in KEPT)
			if (fixed.contains('final $name ') || fixed.contains('final $name:'))
				throw 'prefer-final --fix declared final "$name", which is written:\n$fixed';
		if (!fixed.startsWith("// Größe → ü\n"))
			throw 'prefer-final --fix cut at the wrong byte:\n$fixed';
		// The parser rejects a write to a final local.
		var fixedFile = new SourceFile(path, fixed), conditional = ConditionalCompilation.process(fixedFile, [], false);
		new Parser(new Lexer(fixedFile, conditional.text).tokenizeTable(), null, conditional.inactive).parseProgram();
		if (LintCommand.run(["--only", "prefer-final", path]) != 0)
			throw "prefer-final still reported after --fix";

		HostFiles.writeText(path, "// @lint:off prefer-final: kept as var\n" + SOURCE);
		if (LintCommand.run(["--only", "prefer-final", path]) != 0)
			throw "prefer-final ignored @lint:off";
	}

	static function shadowedLocal(base:String):Void {
		var path = Paths.join([base, "Shadows.hx"]),
			source = [
				'function f(value:Int, items:Array<Int>):Int {',
				'\tvar total = 0;',
				'\tfor (item in items) {',
				'\t\tvar total = item;',
				'\t\tvalue += total;',
				'\t}',
				'\tvar value = value * 2;',
				'\tvar map = items.map(item -> item + 1);',
				'\tvar each = items.map(total -> total);',
				'\tfor (i in 0...2)',
				'\t\tfor (i in 0...2)',
				'\t\t\ttotal += i;',
				'\ttry {} catch (value:Dynamic) {}',
				'\tswitch Some(1) {',
				'\t\tcase Some(n) | Some(n): total += n;',
				'\t\tdefault:',
				'\t}',
				'\tvar _total = 1;',
				'\treturn total + value + map.length + each.length;',
				'}',
				''
			].join("\n");
		HostFiles.writeText(path, source);
		if (LintCommand.run([path]) != 0)
			throw "default lint reported the opt-in shadowed-local";
		if (LintCommand.run(["--only", "shadowed-local", path]) != 1)
			throw "shadowed-local reported nothing";
		var file = new SourceFile(path, source),
			found = [
				for (shadow in bindings(path, source).shadows)
					'${file.lineAt(shadow.start)}:${shadow.what} ${shadow.name}:${shadow.outerWhat} ${file.lineAt(shadow.outerStart)}'
			],
			wanted = [
				"4:local total:local 2",
				"7:local value:parameter 1",
				"9:parameter total:local 2",
				"11:loop variable i:loop variable 10",
				"13:catch variable value:local 7"
			];
		if (found.join("\n") != wanted.join("\n"))
			throw 'shadowed-local found:\n${found.join("\n")}\nwanted:\n${wanted.join("\n")}';
		if (LintCommand.run(["--fix", "--only", "shadowed-local", path]) != 0)
			throw "shadowed-local --fix left a finding";
		if (bindings(path, HostFiles.readText(path)).shadows.length != 0)
			throw 'shadowed-local still finds locals after --fix:\n${HostFiles.readText(path)}';
	}
}
