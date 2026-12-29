using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.inspect.IrInterpreter;

/**
 * A constructor leaves out the stores of 0, 0.0 and false its new object holds already, unless a class extends its class: the
 * subclass's `super` runs it on an object the subclass may have written. A warm build lowers it again when a subclass comes or
 * goes, and keeps it, with the functions it is inlined into, when its class gains a field that starts at zero.
 */
class ZeroStoreReuseMain {
	/** `low` is -0.0, whose bits are not a new object's, and `seen` is stored 5 before the body stores 0 in it. */
	static final cellSource =
		"class Cell { public var count:Int = 0; public var seen:Int = 5; public var on:Bool = false; public var low:Float; public function new() { seen = 0; low = -0.0; } }";

	static final subSource = "class Sub extends Cell { public function new() { count = 7; super(); } }";

	static final mainSource =
		"class Main { static function main():Int { var cell = new Cell(); return cell.count * 1000 + cell.seen * 100 + (1.0 / cell.low < 0.0 ? 10 : 0) + (cell.on ? 1 : 0); } }";

	/** `Sub`'s initializers and `super` leave `count` what `Cell`'s own initializer makes it, not the 7 written before. */
	static final extendedMainSource =
		"class Main { static function main():Int { var cell = new Sub(); return cell.count * 1000 + cell.seen * 100 + (1.0 / cell.low < 0.0 ? 10 : 0) + (cell.on ? 1 : 0); } }";

	static function main():Void {
		for (check in [false, true]) {
			var files = ["Cell.hx" => cellSource, "Main.hx" => mainSource], session = newCompiler(files, check);
			run(session.compile("Main"), files, "alone");

			// After the constructor, so that no code the constructor keeps moves in the file.
			var grown = StringTools.replace(cellSource, "low = -0.0; }", "low = -0.0; } public var extra:Int = 0;");
			var before = session.compile("Main");
			update(session, files, "Cell.hx", grown);
			var after = session.compile("Main");
			run(after, files, "with a field that starts at zero");
			// The constructor is inlined here.
			if (!IrFunctionStateEquality.same(named(before, "Main.main"), named(after, "Main.main")))
				throw "Main.main changed when a class it makes gained a field that starts at zero";

			update(session, files, "Sub.hx", subSource);
			update(session, files, "Main.hx", extendedMainSource);
			run(session.compile("Main"), files, "with a subclass");

			update(session, files, "Main.hx", mainSource);
			session.remove("Sub.hx");
			files.remove("Sub.hx");
			run(session.compile("Main"), files, "with the subclass gone");
		}
		Sys.println("PASS: a constructor keeps its zero stores exactly while a class extends its class");
	}

	/** Runs `warm` and compares its module with a fresh compiler's: 10 is `low` still -0.0, everything else zero. */
	static function run(warm:CompileResult, files:Map<String, String>, what:String):Void {
		var fresh = newCompiler(files, false).compile("Main"),
			warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
			freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
		if (warmBytes.compare(freshBytes) != 0)
			throw 'the warm module differs from a fresh one $what (${warmBytes.length} and ${freshBytes.length} bytes)';
		var result:Int = new IrInterpreter(warm.ir).run("Main.main");
		if (result != 10)
			throw 'Main.main gave $result $what';
	}

	static function named(result:CompileResult, name:String):compiler.ir.IrFunction {
		for (fn in result.ir.functions)
			if (fn.name == name)
				return fn;
		throw 'the program has no function $name';
	}

	static function update(session:Compiler, files:Map<String, String>, path:String, source:String):Void {
		files.set(path, source);
		session.update(path, source);
	}

	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: check});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}
}
