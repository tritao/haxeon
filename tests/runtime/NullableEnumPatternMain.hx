using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;

class NullableEnumPatternMain {
	static function main():Void {
		// A program is typed for its target (the standard library differs by target): each Wasm target has its own compiler.
		var compiler = new Compiler("stdlib"),
			wasmCompilers = [for (target in [Wasm32, WasmGc]) {
				target: target,
				compiler: wasmCompiler(target, "nullable-enum-pattern")
			}];
		var source = HostFiles.readText("tests/programs/nullable-enum-array-pattern.hx");
		for (incremental in [false, true]) {
			var edited = incremental ? source.replace("return 42;", "return 43;") : source;
			compiler.update("Main.hx", edited);
			for (wasm in wasmCompilers)
				wasm.compiler.update("Main.hx", edited);
			var result = compiler.compile("Main"),
				build = incremental ? "incremental" : "clean";
			var path = SuiteOutput.path('nullable-enum-pattern-$build.hl');
			HostFiles.writeBytes(path, result.artifact.hashLink().hashLinkBytes().toBytes());
			var child = ProcessStatus.start(Environment.variable("HAXEON_SDK") + "/bin/hl", [path]);
			var output = ProcessStatus.readAll(ProcessStatus.output(child)).toString()
				+ ProcessStatus.readAll(ProcessStatus.errors(child)).toString(),
				code = ProcessStatus.wait(child);
			child.close();
			if (code != (incremental ? 43 : 42))
				throw 'Nullable enum patterns ($build) returned $code: $output';
			for (wasm in wasmCompilers)
				HostFiles.writeBytes(SuiteOutput.path('nullable-enum-pattern-${wasm.target}-$build.wasm'),
					new WasmBackend().compile(wasm.compiler.compile("Main").ir, {
						target: wasm.target,
						debugNames: true
					}).bytes);
		}
		println("PASS: nullable tuple and payload enum patterns, clean and incremental");
	}

	/** A compiler that types a program for Wasm target `target`, as a build for it does. */
	static function wasmCompiler(target:BackendTarget, scope:String):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.configure('$scope-$target', scope, BackendTargets.defines(target == Wasm32 ? "wasm32" : "wasm-gc"));
		return compiler;
	}
}
