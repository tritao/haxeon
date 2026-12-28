package compiler.ir.analysis;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.scalars.IrScalarWordBits;

/**
 * Shared pure-expression, scalar-type, and runtime-call effect queries for IR optimization and analysis passes
 * (`IrLicm`, `IrGvn`, `IrLoadStoreForwarding`, `IrBoundsCheckElimination`, `IrLoopBounds`).
 */
class IrEffectQueries {
	public static inline function isScalar(type:IrType):Bool
		return switch type {
			case F64, F32, I32, I64, Bool, EnumTag(_): true;
			default: false;
		};

	public static inline function isComparison(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual, IrOpcode.Equal,
				IrOpcode.ExactTypeTest:
				true;
			default:
				false;
		};

	public static inline function isScalarBinary(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr,
				IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual:
				true;
			default:
				false;
		};

	public static inline function isConstNull(body:IrBody, value:IrValueId, resolved:Bool = false):Bool {
		var v = resolved ? body.resolve(value) : value;
		var def = body.definingRow(v);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstNull;
	}

	/** Whether `IrOpcode.Equal` between values of `type` cannot invoke user code (`__compare` / `hl_dyn_compare`). */
	public static function isPureEqualType(type:IrType):Bool
		return switch type {
			case F64, F32, I32, I64, Bool, EnumTag(_), Bytes, ManagedBytes, RawPtr, TypeRef, Array(_), Enum(_): true;
			case Nullable(inner):
				switch inner {
					case F64, F32, I32, I64, Bool, EnumTag(_), Bytes, ManagedBytes, RawPtr, TypeRef, Array(_),
						Enum(_): true;
					default: false;
				}
			default: false;
		};

	/** Whether `IrOpcode.Equal` at `row` cannot invoke user code (`__compare` / `hl_dyn_compare`). */
	public static function isPureEqual(body:IrBody, row:Int, resolved:Bool = false):Bool {
		if (body.operandCount(row) != 2)
			return false;
		var a = body.operand(row, 0), b = body.operand(row, 1);
		if (isConstNull(body, a, resolved) || isConstNull(body, b, resolved))
			return true;
		var ra = resolved ? body.resolve(a) : a;
		var rb = resolved ? body.resolve(b) : b;
		return isPureEqualType(body.valueType(ra)) && isPureEqualType(body.valueType(rb));
	}

	/** Whether `Call` at `row` to `name` is a pure scalar math runtime helper. */
	public static function isPureScalarMathCall(body:IrBody, row:Int, name:String, resolved:Bool = false):Bool {
		switch name {
			case "__math_sqrt", "__math_abs", "__math_floor", "__math_ceil", "__math_min", "__math_max",
				"__math_is_finite", "__math_is_nan", "__math_fmod", "__std_int_f64":
				var out = body.output(row);
				if (out.exists() && !isScalar(body.valueType(out)))
					return false;
				for (i in 0...body.operandCount(row)) {
					var value = body.operand(row, i);
					if (!isScalar(body.valueType(resolved ? body.resolve(value) : value)))
						return false;
				}
				return true;
			default:
				return false;
		}
	}

	/**
	 * `haxeon_runtime` C helpers guaranteed to run no user code, resize no existing array,
	 * and write no Haxe object fields or globals.
	 */
	public static function isLengthPreservingRuntimeCall(name:String, allowMap:Bool = true):Bool {
		if (name.length < 7 || StringTools.fastCodeAt(name, 0) != 95 || StringTools.fastCodeAt(name, 1) != 95)
			return false;
		if (name == "__int64_to_string")
			return true;
		if (StringTools.startsWith(name, "__string_"))
			return switch name {
				case "__string_length", "__string_equal", "__string_compare_full", "__string_hash",
					"__string_index_of", "__string_index_of_from", "__string_last_index_of",
					"__string_last_index_of_from", "__string_substring", "__string_substr", "__string_byte_slice",
					"__string_from_char_code", "__string_char_at", "__string_char_code_at", "__string_concat",
					"__string_concat3", "__string_concat4", "__string_concat5", "__string_concat6",
					"__string_concat7", "__string_concat8", "__string_from_int", "__string_from_f64",
					"__string_to_lower_case", "__string_to_upper_case", "__string_ltrim", "__string_rtrim",
					"__string_trim", "__string_replace", "__string_split", "__string_from_bytes", "__string_bytes",
					"__string_buffer_new", "__string_buffer_add", "__string_buffer_add_char",
					"__string_buffer_add_sub", "__string_buffer_to_string", "__string_buffer_length":
					true;
				default:
					false;
			};
		if (StringTools.startsWith(name, "__bytes_"))
			return switch name {
				case "__bytes_length", "__bytes_get", "__bytes_get_data", "__bytes_get_i32", "__bytes_get_float",
					"__bytes_get_double", "__bytes_try_set", "__bytes_try_set_i32", "__bytes_try_set_float",
					"__bytes_try_set_double", "__bytes_try_blit", "__bytes_compare", "__bytes_to_string",
					"__bytes_alloc", "__bytes_of_string", "__bytes_sub", "__bytes_get_string", "__bytes_of_data":
					true;
				default:
					false;
			};
		return allowMap && StringTools.startsWith(name, "__map_");
	}

	/**
	 * `haxeon_runtime` array C helpers that may resize arrays (so NOT safe for `ArraySize`),
	 * but run no user code and never write Haxe object fields or globals.
	 */
	public static function isFieldPreservingArrayCall(name:String):Bool {
		if (!StringTools.startsWith(name, "__array_"))
			return false;
		return StringTools.startsWith(name, "__array_push_")
			|| StringTools.startsWith(name, "__array_pop_")
			|| StringTools.startsWith(name, "__array_resize_")
			|| StringTools.startsWith(name, "__array_copy_")
			|| StringTools.startsWith(name, "__array_slice_")
			|| StringTools.startsWith(name, "__array_concat_")
			|| StringTools.startsWith(name, "__array_splice_")
			|| StringTools.startsWith(name, "__array_shift_")
			|| StringTools.startsWith(name, "__array_unshift_")
			|| StringTools.startsWith(name, "__array_reverse_")
			|| StringTools.startsWith(name, "__array_insert_")
			|| StringTools.startsWith(name, "__array_get_")
			|| StringTools.startsWith(name, "__array_set_");
	}

	/**
	 * Calls that leave every array's size as it is: the runtime's value array reads and checks, and the conversions of a
	 * scalar to and from its storage word (`IrScalarWordBits`).
	 */
	public static function readsValueArray(sym:IrSymbol):Bool {
		if (IrScalarWordBits.isTransport(sym.intrinsic()))
			return true;
		var name = sym.name;
		return StringTools.startsWith(name, "__value_array_read_") || name == "__value_array_validate"
			|| name == "__value_array_check_index" || name == "__value_array_is_initialized";
	}

	/**
	 * Calls that leave every array's size, and the presence of every value array element, as they are: `readsValueArray`, and the
	 * runtime's writes into an element that is there. They run no code of the program's. `__value_array_clear` is not one: it takes
	 * an element's presence away.
	 */
	public static function keepsValueArrayElements(sym:IrSymbol):Bool {
		if (readsValueArray(sym))
			return true;
		switch sym.intrinsic() {
			case IrIntrinsic.LaneReferencePack, IrIntrinsic.LaneReferenceUnpack: return true;
			default:
		}
		var name = sym.name;
		return StringTools.startsWith(name, "__value_array_write_") || name == "__value_array_mark"
			|| name == "__value_array_clear_scalar" || name == "__value_array_clear_ref";
	}

	/**
	 * Returns true ONLY if `row` cannot run arbitrary user code and cannot resize (shrink OR grow) any array.
	 * Only BCE-proven in-bounds `ArraySet` (`aux == UNCHECKED_AUX`) is length-preserving.
	 */
	public static function keepsArrayLengths(body:IrBody, row:Int, allowSafeCast:Bool = true,
			allowMap:Bool = true):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet,
				IrOpcode.ToDyn, IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Upcast,
				IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.GlobalGet,
				IrOpcode.TypeDescriptor, IrOpcode.GlobalSet,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.ValueInit,
				IrOpcode.FieldGet, IrOpcode.StructureGet, IrOpcode.StructureSet, IrOpcode.ArrayGet, IrOpcode.ArraySize,
				IrOpcode.MakeEnum, IrOpcode.EnumIndex, IrOpcode.EnumField, IrOpcode.BeginTry,
				IrOpcode.EndTry, IrOpcode.Catch, IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw,
				IrOpcode.Rethrow, IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch:
				true;
			case IrOpcode.SafeCast:
				allowSafeCast;
			case IrOpcode.ArraySet:
				IrBoundsCheckElimination.unchecked(body.aux(row));
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				isScalar(body.valueType(body.operand(row, 0))) && isScalar(body.valueType(body.operand(row, 1)));
			case IrOpcode.Equal:
				isPureEqual(body, row);
			case IrOpcode.FieldSet:
				switch body.valueType(body.operand(row, 0)) {
					case Obj(_), Nullable(Obj(_)): true;
					default: false;
				}
			case IrOpcode.Call:
				var sym = body.symbol(row);
				sym.hasFlag(IrSymbol.FLAG_RECEIVER_CHECK | IrSymbol.FLAG_REFERENCE_IDENTITY
					| IrSymbol.FLAG_ALLOCATES_ARRAY | IrSymbol.FLAG_STRING_LENGTH | IrSymbol.FLAG_STRING_EQUAL)
					|| isPureScalarMathCall(body, row, sym.name)
					|| readsValueArray(sym)
					|| isLengthPreservingRuntimeCall(sym.name, allowMap);
			default:
				false;
		};

	/**
	 * Non-`Call` part of `keepsArrays`: returns true ONLY if `row` cannot run arbitrary user code and cannot shrink
	 * any array (`ArraySet` and `FieldSet` on `Obj(_)` can only grow an array). Returns `false` for `IrOpcode.Call`;
	 * callers check `IrOpcode.Call` against their own safe-call set.
	 */
	public static function keepsArraysNonCall(body:IrBody, row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet,
				IrOpcode.ToDyn, IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Upcast,
				IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.GlobalGet,
				IrOpcode.TypeDescriptor, IrOpcode.GlobalSet,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.ValueInit,
				IrOpcode.FieldGet, IrOpcode.ArrayGet, IrOpcode.ArraySet, IrOpcode.ArraySize, IrOpcode.MakeEnum,
				IrOpcode.EnumIndex, IrOpcode.EnumField, IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch,
				IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Jump,
				IrOpcode.Branch, IrOpcode.Switch:
				true;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				isScalar(body.valueType(body.operand(row, 0))) && isScalar(body.valueType(body.operand(row, 1)));
			case IrOpcode.Equal:
				isPureEqual(body, row);
			case IrOpcode.FieldSet:
				switch body.valueType(body.operand(row, 0)) {
					case Obj(_): true;
					default: false;
				}
			default:
				false;
		};
}
