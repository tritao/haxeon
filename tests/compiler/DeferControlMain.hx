import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.codec.IrBodyCodec;

class DeferControlMain {
	static function reject(source:String):Void {
		try Frontend.compile(source) catch (error:CompileError) {
			if (error.diagnostic.code != "E1019") throw error;
			return;
		}
		throw "Nonlocal control transfer from deferred code was accepted";
	}
	static function main():Void {
		reject('function main():Int { defer { return 1; } return 42; }');
		reject('function main():Int { while (true) { defer { break; } break; } return 42; }');
		reject('function main():Int { while (true) { defer { continue; } break; } return 42; }');
		reject('function main():Int { defer { var value = { return 1; 0; }; } return 42; }');
		Frontend.compile('function main():Int { defer { var f = function():Int { return 1; }; f(); while (true) { break; } } return 42; }');
		// A cleanup guard and a terminal disposal survive serialization: the try's preserve flag and the call's terminal receiver.
		var builder = new IrBuilder(),
			receiver = builder.argument("receiver", Obj(SymbolTable.intern("Resource"))),
			handler = builder.createBlock(),
			after = builder.createBlock();
		builder.beginTry(handler, after, true);
		var out = builder.methodCall(receiver, "dispose", [], Void, true);
		builder.endTry(handler, true);
		builder.jump(after);
		builder.select(handler);
		builder.unreachable();
		builder.select(after);
		builder.returnValue(out);
		var cleanup = builder.finish("cleanup", Void, Ordinary);
		var bytes = IrBodyCodec.encode(cleanup),
			restored = IrBodyCodec.decode(bytes).encodedBody(),
			first = restored.firstRow(0),
			call = restored.nextRow(first),
			end = restored.nextRow(call);
		if (restored.opcode(first) != IrOpcode.BeginTry || restored.auxInt(first, 2) != 1
			|| restored.opcode(end) != IrOpcode.EndTry || restored.auxInt(end, 1) != 1)
			throw "Cleanup guard did not survive IR serialization";
		if (restored.opcode(call) != IrOpcode.MethodCall || restored.symbol(call).name != "dispose"
			|| restored.aux(call) & 1 != 1 || restored.operandCount(call) != 1)
			throw "Terminal disposal did not survive IR serialization";
		if (IrBodyCodec.encode(IrFunction.ofBody(restored)).compare(bytes) != 0)
			throw "A decoded cleanup function encodes differently";
		Sys.println('PASS: deferred control transfers stay inside their own body');
	}
}
