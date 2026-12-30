import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.query.QueryStore.StoredQueries;
import platform.HostFiles;
import runtime.NumberText;
import runtime.SystemRandom;
import std.Exception;
import std.bytes.Bytes;
import std.process.Environment;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * A build that takes Wasm functions from a query store still dispatches interface methods that return and take a struct. Their
 * typed dispatcher is rewritten after it is lowered (`WasmTypedInterfaceTables`), so it is not itself taken from the store
 * (`WasmModulePipeline.lowerFunctionWithCache`): that left its fallback, which throws for a null receiver, without a body.
 */
class WasmDispatcherRestartMain {
	static final PROGRAM = "tests/programs/interface-struct-results.hx";

	static function main():Void {
		var source = HostFiles.readText(PROGRAM);
		for (target in ["wasm32", "wasm-gc"])
			for (inlining in [true, false])
				check(source, target, inlining);
		println("PASS: interface methods with structs dispatch in Wasm builds that reuse stored functions");
	}

	static function check(source:String, target:String, inlining:Bool):Void {
		var label = '$target inlining=$inlining',
			identity = "wasm-dispatcher-restart:" + target,
			segments:Array<Bytes> = [];
		// The program as it is, then two edits: the second build reads what the first one saved, and the third what the second did.
		for (expected in [42, 43, 44]) {
			var stored = segments.length == 0 ? null : new StoredQueries(identity, segments),
				compiler = new Compiler("stdlib", null, null, stored);
			compiler.livePatching = false;
			compiler.configure("wasm-dispatcher-restart-" + target, "wasm-dispatcher-restart",
				BackendTargets.defines(target));
			compiler.options = new CompileOptions({inlining: inlining});
			compiler.update("Main.hx", source.replace("return 42;", 'return $expected;'));
			var result = compiler.compile("Main"), reused = result.metrics.linkedFunctions;
			if ((reused > 0) != (segments.length > 0))
				throw new Exception('$label: the build that returns $expected reused $reused functions');
			var status = run(result.artifact.wasm().bytes, label);
			if (status != expected)
				throw new Exception('$label: the build that returns $expected returned $status');
			segments.push(compiler.state.queries.save(identity, segments.length == 0).bytes());
		}
	}

	/** What `main` of the module returns. */
	static function run(bytes:Bytes, label:String):Int {
		var path = (Environment.variable("TMPDIR")
			?? "out") + "/wasm-dispatcher-restart-" + SystemRandom.next(0x7fffffff) + ".wasm";
		HostFiles.writeBytes(path, bytes);
		var process = new TestProcess("node", [
			"-e",
			'const module=new WebAssembly.Module(require("fs").readFileSync(process.argv[1]));'
				+ 'console.log(new WebAssembly.Instance(module,{}).exports.main());',
			path
		]);
		var output = process.stdout.text(),
			error = process.stderr.text(),
			status = process.exitCode();
		process.close();
		HostFiles.deleteFile(path);
		if (status != 0)
			throw new Exception('$label: $error');
		return NumberText.parseIntPrefix(output.trim()) ?? -1;
	}
}
