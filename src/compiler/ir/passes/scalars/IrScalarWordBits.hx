package compiler.ir.passes.scalars;

import compiler.ir.model.Ir.IrType;
import compiler.ir.model.IrIntrinsic;
import compiler.ir.verify.IrVerifier;

/**
 * Internal bit transport for nominal scalar carriers; this never performs a source-level cast. A call names it as the intrinsics
 * `ScalarWordPack` and `ScalarWordUnpack` (`IrIntrinsic`); these names are their linkage.
 */
@:nullSafety(Strict)
class IrScalarWordBits {
	public static inline final PACK = "$word:scalar-pack";
	public static inline final UNPACK = "$word:scalar-unpack";

	/** Whether `name` is the linkage of either transport, for the passes that list the calls they may move by name. */
	public static function matches(name:String):Bool return name == PACK || name == UNPACK;

	public static function scalar(type:IrType):Bool return switch type {
		case RawPtr, TypeRef, Abstract("native_callback"): true;
		default: false;
	};

	/** Whether `intrinsic`, a transport, moves `input` into `output`; any other intrinsic is not one. */
	public static function valid(intrinsic:IrIntrinsic, input:IrType, output:IrType):Bool
		return switch intrinsic {
			case IrIntrinsic.ScalarWordPack: switch [input, output] {
					case [EnumTag(_), I32]: true;
					default: scalar(input) && IrVerifier.sameType(output, I64);
				};
			case IrIntrinsic.ScalarWordUnpack: switch [input, output] {
					case [I32, EnumTag(_)]: true;
					default: IrVerifier.sameType(input, I64) && scalar(output);
				};
			default: false;
		};
}
