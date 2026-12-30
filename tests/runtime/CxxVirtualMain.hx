using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

class CxxVirtualMain {
	static function main():Void {
		var output = Environment.arguments()[0],
			hxiPath = Environment.arguments()[1],
			projectionPath = Environment.arguments()[2],
			compiler = new Compiler("stdlib");
		compiler.addFfiInterface(hxiPath, HostFiles.readText(hxiPath));
		compiler.update("Renderer.hx", HostFiles.readText(projectionPath));
		compiler.update("Main.hx",
			"import CxxVirtual; import Renderer; function main():Int { var renderer = Renderer.fromNative(CxxVirtual.__cxx_cxxvirt__acquire()); return renderer.draw(21) == 42 ? 42 : 1; }");
		HostFiles.writeBytes(output, compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes());
	}
}
