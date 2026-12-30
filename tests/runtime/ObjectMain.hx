import compiler.backend.hl.HlWriter;
import compiler.backend.hl.lower.HlLower;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import platform.HostFiles;
import std.process.Environment;

class ObjectMain {
	static function main():Void {
		var builder = new IrBuilder(),
			object = builder.newObject("Box"),
			value = builder.constInt(42);
		builder.fieldSet(object, "value", value);
		var result = builder.fieldGet(object, "value", IrType.I32);
		builder.returnValue(result);
		var program = new IrProgram("main");
		program.natives.push({
			name: "__exit",
			library: "std",
			symbol: "sys_exit",
			arguments: [IrType.I32],
			result: IrType.Void
		});
		program.objects.push({
			name: "Box",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "value", type: IrType.I32}],
			methods: []
		});
		program.functions.push(builder.finish("main", IrType.I32, Ordinary));
		var entry = new IrBuilder(),
			mainResult = entry.call("main", [], IrType.I32),
			exited = entry.call("__exit", [mainResult], IrType.Void);
		entry.returnValue(exited);
		program.functions.push(entry.finish("__entry", IrType.Void, Ordinary));
		program.entryPoint = "__entry";
		var lowered = HlLower.lower(program);
		var output = Environment.arguments()[0];
		HostFiles.writeBytes(output, HlWriter.encode(lowered));
	}
}
