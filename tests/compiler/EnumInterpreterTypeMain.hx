import compiler.Frontend;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.inspect.IrInterpreter;

class EnumInterpreterTypeMain {
	static function main():Void {
		var source = 'enum First { Item(value:Int); } enum Second { Item(value:Int); } '
			+ 'function main():Int { var value:Dynamic = First.Item(1); '
			+ 'return value is First && !(value is Second) ? 42 : 1; }';
		var program = Frontend.compile(source);
		if (new IrInterpreter(program).run("Main.main") != 42)
			throw "The IR interpreter did not recognize the concrete enum type";
		var changed = false, ofType = IrSymbol.of("__std_is_of_type").id, exact = IrSymbol.of("__std_is_exact_type").id;
		for (index in 0...program.functions.length) {
			var edit = IrBodyEdit.openCopy(program.functions[index].body), body = edit.acquire(), edited = false;
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.Call && body.aux(row) == ofType) {
					body.setAux(row, exact);
					edited = true;
				}
			if (edited) {
				program.functions[index] = IrFunction.ofBody(edit.publish(true));
				changed = true;
			} else
				edit.discard();
		}
		if (!changed || new IrInterpreter(program).run("Main.main") != 42)
			throw "The IR interpreter did not recognize the exact enum type";
		println("PASS: enum values retain their type in the IR interpreter");
	}
}
