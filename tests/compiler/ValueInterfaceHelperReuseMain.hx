using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;

/** Generated closure conversions reuse interface helpers already assembled by earlier passes. */
class ValueInterfaceHelperReuseMain {
	static function main() {
		for (target in ["hl", "wasm32", "wasm-gc"]) for (inlining in [false, true]) {
			var c = new Compiler("stdlib");
			c.configure("interface-reuse-" + target + inlining, "interface-reuse",
				BackendTargets.defines(target));
			// The fixture erases the callback through Reflect.field, the dynamic read whose closure conversion is checked.
			c.options = new CompileOptions({inlining: inlining, compatHaxe: true});
			c.update("Main.hx", sys.io.File.getContent("tests/programs/value-interface-helper-reuse.hx"));
			var result = c.compile("Main"), temp = Sys.getEnv("TMPDIR");
			if (temp == null) temp = "out";
			var path = temp + "/interface-reuse-" + target + inlining + (target == "hl" ? ".hl" : ".wasm");
			sys.io.File.saveBytes(path,
				target == "hl"
				? result.artifact.hashLink().hashLinkBytes().flatten() : new WasmBackend().compile(result.ir, {
					target: target == "wasm32" ? Wasm32 : WasmGc,
					debugNames: true
				}).bytes);
			var status = Sys.command(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
				"-e",
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;if(e.main()!==42)throw Error("interface callback result");',
				path
			]);
			if (status != (target == "hl" ? 42 : 0)) throw "Failed " + target + " inline=" + inlining + ": " + status;
			sys.FileSystem.deleteFile(path);
			Sys.println("PASS " + target + " inline=" + inlining);
		}
	}
}
