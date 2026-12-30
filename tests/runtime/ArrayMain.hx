using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.types.Type.CompilerType;
import platform.HostFiles;
import std.process.Environment;

class ArrayMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.registerNative("array_int_alloc", "haxeon_runtime", "array_int_alloc", [CompilerType.TInt],
			CompilerType.TArray(CompilerType.TInt));
		compiler.update("Main.hx",
			"function main():Int { var values:Array<Int> = array_int_alloc(2); values[0] = 40; values[1] = 2; return values[0] + values.length; }");
		var result = compiler.compile("Main");
		HostFiles.writeBytes(Environment.arguments()[0], result.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
