import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.query.QueryStore.StoredQueries;
import haxe.Exception;
import haxe.io.Bytes;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * A build that takes Wasm functions from a query store still dispatches interface methods that return and take a struct. Their
 * typed dispatcher is rewritten after it is lowered (`WasmTypedInterfaceTables`), so it is not itself taken from the store
 * (`WasmModulePipeline.lowerFunctionWithCache`): that left its fallback, which throws for a null receiver, without a body.
 */
class WasmDispatcherRestartMain {
	static final PROGRAM = "tests/programs/interface-struct-results.hx";

	static function main():Void {
		var source = File.getContent(PROGRAM);
		for (target in ["wasm32", "wasm-gc"])
			for (inlining in [true, false])
				check(source, target, inlining);
		Sys.println("PASS: interface methods with structs dispatch in Wasm builds that reuse stored functions");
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
			compiler.update("Main.hx", StringTools.replace(source, "return 42;", 'return $expected;'));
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
		var path = (Sys.getEnv("TMPDIR") ?? "out") + "/wasm-dispatcher-restart-" + Std.random(0x7fffffff) + ".wasm";
		File.saveBytes(path, bytes);
		var process = new Process("node", [
			"-e",
			'const module=new WebAssembly.Module(require("fs").readFileSync(process.argv[1]));'
				+ 'console.log(new WebAssembly.Instance(module,{}).exports.main());',
			path
		]);
		var output = process.stdout.readAll().toString(),
			error = process.stderr.readAll().toString(),
			status = process.exitCode();
		process.close();
		FileSystem.deleteFile(path);
		if (status != 0)
			throw new Exception('$label: $error');
		return Std.parseInt(StringTools.trim(output)) ?? -1;
	}
}
