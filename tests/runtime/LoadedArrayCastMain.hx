using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import platform.ProcessStatus;
import std.code.LoadedModule;
import std.process.Environment;

/** Native arrays and module-local arrays must agree on String storage without copying. */
class LoadedArrayCastMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		var source = HostFiles.readText("tests/fixtures/loaded-array-cast/Main.hx");
		for (incremental in [false, true]) {
			compiler.update("Main.hx", incremental ? source.replace("return 42;", "return 43;") : source);
			var result = compiler.compile("Main"),
				bytes = result.artifact.hashLink().hashLinkBytes().toBytes();
			var expected = incremental ? 43 : 42;
			var path = "out/loaded-array-cast-" + (incremental ? "incremental" : "clean") + ".hl";
			HostFiles.writeBytes(path, bytes);
			var child = ProcessStatus.start(Environment.variable("HAXEON_SDK") + "/bin/hl", [path]);
			var output = ProcessStatus.readAll(ProcessStatus.output(child)).toString()
				+ ProcessStatus.readAll(ProcessStatus.errors(child)).toString();
			var code = ProcessStatus.wait(child);
			child.close();
			if (code != expected)
				throw 'Standalone array cast returned $code: $output';
			// Repeated loads exercise independent module descriptors in one host.
			for (_ in 0...2) {
				var live = LoadedModule.load(bytes, result.artifact.hashLink().runtimeIdentity).unwrap();
				var code = live.callInt(live.requireFunctionId("Main.main"));
				live.dispose();
				if (code != expected)
					throw 'Loaded array cast returned $code (incremental=$incremental)';
			}
		}
		println("PASS: loaded String array casts and concatenation, clean and incremental");
	}
}
