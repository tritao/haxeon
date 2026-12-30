import compiler.Compiler;
import compiler.core.Paths;
import compiler.formatter.Formatter;
import compiler.formatter.ProjectFormat;
import lint.LintCommand;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.fs.FileTree;

/**
 * `haxeon lint --fix --only shadowed-local` renames the inner local, and every use of it but nothing else: uses in interpolated
 * strings follow it, while fields, keys, double-quoted strings, `$$` and other locals of the name keep theirs. What it cannot
 * explain it reports and leaves. Its output compiles, is formatted, and has nothing left to fix.
 */
class LintShadowedLocalFixMain {
	static final PRELUDE = [
		'class Box {',
		'\tpublic var x:Int = 0;',
		'\tpublic var start:Int = 0;',
		'',
		'\tpublic function new() {}',
		'}',
		'',
		'enum Shape {',
		'\tx;',
		'\tCircle(r:Int);',
		'}',
		'',
		'function area(x:Int, start:Int = 1):Int',
		'\treturn x * start;',
		''
	];

	static var path = "";

	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-shadowed-fix-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		path = Paths.join([base, "Main.hx"]);
		try {
			interpolation();
			fieldsAndKeys();
			shorthands();
			scopes();
			writes();
			names();
			refusals();
		} catch (e:Exception) {
			FileTree.removeAll(base).unwrap();
			throw e;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: shadowed-local --fix renames the uses of the inner local only, and leaves what it cannot prove");
	}

	/** Wraps `body` in `function f(<parameters>)`, whose parameters its locals shadow. */
	static function file(parameters:String, body:Array<String>):String
		return PRELUDE.concat(['function f($parameters):Void {']).concat([for (line in body) '\t$line'])
			.concat(['}', '', 'function main():Void {}', '']).join("\n");

	/** Fixes `body`, which must become `wanted`, compile before and after, stay formatted and have no finding left. */
	static function fixes(parameters:String, body:Array<String>, wanted:Array<String>):Void {
		var source = file(parameters, body), expected = file(parameters, wanted);
		compiles(source);
		var fixed = fix(source, 0);
		if (fixed != expected)
			throw new Exception('shadowed-local --fix wrote:\n$fixed\nwanted:\n$expected');
		compiles(fixed);
		if (Formatter.format(source, new ProjectFormat().forFile(path)) == source
			&& Formatter.format(fixed, new ProjectFormat().forFile(path)) != fixed)
			throw new Exception('shadowed-local --fix left unformatted:\n$fixed');
		if (LintCommand.run(["--only", "shadowed-local", path]) != 0)
			throw new Exception('shadowed-local still reports after --fix:\n$fixed');
		if (fix(fixed, 0) != fixed)
			throw new Exception('shadowed-local --fix is not idempotent on:\n$fixed');
	}

	/** `body` is reported and left as it is. */
	static function refuses(parameters:String, body:Array<String>):Void {
		var source = file(parameters, body), left = fix(source, 1);
		if (left != source)
			throw new Exception('shadowed-local --fix changed what it cannot prove safe:\n$left');
	}

	static function fix(source:String, status:Int):String {
		HostFiles.writeText(path, source);
		var found = LintCommand.run(["--fix", "--only", "shadowed-local", path]);
		if (found != status)
			throw new Exception('shadowed-local --fix returned $found, wanted $status, for:\n$source');
		return HostFiles.readText(path);
	}

	static function compiles(source:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		compiler.compile("Main");
	}

	static function interpolation():Void
		fixes("start:Int", [
			"{",
			"\tfinal start = 2;",
			"\tprintln('$start ${start} ${start + 1} é $start!');",
			"\tprintln('start $$start $${start} ${'in $start'} ${\"$start\" + start}');",
			"\tprintln(\"$start ${start}\"); // start",
			"}",
			"println('$start');"
		], [
			"{",
			"\tfinal innerStart = 2;",
			"\tprintln('$innerStart ${innerStart} ${innerStart + 1} é $innerStart!');",
			"\tprintln('start $$start $${start} ${'in $innerStart'} ${\"$start\" + innerStart}');",
			"\tprintln(\"$start ${start}\"); // start",
			"}",
			"println('$start');"
		]);

	static function fieldsAndKeys():Void {
		fixes("flange:{id:Int, flange:Int}, x:Int, value:Int", [
			"println([flange].map(flange -> flange.id + flange.flange));",
			"println([flange].map(flange -> flange?.flange));",
			"println([1].map(x -> {x: value}));",
			"println([1].map(x -> {value: x}));",
			"println([1].map(value -> {x: value}.x));",
			"println([1].map(x -> {x: x}.x + area(x: x)));"
		], [
			"println([flange].map(innerFlange -> innerFlange.id + innerFlange.flange));",
			"println([flange].map(innerFlange2 -> innerFlange2?.flange));",
			"println([1].map(innerX -> {x: value}));",
			"println([1].map(innerX2 -> {value: innerX2}));",
			"println([1].map(innerValue -> {x: innerValue}.x));",
			"println([1].map(innerX3 -> {x: innerX3}.x + area(x: innerX3)));"
		]);
		fixes("x:Int", ["for (x in 0...x)", "\tfor (y in 0...x)", "\t\tprintln(x + y);"],
			["for (innerX in 0...x)", "\tfor (y in 0...innerX)", "\t\tprintln(innerX + y);"]);
	}

	static function shorthands():Void
		fixes("x:Int, start:Int", [
			"println([1].map(x -> area(x:)));",
			"println([1].map(x -> area(x:, start:)));",
			"println([1].map(start -> new Box {x, start}));",
			"println([1].map(start -> new Box {x = start, start = 2}));"
		], [
			"println([1].map(innerX -> area(x: innerX)));",
			"println([1].map(innerX2 -> area(x: innerX2, start:)));",
			"println([1].map(innerStart -> new Box {x, start = innerStart}));",
			"println([1].map(innerStart2 -> new Box {x = innerStart2, start = 2}));"
		]);

	static function scopes():Void {
		// The initializer reads the outer one, closures the one they see, and each shadowing local gets its own name.
		fixes("x:Int", [
			"{",
			"\tfinal x = x + 1;",
			"\tfinal g = () -> x;",
			"\tprintln([7].map(x -> x * 2)[0] + g() + x);",
			"\t{",
			"\t\tfinal x = '$x';",
			"\t\tprintln(x);",
			"\t}",
			"\tprintln(x);",
			"}",
			"println(x);"
		], [
			"{",
			"\tfinal innerX = x + 1;",
			"\tfinal g = () -> innerX;",
			"\tprintln([7].map(innerX2 -> innerX2 * 2)[0] + g() + innerX);",
			"\t{",
			"\t\tfinal innerX3 = '$innerX';",
			"\t\tprintln(innerX3);",
			"\t}",
			"\tprintln(innerX);",
			"}",
			"println(x);"
		]);
		fixes("n:Int, e:Int, k:Int", [
			"{",
			"\tfunction n(k:Int):Int",
			"\t\treturn k < 1 ? 0 : k + n(k - 1);",
			"\tprintln(n(4));",
			"}",
			"println([for (k in 0...3) if (k > 1) k]);",
			"try",
			"\tthrow new Exception('$n')",
			"catch (e:Exception)",
			"\tprintln(e.message);",
			"println(e + k);"
		], [
			"{",
			"\tfunction innerN(innerK:Int):Int",
			"\t\treturn innerK < 1 ? 0 : innerK + innerN(innerK - 1);",
			"\tprintln(innerN(4));",
			"}",
			"println([for (innerK2 in 0...3) if (innerK2 > 1) innerK2]);",
			"try",
			"\tthrow new Exception('$n')",
			"catch (innerE:Exception)",
			"\tprintln(innerE.message);",
			"println(e + k);"
		]);
	}

	static function writes():Void
		fixes("x:Int, list:Array<Int>, box:Box", [
			"{",
			"\tvar x = 1;",
			"\tx = x + 1;",
			"\tx += x;",
			"\tx++;",
			"\t++x;",
			"\tfinal list = [x];",
			"\tlist[0] = list[0] + 1;",
			"\tlist.push(x);",
			"\tfinal box = new Box();",
			"\tbox.x = x;",
			"\tbox.x += box.start;",
			"}",
			"println(x + list.length + box.x);"
		], [
			"{",
			"\tvar innerX = 1;",
			"\tinnerX = innerX + 1;",
			"\tinnerX += innerX;",
			"\tinnerX++;",
			"\t++innerX;",
			"\tfinal innerList = [innerX];",
			"\tinnerList[0] = innerList[0] + 1;",
			"\tinnerList.push(innerX);",
			"\tfinal innerBox = new Box();",
			"\tinnerBox.x = innerX;",
			"\tinnerBox.x += innerBox.start;",
			"}",
			"println(x + list.length + box.x);"
		]);

	/** A name the file writes anywhere, in an outer scope, an inner one or not at all as a local, is not taken. */
	static function names():Void
		fixes("x:Int, innerX:Int", [
			"{",
			"\tfinal x = 1;",
			"\t{",
			"\t\tfinal innerX2 = x;",
			"\t\tprintln(innerX2 + x + innerX);",
			"\t}",
			"}",
			"println(x);"
		], [
			"{",
			"\tfinal innerX3 = 1;",
			"\t{",
			"\t\tfinal innerX2 = innerX3;",
			"\t\tprintln(innerX2 + innerX3 + innerX);",
			"\t}",
			"}",
			"println(x);"
		]);

	static function refusals():Void {
		// `case x:` matches the constructor `x` of `Shape`, so neither it nor a local its arm may read is renamed.
		refuses("x:Shape", ["switch x {", "\tcase x: println(1);", "\tcase Circle(_): println(2);", "}"]);
		refuses("r:Int, s:Shape", [
			"{",
			"\tfinal r = 5;",
			"\tswitch s {",
			"\t\tcase Circle(r): println(r);",
			"\t\tdefault: println(r);",
			"\t}",
			"}"
		]);
		// Another configuration reads the local.
		refuses("k:Int", ["{", "\tfinal k = 2;", "\t#if never", "\tprintln(k);", "\t#end", "\tprintln(k);", "}"]);
		// Text the formatter keeps is not read for tokens, so the word in the string cannot be told from a use.
		refuses("k:Int", [
			"{",
			"\tfinal k = 2;",
			"\t// @formatter:off",
			"\tprintln(\"k\" + k);",
			"\t// @formatter:on",
			"}"
		]);
		// `@lint:off` leaves the file alone.
		var off = "// @lint:off shadowed-local: on purpose\n" + file("x:Int", [
			"{",
			"\tfinal x = 1;",
			"\tprintln(x);",
			"}"
		]);
		if (fix(off, 0) != off)
			throw new Exception("shadowed-local --fix ignored @lint:off");
	}
}
