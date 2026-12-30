import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlFunction.HlInstruction;
import compiler.backend.hl.HlType;
import compiler.backend.hl.HlWriter;
import platform.HostFiles;
import std.process.Environment;

/**
 * A module with a virtual type that names itself, which the dumper must print without recursing forever. No Haxeon program yields
 * one since interface values became objects; stock Haxe's modules still do.
 */
class RecursiveVirtualFixture {
	static function main():Void {
		var code = new HlCode();
		code.ints = [42];
		code.strings = ["Node", "next"];
		code.types = [Simple(HlType.I32), Virtual(0, [{name: 1, type: 1}]), Function([], 0)];
		var operations:Array<HlInstruction> = [LoadInt(0, 0), Return(0)];
		code.functions = [new HlFunction(2, 0, [0], operations, null)];
		HostFiles.writeBytes(Environment.arguments()[0], HlWriter.encode(code));
	}
}
