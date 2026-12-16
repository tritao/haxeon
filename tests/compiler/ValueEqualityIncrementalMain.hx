import compiler.Compiler;
import compiler.ir.inspect.IrInterpreter;

/** A cached caller must pick up a value type's added comparison field. */
class ValueEqualityIncrementalMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("std/Equatable.hx", "package std;\n\ninterface Equatable {}");
		compiler.update("Point.hx",
			"struct Point implements Equatable { public var x:Int; public function new(seed:Int) x = seed % 2; }");
		compiler.update("Main.hx",
			"function main():Int { var a = new Point(1); var b = new Point(3); return a == b ? 1 : 2; }");
		var first = compiler.compile("Main");
		if (new IrInterpreter(first.ir).run("Main.main") != 1)
			throw "value equality did not compare the original field";
		compiler.update("Point.hx",
			"struct Point implements Equatable { public var x:Int; public var y:Int; public function new(seed:Int) { x = seed % 2; y = seed; } }");
		var changed = compiler.compile("Main");
		if (new IrInterpreter(changed.ir).run("Main.main") != 2)
			throw "value equality retained a stale field list after a layout edit";
		var declared = new Compiler("stdlib");
		declared.update("std/Equatable.hx", "package std;\n\ninterface Equatable {}");
		declared.update("Record.hx", "class Record { public var x:Int; public function new(seed:Int) x = seed % 2; }");
		declared.update("Main.hx",
			"function main():Int { var a = new Record(1); var b = new Record(3); return a == b ? 1 : 2; }");
		if (new IrInterpreter(declared.compile("Main").ir).run("Main.main") != 2)
			throw "classes must compare by identity";
		declared.update("Record.hx",
			"class Record { public var x:Int; public var y:Int; public function new(seed:Int) { x = seed % 2; y = seed; } }");
		if (new IrInterpreter(declared.compile("Main").ir).run("Main.main") != 2)
			throw "class identity changed after a field layout edit";
		Sys.println("PASS: value equality follows incremental changes to its fields");
	}
}
