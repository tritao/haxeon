package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.ir.Ir.IrType;

/**
 * The number boxes of the Wasm targets (ADR 0024 decision 5). A sized number boxes at its own width, in the layout of its
 * family's box: a byte or a short in an Int box's (an i32 payload), a UInt32 in an Int64 box's (its value zero-extended),
 * a UInt64 in an Int64 box's (its bits), a Float32 in a Float box's (its value widened). A type test reads the width; every
 * other reader of a number takes it from each backend's box reader, which answers a kind and the value as HashLink's
 * `hl_box_number` does: an integer as an i64, one past the Int64 range (a UInt64's) as its bits, a Float as an f64.
 */
class WasmNumberBoxes {
	/** No number: null, or a box of another type. */
	public static inline final NONE = 0;

	/** An integer, its value in the i64. */
	public static inline final INTEGER = 1;

	/** A Float, its value in the f64. */
	public static inline final FLOAT = 2;

	/** A UInt64 past the Int64 range, its bits in the i64. */
	public static inline final UNSIGNED = 3;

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
	 * Shared number-box decoder into `(kind, integer, number)` locals: tests I32, I64 (marking negative U64 bits as
	 * `UNSIGNED`), and F64 box families.
	 */
	public static function emitReadBox(kind:Int, integer:Int, number:Int, isI32:Array<WasmInstruction>,
			loadI32:Array<WasmInstruction>, isI64:Array<WasmInstruction>, loadI64:Array<WasmInstruction>,
			isU64:Array<WasmInstruction>, isF64:Array<WasmInstruction>,
			loadF64:Array<WasmInstruction>):Array<WasmInstruction>
		return isI32.concat([If(null)])
			.concat(loadI32)
			.concat([I64ExtendI32S, LocalSet(integer), I32Const(INTEGER), LocalSet(kind), Else])
			.concat(isI64)
			.concat([If(null)])
			.concat(loadI64)
			.concat([LocalTee(integer), I64Const(0), I64LtS])
			.concat(isU64)
			.concat([
				I32And,
				If(WasmValueType.I32),
				I32Const(UNSIGNED),
				Else,
				I32Const(INTEGER),
				End,
				LocalSet(kind),
				Else
			])
			.concat(isF64)
			.concat([If(null)])
			.concat(loadF64)
			.concat([
				LocalSet(number),
				I32Const(FLOAT),
				LocalSet(kind),
				Else,
				I32Const(NONE),
				LocalSet(kind),
				End,
				End,
				End
			]);

	/** Converts a decoded number in `(kind, integer, number)` to `target` (`I32`, `I64`, or `F64`) on the stack. */
	public static function emitToNumeric(target:IrType, kind:Int, integer:Int, number:Int):Array<WasmInstruction>
		return switch target {
			case F64: asFloat(kind, integer, number);
			case I64: [
				LocalGet(kind),
				I32Const(FLOAT),
				I32Eq,
				If(WasmValueType.I64),
				LocalGet(number),
				I64FromF64,
				Else,
				LocalGet(integer),
				End
			];
			default: [
				LocalGet(kind),
				I32Const(FLOAT),
				I32Eq,
				If(WasmValueType.I32),
				LocalGet(number),
				I32FromF64,
				Else,
				LocalGet(integer),
				I32WrapI64,
				End
			];
		};

	/** The number a box reader read into `kind`, `integer` and `number`, as an f64: an integer past the Int64 range unsigned. */
	public static function asFloat(kind:Int, integer:Int, number:Int):Array<WasmInstruction>
		return [
			LocalGet(kind), I32Const(FLOAT), I32Eq, If(WasmValueType.F64), LocalGet(number), Else, LocalGet(kind),
			I32Const(UNSIGNED), I32Eq,
			If(WasmValueType.F64), LocalGet(integer), F64ConvertI64U, Else, LocalGet(integer), F64ConvertI64S, End, End
		];

	/**
	 * Whether two numbers a box reader read are equal: as f64s when either is a Float, otherwise when they are of one kind
	 * and their i64s are equal, so a UInt64 past the Int64 range equals no Int64.
	 */
	public static function equal(leftKind:Int, leftInteger:Int, leftNumber:Int, rightKind:Int, rightInteger:Int,
			rightNumber:Int):Array<WasmInstruction>
		return [
			LocalGet(leftKind),
			I32Const(FLOAT),
			I32Eq,
			LocalGet(rightKind),
			I32Const(FLOAT),
			I32Eq,
			I32Or,
			If(WasmValueType.I32)
		]
			.concat(asFloat(leftKind, leftInteger, leftNumber))
			.concat(asFloat(rightKind, rightInteger, rightNumber))
			.concat([
				F64Eq, Else, LocalGet(leftKind), LocalGet(rightKind), I32Eq, LocalGet(leftInteger),
				LocalGet(rightInteger), I64Eq,
				I32And, End
			]);
}
