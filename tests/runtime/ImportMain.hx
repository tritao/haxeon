using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

class ImportMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("editor/util/Math.hx", "package editor.util; function add(a:Int, b:Int):Int { return a + b; }");
		compiler.update("editor/Main.hx",
			"package editor; import editor.util.Math; function main():Int { return Math.add(20, 22); }");
		var result = compiler.compile("editor.Main");
		HostFiles.writeBytes(Environment.arguments()[0], result.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
