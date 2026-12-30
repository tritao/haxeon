using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

class CxxLifetimeMain {
	static function main():Void {
		var output = Environment.arguments()[0],
			hxiPath = Environment.arguments()[1],
			projectionPath = Environment.arguments()[2],
			compiler = new Compiler("stdlib");
		compiler.addFfiInterface(hxiPath, HostFiles.readText(hxiPath));
		compiler.update("Widget.hx", HostFiles.readText(projectionPath));
		compiler.update("Main.hx",
			"import Widget; function main():Int { var widget = Widget.create(21); var value = widget.value(); widget.close(); widget.close(); return value == 21 && widget.isClosed() && Widget.destroyed() == 1 ? 42 : 1; }");
		HostFiles.writeBytes(output, compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes());
	}
}
