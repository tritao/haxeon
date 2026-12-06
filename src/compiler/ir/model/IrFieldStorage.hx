package compiler.ir.model;

import compiler.ir.model.Ir.IrObjectField;
import compiler.ir.model.Ir.IrScalarStorage;
import compiler.ir.model.Ir.IrType;

/** Scalar width applies to managed fields as well as fields with an enclosing C layout. */
@:nullSafety(Strict)
class IrFieldStorage {
	public static function scalar(field:IrObjectField):Null<IrScalarStorage> {
		if (field.scalarStorage != null) return field.scalarStorage;
		var native = field.nativeLayout;
		return native == null || native.inlineRecord ? null : {size: native.size, signed: native.signed};
	}

	/**
	 * Whether `storage` packs a `Null` field of `type`: it is narrower than the register the value is held in, which a
	 * store normalizes the value to (`IrNullableScalarFields`); a storage as wide as the register has nothing to pack.
	 */
	public static function packsNullable(type:IrType, storage:IrScalarStorage):Bool
		return switch type {
			case Nullable(I32): storage.size < 4;
			case Nullable(I64): storage.size < 8;
			default: false;
		};
}
