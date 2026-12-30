import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiWriter;
import platform.Console;
import platform.HostFiles;
import std.process.Environment;

class RenderGeometryHxi {
	static function main():Void {
		var path = Environment.arguments()[0];
		Console.write(HxiWriter.write(HxiParser.parse(path, HostFiles.readText(path)), null, null, 38));
	}
}
