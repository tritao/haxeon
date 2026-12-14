package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmModuleSupport;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.passes.values.IrValueLaneRuntime;

/** Link the portable lane policy before the representation-specific storage and Dynamic array paths. */
@:nullSafety(Strict)
class WasmValueLaneRuntime {
	/** A type descriptor alone does not make lane operations reachable. */
	public static function isLinked(functions:Map<String, Int>):Bool
		return functions.exists(IrValueLaneRuntime.name(IrValueLaneRole.PrepareWrite));

	public static function attach(program:IrProgram, reachable:compiler.core.Symbol.SymbolMap<Bool>, used:Map<String, Bool>):Void {
		var needed = false;
		for (native in program.natives) if (used.exists(native.name)
			&& StringTools.startsWith(native.symbol, "__value_array_")) needed = true;
		if (!needed) return;
		for (fn in program.functions) if (fn.kind.match(ValueLaneRuntime(_)))
			throw new InternalError("Lane runtime linked twice");
		// Keep existing Wasm backing-lane sizes: sparse requests need no geometric over-reservation.
		var policy = IrValueLaneRuntime.program(false);
		program.functions = program.functions.concat(policy.functions);
		program.natives = program.natives.concat(policy.natives);
		for (fn in policy.functions) reachable.set(fn.symbol.symbolId(), true);
		for (native in policy.natives) used.set(native.name, true);
	}

	/** The lane runtime role a value array native carries out on lane storage, by its runtime symbol, or null. */
	public static function operation(symbol:String):Null<IrValueLaneRole> return switch symbol {
		case "__value_array_prepare_write": IrValueLaneRole.PrepareWrite;
		case "__value_array_clear": IrValueLaneRole.ClearElement;
		case "__value_array_resize": IrValueLaneRole.Resize;
		case "__value_array_insert_empty": IrValueLaneRole.Insert;
		case "__value_array_remove_at": IrValueLaneRole.RemoveAt;
		case "__value_array_reverse": IrValueLaneRole.Reverse;
		case "__value_array_copy": IrValueLaneRole.Copy;
		case "__value_array_slice": IrValueLaneRole.Slice;
		case "__value_array_concat": IrValueLaneRole.Concat;
		case "__value_array_splice": IrValueLaneRole.Splice;
		default: null;
	};

	public static function bind(functions:Map<String, Int>, native:IrNative):Bool {
		var lane = operation(native.symbol);
		if (lane == null) return false;
		functions.set(native.name, WasmModuleSupport.requiredFunctionIndex(functions, IrValueLaneRuntime.name(lane)));
		return true;
	}
}
