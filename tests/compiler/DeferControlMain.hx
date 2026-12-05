import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.ir.model.Ir.IrInstruction;
import compiler.ir.model.Ir.IrTerminator;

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
		var where = compiler.ir.model.SourceProvenance.generated("defer-test");
		var out = new compiler.ir.model.Ir.IrValue(1, "result", compiler.ir.model.Ir.IrType.Void);
		var receiver = new compiler.ir.model.Ir.IrValue(0, "receiver", compiler.ir.model.Ir.IrType.Obj("Resource"));
		var entry = new compiler.ir.model.Ir.IrBlock(0),
			handler = new compiler.ir.model.Ir.IrBlock(1),
			after = new compiler.ir.model.Ir.IrBlock(2);
		entry.instructions.push(new compiler.ir.model.SourceProvenance.Located(BeginTry(1, 2, true), where));
		entry.instructions.push(new compiler.ir.model.SourceProvenance.Located(MethodCall(out, receiver, "dispose", [],
			true), where));
		entry.instructions.push(new compiler.ir.model.SourceProvenance.Located(EndTry(1, true), where));
		entry.terminator = new compiler.ir.model.SourceProvenance.Located(Jump(2), where);
		handler.terminator = new compiler.ir.model.SourceProvenance.Located(Unreachable, where);
		after.terminator = new compiler.ir.model.SourceProvenance.Located(Return(out), where);
		var cleanup = new compiler.ir.model.IrFunction("cleanup", [receiver], compiler.ir.model.Ir.IrType.Void,
			[entry, handler, after], Ordinary);
		var bytes = compiler.ir.codec.IrBodyCodec.encode(cleanup),
			restored = compiler.ir.codec.IrBodyCodec.decode(bytes),
			rows = [for (located in restored.blocks[0].instructions) located.value];
		if (rows.length != 3 || !rows[0].match(BeginTry(1, 2, true)) || !rows[2].match(EndTry(1, true)))
			throw "Cleanup guard did not survive IR serialization";
		if (!rows[1].match(MethodCall(_, _, "dispose", [], true)))
			throw "Terminal disposal did not survive IR serialization";
		if (compiler.ir.codec.IrBodyCodec.encode(restored).compare(bytes) != 0)
			throw "A decoded cleanup function encodes differently";
		Sys.println('PASS: deferred control transfers stay inside their own body');
	}
}
