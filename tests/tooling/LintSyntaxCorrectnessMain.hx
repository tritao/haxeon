import cli.lint.DisposableInterfaceLint;
import cli.lint.DuplicateBranchLint;
import cli.lint.LintCommand;
import cli.lint.MathRoundOverflowLint;
import cli.lint.NanComparisonLint;
import cli.lint.NoDynamicLint;
import cli.lint.NoNullSafetyOffLint;
import cli.lint.NoUnsafeCastLint;
import cli.lint.NoUntypedLint;
import compiler.Compiler;
import compiler.core.InternalError;
import compiler.formatter.Formatter;
import compiler.formatter.ProjectFormat;
import haxe.Exception;
import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * Verifies the 7 opt-in syntax/correctness lint rules:
 * `no-unsafe-cast`, `no-dynamic`, `no-untyped`, `no-null-safety-off`, `disposable-interface`,
 * `nan-comparison`, and `duplicate-branch`.
 */
class LintSyntaxCorrectnessMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-syntax-correctness-" + Std.random(0x7fffffff)]);
		FileSystem.createDirectory(base);
		try {
			testNoUnsafeCast(base);
			testNoDynamic(base);
			testNoUntyped(base);
			testNoNullSafetyOff(base);
			testDisposableInterface(base);
			testNanComparison(base);
			testDuplicateBranch(base);
			testMathRoundOverflow(base);
		} catch (e:Exception) {
			FileTree.remove(base);
			throw e;
		}
		FileTree.remove(base);
		Sys.println("PASS: LintSyntaxCorrectnessMain");
	}

	static function assertOptInAndUnfixable(rule:String, dir:String, samplePath:String, suppressedSource:String):Void {
		var suppressed = assertOptIn(rule, dir, samplePath, suppressedSource), threw = false;
		try {
			LintCommand.run(["--fix", "--only", rule, suppressed]);
		} catch (e:InternalError) {
			threw = e.message.indexOf("has no fix") >= 0;
		}
		if (!threw)
			throw new Exception('expected --fix --only $rule to throw InternalError');
	}

	/** Checks that `rule` runs only when named and that `// @lint:off` silences it, and returns the silenced file. */
	static function assertOptIn(rule:String, dir:String, samplePath:String, suppressedSource:String):String {
		var mockTyped = (_:String, _:Array<String>, _:Bool) -> 0;
		if (LintCommand.run([samplePath]) != 0)
			throw new Exception('default lint must not run opt-in rule "$rule"');
		if (LintCommand.run(["--only", "style", samplePath]) != 0)
			throw new Exception('--only style must not run opt-in rule "$rule"');
		if (LintCommand.run(["--all", samplePath], null, mockTyped) != 0)
			throw new Exception('--all must not run opt-in rule "$rule"');
		if (LintCommand.run(["--only", rule, samplePath]) != 1)
			throw new Exception('--only $rule did not report findings');

		var suppressed = Path.join([dir, 'Suppressed_${StringTools.replace(rule, "-", "_")}.hx']);
		File.saveContent(suppressed, '// @lint:off $rule\n$suppressedSource');
		if (LintCommand.run(["--only", rule, suppressed]) != 0)
			throw new Exception('expected @lint:off $rule to suppress findings');
		return suppressed;
	}

	static function testNoUnsafeCast(base:String):Void {
		var dir = Path.join([base, "unsafe-cast"]);
		FileSystem.createDirectory(dir);
		var path = Path.join([dir, "Sample.hx"]);
		var source = [
			'class Foo {}',
			'function check(x:Dynamic, y:Dynamic):Foo {',
			'\tfinal bad1 = cast x;',
			'\tfinal bad2:Foo = cast (x);',
			'\tfinal bad3 = cast (cast y : Foo);',
			'\tfinal ok1 = cast(x, Foo);',
			'\tfinal bad4 = (cast x : Foo);',
			'\tfinal bad5 = (cast y : Array<Int>);',
			'\tfinal bad6 = (cast bad4 : Foo) as? Foo;',
			'\tfinal ok2 = x as? Foo;',
			'\treturn ok2 ?? ok1;',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		var findings = NoUnsafeCastLint.find(path, source);
		// Two in `bad3`, whose casts nest: the type written around an untyped cast does not check it.
		var lines = [for (finding in findings) source.substr(0, finding.start).split("\n").length];
		if (lines.join(",") != "3,4,5,5,7,8,9")
			throw new Exception('expected no-unsafe-cast on lines 3, 4, 5 (twice), 7, 8 and 9, got ${lines.join(",")}');
		assertOptInAndUnfixable("no-unsafe-cast", dir, path, source);

		var clean = Path.join([dir, "Clean.hx"]);
		var cleanSrc =
			'class Foo {}\nfunction f(x:Any, y:Foo):Foo { final a = cast(x, Foo); final b = x as? Foo; return (b ?? a : Foo); }\n';
		File.saveContent(clean, cleanSrc);
		if (NoUnsafeCastLint.find(clean, cleanSrc).length != 0)
			throw new Exception("expected 0 no-unsafe-cast findings on clean file");
	}

	static function testNoDynamic(base:String):Void {
		var dir = Path.join([base, "no-dynamic"]);
		FileSystem.createDirectory(dir);
		var path = Path.join([dir, "Sample.hx"]);
		var source = [
			'typedef Holder = { value:Dynamic };',
			'class Box {',
			'\tpublic var raw:Dynamic;',
			'\tpublic function f(a:Array<Dynamic>, m:Map<String, Dynamic>, n:Null<Dynamic>):Void {',
			'\t\ttry {',
			'\t\t\tfinal c = cast(a, Dynamic);',
			'\t\t\tif (c != null) {}',
			'\t\t} catch (e:Dynamic) {}',
			'\t}',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		var findings = NoDynamicLint.find(path, source);
		if (findings.length != 7)
			throw new Exception('expected 7 no-dynamic findings, got ${findings.length}');
		assertOptInAndUnfixable("no-dynamic", dir, path, source);

		var clean = Path.join([dir, "Clean.hx"]);
		var cleanSrc =
			'class Box {\n\tpublic var items:Array<Int> = [];\n\tpublic var other:my.pkg.Dynamic = null;\n}\n';
		File.saveContent(clean, cleanSrc);
		if (NoDynamicLint.find(clean, cleanSrc).length != 0)
			throw new Exception("expected 0 no-dynamic findings on clean file");
	}

	static function testNoUntyped(base:String):Void {
		var dir = Path.join([base, "no-untyped"]);
		FileSystem.createDirectory(dir);
		var reflectPath = Path.join([dir, "ReflectSample.hx"]);
		var reflectSource = [
			'import Reflect;',
			'using Reflect;',
			'function read(obj:Any):Any {',
			'\tfinal a = Reflect.field(obj, "x");',
			'\tReflect.setField(obj, "y", a);',
			'\treturn a;',
			'}',
			''
		].join("\n");
		File.saveContent(reflectPath, reflectSource);

		var reflectFindings = NoUntypedLint.find(reflectPath, reflectSource);
		if (reflectFindings.length != 4)
			throw new Exception('expected 4 no-untyped Reflect findings, got ${reflectFindings.length}');
		assertOptInAndUnfixable("no-untyped", dir, reflectPath, reflectSource);

		var untypedPath = Path.join([dir, "UntypedSample.hx"]);
		var untypedSource = [
			'import Reflect;',
			'function raw():Int {',
			'\tuntyped __cpp__("1");',
			'\treturn untyped 2;',
			'}',
			'function r(o:Any):Any return Reflect.field(o, "k");',
			''
		].join("\n");
		File.saveContent(untypedPath, untypedSource);
		var untypedFindings = NoUntypedLint.find(untypedPath, untypedSource);
		if (untypedFindings.length != 4)
			throw new Exception('expected 4 no-untyped (untyped+Reflect) findings, got ${untypedFindings.length}');

		var clean = Path.join([dir, "Clean.hx"]);
		var cleanSrc = [
			'class Sample {',
			'\tpublic var untyped:Bool = false;',
			'\tpublic function f(obj:Sample):Bool {',
			'\t\tfinal local = obj.untyped;',
			'\t\tfinal rec = { untyped: 1 };',
			'\t\tfinal x = MyReflect.field(obj, "a");',
			'\t\tif (local == true && x != null && rec.untyped > 0) return local;',
			'\t\treturn untyped;',
			'\t}',
			'}',
			''
		].join("\n");
		File.saveContent(clean, cleanSrc);
		var cleanFindings = NoUntypedLint.find(clean, cleanSrc);
		if (cleanFindings.length != 0)
			throw new Exception('expected 0 no-untyped findings on clean file, got ${cleanFindings.length}: ${cleanFindings[0].message}');
	}

	static function testNoNullSafetyOff(base:String):Void {
		var dir = Path.join([base, "no-null-safety-off"]);
		FileSystem.createDirectory(dir);
		var path = Path.join([dir, "Sample.hx"]);
		var source = [
			'@:nullSafety(Off)',
			'class BadClass {',
			'\t@:nullSafety(false)',
			'\tpublic var x:Int = 0;',
			'\t@:nullSafety(NullSafetyMode.Off)',
			'\tpublic function m(@:nullSafety(Off) p:Int):Void {',
			'\t\t@:nullSafety(Off)',
			'\t\tfinal y = p + 1;',
			'\t\tfinal z = @:nullSafety(Off) (y + 2);',
			'\t\tif (z > 0) {}',
			'\t}',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		var findings = NoNullSafetyOffLint.find(path, source);
		if (findings.length != 6)
			throw new Exception('expected 6 no-null-safety-off findings, got ${findings.length}');
		assertOptInAndUnfixable("no-null-safety-off", dir, path, source);

		var clean = Path.join([dir, "Clean.hx"]);
		var cleanSrc = [
			'@:nullSafety(Strict)',
			'class GoodClass {',
			'\tpublic function f():Void {',
			'\t\t// @:nullSafety(Off) in a comment is ignored',
			'\t\tfinal s = "@:nullSafety(Off)";',
			'\t\tif (s.length > 0) {}',
			'\t}',
			'}',
			''
		].join("\n");
		File.saveContent(clean, cleanSrc);
		if (NoNullSafetyOffLint.find(clean, cleanSrc).length != 0)
			throw new Exception("expected 0 no-null-safety-off findings on clean file");
	}

	static function testDisposableInterface(base:String):Void {
		var dir = Path.join([base, "disposable"]);
		FileSystem.createDirectory(dir);
		var path = Path.join([dir, "Sample.hx"]);
		var source = [
			'import std.Disposable as D;',
			'class Missing1 {',
			'\tpublic function dispose():Void {}',
			'}',
			'class Missing2 {',
			'\tpublic function dispose() {}',
			'}',
			'class GoodOptionalArg {',
			'\tpublic function dispose(?extra:Int):Void {}',
			'}',
			'class GoodDefaultArg {',
			'\tpublic function dispose(force:Bool = false):Void {}',
			'}',
			'class GoodFull implements std.Disposable {',
			'\tpublic function dispose():Void {}',
			'}',
			'class GoodShort implements Disposable {',
			'\tpublic function dispose():Void {}',
			'}',
			'class GoodAlias implements D {',
			'\tpublic function dispose():Void {}',
			'}',
			'class GoodSub extends GoodFull {',
			'\toverride public function dispose():Void {}',
			'}',
			'class GoodPrivate {',
			'\tprivate function dispose():Void {}',
			'}',
			'class GoodStatic {',
			'\tpublic static function dispose():Void {}',
			'}',
			'class GoodArgs {',
			'\tpublic function dispose(force:Bool):Void {}',
			'}',
			'class GoodReturn {',
			'\tpublic function dispose():Int return 0;',
			'}',
			'extern class GoodExtern {',
			'\tpublic function dispose():Void;',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		var findings = DisposableInterfaceLint.find(path, source);
		if (findings.length != 2)
			throw new Exception('expected 2 disposable-interface findings, got ${findings.length}: ${[for (f in findings) f.className].join(", ")}');
		if (findings[0].className != "Missing1" || findings[1].className != "Missing2")
			throw new Exception('unexpected disposable-interface class names: ${[for (f in findings) f.className].join(", ")}');
		var suppressed = assertOptIn("disposable-interface", dir, path, source), kept = File.getContent(suppressed);
		if (LintCommand.run(["--fix", "--only", "disposable-interface", suppressed]) != 0
			|| File.getContent(suppressed) != kept)
			throw new Exception("disposable-interface --fix ignored @lint:off");
		testDisposableInterfaceFix(dir);
	}

	/** `--fix` ends each header with `implements std.Disposable`, and the result compiles, is formatted and has no finding left. */
	static function testDisposableInterfaceFix(dir:String):Void {
		var path = Path.join([dir, "Fix.hx"]);
		function source(added:String, note:Array<String>):String
			return [
				'interface Named<T> {}',
				'',
				'interface Tagged {}',
				'',
				'class Base {',
				'\tpublic function new() {}',
				'}',
				'',
				'class Plain$added {',
				'\tpublic function new() {}',
				'',
				'\tpublic function dispose():Void {}',
				'}',
				'',
				'class Sub extends Base$added {',
				'\tpublic function dispose() {}',
				'}'
			].concat(note).concat([
				'\tpublic function dispose():Void {}',
				'}',
				'',
				'class Both<T:{x:Int}> extends Base implements Named<{x:Int}> implements Tagged$added {',
				'\tpublic function dispose():Void',
				'\t\tprintln("both");',
				'}',
				'',
				'struct Pair$added {',
				'\tpublic final x:Int;',
				'',
				'\tpublic function dispose():Void {}',
				'}',
				'',
				'function main():Void {}',
				''
			]).join("\n");
		var before = source("", ['', '// é', 'class Noted extends Base {']),
			wanted = source(" implements std.Disposable", [
				'',
				'// é',
				'class Noted extends Base implements std.Disposable {'
			]);
		File.saveContent(path, before);
		if (LintCommand.run(["--fix", "--only", "disposable-interface", path]) != 0)
			throw new Exception("disposable-interface --fix left a finding");
		var fixed = File.getContent(path);
		if (fixed != wanted)
			throw new Exception('disposable-interface --fix wrote:\n$fixed\nwanted:\n$wanted');
		var config = new ProjectFormat().forFile(path);
		if (Formatter.format(before, config) != before || Formatter.format(fixed, config) != fixed)
			throw new Exception('disposable-interface --fix is not formatted:\n$fixed');
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", fixed);
		compiler.compile("Main");
		if (LintCommand.run(["--fix", "--only", "disposable-interface", path]) != 0 || File.getContent(path) != fixed)
			throw new Exception("disposable-interface --fix is not idempotent");

		// A `dispose` that is not the interface's, a type that implements none, and a header `#if` divides are only reported.
		var left = [
			'class Valued {',
			'\tpublic function dispose()',
			'\t\treturn 3;',
			'}',
			'',
			'@:value class Flat {',
			'\tpublic function dispose():Void {}',
			'}',
			'',
			'class Divided #if never extends Base #end {',
			'\tpublic function dispose():Void {}',
			'}',
			''
		].join("\n");
		File.saveContent(path, left);
		if (LintCommand.run(["--fix", "--only", "disposable-interface", path]) != 1 || File.getContent(path) != left)
			throw new Exception('disposable-interface --fix changed what it cannot fix:\n${File.getContent(path)}');
	}

	static function testNanComparison(base:String):Void {
		var dir = Path.join([base, "nan"]);
		FileSystem.createDirectory(dir);
		var path = Path.join([dir, "Sample.hx"]);
		var source = [
			'function check(x:Float):Bool {',
			'\tfinal a = x == Math.NaN;',
			'\tfinal b = x != Math.NaN;',
			'\tfinal c = Math.NaN == x;',
			'\tfinal d = Math.NaN != x;',
			'\tfinal e = x == std.Math.NaN;',
			'\tfinal ok1 = Math.isNaN(x);',
			'\tfinal ok2 = !Math.isNaN(x);',
			'\tfinal ok3 = x == 0.0;',
			'\treturn a || b || c || d || e || ok1 || ok2 || ok3;',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		var findings = NanComparisonLint.find(path, source);
		if (findings.length != 5)
			throw new Exception('expected 5 nan-comparison findings, got ${findings.length}');
		assertOptInAndUnfixable("nan-comparison", dir, path, source);
	}

	static function testDuplicateBranch(base:String):Void {
		var dir = Path.join([base, "dup-branch"]);
		FileSystem.createDirectory(dir);
		var path = Path.join([dir, "Sample.hx"]);
		var source = [
			'class Box {',
			'\tpublic var x:Int = 0;',
			'\tpublic var b:Box;',
			'\tpublic function new(x:Int) {',
			'\t\tthis.x = x;',
			'\t\tthis.b = this;',
			'\t}',
			'\tpublic function check(a:Int, next:() -> Bool, getObj:() -> Box, arr:Array<Int>):Int {',
			'\t\tvar i = 0;',
			'\t\tif (a == 1) {',
			'\t\t\ti = 1;',
			'\t\t} else if (a == 1) {',
			'\t\t\ti = 2;',
			'\t\t}',
			'\t\tif (a > 0) {',
			'\t\t\ti = 3;',
			'\t\t} else {',
			'\t\t\ti = 3;',
			'\t\t}',
			'\t\ti = i;',
			'\t\tthis.x = this.x;',
			'\t\tthis.b.x = this.b.x;',
			'\t\t// Clean cases:',
			'\t\tif (next()) i = 4; else if (next()) i = 5;',
			'\t\tif (a > 10) i = 6; else i = 7;',
			'\t\tarr[i++] = arr[i++];',
			'\t\tgetObj().x = getObj().x;',
			'\t\treturn i;',
			'\t}',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		var findings = DuplicateBranchLint.find(path, source);
		if (findings.length != 5)
			throw new Exception('expected 5 duplicate-branch findings, got ${findings.length}: ${[for (f in findings) f.message].join(" | ")}');
		assertOptInAndUnfixable("duplicate-branch", dir, path, source);
	}

	static function testMathRoundOverflow(base:String):Void {
		var dir = Path.join([base, "math-round-overflow"]);
		FileSystem.createDirectory(dir);
		var path = Path.join([dir, "Sample.hx"]);
		var source = [
			'function check(x:Float, dt:Float):Float {',
			'\tfinal a = Math.round(x * 1000.0) / 1000.0;',
			'\tfinal b = Math.round(x * 1e6) / 1e6;',
			'\tfinal c = std.Math.floor(x * 100.0) / 100.0;',
			'\tfinal d = Int64.fromFloat(Math.round(dt * 1e9));',
			'\tfinal e = std.Int64.fromFloat(Math.max(1, Math.round(dt * 1e9)));',
			'\t// Clean cases:',
			'\tfinal ok1 = x.roundTo(3);',
			'\tfinal ok2 = Math.fround(x * 1e6) / 1e6;',
			'\tfinal ok3 = (dt * 1e9).round().toInt64();',
			'\tfinal ok4 = Math.round(x);',
			'\tfinal ok5 = Math.round(x * 100);',
			'\treturn a + b + c + ok1 + ok2 + ok4 + ok5 + d.toFloat() + e.toFloat() + ok3.toFloat();',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		var findings = MathRoundOverflowLint.find(path, source);
		if (findings.length != 5)
			throw new Exception('expected 5 math-round-overflow findings, got ${findings.length}: ${[for (f in findings) f.message].join(" | ")}');
		assertOptInAndUnfixable("math-round-overflow", dir, path, source);
	}
}
