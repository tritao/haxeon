package compiler.core;

/**
 * The names of the built-in Wasm runtimes' interface files under `stdlib/runtime/wasm/`, which hosts and caches read without
 * linking the Wasm backend; `WasmBuiltinRuntime` links the runtimes themselves.
 */
class WasmHostFfi {
	static final INTERFACE_BASES = ["HaxeonCrypto", "HaxeonLz4", "HaxeonBlake3", "HaxeonChaCha20", "HaxeonDeflate"];

	/** Interface and projection filenames (`<HxiBase>.hxi`, `<HxiBase>.hxmap`) under `stdlib/runtime/wasm/`. */
	public static function hostInterfaceFiles():Array<String> {
		var files:Array<String> = [];
		for (base in INTERFACE_BASES) {
			files.push(base + ".hxi");
			files.push(base + ".hxmap");
		}
		return files;
	}
}
