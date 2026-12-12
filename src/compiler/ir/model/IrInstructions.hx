package compiler.ir.model;

import compiler.ir.model.Ir;

/** Instruction sequences more than one builder user emits. */
@:nullSafety(Strict)
class IrInstructions {
	/**
	 * The runtime function that boxes a sized integer held in its compute type: `__box_sized_<kind>`
	 * (`IrArrayNatives.kindOf`).
	 */
	public static inline final SIZED_BOX_PREFIX = "__box_sized_";

	/** The sized integers boxed by a runtime function of their own, each taking its compute type. */
	public static final SIZED_BOX_WIDTHS:Array<IrType> = [I8, U8, I16, U16, U32, U64];

	/** The runtime function that boxes the sized integer type `width`. */
	public static function sizedBoxName(width:IrType):String
		return SIZED_BOX_PREFIX + IrArrayNatives.kindOf(width);

	/** The sized integer type the runtime function `name` boxes, or null for any other name. */
	public static function sizedBoxWidth(name:String):Null<IrType> {
		for (width in SIZED_BOX_WIDTHS)
			if (sizedBoxName(width) == name)
				return width;
		return null;
	}

	/** Declares the sized box functions in `natives`, for code that calls one (`toDynSized`). */
	public static function declareSizedBoxes(natives:Array<IrNative>):Void
		for (width in SIZED_BOX_WIDTHS) {
			var name = sizedBoxName(width);
			if (!Lambda.exists(natives, native -> native.name == name))
				natives.push({
					name: name,
					library: "haxeon_runtime",
					symbol: name,
					arguments: [IrTypeTools.valueType(width)],
					result: Dyn
				});
		}

	/**
	 * The zero of `type`: 0, false or null, held in the type's value type (`IrTypeTools.valueType`) for an integer storage
	 * type. A type handle has no zero here; such callers place their own.
	 */
	public static function zero(builder:IrBuilder, type:IrType):IrValue
		return switch IrTypeTools.valueType(type) {
			case Bool: builder.constBool(false);
			case I32: builder.constInt(0);
			case I64: builder.constInt(0, I64);
			case F32, F64: builder.constFloat(0, type);
			case held: builder.constNull(held);
		};

	/**
	 * `value`, held in the compute type of the sized type `width` (an array element's, a field's or a result's), as a
	 * Dynamic: a box of its width (ADR 0024 decision 5), which compares, converts and prints as its value. Any other type
	 * boxes as itself.
	 */
	public static function toDynSized(builder:IrBuilder, value:IrValue, width:IrType):IrValue
		return IrTypeTools.isIntegerStorage(width) && IrTypeIdentity.same(value.type, IrTypeTools.valueType(width))
			? builder.call(sizedBoxName(width), [value], Dyn) : builder.toDyn(value);
}
