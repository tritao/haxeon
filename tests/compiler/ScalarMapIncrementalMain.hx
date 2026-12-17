import compiler.Compiler;
import compiler.ir.IrOpcode;

/** Cached map operations must retain the typer's selected physical owner. */
class ScalarMapIncrementalMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Other.hx", "class Other { public static function code():Int return 42; }");
		compiler.update("Main.hx", 'import std.collections.HashMap; function main():Int { '
			+ 'var map:Map<Float,Int> = new Map(); map.set(Math.NaN, 7); map.set(Math.NaN, 8); '
			+ 'var native:Map<Int,Int> = new Map(); native.set(1, 9); '
			+ 'var generic:HashMap<Int,Int> = new HashMap(); generic.set(1, 10); '
			+ 'return map.size()==1 && map.get(Math.NaN)==8 && native.get(1)==9 && generic.get(1)==10 ? Other.code() : 1; }');
		if (GeneratedProgramRunner.exitCode(compiler.compile("Main")) != 42) throw "initial map specialization failed";
		compiler.update("Other.hx", "class Other { public static function code():Int return 41; }");
		if (GeneratedProgramRunner.exitCode(compiler.compile("Main")) != 41)
			throw "incremental map owner selection failed";
		compiler.update("Main.hx", 'function main():Int { '
			+ 'var a = [for (i in 0...100) i => i]; var b = [for (k => v in a) k => v + 1]; '
			+ 'var c = ["a"=>1,"b"=>2,"c"=>3,"d"=>4,"e"=>5]; return (b.get(36) ?? 0) + (c.get("e") ?? 0); }');
		checkHints(compiler, 3);
		compiler.update("Main.hx", 'function main():Int { '
			+ 'var a = [for (i in 0...100) if (i < 2) i => i]; var b = [for (i in 0...100) i % 2 => i]; '
			+ 'var c = [1=>1,1=>2,1=>3,1=>4,1=>5]; var d = [for (i in [1,1,1,1,1]) i => i]; '
			+ 'return a.size() + b.size() + c.size() + d.size() + 36; }');
		checkHints(compiler, 0);
		Sys.println("PASS: map owners remain consistent across incremental compilation");
	}

	static function checkHints(compiler:Compiler, expected:Int):Void {
		var result = compiler.compile("Main"), hints = 0;
		for (fn in result.ir.functions) {
			var body = fn.body;
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.Call && StringTools.endsWith(body.symbol(row).name, ".reserve"))
					hints++;
		}
		if (hints != expected) throw 'Expected $expected map capacity hints, got $hints';
		if (new compiler.ir.inspect.IrInterpreter(result.ir).run("Main.main") != 42)
			throw "map capacity hint changed the interpreted result";
		if (GeneratedProgramRunner.exitCode(result) != 42) throw "map capacity hint changed the result";
	}
}
