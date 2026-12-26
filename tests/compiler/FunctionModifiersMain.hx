import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.core.Diagnostic.CompileError;
import compiler.ir.IrFunction;
import compiler.ir.inspect.IrInterpreter;

/**
 * `inline` and `@:keep` reach the lowered function whatever path the declaration takes: an inferred result or argument, a class method,
 * an abstract method, and a body edit that reuses the validated signatures. Each of these passes copies the function, and they used to
 * drop the modifiers.
 */
class FunctionModifiersMain {
	static function main():Void {
		var session = new Compiler("stdlib");
		session.options = new CompileOptions({inlining: false});
		session.configure("function-modifiers", "function-modifiers", BackendTargets.defines("hl"));
		session.update("Main.hx",
			"import Edited.Length; "
			+ "inline function inlineExplicit():Int return 1; "
			+ "inline function inlineInferred() return 2; "
			+ "inline function inlineArgument(value = 3):Int return value; "
			+ "@:keep function keptExplicit():Int return 4; "
			+ "@:keep function keptInferred() return 5; "
			+ "@:keep function keptVoid() {} "
			+ "@:keep function keptArgument(value = 6):Int return value; "
			+ "class C { public static inline function inlineExplicit():Int return 7; public static inline function inlineInferred() return 8; "
			+ "@:keep public static function keptInferred() return 9; } "
			+ "abstract Meters(Int) { public inline function new(value:Int) this = value; public inline function raw():Int return this; "
			+ "public static inline function zero():Int return 0; @:keep public static function kept():Int return 10; } "
			+ "function main():Int return inlineExplicit() + inlineInferred() + inlineArgument() + C.inlineExplicit() + C.inlineInferred() "
			+ "+ new Meters(1).raw() + Meters.zero() + Edited.inlineMethod() + Length.zero();");
		session.update("Edited.hx", edited(1));
		var inlined = [
			"Main.inlineExplicit",
			"Main.inlineInferred",
			"Main.inlineArgument",
			"C.inlineExplicit",
			"C.inlineInferred",
			"Meters.zero",
			"Edited.inlineMethod",
			"Length.zero"
		];
		var kept = [
			"Main.keptExplicit",
			"Main.keptInferred",
			"Main.keptVoid",
			"Main.keptArgument",
			"C.keptInferred",
			"Meters.kept",
			"Edited.keptMethod",
			"Length.kept"
		];
		// Abstract instance members are lowered as their (non-generic) specializations.
		for (name in ["Meters.new", "Meters.raw"])
			inlined.push("$" + 'generic:$name[]<>');
		check(session.compile("Main").ir.functions, "initial build", inlined, kept);
		// Only explicitly typed bodies of Edited.hx change, so the semantic program is reused with the new bodies.
		session.update("Edited.hx", edited(2));
		check(session.compile("Main").ir.functions, "body edit", inlined, kept);
		checkUncalledLocalInline();
		checkFunctionTypeSyntax();
		checkBaseStaticWarmReuse();
		Sys.println("PASS: inline and @:keep survive inferred signatures, class and abstract methods, and body edits");
	}

	/** Uncalled local inline functions are still type-checked at their declaration, matching Haxe. */
	static function checkUncalledLocalInline():Void {
		var badReturn = new Compiler("stdlib");
		badReturn.update("Main.hx",
			'function main():Int { inline function bad(x:Int):Int return "wrong"; return 42; }');
		var failed = false;
		try {
			badReturn.compile("Main");
		} catch (_:CompileError) {
			failed = true;
		}
		expect(failed, "an uncalled local inline function with a bad return type must fail");

		var badName = new Compiler("stdlib");
		badName.update("Main.hx",
			"function main():Int { inline function bad(x) return unknownIdentifier; return 42; }");
		failed = false;
		try {
			badName.compile("Main");
		} catch (_:CompileError) {
			failed = true;
		}
		expect(failed, "an uncalled local inline function referencing an unknown name must fail");

		var ok = new Compiler("stdlib");
		ok.update("Main.hx",
			"function main():Int { inline function unusedTyped(x:Int):Int return x + 1; "
			+ "inline function unusedUntyped(a, b) return a + b; "
			+ "inline function add(x:Int, y:Int):Int return x + y; return add(40, 2); }");
		expect(new IrInterpreter(ok.compile("Main").ir).run("Main.main") == 42,
			"valid uncalled and called local inline functions must compile and run");
	}

	/** Optional-argument arrow types (`?Int->Int`) and parenthesized function results (`Int->(Int->Int)`). */
	static function checkFunctionTypeSyntax():Void {
		var session = new Compiler("stdlib");
		session.update("Main.hx",
			"function applyOpt(f:?Int->Int):Int return f() + f(10);\n"
			+ "function applyTwoOpt(f:Int->?Int->Int):Int return f(10) + f(10, 5);\n"
			+ "function applyCurried(f:Int->(Int->Int)):Int return f(20)(22);\n"
			+ "function applyParen(f:(Int->Int)):Int return f(40);\n"
			+ "function main():Int {\n"
			+ "  var a = applyOpt((?x:Int = 5) -> x);\n"
			+ "  var b = applyTwoOpt((x:Int, ?y:Int = 2) -> x + y);\n"
			+ "  var c = applyCurried((x:Int) -> (y:Int) -> x + y);\n"
			+ "  var d = applyParen((x:Int) -> x + 2);\n"
			+ "  return a == 15 && b == 27 && c == 42 && d == 42 ? 42 : 0;\n"
			+ "}");
		expect(new IrInterpreter(session.compile("Main").ir).run("Main.main") == 42,
			"function type syntax (?T->U and T->(U->V)) must parse, type, and run");
	}

	/** Editing a base class static must not invalidate a subclass's static calls on warm rebuilds. */
	static function checkBaseStaticWarmReuse():Void {
		var session = new Compiler("stdlib");
		session.update("Base.hx",
			"class Base { public function new() {} public static function helper():Int return 1; }");
		session.update("Derived.hx",
			"class Derived extends Base { public static function own():Int return 42; public static function use():Int return Derived.own(); }");
		session.update("Main.hx", "function main():Int return Derived.use();");
		expect(new IrInterpreter(session.compile("Main").ir).run("Main.main") == 42, "initial base-static build");
		session.update("Base.hx",
			"class Base { public function new() {} public static function helper():Int return 2; public static function own():Int return 99; }");
		var warm = session.compile("Main");
		for (entry in warm.invalidations)
			expect(entry.artifact != "Derived.use",
				"editing Base statics must not retype Derived.use, got: " + warm.invalidations);
		expect(new IrInterpreter(warm.ir).run("Main.main") == 42, "warm base-static build");
	}

	static function edited(revision:Int):String
		return 'class Edited { public static inline function inlineMethod():Int return $revision; '
			+ '@:keep public static function keptMethod():Int return $revision; } '
			+ 'abstract Length(Int) { public static inline function zero():Int return $revision; '
			+ '@:keep public static function kept():Int return $revision; }';

	static function check(functions:Array<IrFunction>, phase:String, inlined:Array<String>, kept:Array<String>):Void {
		var byName = [for (fn in functions) fn.name => fn];
		for (name in inlined)
			expect(byName.exists(name) && byName.get(name).inlineHint, '$phase: $name should carry the inline hint');
		for (name in kept)
			expect(byName.exists(name) && byName.get(name).retention == IrRetention.Keep,
				'$phase: $name should be kept');
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
