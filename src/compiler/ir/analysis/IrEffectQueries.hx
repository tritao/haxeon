package compiler.ir.analysis;

import compiler.core.StdlibNames;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrFunctionEffects.IrCalleeEffects;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.scalars.IrScalarWordBits;

/** What an instruction may do to the memory `__bytes_held` answered for (`IrEffectQueries.heldEffect`), the least first. */
enum abstract IrHeldEffect(Int) to Int {
	/** It neither gives memory back nor lets the collector run: the answer and the pointer both stay good. */
	var Keeps = 0;

	/**
	 * It may collect, but gives nothing back itself: the answer stays good, the pointer only while something else holds the `Bytes`,
	 * as a raw pointer does not and the memory's finalizer frees it.
	 */
	var Collects = 1;

	/**
	 * It may give the memory back (`dispose`, `trim`), or run code that does: every call not known better, by its name or by what
	 * the program's functions do (`IrFunctionEffects`).
	 */
	var Ends = 2;
}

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
	 * A math native every backend computes in place (`sqrtsd`/`fsqrt`/`f64.sqrt` and the like), so no register is lost across
	 * it. `floor` and `ceil` are not listed: the x86-64 JIT calls them on a CPU without SSE4.1.
	 */
	public static inline function isInlineScalarMath(name:String):Bool
		return name == "__math_sqrt" || name == "__math_abs";

	/**
	 * `haxeon_runtime` C helpers guaranteed to run no user code, resize no existing array,
	 * and write no Haxe object fields or globals.
	 */
	public static function isLengthPreservingRuntimeCall(name:String, allowMap:Bool = true):Bool {
		if (name == StdlibNames.BYTES_HELD)
			return true;
		if (name.byteLength() < 7 || name.utf8Bytes().get(0) != 95 || name.utf8Bytes().get(1) != 95)
			return false;
		if (name == "__int64_to_string")
			return true;
		if (name.startsWith("__string_"))
			return switch name {
				case "__string_equal", "__string_compare_full", "__string_hash", "__string_byte_slice",
					"__string_from_char_code", "__string_concat",
					"__string_concat3", "__string_concat4", "__string_concat5", "__string_concat6",
					"__string_concat7", "__string_concat8", "__string_from_int", "__string_from_f64",
					"__string_to_lower_case", "__string_to_upper_case", "__string_ltrim", "__string_rtrim",
					"__string_trim", "__string_replace", "__string_split", "__string_from_bytes", "__string_bytes",
					"__string_buffer_new", "__string_buffer_add", "__string_buffer_add_char",
					"__string_buffer_add_bytes",
					"__string_buffer_to_string", "__string_buffer_byte_length":
					true;
				default:
					false;
			};
		if (name.startsWith("__bytes_"))
			return switch name {
				case "__bytes_length", "__bytes_get", "__bytes_get_data", "__bytes_get_i32", "__bytes_get_float",
					"__bytes_get_double", "__bytes_try_set", "__bytes_try_set_i32", "__bytes_try_set_float",
					"__bytes_try_set_double", "__bytes_try_blit", "__bytes_compare", "__bytes_to_string",
					"__bytes_alloc", "__bytes_of_string", "__bytes_sub", "__bytes_get_string", "__bytes_of_data":
					true;
				default:
					false;
			};
		return allowMap && name.startsWith("__map_");
	}

	/**
	 * `haxeon_runtime` array C helpers that may resize arrays (so NOT safe for `ArraySize`),
	 * but run no user code and never write Haxe object fields or globals.
	 */
	public static function isFieldPreservingArrayCall(name:String):Bool {
		if (!name.startsWith("__array_"))
			return false;
		return name.startsWith("__array_push_")
			|| name.startsWith("__array_pop_")
			|| name.startsWith("__array_resize_")
			|| name.startsWith("__array_copy_")
			|| name.startsWith("__array_slice_")
			|| name.startsWith("__array_concat_")
			|| name.startsWith("__array_splice_")
			|| name.startsWith("__array_shift_")
			|| name.startsWith("__array_unshift_")
			|| name.startsWith("__array_reverse_")
			|| name.startsWith("__array_insert_")
			|| name.startsWith("__array_get_")
			|| name.startsWith("__array_set_");
	}

	/**
	 * Verified `haxeon_runtime` array helpers that run no user code and never shrink any existing array
	 * (they read, allocate, or only grow/preserve length).
	 */
	public static function isNonShrinkingArrayRuntimeCall(name:String):Bool {
		if (!name.startsWith("__array_"))
			return false;
		if (name.startsWith("__array_index_of_"))
			return name != "__array_index_of_any";
		return name.startsWith("__array_push_")
			|| name.startsWith("__array_alloc_")
			|| name.startsWith("__array_copy_")
			|| name.startsWith("__array_concat_")
			|| name.startsWith("__array_slice_")
			|| name.startsWith("__array_reverse_")
			|| name.startsWith("__array_insert_")
			|| name.startsWith("__array_unshift_")
			|| name == "__array_get_any"
			|| name == "__array_set_any";
	}

	/**
	 * Calls that leave every array's size as it is: the runtime's value array reads and checks, and the conversions of a
	 * scalar to and from its storage word (`IrScalarWordBits`).
	 */
	public static function readsValueArray(sym:IrSymbol):Bool {
		if (IrScalarWordBits.isTransport(sym.intrinsic()))
			return true;
		var name = sym.name;
		return name.startsWith("__value_array_read_") || name == "__value_array_validate"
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
		return name.startsWith("__value_array_write_") || name == "__value_array_mark"
			|| name == "__value_array_clear_scalar" || name == "__value_array_clear_ref";
	}

	/**
	 * Single source of truth for non-`Call` instructions that cannot run arbitrary user code and cannot shrink any array.
	 * Returns `false` for `IrOpcode.Call`; callers check `IrOpcode.Call` against their own safe-call set.
	 *
	 * Subtle semantic flags:
	 * - `allowSafeCast`: `SafeCast` never runs user code or resizes arrays, but may throw `InvalidCast`; callers that
	 *   permit trapping casts across the analyzed span (e.g. GVN, non-try BCE/versioning) pass `true`.
	 * - `allowCheckedArraySet`: checked `ArraySet` (without `UNCHECKED_AUX`) never shrinks an array (and throws on
	 *   out-of-bounds per ADR 0031), so bounds-preservation queries (`IrLoopBounds`, `IrBoundsCheckElimination`,
	 *   `IrLoopBoundsVersioning`) pass `true`. `keepsArrayLengths` passes `false` so LICM/GVN/callee-effects remain
	 *   conservative on unverified array writes.
	 */
	public static function keepsArraysNonCall(body:IrBody, row:Int, allowSafeCast:Bool = false,
			allowCheckedArraySet:Bool = true):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset, IrOpcode.MemoryLoad, IrOpcode.SpanGet,
				IrOpcode.ToDyn, IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Upcast,
				IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.NullCheck, IrOpcode.Select,
				IrOpcode.FloatUnary, IrOpcode.GlobalGet,
				IrOpcode.TypeDescriptor, IrOpcode.GlobalSet,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.NewObject, IrOpcode.NewArray,
				IrOpcode.ValueInit,
				IrOpcode.FieldGet, IrOpcode.StructureGet, IrOpcode.StructureSet, IrOpcode.ArrayGet, IrOpcode.ArraySize,
				IrOpcode.MakeEnum, IrOpcode.EnumIndex, IrOpcode.EnumField, IrOpcode.BeginTry,
				IrOpcode.EndTry, IrOpcode.Catch, IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw,
				IrOpcode.Rethrow, IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch:
				true;
			case IrOpcode.SafeCast:
				allowSafeCast;
			case IrOpcode.ArraySet:
				allowCheckedArraySet || IrBoundsCheckElimination.unchecked(body.aux(row));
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
			default:
				false;
		};

	/**
	 * Returns true ONLY if `row` cannot run arbitrary user code and cannot resize (shrink OR grow) any array.
	 * Only BCE-proven in-bounds `ArraySet` (`aux == UNCHECKED_AUX`) is treated as length-preserving here. With `callees`,
	 * a call of a function of the program is judged by what it does.
	 */
	public static function keepsArrayLengths(body:IrBody, row:Int, allowSafeCast:Bool = true, allowMap:Bool = true,
			?callees:IrCalleeEffects):Bool {
		if (body.opcode(row) == IrOpcode.Call) {
			var sym = body.symbol(row);
			return sym.hasFlag(IrSymbol.FLAG_REFERENCE_IDENTITY
				| IrSymbol.FLAG_ALLOCATES_ARRAY | IrSymbol.FLAG_STRING_EQUAL)
				|| isPureScalarMathCall(body, row, sym.name)
				|| readsValueArray(sym)
				|| isLengthPreservingRuntimeCall(sym.name, allowMap)
				|| (callees != null && !callees.mayResize(body, row));
		}
		return keepsArraysNonCall(body, row, allowSafeCast, false);
	}

	/**
	 * Returns true ONLY if `row` cannot run arbitrary user code and cannot shrink any array (arrays may still grow,
	 * e.g. via `__array_push_*`). Used by non-try bounds-check elimination and loop bounds versioning.
	 * With `callees`, direct calls whose whole-program callee effects prove `!callees.mayResize` are also allowed.
	 */
	public static function keepsArrays(body:IrBody, row:Int, ?callees:IrCalleeEffects):Bool {
		if (body.opcode(row) == IrOpcode.Call) {
			var sym = body.symbol(row);
			return keepsArrayLengths(body, row, true, true, callees)
				|| isNonShrinkingArrayRuntimeCall(sym.name);
		}
		return keepsArraysNonCall(body, row, true, true);
	}

	/** Whether `row` asks the runtime where a `Bytes` is while it has its first `end` bytes (`__bytes_held`), which never traps. */
	public static inline function isBytesHeld(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.symbol(row).name == StdlibNames.BYTES_HELD
			&& body.operandCount(row) == 2;

	/**
	 * What `row` may do to memory `__bytes_held` answered for. Only what is known to be harmless is less than `Ends`. A thread stops
	 * for another's collection only where it allocates or blocks, so an instruction that does neither keeps the pointer too. With
	 * `callees`, a call of a function of the program is judged by what it does.
	 */
	public static function heldEffect(body:IrBody, row:Int, objects:Null<IrObjectTable>,
			?callees:IrCalleeEffects):IrHeldEffect
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.StaticDataAddress, IrOpcode.PointerOffset,
				IrOpcode.MemoryLoad, IrOpcode.MemoryStore, IrOpcode.SpanGet, IrOpcode.IntToFloat, IrOpcode.IntToInt64,
				IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat, IrOpcode.UnsignedToFloat, IrOpcode.FloatToInt,
				IrOpcode.FloatToFloat, IrOpcode.ClassId, IrOpcode.ExactTypeTest, IrOpcode.NullCheck, IrOpcode.Select,
				IrOpcode.FloatUnary, IrOpcode.ArraySize,
				IrOpcode.EnumIndex, IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow,
				IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch:
				IrHeldEffect.Keeps;
			case IrOpcode.GlobalGet, IrOpcode.EnumField, IrOpcode.ArrayGet:
				isPlainWord(body.valueType(body.output(row))) ? IrHeldEffect.Keeps : IrHeldEffect.Collects;
			case IrOpcode.FieldGet:
				keepsFieldAccess(body, body.operand(row, 0), body.output(row),
					objects) ? IrHeldEffect.Keeps : IrHeldEffect.Collects;
			case IrOpcode.FieldSet:
				if (!isObject(body.valueType(body.operand(row, 0))))
					IrHeldEffect.Ends;
				else
					keepsFieldAccess(body, body.operand(row, 0), body.operand(row, 1),
						objects) ? IrHeldEffect.Keeps : IrHeldEffect.Collects;
			case IrOpcode.ArraySet:
				IrBoundsCheckElimination.unchecked(body.aux(row))
					&& isPlainWord(body.valueType(body.operand(row, 2))) ? IrHeldEffect.Keeps : IrHeldEffect.Collects;
			case IrOpcode.NewArray:
				IrHeldEffect.Collects;
			case IrOpcode.Call:
				var sym = body.symbol(row);
				if (sym.hasFlag(IrSymbol.FLAG_REFERENCE_IDENTITY | IrSymbol.FLAG_STRING_EQUAL)
					|| isBytesHeld(body, row) || isBytesAccess(sym.name) || isPureScalarMathCall(body, row, sym.name))
					IrHeldEffect.Keeps;
				else if (sym.hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY) || keepsValueArrayElements(sym)
					|| isLengthPreservingRuntimeCall(sym.name, false) || isFieldPreservingArrayCall(sym.name))
					IrHeldEffect.Collects;
				else
					callees == null ? IrHeldEffect.Ends : callees.heldEffect(body, row, objects);
			case IrOpcode.Equal, IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd,
				IrOpcode.BitXor, IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight,
				IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				keepsArrayLengths(body, row) ? IrHeldEffect.Keeps : IrHeldEffect.Ends;
			default:
				keepsArrayLengths(body, row, false, false) ? IrHeldEffect.Collects : IrHeldEffect.Ends;
		};

	static function isObject(type:IrType):Bool
		return switch type {
			case Obj(_), Nullable(Obj(_)): true;
			default: false;
		};

	/** Whether a value of `type` is a word that is copied as it is: no box is made for it, and it is no value object. */
	static function isPlainWord(type:IrType):Bool
		return switch type {
			case Bytes, ManagedBytes, RawPtr, Array(_): true;
			default: isScalar(type);
		};

	/** Whether reading or writing `value` in a field of `object` moves one word. */
	static function keepsFieldAccess(body:IrBody, object:IrValueId, value:IrValueId,
			objects:Null<IrObjectTable>):Bool
		return isObject(body.valueType(object)) && isWord(body, value, objects);

	/**
	 * Whether every argument of the call `row`, and its result, is one word handed over as it is, so that making the call allocates
	 * nothing whatever way a backend passes values and optionals.
	 */
	public static function passesPlainWords(body:IrBody, row:Int, objects:Null<IrObjectTable>):Bool {
		for (index in 0...body.operandCount(row))
			if (!isWord(body, body.operand(row, index), objects))
				return false;
		var result = body.output(row);
		return !result.exists() || body.valueType(result).match(Void) || isWord(body, result, objects);
	}

	/**
	 * Whether `row` does nothing but compute a value from its operands, the same each time: it reads and writes no memory, makes
	 * nothing, and calls nothing but scalar math.
	 */
	public static function computesFromOperands(body:IrBody, row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.PointerOffset, IrOpcode.IntToFloat,
				IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat, IrOpcode.UnsignedToFloat,
				IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.Select, IrOpcode.FloatUnary, IrOpcode.Return,
				IrOpcode.Jump, IrOpcode.Branch,
				IrOpcode.Switch:
				true;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitXor,
				IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual, IrOpcode.UnsignedDiv,
				IrOpcode.UnsignedMod, IrOpcode.Equal:
				isScalar(body.valueType(body.operand(row, 0))) && isScalar(body.valueType(body.operand(row, 1)));
			case IrOpcode.Call:
				isPureScalarMathCall(body, row, body.symbol(row).name);
			default:
				false;
		};

	/** Whether `value` is one word: a plain one, or a reference to an object `objects` knows to be no value. */
	static function isWord(body:IrBody, value:IrValueId, objects:Null<IrObjectTable>):Bool {
		if (isPlainWord(body.valueType(value)))
			return true;
		if (objects == null)
			return false;
		return switch body.valueType(value) {
			case Obj(_):
				var descriptor = objects.getById(body.valueSymbolId(value));
				descriptor != null && !descriptor.isValue;
			default: false;
		};
	}

	/** The runtime's reads, writes and copies of `Bytes` in place, which allocate nothing. */
	static function isBytesAccess(name:String):Bool
		return switch name {
			case "__bytes_length", "__bytes_get", "__bytes_get_data", "__bytes_get_i32", "__bytes_get_float",
				"__bytes_get_double", "__bytes_try_set", "__bytes_try_set_i32", "__bytes_try_set_float",
				"__bytes_try_set_double", "__bytes_try_blit", "__bytes_compare":
				true;
			default:
				false;
		};

}
