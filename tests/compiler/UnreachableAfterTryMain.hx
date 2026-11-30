import compiler.Compiler;
import compiler.core.Diagnostic;
import compiler.runtime.CompilerIntrinsics;

/**
 * A statement after a `try` whose every branch returns or throws is unreachable, which Haxe accepts: Haxeon warns once
 * (`W1007`) and types the rest of the block. Any other unreachable statement stays the error `E1012`.
 */
class UnreachableAfterTryMain {
	static function main():Void {
		var compiler = new Compiler(null, CompilerIntrinsics.configuration());
		compiler.update("Main.hx", [
			"function main():Int {",
			"  try { return 1; } catch (error:Dynamic) { return 2; }",
			"  var after = 3;",
			"  return after;",
			"}"
		].join("\n"));
		var warnings = [for (warning in compiler.warnings(compiler.compile("Main").moduleNames)) if (warning.code
			== "W1007") warning];
		if (warnings.length != 1 || !StringTools.startsWith(warnings[0].span.file.text.substring(warnings[0].span.start,
			warnings[0].span.end), "var after = 3"))
			throw 'expected one W1007 at the first statement after the try, got ${describe(warnings)}';
		for (source in [
			"function main():Int { return 1; var after = 2; }",
			"function main():Int { if (true) return 1; else throw 'x'; var after = 2; }"
		]) {
			compiler.update("Main.hx", source);
			var code = try {
				compiler.compile("Main");
				"none";
			} catch (error:compiler.core.Diagnostic.CompileError) error.diagnostic.code;
			if (code != "E1012")
				throw 'code after a return outside a try is still E1012, got $code for $source';
		}
		Sys.println("PASS: code after a returning try warns and builds; other unreachable code is still an error");
	}

	static function describe(diagnostics:Array<Diagnostic>):String
		return '[' + [for (diagnostic in diagnostics) diagnostic.format()].join("; ") + ']';
}
