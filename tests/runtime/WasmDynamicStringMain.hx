import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.backend.BackendTarget;
import compiler.backend.wasm.WasmBackend;
import platform.HostFiles;

class WasmDynamicStringMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.configure("wasm-dynamic-string", "wasm-dynamic-string", ["wasm", "target=wasm32"]);
		// The program calls a null function on purpose, as DynamicStringMain's does, and uses Reflect/Std.
		compiler.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Off)], compatHaxe: true});
		var source = HostFiles.readText("tests/fixtures/dynamic-string-methods/Main.hx");
		for (incremental in [false, true]) {
			compiler.update("Main.hx", incremental ? source.replace("return 42;", "return 43;") : source);
			var result = compiler.compile("Main");
			for (target in [Wasm32, WasmGc]) {
				HostFiles.writeBytes(SuiteOutput.path('dynamic-string-$target-' + (incremental
					? "incremental" : "clean")
					+ ".wasm"),
					new WasmBackend().compile(result.ir, {
						target: target,
						debugNames: true
					}).bytes);
				if (target == Wasm32)
					HostFiles.writeBytes(SuiteOutput.path('dynamic-string-Wasm32-stress-'
						+ (incremental ? "incremental" : "clean") + ".wasm"),
						new WasmBackend().compile(result.ir, {
							target: target,
							debugNames: true,
							wasmGcStress: true
						}).bytes);
			}
		}
	}
}
