import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.types.analysis.Scope;

class FinalLocalMain {
	static function main():Void {
		var scope = new Scope(), nested = new Scope(scope), span = new SourceFile("names.hx", "x").span(0, 1);
		for (id in 0...102) {
			var name = "x" + id, local = (id % 2 == 0 ? scope : nested).define(name, TInt, span).local;
			if (local.text != "$l" + id + ":" + name || local.sourceName != name)
				throw 'Incorrect local name at $id';
		}
		if (new Scope().define("x", TInt, span).local.text != "$l0:x")
			throw "Local numbering must restart for a new root";
		for (body in [
			"final a = 1, b:Int = a + 1; return b;",
			"final a = 1; if (true) { var a = 2; a++; } return a;",
			"final a = [1]; a[0] = 2; return a[0];",
			"var f = function():Int return 1; f = function():Int return 2; return f();"
		])
			Frontend.compile("function main():Int { " + body + " }");
		for (body in [
			"final a = 1, b = 2; b = 3;",
			"final a = 1; a++;",
			"final a = 1; a += 2;",
			"final a = 1; var f = function() { a = 2; };",
			"final a = 1; if (true) a = 2;",
			"function f():Int return 1; f = null;"
		]) {
			try {
				Frontend.compile("function main():Int { " + body + " return 0; }");
			} catch (error:CompileError) {
				if (error.diagnostic.code == "E1026")
					continue;
				throw error;
			}
			throw "Accepted a write to a final local or a local function: " + body;
		}
		Sys.println("PASS: local final declarations, local functions and immutable bindings");
	}
}
