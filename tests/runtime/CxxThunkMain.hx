using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

class CxxThunkMain {
	static function main():Void {
		var output = Environment.arguments()[0],
			hxiPath = Environment.arguments()[1],
			counterPath = Environment.arguments()[2],
			functionsPath = Environment.arguments()[3],
			compiler = new Compiler("stdlib");
		compiler.addFfiInterface(hxiPath, HostFiles.readText(hxiPath));
		compiler.update("Counter.hx", HostFiles.readText(counterPath));
		compiler.update("CxxThunkFixtureFunctions.hx", HostFiles.readText(functionsPath));
		compiler.update("Main.hx",
			"import CxxThunkFixture; import Counter; import CxxThunkFixtureFunctions; function main():Int { var counter = Counter.fromNative(CxxThunkFixture.__cxx_cxxthunk__acquire()); var value = counter.value(); var methodFailed = false; try counter.fail() catch (error:Dynamic) methodFailed = '$error'.indexOf(\"counter failed\") >= 0; var functionWorked = CxxThunkFixtureFunctions.add(20, 22) == 42; var functionFailed = false; try CxxThunkFixtureFunctions.add(1, 0) catch (error:Dynamic) functionFailed = '$error'.indexOf(\"division-like failure\") >= 0; return value == 42 && methodFailed && functionWorked && functionFailed ? 42 : 1; }");
		HostFiles.writeBytes(output, compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes());
	}
}
