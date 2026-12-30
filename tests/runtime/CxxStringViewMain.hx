using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

class CxxStringViewMain {
	static function main():Void {
		var output = Environment.arguments()[0],
			hxiPath = Environment.arguments()[1],
			textPath = Environment.arguments()[2],
			functionsPath = Environment.arguments()[3],
			compiler = new Compiler("stdlib");
		compiler.addFfiInterface(hxiPath, HostFiles.readText(hxiPath));
		compiler.update("Text.hx", HostFiles.readText(textPath));
		compiler.update("cxx_viewFunctions.hx", HostFiles.readText(functionsPath));
		compiler.update("Main.hx",
			'import cxx_view; import Text; import cxx_viewFunctions; function main():Int { var text = Text.fromNative(cxx_view.__cxx_cxxview__acquire()); var value = "hé"; return text.count(value) == 3 && cxx_viewFunctions.count(value) == 3 ? 42 : 1; }');
		HostFiles.writeBytes(output, compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes());
	}
}
