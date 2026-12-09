import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * W1008: a local named as a built-in type with statics hides them in its scope (`Int64.MAX` there names the local), so the
 * parser warns at the local's name. A local named as a built-in type without statics hides nothing and is not reported.
 */
class HiddenBuiltinTypeMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", [
			"function twice(Int64:Int):Int return Int64 * 2;",
			"function main():Int {",
			"  var UInt8 = 4;",
			"  function UInt16():Int return 1;",
			"  var Iterator = 2;",
			"  return twice(UInt8) + UInt16() + Iterator;",
			"}"
		].join("\n"));
		var warnings = [for (warning in compile(compiler)) if (warning.code == "W1008") warning];
		var expected = [
			"The parameter Int64 hides the built-in type Int64: Int64.MIN here names the parameter",
			"The local UInt8 hides the built-in type UInt8: UInt8.MIN here names the local",
			"The local function UInt16 hides the built-in type UInt16: UInt16.MIN here names the local function"
		];
		var messages = [for (warning in warnings) warning.message];
		messages.sort(Reflect.compare);
		expected.sort(Reflect.compare);
		if (messages.join("; ") != expected.join("; "))
			throw 'expected ${expected.join("; ")}, got ${describe(warnings)}';
		for (warning in warnings) {
			var name = warning.message.split(" ")[warning.message.indexOf("The local function") == 0 ? 3 : 2];
			if (!warning.severity.match(Warning)
				|| warning.span.file.text.substring(warning.span.start, warning.span.end) != name)
				throw 'the warning for $name is not a warning at its name: ${warning.format()}';
		}
		Sys.println("PASS: a local that hides a built-in type's statics warns at its name");
	}

	static function compile(compiler:Compiler):Array<Diagnostic>
		return compiler.warnings(compiler.compile("Main").moduleNames);

	static function describe(diagnostics:Array<Diagnostic>):String
		return '[' + [for (diagnostic in diagnostics) diagnostic.format()].join("; ") + ']';
}
