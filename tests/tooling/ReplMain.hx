import compiler.Compiler;
import compiler.service.Repl;
import std.code.LoadedModule;

class ReplMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Math.hx", "function add(a:Int, b:Int):Int { return a + b; }");
		compiler.update("Main.hx", "function main():Int { return 0; }");
		compiler.compile("Main");
		var program = new Repl(compiler).compileInt("Math.add(20, 22)"),
			loaded = LoadedModule.load(program.bytes, program.identity).unwrap();
		if (loaded.callInt(loaded.requireFunctionId(program.entry)) != 42)
			throw "REPL expression returned the wrong result";
		loaded.dispose();
		if (compiler.modules.exists("__repl__"))
			throw "REPL compilation mutated the live compiler modules";
		Sys.println("PASS: compiler-backed integer REPL expression executed");
	}
}
