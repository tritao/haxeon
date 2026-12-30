using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

class NativeKitCxxMain {
	static function main():Void {
		var output = Environment.arguments()[0],
			hxiPath = Environment.arguments()[1],
			projectionPath = Environment.arguments()[2],
			functionsPath = Environment.arguments()[3],
			compiler = new Compiler("stdlib");
		compiler.addFfiInterface(hxiPath, HostFiles.readText(hxiPath));
		compiler.update("DisplayList.hx", HostFiles.readText(projectionPath));
		compiler.update("NativeKitDisplayListFunctions.hx", HostFiles.readText(functionsPath));
		compiler.update("Main.hx",
			'import NativeKitDisplayList; import DisplayList; import NativeKitDisplayListFunctions; function main():Int { var list = DisplayList.fromNative(NativeKitDisplayListFunctions.haxeon_display_list_acquire()); list.reset(); return list.size() == 0 ? 42 : 1; }');
		HostFiles.writeBytes(output, compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes());
	}
}
