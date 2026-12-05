import compiler.Frontend;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrSymbol;
import compiler.ir.tools.IrInterpreter;

class EnumInterpreterTypeMain {
	static function main():Void {
		var source = 'enum First { Item(value:Int); } enum Second { Item(value:Int); } '
			+ 'function main():Int { var value:Dynamic = First.Item(1); '
			+ 'return Std.isOfType(value, First) && !Std.isOfType(value, Second) ? 42 : 1; }';
		var program = Frontend.compile(source);
		if (new IrInterpreter(program).run("main") != 42)
			throw "The IR interpreter did not recognize the concrete enum type";
		var changed = false, ofType = IrSymbol.of("__std_is_of_type").id, exact = IrSymbol.of("__std_is_exact_type").id;
		for (index in 0...program.functions.length) {
			var body = program.functions[index].body.thaw(), edited = false;
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.Call && body.aux(row) == ofType) {
					body.setAux(row, exact);
					edited = true;
				}
			if (edited) {
				program.functions[index] = IrFunction.ofBody(body.freeze(true));
				changed = true;
			}
		}
		if (!changed || new IrInterpreter(program).run("main") != 42)
			throw "The IR interpreter did not recognize the exact enum type";
		Sys.println("PASS: enum values retain their type in the IR interpreter");
	}
}
