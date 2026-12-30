using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import platform.HostFiles;
import platform.ProcessStatus;
import std.code.LoadedModule;
import std.process.Environment;

class NullStringMapMain {
	static function main():Void {
		var source = HostFiles.readText("tests/programs/map-null-string-keys.hx");
		if (new compiler.ir.inspect.IrInterpreter(compiler.Frontend.compile(source)).run("Main.main") != 42)
			throw "Interpreter String map null-key semantics differ";
		println("PASS: String map null keys interpreter");
		var exports = ["NullStringMapCensus.prepare", "NullStringMapCensus.perform"];
		for (target in ["hl", "wasm32", "wasm-gc"]) for (inlining in [false, true]) {
			var c = new Compiler("stdlib");
			// The host calls `Main.census` by name, which nothing in the program calls.
			c.setExportedFunctions(target == "hl" ? exports.concat(["Main.census"]) : exports);
			c.configure("null-map-" + target + inlining, "null-map",
				BackendTargets.defines(target));
			c.options = new CompileOptions({inlining: inlining});
			var input = source;
			if (target == "hl") input +=
				'function census():Int { NullStringMapCensus.prepare(); var before=std.memory.Collector.allocatedBytes(); var small=NullStringMapCensus.perform(8); if(small!=8 || std.memory.Collector.allocatedBytes()!=before) return 1; before=std.memory.Collector.allocatedBytes(); var result=NullStringMapCensus.perform(1024); return result==1024 && std.memory.Collector.allocatedBytes()==before ? 42 : 1; }';
			c.update("Main.hx", input);
			var result = c.compile("Main"), temp = Environment.variable("TMPDIR");
			if (temp == null) temp = "out";
			var path = temp + "/null-map-" + target + inlining + (target == "hl" ? ".hl" : ".wasm");
			HostFiles.writeBytes(path,
				target == "hl"
				? result.artifact.hashLink().hashLinkBytes().toBytes() : new WasmBackend().compile(result.ir, {
					target: target == "wasm32" ? Wasm32 : WasmGc, debugNames: true, wasmMemoryStats: target == "wasm32",
					wasmGcAllocationCount: target == "wasm-gc", exports: exports
				}).bytes);
			if (target == "hl") {
				var status = ProcessStatus.run(TestHashLink.vm(), [path]);
				if (status != 42) throw "HL null map returned " + status;
				var live = LoadedModule.load(HostFiles.readBytes(path),
					result.artifact.hashLink().runtimeIdentity).unwrap();
				if (live.callInt(live.requireFunctionId("Main.census")) != 42)
					throw "HL null map query allocated";
				live.dispose();
			} else {
				var js =
					'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;const result=e.main();if(result!==42)throw Error("result "+result);const c=e.__allocation_count||e["haxeon.memory.allocation_count"];e["NullStringMapCensus.prepare"]();for(const n of [8,1024]){const before=c();if(e["NullStringMapCensus.perform"](n)!==n||c()!==before)throw Error("null query allocated");}';
				if (ProcessStatus.run("node", ["-e", js, path]) != 0) throw target + " null map failed";
			}
			HostFiles.deleteFile(path);
			println("PASS: String map null keys " + target + " inline=" + inlining);
		}
	}
}
