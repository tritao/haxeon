using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;

/** Generated closure conversions reuse interface helpers already assembled by earlier passes. */
class ValueInterfaceHelperReuseMain {
	static function main() {
		for (target in ["hl", "wasm32", "wasm-gc"]) for (inlining in [false, true]) {
			var c = new Compiler("stdlib");
			c.configure("interface-reuse-" + target + inlining, "interface-reuse",
				BackendTargets.defines(target));
			// The fixture erases the callback through Reflect.field, the dynamic read whose closure conversion is checked.
			c.options = new CompileOptions({inlining: inlining});
			c.update("Main.hx", HostFiles.readText("tests/programs/value-interface-helper-reuse.hx"));
			var result = c.compile("Main"), temp = Environment.variable("TMPDIR");
			if (temp == null) temp = "out";
			var path = temp + "/interface-reuse-" + target + inlining + (target == "hl" ? ".hl" : ".wasm");
			HostFiles.writeBytes(path,
				target == "hl"
				? result.artifact.hashLink().hashLinkBytes().toBytes() : new WasmBackend().compile(result.ir, {
					target: target == "wasm32" ? Wasm32 : WasmGc,
					debugNames: true
				}).bytes);
			var status = ProcessStatus.run(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
				"-e",
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;if(e.main()!==42)throw Error("interface callback result");',
				path
			]);
			if (status != (target == "hl" ? 42 : 0)) throw "Failed " + target + " inline=" + inlining + ": " + status;
			HostFiles.deleteFile(path);
			println("PASS " + target + " inline=" + inlining);
		}
	}
}
