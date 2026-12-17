package compiler.ir.passes.values;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;

/** Opaque carrier for a traced lane slot. It is not a Haxe Dynamic value and must never box its input. */
class IrValueLaneReference {
	public static inline final TYPE_NAME = "value_lane_reference";
	public static final TYPE_SYMBOL:SymbolId = SymbolTable.intern(TYPE_NAME);
	public static inline final PACK = "$lane:reference-pack";
	public static inline final UNPACK = "$lane:reference-unpack";
	public static inline final READ = "__value_array_read_ref";
	public static inline final WRITE = "__value_array_write_ref";

	public static function type():IrType return Abstract(TYPE_SYMBOL);
	public static function isCarrier(type:IrType):Bool return switch type {
		case Abstract(sym) if (sym == TYPE_SYMBOL): true;
		default: false;
	};

	/** Target lowering checks that the chosen lane actually stores this type as a reference. */
	public static function canCarry(type:IrType):Bool return switch type {
		case Dyn, SharedRef, Bytes, ManagedBytes, Obj(_), Enum(_), Array(_), Iterator(_), Function(_, _), Virtual(_),
			Structure(_): true;
		case Abstract(sym): sym != TYPE_SYMBOL;
		case Nullable(inner): canCarry(inner) || switch inner {
				case I32, I64, F32, F64, Bool: true;
				default: false;
			};
		default: false;
	};
}
