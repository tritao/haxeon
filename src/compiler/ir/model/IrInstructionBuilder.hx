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
	/**
	 * `value`, held in the compute type of the sized type `width` (an array element's, a field's or a result's), as a
	 * Dynamic: a `UInt32` boxes as the Int64 that holds its value (ADR 0024, decision 5), any other as its compute type.
	 */
	public static function toDynSized(builder:IrInstructionBuilder, value:IrValue, width:IrType):IrValue
		return switch width {
			case U32 if (value.type.match(I32)):
				builder.toDyn(builder.bitAnd(builder.intToInt64(value),
					builder.unsignedShiftRight(builder.constInt(-1, I64), builder.constInt(32))));
			default: builder.toDyn(value);
		};
}
