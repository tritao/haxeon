package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import haxe.io.Bytes;

/** The versioned module contract shared by the compiler and a runtime-neutral Wasm host. */
@:nullSafety(Strict)
class WasmRuntimeNeutralProfile {
	public static inline final SECTION_NAME = "haxeon.runtime.profile";
	public static inline final FUEL_MODULE = "haxeon_host";
	public static inline final FUEL_IMPORT = "fuel_charge";
	public static inline final FUEL_FUNCTION = "__haxeon_fuel_charge";

	/**
	 * Exported `() -> i32`: 1 after an export trapped because an exception reached it, 0 after any other trap. An export
	 * clears the pending state when it is called, and a trap leaves it, so a host reads it after the trap to tell an
	 * exception nothing handled from a fuel refusal or a fault.
	 */
	public static inline final PENDING_EXPORT = "haxeon.exception.pending";

	public static function addFuelImport(module:WasmModule):Int
		return module.addImport(FUEL_MODULE, FUEL_IMPORT, {parameters: [], results: [I32]});

	/** Traps immediately when the host refuses a charge. The host call itself is the only fuel ABI. */
	public static function addFuelFunction(module:WasmModule, importIndex:Int):Int {
		var type:WasmFunctionType = {parameters: [], results: []},
			builder = new WasmFunctionBuilder(FUEL_FUNCTION, type);
		builder.emit(Call(importIndex));
		builder.emit(I32Eqz);
		builder.emit(If(null));
		builder.emit(Unreachable);
		builder.emit(End);
		return module.addFunction(builder.finish());
	}

	public static function sectionBytes():Bytes
		return Bytes.ofString('{"formatVersion":1,"profile":"haxeon.wasm.runtime-neutral","memory":"wasm32-linear","gc":"precise-roots-v1","exceptions":{"protocol":"pending-global-v1","unhandled":"unreachable","pending":"${PENDING_EXPORT}"},"initialization":{"kind":"metered-start-v1","fuel":"host-initialization-budget"},"fuel":{"import":"haxeon_host.fuel_charge","parameters":[],"result":"i32","charges":["function-entry","loop-backedge"],"exhaustion":"unreachable"}}');
}
