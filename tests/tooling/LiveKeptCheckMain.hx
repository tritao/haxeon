import compiler.Frontend;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.incremental.HlLoweredFunction;
import compiler.backend.hl.incremental.HlPublishedFunctions;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.backend.hl.lower.HlLower;
import runtime.ValueText;

/**
 * A compile that checks its reuse lowers every function a live build keeps again and compares it with the kept one. This shows the check can
 * fail: a kept entry with one operand changed must be reported by name, and the same entries unchanged must pass.
 */
class LiveKeptCheckMain {
	static function main():Void {
		checkOpcodeComparison();
		var program = Frontend.compile("function value():Int return 7; function main():Int return value() + 1;");
		var layout:Map<String, Int> = [];
		HlLower.lower(program, layout);
		var symbols = new HlSymbolTable(), cache = new HlPublishedFunctions();
		HlLower.lowerStableMeasured(program, symbols, layout, [], null, 0, true, cache, false, true);
		HlLower.lowerStableMeasured(program, symbols, layout, [], null, 0, true, cache, false, true, null,
			true);
		println("PASS: kept functions lower to the same code again");
		var entry = cache.entries.get(Frontend.functionName("value"));
		if (entry == null)
			throw "missing entry";
		var opcodes = entry.fn.opcodes.copy(), mutated = false;
		for (index in 0...opcodes.length)
			switch opcodes[index] {
				case LoadInt(destination, constant) if (!mutated):
					opcodes[index] = LoadInt(destination, constant + 1);
					mutated = true;
				default:
			}
		if (!mutated)
			throw "no integer load to change in value()";
		var wrong = new HlFunction(entry.fn.type, entry.fn.functionIndex, entry.fn.registers, opcodes,
			entry.fn.debugLocations, entry.fn.debugAssignments);
		var name = Frontend.functionName("value");
		cache.entries.set(name, HlLoweredFunction.recorded(name, entry.source, wrong, [], []));
		var message:Null<String> = null;
		try
			HlLower.lowerStableMeasured(program, symbols, layout, [], null, 0, true, cache, false, true,
				null, true)
		catch (error:Dynamic)
			message = ValueText.of(error);
		if (message == null || !message.contains('kept function $name') || !message.contains("opcode"))
			throw 'a wrong kept opcode must be reported by name, got: $message';
		println("PASS: a wrong kept function is reported by name");
	}
	static function checkOpcodeComparison():Void {
		var left:Array<HlInstruction> = [Jump(0), Label(0), CallN(0, 3, [1, 2]), LoadBool(0, true)];
		var right:Array<HlInstruction> = [Jump(1), Label(1), CallN(0, 3, [1, 2]), LoadBool(0, true)];
		var functionOf = (ops:Array<HlInstruction>) -> new HlFunction(0, 0, [], ops);
		var compare = (ops:Array<HlInstruction>) -> compiler.backend.hl.HlFunctionEquality
			.difference(functionOf(left), functionOf(ops));
		if (compare(right) != null)
			throw "Equivalent labels and copied register arrays must compare equal";
		right[2] = CallN(0, 3, [1, 4]);
		if (compare(right) == null)
			throw "A changed array operand must compare unequal";
		right[2] = CallN(0, 3, [1, 2]);
		right[1] = Label(2);
		if (compare(right) == null)
			throw "Label renaming must be consistent";
		right[1] = Label(1);
		right[3] = LoadBool(0, false);
		if (compare(right) == null)
			throw "A changed boolean operand must compare unequal";
		right[3] = LoadInt(0, 1);
		if (compare(right) == null)
			throw "Different constructors must compare unequal";
		if (compiler.backend.hl.HlFunctionEquality.difference(functionOf([Label(0), Label(3)]),
			functionOf([
				Label(4),
				Label(4)
			])) == null)
			throw "Label renaming must be one-to-one";
		println("PASS: typed opcode comparison preserves operands and label bijections");
	}

}
