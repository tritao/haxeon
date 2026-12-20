import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.core.Diagnostic.CompileError;

/**
 * `Any` is an opaque top type (`abstract Any(Dynamic)`): any non-`Void` value converts
 * implicitly to `Any`, while untyped field access and implicit downcasts are rejected at
 * compile time. Narrowing with `is`, explicit `cast`, equality, interpolation and `Null<Any>`
 * all work at compile time and runtime.
 */
class SafeAnyMain {
	static final runtimeSource = '
class Foo {
	public final label:String;
	public function new(label:String) this.label = label;
}

struct Point {
	public final x:Int;
	public final y:Int;
}

enum Color {
	Red;
	Rgb(r:Int, g:Int, b:Int);
}

abstract UserId(Int) from Int to Int {}

function wrap<T>(value:T):Any
	return value;

function main():Int {
	var x:Any = 42;
	if (cast(x, Int) != 42) return 1;
	var fromUntypedCast:Int = cast x;
	if (fromUntypedCast != 42) return 2;
	if (\'$$x\' != "42") return 3;

	x = 3.5;
	if (cast(x, Float) != 3.5) return 4;

	x = true;
	if (cast(x, Bool) != true) return 5;

	x = "hello";
	if (\'$$x\' != "hello") return 6;
	var narrowed = "";
	if (x is String) {
		var s:String = x;
		narrowed = s;
	}
	if (narrowed != "hello") return 7;
	var s1:String = cast x;
	var s2:String = cast(x, String);
	if (s1 != "hello" || s2 != "hello") return 8;

	var y:Any = "hello";
	if (!(x == y) || x != y) return 9;
	if (!(x == "hello")) return 10;

	var foo = new Foo("ok");
	x = foo;
	if (!(x is Foo)) return 11;
	var fooLabel = "";
	if (x is Foo) {
		fooLabel = x.label;
	}
	if (fooLabel != "ok") return 12;
	var fooAgain:Any = foo;
	if (!(x == fooAgain)) return 13;

	var pt = new Point(3, 4);
	x = pt;
	var ptBack:Point = cast x;
	if (ptBack.x != 3 || ptBack.y != 4) return 14;

	x = Color.Rgb(1, 2, 3);
	var cBack:Color = cast x;
	var sum = switch cBack {
		case Rgb(r, g, b): r + g + b;
		case Red: 0;
	};
	if (sum != 6) return 15;

	var id:UserId = 99;
	x = id;
	if (cast(x, Int) != 99) return 16;

	var wrapped:Any = wrap("generic");
	if (!(wrapped is String) || cast(wrapped, String) != "generic") return 17;

	var opt:Null<Any> = null;
	if (opt != null) return 18;
	if (\'$$opt\' != "null") return 19;
	opt = 7;
	if (opt == null || cast(opt, Int) != 7) return 20;
	var maybeInt:Null<Int> = null;
	opt = maybeInt;
	if (opt != null) return 21;
	maybeInt = 11;
	opt = maybeInt;
	if (opt == null || cast(opt, Int) != 11) return 22;
	var optStr:Null<Any> = "nullable-any";
	if (optStr != null && optStr is String) {
		var ns:String = optStr;
		if (ns != "nullable-any") return 23;
	} else {
		return 24;
	}

	return 0;
}
';

	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Strict)]});
		compiler.update("Main.hx", runtimeSource);
		var code = GeneratedProgramRunner.exitCode(compiler.compile("Main"));
		if (code != 0)
			throw 'SafeAny runtime fixture failed with exit code $code';

		expectRejected("untyped method call on Any",
			'
function main():Int {
	var x:Any = "hello";
	x.foo();
	return 0;
}
');
		expectRejected("untyped field read on Any",
			'
function main():Int {
	var x:Any = "hello";
	var n = x.length;
	return n;
}
');
		expectRejected("implicit downcast from Any to String",
			'
function main():Int {
	var x:Any = "hello";
	var s:String = x;
	return s.length;
}
');
		expectRejected("implicit downcast from Any to Int",
			'
function main():Int {
	var x:Any = 42;
	var n:Int = x;
	return n;
}
');
		expectRejected("implicit conversion from Void to Any",
			'
function noop():Void {}
function main():Int {
	var x:Any = noop();
	return 0;
}
');
		expectRejected("null assigned to non-null Any in strict mode",
			'
function main():Int {
	var x:Any = null;
	return 0;
}
');

		Sys.println("PASS: Any is an opaque top type with implicit @:from, no untyped access or implicit downcast");
	}

	static function expectRejected(label:String, source:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Strict)]});
		compiler.update("Main.hx", source);
		try {
			compiler.compile("Main");
		} catch (_:CompileError) {
			return;
		}
		throw '$label: expected compile-time error';
	}
}
