package compiler.ir.model;

import compiler.ir.model.Ir.IrObjectFieldNativeLayout;
import compiler.ir.model.Ir.IrScalarStorage;
import compiler.ir.model.Ir.IrType;

/**
 * The stored width of a field, as its declaration states it (docs/design/DECLARED_WIDTHS.md): a C record's field by its
 * layout, which alone can say a width no IR type has (a 4-byte `c_long` held in an I64), any other by its width type.
 */
@:nullSafety(Strict)
class IrFieldStorage {
	/**
	 * The width a field declared as `declared`, with the C layout `native` if it has one, stores a scalar at, or null for a
	 * register-wide scalar, a reference or an inline record.
	 */
	public static function scalar(declared:IrType, native:Null<IrObjectFieldNativeLayout>):Null<IrScalarStorage> {
		if (native != null)
			return native.inlineRecord ? null : {size: native.size, signed: native.signed};
		return ofType(declared);
	}

	/**
	 * The width a `Null` field declared as `declared` stores its payload at when that is narrower than the register the value
	 * is held in, which a store normalizes the value to (`IrNullableScalarFields`); a payload as wide as the register has
	 * nothing to pack.
	 */
	public static function nullable(declared:IrType):Null<IrScalarStorage>
		return switch declared {
			case Nullable(inner) if (IrTypeTools.isIntegerStorage(inner)
				&& IrTypeTools.storageBytes(inner) < registerBytes(IrTypeTools.valueType(inner))):
				ofType(inner);
			default: null;
		};

	/** The width of the width type `type`, or null for any other type. */
	public static function ofType(type:IrType):Null<IrScalarStorage>
		return IrTypeTools.isIntegerStorage(type) ? {
			size: IrTypeTools.storageBytes(type),
			signed: IrTypeTools.storageSigned(type)
		} : null;

	static function registerBytes(type:IrType):Int
		return switch type {
			case I64: 8;
			default: 4;
		};
}
