import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlFunction.HlInstruction;
import compiler.backend.hl.HlType;
import compiler.backend.hl.HlWriter;
import platform.HostFiles;
import std.process.Environment;

/** Emits consecutive EndTrap opcodes on an early return from nested handlers. */
class NestedTrapMain {
	static function main():Void {
		var code = new HlCode();
		code.types = [
			Simple(HlType.Void),
			Simple(HlType.I32),
			Simple(HlType.Dyn),
			Function([], 1),
			Function([1], 0)
		];
		code.ints = [7, 8, 9, 13, 42];
		code.strings = ["std", "sys_exit"];
		code.natives = [
			{
				library: 0,
				name: 1,
				type: 4,
				functionIndex: 0
			}
		];
		code.functions = [
			new HlFunction(3, 1, [1, 2, 2], [
				Trap(1, 1, false),
				Trap(2, 0, false),
				LoadInt(0, 0),
				EndTrap(2, false),
				EndTrap(1, false),
				Return(0),
				Label(0),
				LoadInt(0, 1),
				EndTrap(1, false),
				Return(0),
				Label(1),
				LoadInt(0, 2),
				Return(0)
			]),
			new HlFunction(3, 2, [1, 2, 1, 0], [
				Trap(1, 2, false),
				Call0(0, 1),
				LoadInt(2, 3),
				ToDyn(1, 2),
				Throw(1),
				Label(2),
				LoadInt(0, 4),
				Call1(3, 0, 0),
				Return(0)
			])
		];
		code.entryPoint = 2;
		HostFiles.writeBytes(Environment.arguments()[0], HlWriter.encode(code));
	}
}
