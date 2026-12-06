package compiler.backend.wasm;

import compiler.ir.model.Ir.IrType;

/**
 * The number boxes of the Wasm targets (ADR 0024 decision 5). A sized number boxes at its own width, in the layout of its
 * family's box: a byte or a short in an Int box's (an i32 payload), a UInt32 in an Int64 box's (its value zero-extended),
 * a UInt64 in an Int64 box's (its bits), a Float32 in a Float box's (its value widened). Readers that take a box's value
 * read it by family, and a UInt64's as unsigned where its sign shows (`unsigned`); a type test reads the width.
 */
class WasmNumberBoxes {
	/** The sized numbers with boxes of their own. */
	public static final WIDTHS:Array<IrType> = [I8, U8, I16, U16, U32, U64, F32];

	/** The number types a box can have, each a target of a type test. */
	public static final TYPES:Array<IrType> = [I8, U8, I16, U16, U32, U64, F32, I32, I64, F64];

	/** The core box whose layout a box of `type` has: an Int's, an Int64's or a Float's; null for no number type. */
	public static function family(type:IrType):Null<IrType>
		return switch type {
			case I8 | U8 | I16 | U16 | I32: I32;
			case U32 | U64 | I64: I64;
			case F32 | F64: F64;
			default: null;
		};

	/** The types of the boxes in the family of the core box `core` (I32, I64 or F64): itself first. */
	public static function members(core:IrType):Array<IrType>
		return switch core {
			case I32: [I32, I8, U8, I16, U16];
			case I64: [I64, U32, U64];
			case F64: [F64, F32];
			default: [core];
		};

	/**
	 * Whether every value of the number type `from` is one of `to` (decision 2): an integer type holds each integer type
	 * whose range it covers, Float each integer an Int holds and Float32, and Float32 only itself. As the HashLink
	 * runtime's `realtime_number_widens`.
	 */
	public static function widens(from:IrType, to:IrType):Bool {
		var source = range(from), target = range(to);
		if (target != null)
			return source != null && (target.signed ? source.bits < target.bits
				|| (source.signed && source.bits == target.bits) : !source.signed && source.bits <= target.bits);
		return switch to {
			case F64: from.match(F64 | F32) || (source != null && widens(from, I32));
			case F32: from.match(F32);
			default: false;
		};
	}

	static function range(type:IrType):Null<{bits:Int, signed:Bool}>
		return switch type {
			case I8: {bits: 8, signed: true};
			case U8: {bits: 8, signed: false};
			case I16: {bits: 16, signed: true};
			case U16: {bits: 16, signed: false};
			case I32: {bits: 32, signed: true};
			case U32: {bits: 32, signed: false};
			case I64: {bits: 64, signed: true};
			case U64: {bits: 64, signed: false};
			default: null;
		};
}
