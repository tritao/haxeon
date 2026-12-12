package compiler.ir.names;

import compiler.ir.model.Ir.IrNative;
import compiler.ir.model.IrBuilder;

/**
 * A failed runtime check that IR code makes itself (a checked cast, a structure reader's null check): it throws the
 * `std.RuntimeError` of its kind on every target (ADR 0033). HashLink's runtime throws it through the thrower the program
 * installs (`hl_throw_error`); Wasm calls `RuntimeError.raise`, or traps in a module that cannot throw; the interpreter throws.
 * The kinds are `RuntimeErrorKind`'s indices, shared with the fork's `HL_ERROR_*` and `WasmRuntimeFailure.kind()`.
 */
@:nullSafety(Strict)
class IrRuntimeFailure {
	public static inline final NAME = "__runtime_fail";

	public static inline final INDEX_OUT_OF_BOUNDS = 0;
	public static inline final NULL_ACCESS = 1;
	public static inline final INVALID_CAST = 2;
	public static inline final INVALID_LENGTH = 3;
	public static inline final INVALID_STATE = 4;

	/** `__runtime_fail(kind, message)`: never returns. */
	public static final NATIVE:IrNative = {
		name: NAME,
		library: "haxeon_runtime",
		symbol: NAME,
		arguments: [I32, Bytes],
		result: Void
	};

	/** Fails with `kind` and `message` where `builder` is, and ends the block. */
	public static function fail(builder:IrBuilder, kind:Int, message:String):Void {
		builder.call(NAME, [builder.constInt(kind), builder.constString(message)], Void);
		builder.unreachable();
	}

	/** Declares the native in `natives` unless it is there already. */
	public static function declare(natives:Array<IrNative>):Void {
		for (native in natives)
			if (native.name == NAME)
				return;
		natives.push(NATIVE);
	}
}
