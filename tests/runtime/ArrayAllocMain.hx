using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

class ArrayAllocMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx",
			"function main():Int { var values = new Array<Int>(2); values[0] = 40; values[1] = 2; var floats = new Array<Float>(2); floats[0] = 1.5; floats[1] = 2.5; var strings = new Array<Null<String>>(1); strings[0] = \"ok\"; var flags = new Array<Bool>(2); flags[0] = true; flags[1] = false; return values[0] + values.length + floats.length + strings.length + flags.length; }");
		var result = compiler.compile("Main");
		HostFiles.writeBytes(Environment.arguments()[0], result.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
