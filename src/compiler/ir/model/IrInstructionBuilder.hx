package compiler.ir.model;

import compiler.ir.model.Ir;

/**
 * The instructions both the generator's builder (`IrLocalsBuilder`) and the passes' builder (`IrBuilder`) emit, so an access
 * sequence both need is written once (`IrNullableScalarFlow.readSplit`, `writeSplit`, `IrGenerator.typeTest`).
 */
interface IrInstructionBuilder {
	function constBool(value:Bool):IrValue;
	function constNull(type:IrType):IrValue;
	function equal(a:IrValue, b:IrValue):IrValue;
	function call(name:String, args:Array<IrValue>, result:IrType):IrValue;
	function typeValue(type:IrType):IrValue;
	function fieldGet(object:IrValue, fieldName:String, type:IrType):IrValue;
	function fieldSet(object:IrValue, fieldName:String, value:IrValue):Void;
	function constInt(value:Int, type:IrType = I32):IrValue;
	function intToInt64(value:IrValue):IrValue;
	function bitAnd(a:IrValue, b:IrValue):IrValue;
	function unsignedShiftRight(a:IrValue, b:IrValue):IrValue;
	function toDyn(value:IrValue, ?target:IrType):IrValue;
}

/** The sequences of `IrInstructionBuilder` instructions both builders emit. */
class IrInstructions {
	/** The runtime function that boxes a sized integer held in an Int: `__box_sized_<kind>` (`IrArrayNatives.kindOf`). */
	public static inline final SIZED_BOX_PREFIX = "__box_sized_";

	/** Every sized box function, which a program that boxes any one declares. */
	public static final SIZED_BOXES = [for (kind in ["i8", "u8", "i16", "u16", "u32"]) SIZED_BOX_PREFIX + kind];

	/** Declares the sized box functions in `natives`, for code that calls one (`toDynSized`). */
	public static function declareSizedBoxes(natives:Array<IrNative>):Void
		for (name in SIZED_BOXES)
			if (!Lambda.exists(natives, native -> native.name == name))
				natives.push({
					name: name,
					library: "haxeon_runtime",
					symbol: name,
					arguments: [I32],
					result: Dyn
				});

	/**
	 * `value`, held in the compute type of the sized type `width` (an array element's, a field's or a result's), as a
	 * Dynamic: a box of its width (ADR 0024 decision 5), which compares, converts and prints as its value. A `UInt64` still
	 * boxes as the Int64 that holds its bits, and any other type as itself.
	 */
	public static function toDynSized(builder:IrInstructionBuilder, value:IrValue, width:IrType):IrValue
		return switch width {
			case I8 | U8 | I16 | U16 | U32 if (value.type.match(I32)):
				builder.call(SIZED_BOX_PREFIX + IrArrayNatives.kindOf(width), [value], Dyn);
			default: builder.toDyn(value);
		};
}
