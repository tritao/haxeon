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
}
