package compiler.core;

/**
 * Single source of truth for effect and runtime-contract traits of known `haxeon_runtime` natives (and the small set of
 * zero-allocation `$rawptr.*` / `$value.place` operations accepted in `@:noGc` islands).
 *
 * `IrSymbol` computes `nativeFlags = RuntimeNativeFlags.classify(name)` once on interning so every IR pass checks a
 * single O(1) bitmask instead of repeating string switches or `Map<String, Bool>` lookups.
 */
class RuntimeNativeFlags {
	/** Pure scalar math runtime helper (callers still verify scalar operands/result). */
	public static inline final PURE_SCALAR_MATH = 1 << 0;

	/** Math native every backend computes in place (`__math_sqrt`, `__math_abs`). */
	public static inline final INLINE_SCALAR_MATH = 1 << 1;

	/** Length-preserving runtime call (excluding `__map_*`), running no user code and writing no Haxe fields/globals. */
	public static inline final LENGTH_PRESERVING = 1 << 2;

	/** `__map_*` prefix — treated as length-preserving only when `allowMap` is true. */
	public static inline final MAP_NATIVE = 1 << 3;

	/** Array runtime helper that may resize arrays but runs no user code and writes no Haxe fields/globals. */
	public static inline final FIELD_PRESERVING_ARRAY = 1 << 4;

	/** Array runtime helper that runs no user code and never shrinks any existing array. */
	public static inline final NON_SHRINKING_ARRAY = 1 << 5;

	/** Array runtime helpers beyond `LENGTH_PRESERVING` that never mutate existing array elements or object fields. */
	public static inline final ARRAY_PRESERVING_EXTRA = 1 << 6;

	/** Runtime native guaranteed never to return null (`IrSymbol.FLAG_NON_NULL_RETURN`). */
	public static inline final NON_NULL_RETURN = 1 << 7;

	/** Runtime native that reads its operands and stores nothing a value class could alias (`IrCopyElision`). */
	public static inline final COPY_ELISION_PURE = 1 << 8;

	/** Value-array runtime helper that reads/validates without changing any array's size. */
	public static inline final READS_VALUE_ARRAY = 1 << 9;

	/** Non-intrinsic runtime helper that leaves every array's size and value-array element presence intact. */
	public static inline final KEEPS_VALUE_ARRAY_ELEMENTS = 1 << 10;

	/** Runtime reads, writes, and copies of `Bytes` in place that allocate nothing. */
	public static inline final BYTES_ACCESS = 1 << 11;

	/** Runtime operation guaranteed not to allocate on the collector's heap (`NoGcIslands`). */
	public static inline final NO_GC_OP = 1 << 12;

	/** Exact match for `__bytes_length`. */
	public static inline final BYTES_LENGTH = 1 << 13;

	/** Exact match for `__bytes_held` (`StdlibNames.BYTES_HELD`). */
	public static inline final BYTES_HELD = 1 << 14;

	/** Runtime native that writes or deletes an object's field by name. */
	public static inline final REFLECT_FIELD_WRITE = 1 << 15;

	/** Classifies `name` into its bitmask of `RuntimeNativeFlags`. */
	public static function classify(name:String):Int {
		var len = name.byteLength();
		if (len < 7)
			return 0;
		var first = name.utf8Bytes().get(0);
		if (first == 36)
			return classifySynthetic(name);
		if (first != 95 || name.utf8Bytes().get(1) != 95)
			return name == StdlibNames.BYTES_HELD ? LENGTH_PRESERVING | BYTES_HELD : 0;
		if (name.startsWith("__string_"))
			return classifyString(name);
		if (name.startsWith("__bytes_"))
			return classifyBytes(name);
		if (name.startsWith("__array_"))
			return classifyArray(name, len);
		if (name.startsWith("__value_array_"))
			return classifyValueArray(name);
		if (name.startsWith("__math_"))
			return classifyMath(name);
		if (name.startsWith("__map_"))
			return MAP_NATIVE;
		if (name.startsWith("__reflect_"))
			return classifyReflect(name);
		return switch name {
			case "__std_int_f64": PURE_SCALAR_MATH | COPY_ELISION_PURE | NO_GC_OP;
			case "__int64_to_string": LENGTH_PRESERVING | NON_NULL_RETURN | COPY_ELISION_PURE;
			case "__std_string": NON_NULL_RETURN;
			default: 0;
		};
	}

	/** Whether `name` has any bit in `mask` set. */
	public static inline function hasAny(name:String, mask:Int):Bool
		return (classify(name) & mask) != 0;

	static function classifySynthetic(name:String):Int
		return switch name {
			case "$value.place", "$rawptr.isNull", "$rawptr.offset", "$rawptr.byteOffset", "$rawptr.frameBytes",
				"$rawptr.load", "$rawptr.store", "$rawptr.load.flat", "$rawptr.store.flat", "$rawptr.ref.flat":
				NO_GC_OP;
			default:
				0;
		};

	static function classifyMath(name:String):Int
		return switch name {
			case "__math_sqrt", "__math_abs":
				PURE_SCALAR_MATH | INLINE_SCALAR_MATH | (name == "__math_sqrt" ? NO_GC_OP : 0);
			case "__math_min", "__math_max":
				PURE_SCALAR_MATH;
			case "__math_fmod":
				PURE_SCALAR_MATH | COPY_ELISION_PURE | NO_GC_OP;
			case "__math_ceil", "__math_floor":
				NO_GC_OP;
			default:
				0;
		};

	static function classifyString(name:String):Int
		return switch name {
			case "__string_concat", "__string_concat3", "__string_concat4", "__string_concat5",
				"__string_concat6", "__string_concat7", "__string_concat8", "__string_from_int",
				"__string_from_f64":
				LENGTH_PRESERVING | NON_NULL_RETURN | COPY_ELISION_PURE;
			case "__string_equal", "__string_hash":
				LENGTH_PRESERVING | COPY_ELISION_PURE;
			case "__string_from_char_code", "__string_from_bytes", "__string_buffer_new",
				"__string_buffer_to_string", "__string_byte_slice", "__string_ltrim", "__string_rtrim",
				"__string_trim", "__string_to_lower_case", "__string_to_upper_case", "__string_replace",
				"__string_split":
				LENGTH_PRESERVING | NON_NULL_RETURN;
			case "__string_compare_full", "__string_bytes", "__string_buffer_add", "__string_buffer_add_char",
				"__string_buffer_add_bytes", "__string_buffer_byte_length":
				LENGTH_PRESERVING;
			default:
				0;
		};

	static function classifyBytes(name:String):Int
		return switch name {
			case "__bytes_length":
				LENGTH_PRESERVING | BYTES_ACCESS | NO_GC_OP | BYTES_LENGTH;
			case "__bytes_get", "__bytes_get_i32", "__bytes_get_float", "__bytes_get_double", "__bytes_try_set",
				"__bytes_try_set_i32", "__bytes_try_set_float", "__bytes_try_set_double", "__bytes_try_blit",
				"__bytes_compare":
				LENGTH_PRESERVING | BYTES_ACCESS | NO_GC_OP;
			case "__bytes_get_data":
				LENGTH_PRESERVING | BYTES_ACCESS;
			case "__bytes_alloc", "__bytes_of_string", "__bytes_sub", "__bytes_to_string", "__bytes_get_string",
				"__bytes_of_data":
				LENGTH_PRESERVING | NON_NULL_RETURN;
			default:
				0;
		};

	static function classifyArray(name:String, len:Int):Int {
		if (name.startsWith("__array_alloc_"))
			return NON_SHRINKING_ARRAY | (len > 14 ? NON_NULL_RETURN : 0);
		if (name.startsWith("__array_copy_") || name.startsWith("__array_slice_") || name.startsWith("__array_concat_"))
			return FIELD_PRESERVING_ARRAY | NON_SHRINKING_ARRAY | ARRAY_PRESERVING_EXTRA | NON_NULL_RETURN;
		if (name.startsWith("__array_get_"))
			return FIELD_PRESERVING_ARRAY | ARRAY_PRESERVING_EXTRA
				| (name == "__array_get_any" ? NON_SHRINKING_ARRAY : 0);
		if (name.startsWith("__array_push_") || name.startsWith("__array_unshift_")
			|| name.startsWith("__array_reverse_")
			|| name.startsWith("__array_insert_"))
			return FIELD_PRESERVING_ARRAY | NON_SHRINKING_ARRAY;
		if (name.startsWith("__array_splice_"))
			return FIELD_PRESERVING_ARRAY | NON_NULL_RETURN;
		if (name.startsWith("__array_set_"))
			return FIELD_PRESERVING_ARRAY | (name == "__array_set_any" ? NON_SHRINKING_ARRAY : 0);
		if (name.startsWith("__array_pop_") || name.startsWith("__array_resize_") || name.startsWith("__array_shift_"))
			return FIELD_PRESERVING_ARRAY;
		if (name.startsWith("__array_join_"))
			return NON_NULL_RETURN;
		if (name.startsWith("__array_index_of_"))
			return name != "__array_index_of_any" ? NON_SHRINKING_ARRAY : 0;
		return 0;
	}

	static function classifyValueArray(name:String):Int {
		if (name.startsWith("__value_array_read_"))
			return READS_VALUE_ARRAY | KEEPS_VALUE_ARRAY_ELEMENTS;
		if (name.startsWith("__value_array_write_"))
			return KEEPS_VALUE_ARRAY_ELEMENTS;
		return switch name {
			case "__value_array_validate", "__value_array_check_index", "__value_array_is_initialized":
				READS_VALUE_ARRAY | KEEPS_VALUE_ARRAY_ELEMENTS;
			case "__value_array_mark", "__value_array_clear_scalar", "__value_array_clear_ref":
				KEEPS_VALUE_ARRAY_ELEMENTS;
			default:
				0;
		};
	}

	static function classifyReflect(name:String):Int
		return switch name {
			case "__reflect_set_field", "__reflect_delete_field", "__reflect_object_set_field":
				REFLECT_FIELD_WRITE;
			default:
				0;
		};
}
