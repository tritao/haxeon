import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmModule;
import compiler.driver.CompilerArguments;
import platform.HostFiles;
import std.process.Environment;

/** ABI regression: shared imports need a maximum and explicit admission. */
class WasmSharedMemoryMain {
	static function main():Void {
		var request = CompilerArguments.parse([
			"--target=wasm32",
			"--wasm-import-memory",
			"--wasm-shared-memory",
			"--wasm-memory-contract=contract.json",
			"Main.hx"
		]);
		if (request.sharedMemory != true)
			throw "Shared-memory option was lost";
		for (flags in [[], ["--wasm-import-memory"], ["--wasm-memory-contract=contract.json"]]) {
			var rejected = false;
			try
				CompilerArguments.parse(["--target=wasm32", "--wasm-shared-memory", "Main.hx"].concat(flags))
			catch (_:Dynamic)
				rejected = true;
			if (!rejected)
				throw "Unbounded/unimported shared memory was admitted";
		}
		var module = new WasmModule();
		module.importMemory = true;
		module.sharedMemory = true;
		module.memoryMin = 1;
		module.memoryMax = 2;
		HostFiles.writeBytes(Environment.arguments()[0], WasmEncoder.encode(module));
		module.sharedMemory = false;
		module.memoryMax = null;
		HostFiles.writeBytes(Environment.arguments()[1], WasmEncoder.encode(module));
		module.sharedMemory = true;
		var rejected = false;
		try
			WasmEncoder.encode(module)
		catch (_:Dynamic)
			rejected = true;
		if (!rejected)
			throw "Shared memory without maximum was encoded";
		println("PASS: shared memory options and encoding");
	}
}
