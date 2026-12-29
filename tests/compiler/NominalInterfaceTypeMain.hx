using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Frontend;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import compiler.ir.inspect.IrInterpreter;

class NominalInterfaceTypeMain {
	static function main():Void {
		var source = sys.io.File.getContent("tests/programs/identity-class.hx");
		// Keep the interpreter check independent of the fixture's native allocation census.
		var declarations = Needed.present(source.splitOnce("interface IdentityView"), "the interface").before;
		var entry = Needed.present(source.splitOnce("function main():Int {"), "the main").after;
		var body = "function main():Int {" + Needed.present(entry.splitOnce(" var a = new IdentityObject"),
			"the census").before;
		if (new IrInterpreter(Frontend.compile(declarations + body + " return 42; }")).run("Main.main") != 42)
			throw "Interpreter interface conformance differs from declared inheritance";
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true]) {
				var c = new Compiler("stdlib");
				c.configure("nominal-" + target + inlining, "nominal",
					BackendTargets.defines(target));
				// The fixture checks runtime instance tests through Std.isOfType, on typed and Dynamic views alike.
				c.options = new CompileOptions({inlining: inlining, compatHaxe: true});
				c.update("Main.hx", source);
				var result = c.compile("Main"), temp = Sys.getEnv("TMPDIR");
				if (temp == null) temp = "out";
				var path = temp + "/nominal-interface-" + target + inlining + (target == "hl" ? ".hl" : ".wasm");
				sys.io.File.saveBytes(path,
					target == "hl" ? result.artifact.hashLink().hashLinkBytes().toBytes()
					: new WasmBackend().compile(result.ir, {
						target: target == "wasm32" ? Wasm32 : WasmGc, debugNames: true
					}).bytes);
				var js =
					'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;const r=e.main();if(r!==42)throw Error("result "+r);';
				var status = Sys.command(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
					"-e",
					js,
					path
				]);
				if (status != (target == "hl" ? 42 : 0)) throw target + " inline=" + inlining + " failed " + status;
				sys.FileSystem.deleteFile(path);
				Sys.println("PASS: nominal interfaces " + target + " inline=" + inlining);
			}
	}
}
