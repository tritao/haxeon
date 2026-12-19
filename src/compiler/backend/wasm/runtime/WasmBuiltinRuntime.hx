package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;

private typedef BuiltinKernelSpec = {
	final symbol:String;
	final params:Int;
	final results:Int;
}

private typedef BuiltinLibrarySpec = {
	final library:String;
	final hxiBase:String;
	final wasmFile:String;
	final neutralWasmFile:String;
	final kernels:Array<BuiltinKernelSpec>;
}

/** Object-model-neutral built-in C kernels linked through the C ABI, on both browser backends. */
class WasmBuiltinRuntime {
	static final LIBRARIES:Array<BuiltinLibrarySpec> = [
		{
			library: "haxeon_crypto",
			hxiBase: "HaxeonCrypto",
			wasmFile: "crypto-runtime.wasm",
			neutralWasmFile: "crypto-runtime-neutral.wasm",
			kernels: [{symbol: "haxeon_sha256", params: 6, results: 0}]
		},
		{
			library: "haxeon_lz4",
			hxiBase: "HaxeonLz4",
			wasmFile: "lz4-runtime.wasm",
			neutralWasmFile: "lz4-runtime-neutral.wasm",
			kernels: [
				{symbol: "haxeon_lz4_compress", params: 6, results: 1},
				{symbol: "haxeon_lz4_decompress", params: 4, results: 1}
			]
		},
		{
			library: "haxeon_blake3",
			hxiBase: "HaxeonBlake3",
			wasmFile: "blake3-runtime.wasm",
			neutralWasmFile: "blake3-runtime-neutral.wasm",
			kernels: [
				{symbol: "haxeon_blake3_digest", params: 6, results: 0},
				{symbol: "haxeon_blake3_init", params: 2, results: 0},
				{symbol: "haxeon_blake3_update", params: 4, results: 0},
				{symbol: "haxeon_blake3_finalize", params: 4, results: 0}
			]
		},
		{
			library: "haxeon_chacha20",
			hxiBase: "HaxeonChaCha20",
			wasmFile: "chacha20-runtime.wasm",
			neutralWasmFile: "chacha20-runtime-neutral.wasm",
			kernels: [
				{symbol: "haxeon_chacha20_poly1305_seal", params: 10, results: 1},
				{symbol: "haxeon_chacha20_poly1305_open", params: 10, results: 1}
			]
		},
		{
			library: "haxeon_deflate",
			hxiBase: "HaxeonDeflate",
			wasmFile: "deflate-runtime.wasm",
			neutralWasmFile: "deflate-runtime-neutral.wasm",
			kernels: [
				{symbol: "haxeon_deflate_compress", params: 6, results: 1},
				{symbol: "haxeon_deflate_decompress", params: 6, results: 1},
				{symbol: "haxeon_crc32", params: 2, results: 1},
				{symbol: "haxeon_adler32", params: 2, results: 1}
			]
		}
	];

	public static function isBuiltinLibrary(library:Null<String>):Bool {
		if (library == null)
			return false;
		for (spec in LIBRARIES)
			if (spec.library == library)
				return true;
		return false;
	}

	/** Interface and projection filenames (`<HxiBase>.hxi`, `<HxiBase>.hxmap`) under `stdlib/runtime/wasm/`. */
	public static function hostInterfaceFiles():Array<String> {
		var files:Array<String> = [];
		for (spec in LIBRARIES) {
			files.push(spec.hxiBase + ".hxi");
			files.push(spec.hxiBase + ".hxmap");
		}
		return files;
	}

	/** Whether `normalizedPath` (forward slashes) refers to one of the built-in runtime HXI or HXMAP files. */
	public static function isBuiltinHostFfiPath(normalizedPath:String):Bool {
		for (spec in LIBRARIES)
			if (StringTools.endsWith(normalizedPath, 'runtime/wasm/${spec.hxiBase}.hxi')
				|| StringTools.endsWith(normalizedPath, 'runtime/wasm/${spec.hxiBase}.hxmap'))
				return true;
		return false;
	}

	/** Links all built-in kernels `program` uses from the runtimes in `standardLibrary` (`BackendOptions`). */
	public static function linkAll(module:WasmModule, functions:Map<String, Int>, program:IrProgram,
			used:compiler.core.Symbol.SymbolMap<Bool>, standardLibrary:Null<String>, ?fuelChargeFunction:Int):Void {
		for (spec in LIBRARIES)
			linkLibrary(spec, module, functions, program, used, standardLibrary, fuelChargeFunction);
	}

	static function linkLibrary(spec:BuiltinLibrarySpec, module:WasmModule, functions:Map<String, Int>,
			program:IrProgram,
			used:compiler.core.Symbol.SymbolMap<Bool>, standardLibrary:Null<String>, ?fuelChargeFunction:Int):Void {
		var needed = [for (native in program.cNatives) {
			var id = compiler.core.Symbol.SymbolTable.known(native.name);
			if (native.library == spec.library && !id.isNone() && used.exists(id)) native;
		}];
		if (needed.length == 0)
			return;
		var runtimeBytes = WasmRuntimeLinker.shipped(standardLibrary,
			fuelChargeFunction == null ? spec.wasmFile : spec.neutralWasmFile);
		var exports = WasmRuntimeLinker.link(module, runtimeBytes, name -> {
			var fuelCharge = fuelChargeFunction;
			if (name == "fuel_charge" && fuelCharge != null)
				return fuelCharge;
			throw new InternalError('Unexpected ${spec.library} guest import "$name"');
		}, fuelChargeFunction);
		for (native in needed) {
			var index = exports.get(native.symbol);
			if (index == null)
				throw new InternalError('Unknown built-in ${spec.library} kernel "${native.symbol}"');
			var kernel = findKernel(spec, native.symbol);
			var type = module.functionType(index);
			if (kernel == null || type.parameters.length != kernel.params || type.results.length != kernel.results)
				throw new InternalError('Invalid ${spec.library} kernel signature "${native.symbol}"');
			for (parameter in type.parameters)
				if (!isI32(parameter))
					throw new InternalError('Invalid ${spec.library} kernel argument "${native.symbol}"');
			for (result in type.results)
				if (!isI32(result))
					throw new InternalError('Invalid ${spec.library} kernel result "${native.symbol}"');
			functions.set(native.name, index);
		}
	}

	static function findKernel(spec:BuiltinLibrarySpec, symbol:String):Null<BuiltinKernelSpec> {
		for (kernel in spec.kernels)
			if (kernel.symbol == symbol)
				return kernel;
		return null;
	}

	static function isI32(type:WasmValueType):Bool
		return switch (type) {
			case WasmValueType.I32: true;
			default: false;
		};
}
