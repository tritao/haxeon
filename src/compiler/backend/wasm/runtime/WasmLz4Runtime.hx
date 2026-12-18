package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;

/** Object-model-neutral LZ4 C kernels linked through the existing C ABI, on both browser backends. */
class WasmLz4Runtime {
	public static inline var LIBRARY = "haxeon_lz4";

	/** Links the LZ4 kernels `program` uses from the runtime in the standard library at `standardLibrary` (`BackendOptions`). */
	public static function link(module:WasmModule, functions:Map<String, Int>, program:IrProgram,
			used:compiler.core.Symbol.SymbolMap<Bool>, standardLibrary:Null<String>, ?fuelChargeFunction:Int):Void {
		var needed = [for (native in program.cNatives) {
			var id = compiler.core.Symbol.SymbolTable.known(native.name);
			if (native.library == LIBRARY && !id.isNone() && used.exists(id)) native;
		}];
		if (needed.length == 0)
			return;
		var runtimeBytes = WasmRuntimeLinker.shipped(standardLibrary,
			fuelChargeFunction == null ? "lz4-runtime.wasm" : "lz4-runtime-neutral.wasm");
		var exports = WasmRuntimeLinker.link(module, runtimeBytes, name -> {
			var fuelCharge = fuelChargeFunction;
			if (name == "fuel_charge" && fuelCharge != null)
				return fuelCharge;
			throw new InternalError('Unexpected lz4 guest import "$name"');
		}, fuelChargeFunction);
		for (native in needed) {
			var index = exports.get(native.symbol);
			if (index == null)
				throw new InternalError('Unknown built-in lz4 kernel "${native.symbol}"');
			var type = module.functionType(index);
			var expectedParams = switch native.symbol {
				case "haxeon_lz4_compress": 6;
				case "haxeon_lz4_decompress": 4;
				default: -1;
			};
			if (expectedParams < 0 || type.parameters.length != expectedParams || type.results.length != 1
				|| !type.results[0].match(WasmValueType.I32))
				throw new InternalError('Invalid lz4 kernel signature "${native.symbol}"');
			for (parameter in type.parameters)
				if (!parameter.match(WasmValueType.I32))
					throw new InternalError('Invalid lz4 kernel argument "${native.symbol}"');
			functions.set(native.name, index);
		}
	}
}
