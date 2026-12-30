using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.fs.Files;
import std.process.Environment;

class CxxOwnedMain {
	static function main():Void {
		var output = Environment.arguments()[0],
			hxiPath = Environment.arguments()[1],
			projectionDirectory = Environment.arguments()[2],
			compiler = new Compiler("stdlib");
		compiler.addFfiInterface(hxiPath, HostFiles.readText(hxiPath));
		compiler.update("OwnedWidget.hx", HostFiles.readText(projectionDirectory + "/OwnedWidget.hx"));
		compiler.update("Widget.hx", HostFiles.readText(projectionDirectory + "/Widget.hx"));
		compiler.update("CxxOwnedFixtureFunctions.hx",
			HostFiles.readText(projectionDirectory + "/CxxOwnedFixtureFunctions.hx"));
		compiler.update("Main.hx",
			HostFiles.readText(Files.workingDirectory().toString() + "/tests/runtime/CxxOwnedProgram.hx"));
		HostFiles.writeBytes(output, compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes());
	}
}
