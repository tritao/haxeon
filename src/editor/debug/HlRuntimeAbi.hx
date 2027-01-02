package editor.debug;

/**
 * HashLink C runtime struct sizes, field offsets, and flag constants used by the debugger when reading target process memory.
 *
 * Every layout entry corresponds directly to the C struct definitions in `vendor/hashlink/src/hl.h` and is checked against
 * `native/runtime/debug_abi_contract.h` (which enforces C compile-time `_Static_assert` checks against `hl.h`) by
 * `tests/compiler/RuntimeNativeContractMain.hx`.
 */
class HlRuntimeAbi {
	/** `HL_DYNOBJ_INDEX_SHIFT` (`vdynobj` `hl_field_lookup.field_index` packing). */
	public static inline final DYNOBJ_INDEX_SHIFT = 17;

	/** `HL_DYNOBJ_INDEX_MASK` (`(1 << HL_DYNOBJ_INDEX_SHIFT) - 1`). */
	public static inline final DYNOBJ_INDEX_MASK = (1 << DYNOBJ_INDEX_SHIFT) - 1;

	/** `HL_EXC_MAX_STACK` (`hl_thread_info.exc_stack_trace` capacity). */
	public static inline final EXC_MAX_STACK = 256;

	/** `HL_BREAK_REGS` (`hl_thread_info.break_regs` capacity). */
	public static inline final BREAK_REGS = 32;

	/** `sizeof(((hl_thread_info*)0)->thread_name)`. */
	public static inline final THREAD_NAME_SIZE = 128;

	/** `hl_thread_info.flags` bits (`HL_EXC_*` and `HL_THREAD_INVISIBLE`). */
	public static inline final EXC_RETHROW = 1;
	public static inline final EXC_CATCH_ALL = 2;
	public static inline final EXC_IS_THROW = 4;
	public static inline final THREAD_INVISIBLE = 16;

	/** Target pointer width in bytes (`HL_WSIZE`: 8 on 64-bit, 4 on 32-bit). */
	public final ptr:Int;

	public final is64:Bool;

	// `struct hl_type`: { kind (4), class_id (4), union payload (ptr), vobj_proto (ptr), mark_bits (ptr), gc_owner (ptr) }
	public final hlTypeSize:Int;
	public final hlTypeKind:Int;
	public final hlTypePayload:Int;

	// `hl_type_fun`: { args, ret, nargs (+pad on 64-bit), parent, ... }
	public final hlTypeFunParent:Int;

	// `hl_type_obj`: { nfields, nproto, nbindings (+pad on 64-bit), name, super, fields, proto, bindings, global_value, m, rt, ... }
	public final hlTypeObjRt:Int;

	// `struct hl_runtime_obj`: { t, nfields, nproto, size, nmethods, nbindings, pad_size, largest_field, hasPtr (+1 pad), methods, ... }
	public final hlRuntimeObjMethods:Int;

	// `vdynamic`: { t, [__pad on 32-bit], union v (8-byte aligned) }
	public final vdynamicSize:Int;
	public final vdynamicValue:Int;

	// `vobj`: { t } (object instance fields follow immediately)
	public final vobjSize:Int;

	// `vvirtual`: { t, value, next } (`hl_vfields(v)` starts at `vvirtualSize`)
	public final vvirtualSize:Int;
	public final vvirtualValue:Int;

	// `varray`: { t, at, size, capacity, data } (`hl_aptr(a, t)` starts at `*data + ptr`)
	public final varraySize:Int;
	public final varrayAt:Int;
	public final varrayLength:Int;
	public final varrayData:Int;

	// `vclosure`: { t, fun, hasValue, [stackCount on 64-bit], value } (captured 64-bit stack pointers follow `vclosureSize`)
	public final vclosureSize:Int;
	public final vclosureFun:Int;
	public final vclosureHasValue:Int;
	public final vclosureStackCount:Int;
	public final vclosureValue:Int;

	// `hl_field_lookup`: { t, hashed_name, field_index }
	public final hlFieldLookupSize:Int;
	public final hlFieldLookupHashedName:Int;
	public final hlFieldLookupFieldIndex:Int;

	// `vdynobj`: { t, lookup, raw_data, values, nfields, ... }
	public final vdynobjLookup:Int;
	public final vdynobjRawData:Int;
	public final vdynobjValues:Int;
	public final vdynobjNfields:Int;

	// `venum`: { t, index } (constructor parameters follow `venumIndex + 4`, aligned)
	public final venumIndex:Int;

	// `vstring`: { t, bytes, length, hash }
	public final vstringSize:Int;
	public final vstringBytes:Int;
	public final vstringLength:Int;

	// `hl_threads_info`: { count, stopping_world (+pad), threads, global_lock, exclusive_lock, guid_map }
	public final threadsInfoCount:Int;
	public final threadsInfoThreads:Int;
	public final threadsInfoGuidMap:Int;

	// `hl_thread_info`: { thread_id, gc_blocking, stack_top, stack_cur, trap_current, trap_uncaught, exc_handler, exc_value, flags, exc_stack_count, thread_name[128], ... }
	public final threadInfoId:Int;
	public final threadInfoStackTop:Int;
	public final threadInfoTrapCurrent:Int;
	public final threadInfoExcValue:Int;
	public final threadInfoFlags:Int;
	public final threadInfoExcStackCount:Int;
	public final threadInfoName:Int;

	static final ABI_64 = new HlRuntimeAbi(8);
	static final ABI_32 = new HlRuntimeAbi(4);

	function new(ptr:Int) {
		this.ptr = ptr;
		this.is64 = ptr == 8;

		hlTypeKind = 0;
		hlTypePayload = 8;
		hlTypeSize = 8 + ptr * 4;

		hlTypeFunParent = ptr * 3;
		hlTypeObjRt = 8 + ptr * 8;
		hlRuntimeObjMethods = ptr + 24;

		vdynamicValue = 8;
		vdynamicSize = 16;

		vobjSize = ptr;

		vvirtualValue = ptr;
		vvirtualSize = ptr * 3;

		varrayAt = ptr;
		varrayLength = ptr * 2;
		varrayData = ptr * 2 + 8;
		varraySize = ptr * 3 + 8;

		vclosureFun = ptr;
		vclosureHasValue = ptr * 2;
		vclosureStackCount = is64 ? 20 : -1;
		vclosureValue = ptr * 3;
		vclosureSize = ptr * 4;

		hlFieldLookupHashedName = ptr;
		hlFieldLookupFieldIndex = ptr + 4;
		hlFieldLookupSize = ptr + 8;

		vdynobjLookup = ptr;
		vdynobjRawData = ptr * 2;
		vdynobjValues = ptr * 3;
		vdynobjNfields = ptr * 4;

		venumIndex = ptr;

		vstringBytes = ptr;
		vstringLength = ptr * 2;
		vstringSize = ptr * 2 + 8;

		threadsInfoCount = 0;
		threadsInfoThreads = 8;
		threadsInfoGuidMap = 8 + ptr * 3;

		threadInfoId = 0;
		threadInfoStackTop = 8;
		threadInfoTrapCurrent = 8 + ptr * 2;
		threadInfoExcValue = 8 + ptr * 5;
		threadInfoFlags = 8 + ptr * 6;
		threadInfoExcStackCount = threadInfoFlags + 4;
		threadInfoName = threadInfoFlags + 8;
	}

	public static inline function forAlign(align:Align):HlRuntimeAbi
		return align.is64 ? ABI_64 : ABI_32;

	public static inline function for64():HlRuntimeAbi
		return ABI_64;

	public static inline function for32():HlRuntimeAbi
		return ABI_32;

	/** Offset of the `i`-th field pointer slot inside a `vvirtual` (`hl_vfields(v)[i]`). */
	public inline function vvirtualFieldOffset(index:Int):Int
		return vvirtualSize + index * ptr;

	/** Offset of the `i`-th captured stack pointer appended after a 64-bit `vclosure`. */
	public inline function vclosureStackSlotOffset(index:Int):Int
		return vclosureSize + index * ptr;

	/** Offset of `hl_thread_info.exc_stack_trace` for VM version `hlVersion` (assumes Win64 `sizeof(jmp_buf) == 256`). */
	public inline function threadInfoExcStackOffset(hlVersion:Float):Int
		return threadInfoFlags + 8 + 256 + (hlVersion >= 1.13 ? THREAD_NAME_SIZE : 0);

	/** Named constants matching the `HX_DEBUG_ABI{64,32}_*` macros in `native/runtime/debug_abi_contract.h`. */
	public function contractConstants():Map<String, Int> {
		var prefix = is64 ? "HX_DEBUG_ABI64_" : "HX_DEBUG_ABI32_",
			result:Map<String, Int> = [
				prefix + "HL_TYPE_SIZE" => hlTypeSize,
				prefix + "HL_TYPE_KIND" => hlTypeKind,
				prefix + "HL_TYPE_PAYLOAD" => hlTypePayload,
				prefix + "HL_TYPE_FUN_PARENT" => hlTypeFunParent,
				prefix + "HL_TYPE_OBJ_RT" => hlTypeObjRt,
				prefix + "HL_RUNTIME_OBJ_METHODS" => hlRuntimeObjMethods,
				prefix + "VDYNAMIC_SIZE" => vdynamicSize,
				prefix + "VDYNAMIC_VALUE" => vdynamicValue,
				prefix + "VOBJ_SIZE" => vobjSize,
				prefix + "VVIRTUAL_SIZE" => vvirtualSize,
				prefix + "VVIRTUAL_VALUE" => vvirtualValue,
				prefix + "VARRAY_SIZE" => varraySize,
				prefix + "VARRAY_AT" => varrayAt,
				prefix + "VARRAY_LENGTH" => varrayLength,
				prefix + "VARRAY_DATA" => varrayData,
				prefix + "VCLOSURE_SIZE" => vclosureSize,
				prefix + "VCLOSURE_FUN" => vclosureFun,
				prefix + "VCLOSURE_HAS_VALUE" => vclosureHasValue,
				prefix + "VCLOSURE_VALUE" => vclosureValue,
				prefix + "HL_FIELD_LOOKUP_SIZE" => hlFieldLookupSize,
				prefix + "HL_FIELD_LOOKUP_HASHED_NAME" => hlFieldLookupHashedName,
				prefix + "HL_FIELD_LOOKUP_FIELD_INDEX" => hlFieldLookupFieldIndex,
				prefix + "VDYNOBJ_LOOKUP" => vdynobjLookup,
				prefix + "VDYNOBJ_RAW_DATA" => vdynobjRawData,
				prefix + "VDYNOBJ_VALUES" => vdynobjValues,
				prefix + "VDYNOBJ_NFIELDS" => vdynobjNfields,
				prefix + "VENUM_INDEX" => venumIndex,
				prefix + "VSTRING_SIZE" => vstringSize,
				prefix + "VSTRING_BYTES" => vstringBytes,
				prefix + "VSTRING_LENGTH" => vstringLength,
				prefix + "HL_THREADS_INFO_COUNT" => threadsInfoCount,
				prefix + "HL_THREADS_INFO_THREADS" => threadsInfoThreads,
				prefix + "HL_THREADS_INFO_GUID_MAP" => threadsInfoGuidMap,
				prefix + "HL_THREAD_INFO_ID" => threadInfoId,
				prefix + "HL_THREAD_INFO_STACK_TOP" => threadInfoStackTop,
				prefix + "HL_THREAD_INFO_TRAP_CURRENT" => threadInfoTrapCurrent,
				prefix + "HL_THREAD_INFO_EXC_VALUE" => threadInfoExcValue,
				prefix + "HL_THREAD_INFO_FLAGS" => threadInfoFlags,
				prefix + "HL_THREAD_INFO_EXC_STACK_COUNT" => threadInfoExcStackCount,
				prefix + "HL_THREAD_INFO_THREAD_NAME" => threadInfoName
			];
		if (is64)
			result.set(prefix + "VCLOSURE_STACK_COUNT", vclosureStackCount);
		return result;
	}

	/** Word-size-independent constants matching `HX_DEBUG_ABI_*` in `native/runtime/debug_abi_contract.h`. */
	public static function sharedContractConstants():Map<String, Int>
		return [
			"HX_DEBUG_ABI_DYNOBJ_INDEX_SHIFT" => DYNOBJ_INDEX_SHIFT,
			"HX_DEBUG_ABI_EXC_MAX_STACK" => EXC_MAX_STACK,
			"HX_DEBUG_ABI_BREAK_REGS" => BREAK_REGS,
			"HX_DEBUG_ABI_THREAD_NAME_SIZE" => THREAD_NAME_SIZE,
			"HX_DEBUG_ABI_EXC_RETHROW" => EXC_RETHROW,
			"HX_DEBUG_ABI_EXC_CATCH_ALL" => EXC_CATCH_ALL,
			"HX_DEBUG_ABI_EXC_IS_THROW" => EXC_IS_THROW,
			"HX_DEBUG_ABI_THREAD_INVISIBLE" => THREAD_INVISIBLE
		];
}
