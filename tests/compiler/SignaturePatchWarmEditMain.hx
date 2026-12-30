import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;

/**
 * An editor edits a body of one module and then a class's fields in another. The first module's other declarations are
 * parsed again, saying the same, and the second edit patches the class into the kept declarations. Every analysis, under
 * `--check-reuse`, must report what a fresh one reports, also once an edit has moved those declarations.
 */
class SignaturePatchWarmEditMain {
	static function holder(fields:String):String
		return 'class Holder { public var value:Int = 1; $fields public function new() {} }';

	/** Declarations that are not classes come before the body the edits change. */
	static function unit(above:String, body:String):String
		return above
			+ "interface Shape { function area():Int; }\n"
			+ "enum Expr { Lit(v:Int); Neg(e:Expr); }\n"
			+ "typedef Point = { var x:Int; }\n"
			+ "class Square implements Shape { public function new() {} public function area():Int return 4; }\n"
			+ "class Unit { public static function run():Int {\n"
			+ "var holder = new Holder(), shape:Shape = new Square(), point:Point = {x: 1}, expr = Neg(Lit(2));\n"
			+ body
			+ "\nreturn holder.value + shape.area() + point.x + switch expr { case Lit(v): v; case Neg(_): 0; };\n} }";

	static final MAIN = "class Main { static function main():Int return Unit.run(); }";

	static function main():Void {
		var files:Map<String, String> = [
			"Main.hx" => MAIN,
			"Holder.hx" => holder(""),
			"Unit.hx" => unit("", "")
		];
		var session = compilerOf(files, true);
		expect(session, files, "the first analysis", false);

		function edit(label:String, path:String, text:String, fails:Bool):Void {
			files.set(path, text);
			session.update(path, text);
			expect(session, files, label, fails);
		}

		edit("a use of a field not declared yet", "Unit.hx", unit("", "holder.value += holder.first;"), true);
		edit("the field is declared", "Holder.hx", holder("public var first:Int = 2;"), false);
		edit("another body edit", "Unit.hx", unit("", "holder.value += holder.first + holder.second;"), true);
		edit("another field", "Holder.hx", holder("public var second:Int = 3; public var first:Int = 2;"), false);
		// The declarations move, so the kept ones are not the written ones.
		edit("lines above the declarations", "Unit.hx", unit("\n\n", "holder.value += holder.second + holder.third;"),
			true);
		edit("a third field", "Holder.hx",
			holder("public var second:Int = 3; public var first:Int = 2; public var third:Int = 4;"), false);
		edit("a field removed", "Holder.hx", holder("public var first:Int = 2;"), true);
		Sys.println("OK");
	}

	/** Analyzes `session`, which holds `files`, and compares what it reports with what a fresh analysis of them reports. */
	static function expect(session:Compiler, files:Map<String, String>, label:String, fails:Bool):Void {
		var warm = errors(session), fresh = errors(compilerOf(files, false));
		if (warm != fresh)
			throw '$label: the warm analysis reports "$warm", a fresh one "$fresh"';
		if ((warm != "") != fails)
			throw '$label: ${fails ? "no error" : warm}';
	}

	static function errors(compiler:Compiler):String {
		try {
			compiler.analyze("Main", null, {tolerateUnresolved: true});
		} catch (error:CompileError) {
			return [
				for (diagnostic in error.diagnostics)
					diagnostic.span.file.path + ":" + diagnostic.span.start + " " + diagnostic.message
			].join("; ");
		}
		return [
			for (module in compiler.modules)
				for (diagnostic in module.diagnostics)
				diagnostic.span.file.path + ":" + diagnostic.span.start + " " + diagnostic.message
		].join("; ");
	}

	static function compilerOf(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({checkReuse: check});
		compiler.analysisOnly = true;
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
