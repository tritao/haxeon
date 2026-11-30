import compiler.Compiler;
import compiler.WarningRule;
import compiler.core.Diagnostic;
import compiler.runtime.CompilerIntrinsics;

/**
 * W1006: a private declaration its module never names warns (`PrivateDeclarationChecker`): a private module-level variable, a
 * private type, a private member of an abstract, an enum or a private class. A name written anywhere else in the module, even in
 * an interpolated string or an inactive `#if` branch, keeps it unreported, and so do members the compiler calls itself.
 */
class UnusedPrivatesMain {
	static function main():Void {
		var compiler = new Compiler(null, CompilerIntrinsics.configuration());
		compiler.update("Main.hx", [
			"private var counter = 0;",
			"private var used = 1;",
			"private class Hidden {",
			"  public function new() {}",
			"  function neverCalled() {}",
			"  function called() {}",
			"  function run() called();",
			"}",
			"private typedef Shape = {x:Int};",
			"enum Op {",
			"  Add;",
			"  public function label():String return 'op';",
			"  function helper():Int return 1;",
			"}",
			"abstract Meters(Float) {",
			"  public function new(v:Float) this = v;",
			"  function half():Float return this / 2;",
			"  @:op(A + B) static function plus(a:Meters, b:Meters):Meters return new Meters(1);",
			"  public function shown():String return '${twice()}';",
			"  function twice():String return 'two';",
			"  function get_size():Float return this;",
			"}",
			"function main():Int {",
			"  #if never_defined",
			"  trace(counter);",
			"  #end",
			"  return used + Add.label().length + new Meters(1).shown().length;",
			"}"
		].join("\n"));
		var result = compiler.compile("Main"),
			warnings = [for (warning in compiler.warnings(result.moduleNames)) if (warning.code == "W1006") warning],
			messages = [for (warning in warnings) warning.message].join("; "),
			expected = [
				"Unused private type Hidden",
				"Unused private method neverCalled",
				"Unused private method run",
				"Unused private type Shape",
				"Unused private method helper",
				"Unused private method half"
			].join("; ");
		if (messages != expected)
			throw 'expected $expected, got ${describe(warnings)}';
		for (warning in warnings) {
			var name = warning.message.split(" ").pop();
			if (warning.span.file.text.substring(warning.span.start, warning.span.end) != name)
				throw 'the warning for $name is not at its name: ${warning.format()}';
		}
		compiler.options = compiler.options.withWarnings([WarningRule.parse("unused-private=off")]);
		if (compiler.warnings(result.moduleNames).filter(warning -> warning.code == "W1006").length != 0)
			throw "the rule unused-private=off did not silence W1006";
		Sys.println("PASS: unused private declarations warn at their names; any other mention in the module keeps them quiet");
	}

	static function describe(diagnostics:Array<Diagnostic>):String
		return '[' + [for (diagnostic in diagnostics) diagnostic.format()].join("; ") + ']';
}
