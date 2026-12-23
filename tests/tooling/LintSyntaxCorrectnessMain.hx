import cli.lint.DisposableInterfaceLint;
import cli.lint.DuplicateBranchLint;
import cli.lint.LintCommand;
import cli.lint.MutexDeferReleaseLint;
import cli.lint.NanComparisonLint;
import cli.lint.NoDynamicLint;
import cli.lint.NoNullSafetyOffLint;
import cli.lint.NoUnsafeCastLint;
import cli.lint.NoUntypedLint;
import compiler.core.InternalError;
import haxe.Exception;
import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * Verifies the 8 opt-in syntax/correctness lint rules:
 * `no-unsafe-cast`, `no-dynamic`, `no-untyped`, `no-null-safety-off`, `disposable-interface`,
 * `nan-comparison`, `duplicate-branch`, and `mutex-defer-release`.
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
			testMutexDeferRelease(base);
		} catch (e:Exception) {
			FileTree.remove(base);
			throw e;
		}
		FileTree.remove(base);
		Sys.println("PASS: LintSyntaxCorrectnessMain");
	}

	static function assertOptInAndUnfixable(rule:String, dir:String, samplePath:String, suppressedSource:String):Void {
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

		var threw = false;
		try {
			LintCommand.run(["--fix", "--only", rule, suppressed]);
		} catch (e:InternalError) {
			threw = e.message.indexOf("has no fix") >= 0;
		}
		if (!threw)
			throw new Exception('expected --fix --only $rule to throw InternalError');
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
			'\tfinal ok2 = (cast x : Foo);',
			'\tfinal ok3 = (cast y : Array<Int>);',
			'\treturn ok1 != null ? ok2 : bad2;',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		var findings = NoUnsafeCastLint.find(path, source);
		if (findings.length != 3)
			throw new Exception('expected 3 no-unsafe-cast findings, got ${findings.length}');
		assertOptInAndUnfixable("no-unsafe-cast", dir, path, source);

		var clean = Path.join([dir, "Clean.hx"]);
		var cleanSrc = 'class Foo {}\nfunction f(x:Any):Foo { final a = cast(x, Foo); return (cast x : Foo); }\n';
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
		var cleanSrc = 'class Box {\n\tpublic var items:Array<Int> = [];\n\tpublic var other:my.pkg.Dynamic = null;\n}\n';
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
			'class Missing3 {',
			'\tpublic function dispose(?force:Bool):Void {}',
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
		if (findings.length != 3)
			throw new Exception('expected 3 disposable-interface findings, got ${findings.length}');
		if (findings[0].className != "Missing1" || findings[1].className != "Missing2"
			|| findings[2].className != "Missing3")
			throw new Exception('unexpected disposable-interface class names: ${[for (f in findings) f.className].join(", ")}');
		assertOptInAndUnfixable("disposable-interface", dir, path, source);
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

	static function testMutexDeferRelease(base:String):Void {
		var dir = Path.join([base, "mutex"]);
		FileSystem.createDirectory(dir);
		var path = Path.join([dir, "Sample.hx"]);
		var source = [
			'interface Lock {',
			'\tfunction acquire():Void;',
			'\tfunction tryAcquire():Bool;',
			'\tfunction release():Void;',
			'}',
			'class Worker {',
			'\tfinal lock:Lock;',
			'\tpublic function new(lock:Lock) this.lock = lock;',
			'\tpublic function bad1(m:Lock):Void {',
			'\t\tm.acquire();',
			'\t}',
			'\tpublic function bad2():Void {',
			'\t\tthis.lock.acquire();',
			'\t}',
			'\tpublic function badLambda(m:Lock):() -> Void {',
			'\t\tm.acquire();',
			'\t\treturn () -> m.release();',
			'\t}',
			'\tpublic function badWrongReceiver(a:Lock, b:Lock):Void {',
			'\t\ta.acquire();',
			'\t\tdefer b.release();',
			'\t}',
			'\tpublic function okDefer(m:Lock):Void {',
			'\t\tm.acquire();',
			'\t\tdefer m.release();',
			'\t}',
			'\tpublic function okDeferBlock():Void {',
			'\t\tthis.lock.acquire();',
			'\t\tdefer { this.lock.release(); }',
			'\t}',
			'\tpublic function okManual(m:Lock):Void {',
			'\t\tm.acquire();',
			'\t\tm.release();',
			'\t}',
			'\tpublic function okTryAcquire(m:Lock):Bool {',
			'\t\treturn m.tryAcquire();',
			'\t}',
			'}',
			''
		].join("\n");
		File.saveContent(path, source);

		var findings = MutexDeferReleaseLint.find(path, source);
		if (findings.length != 4)
			throw new Exception('expected 4 mutex-defer-release findings, got ${findings.length}: ${[for (f in findings) f.receiver].join(", ")}');
		assertOptInAndUnfixable("mutex-defer-release", dir, path, source);
	}
}
