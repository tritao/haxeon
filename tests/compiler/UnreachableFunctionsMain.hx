import compiler.Compiler;
import compiler.runtime.CompilerIntrinsics;
import compiler.service.UnreachableFunctions;

/**
 * `UnreachableFunctions` (the `unreachable` lint): the source functions a program's entry never runs. A generic function counts
 * through its specializations (`IrFunctionKind.GenericSpecialization` names it), a method through a reached override, and a
 * function a host calls by name is reached when the compile exports it; `@:keep` keeps one. A function nothing names is never typed and is reported
 * as well.
 */
class UnreachableFunctionsMain {
	static function main():Void {
		var compiler = new Compiler(null, CompilerIntrinsics.configuration());
		compiler.options = compiler.options.withInlining(false);
		compiler.update("Main.hx", [
			"class Main {",
			"  public static function main():Int {",
			"    var base:Base = new Big();",
			"    return base.size() + first([1]) + Meters.of(2).value() + helper() + modFn() + app.Tools.used();",
			"  }",
			"  public static function tick():Int return later();",
			"  static function later():Int return 1;",
			"  static function helper():Int return 1;",
			"  static function neverCalled():Int return 2;",
			"  static function first<T>(xs:Array<T>):Int return xs.length;",
			"  static function unusedGeneric<T>(x:T):Int return 0;",
			"  @:keep static function kept():Int return 3;",
			"}",
			"class Base { public function new() {} public function size():Int return 1; }",
			"class Big extends Base { public function new() super(); override public function size():Int return 2; }",
			"class Box { public function new() {} public function unusedMethod():Int return 3; }",
			"abstract Meters(Int) {",
			"  public function new(v:Int) this = v;",
			"  public static function of(v:Int):Meters return new Meters(v);",
			"  public function value():Int return this;",
			"  public function unusedAbs():Int return this;",
			"}",
			"function modFn():Int return 5;",
			"function unusedModFn():Int return 6;"
		].join("\n"));
		compiler.update("app/Tools.hx", [
			"package app;",
			"class Tools { public static function used():Int return 1; public static function unused():Int return 2; }"
		].join("\n"));
		compiler.setExportedFunctions(["Main.tick"]);
		var result = compiler.compile("Main"),
			found = UnreachableFunctions.find(compiler, result, "Main", result.moduleNames),
			names = [for (unreached in found) unreached.name].join(", "),
			expected =
				"Main.neverCalled, Main.unusedGeneric, Box.new, Box.unusedMethod, Meters.unusedAbs, Main.unusedModFn, "
				+ "app.Tools.unused";
		if (names != expected)
			throw 'expected $expected, got $names';
		for (unreached in found) {
			var written = unreached.span.file.text.substring(unreached.span.start, unreached.span.end);
			if (written != unreached.name.split(".").pop())
				throw 'the report for ${unreached.name} is not at its name: "$written"';
		}
		// Without `tick` exported, what only it runs is unreachable too.
		compiler.setExportedFunctions([]);
		var withoutExports = compiler.compile("Main"),
			withoutHost = [for (unreached in UnreachableFunctions.find(compiler, withoutExports, "Main",
				withoutExports.moduleNames)) unreached.name];
		if (withoutHost.indexOf("Main.tick") < 0 || withoutHost.indexOf("Main.later") < 0)
			throw 'without its export, tick and later are unreachable: $withoutHost';
		Sys.println("PASS: unreachable functions are the declared ones no entry, override, specialization or @:keep reaches");
	}
}
