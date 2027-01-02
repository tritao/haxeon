package editor.debug;

import platform.HostSystem;

/**
 * Target OS/CPU ABI for platform-dependent C runtime fields such as `jmp_buf` inside `hl_trap_ctx` and `hl_thread_info`.
 */
enum HlTargetAbi {
	Win64X64;
	Win32X86;
	LinuxX64;
	LinuxArm64;
	MacX64;
	MacArm64;
}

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

	/** Target `sizeof(jmp_buf)` and unmangled saved-PC offsets (`hl_trap_ctx.buf`, `hl_thread_info.gc_regs`). */
	public static inline final WIN64_JMP_BUF_SIZE = 256;
	public static inline final WIN64_JMP_BUF_PC = 80; // MSVC `_JUMP_BUFFER.Rip` (`0x50`) & `jit_x86_64.c` `JIT_CUSTOM_LONGJUMP`
	public static inline final WIN32_JMP_BUF_SIZE = 64;
	public static inline final WIN32_JMP_BUF_PC = 20; // MSVC `__JUMP_BUFFER.Eip` (`0x14`)
	public static inline final LINUX_X64_JMP_BUF_SIZE = 200; // glibc x86-64 `jmp_buf` (`JB_PC` is `PTR_MANGLE`d)
	public static inline final LINUX_ARM64_JMP_BUF_SIZE = 312; // glibc AArch64 `jmp_buf` (`JB_LR` is `PTR_MANGLE`d)
	public static inline final MAC_X64_JMP_BUF_SIZE = 148; // Darwin x86-64 `jmp_buf` (padded to 8-byte alignment in `hl_thread_info`)
	public static inline final MAC_X64_JMP_BUF_PC = 56; // Darwin x86-64 `_setjmp` `JB_RIP` (`0x38`)
	public static inline final MAC_ARM64_JMP_BUF_SIZE = 192; // Darwin ARM64 `jmp_buf` (saved LR is pointer-mangled / PAC-signed)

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

	// `hl_thread_info`: { thread_id, gc_blocking, stack_top, stack_cur, trap_current, trap_uncaught, exc_handler, exc_value, flags, exc_stack_count, thread_name[128], gc_regs, ... }
	public final threadInfoId:Int;
	public final threadInfoStackTop:Int;
	public final threadInfoTrapCurrent:Int;
	public final threadInfoExcValue:Int;
	public final threadInfoFlags:Int;
	public final threadInfoExcStackCount:Int;
	public final threadInfoName:Int;
	public final threadInfoGcRegs:Int;

	// `hl_trap_ctx`: { jmp_buf buf, prev, tcheck, prof_depth }
	public final trapCtxBuf:Int;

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
		threadInfoGcRegs = threadInfoName + THREAD_NAME_SIZE;

		trapCtxBuf = 0;
	}

	/** Resolves the target OS/CPU ABI for platform-dependent `jmp_buf` layouts (`hl_trap_ctx` and `hl_thread_info`). */
	public static function targetAbi(align:Align, arch:CpuArch, isWinCall:Bool):HlTargetAbi {
		if (isWinCall)
			return align.is64 ? Win64X64 : Win32X86;
		if (HostSystem.isMac())
			return arch == Arm64 ? MacArm64 : MacX64;
		return arch == Arm64 ? LinuxArm64 : LinuxX64;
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

	/**
	 * Byte offset of the unmangled saved instruction pointer inside `hl_trap_ctx`, or `-1` when the target platform's
	 * `setjmp` pointer-mangles / PAC-signs the saved PC (`LinuxX64`, `LinuxArm64`, `MacArm64`).
	 *
	 * HashLink's JIT populates `hl_trap_ctx.buf` via `SETJMP_FUN` (`vendor/hashlink/src/jit_emit.c`). On Win64,
	 * `JIT_CUSTOM_LONGJUMP` (`vendor/hashlink/src/jit_x86_64.c`) also reads the saved RIP directly from `[buf + 0x50]`.
	 */
	public function trapCtxPcOffset(target:HlTargetAbi):Int
		return switch (target) {
			case Win64X64: trapCtxBuf + WIN64_JMP_BUF_PC;
			case Win32X86: trapCtxBuf + WIN32_JMP_BUF_PC;
			case MacX64: trapCtxBuf + MAC_X64_JMP_BUF_PC;
			case LinuxX64, LinuxArm64, MacArm64: -1;
		};

	/** Stride of `hl_thread_info.gc_regs` (`sizeof(jmp_buf)` rounded up to `void *` alignment) before `exc_stack_trace`. */
	public function jmpBufStride(target:HlTargetAbi):Int {
		final size = switch (target) {
			case Win64X64: WIN64_JMP_BUF_SIZE;
			case Win32X86: WIN32_JMP_BUF_SIZE;
			case LinuxX64: LINUX_X64_JMP_BUF_SIZE;
			case LinuxArm64: LINUX_ARM64_JMP_BUF_SIZE;
			case MacX64: MAC_X64_JMP_BUF_SIZE;
			case MacArm64: MAC_ARM64_JMP_BUF_SIZE;
		};
		return (size + ptr - 1) & ~(ptr - 1);
	}

	/** Offset of `hl_thread_info.exc_stack_trace` for VM version `hlVersion` and target ABI `target`. */
	public inline function threadInfoExcStackOffset(hlVersion:Float, target:HlTargetAbi):Int
		return (hlVersion >= 1.13 ? threadInfoGcRegs : threadInfoName) + jmpBufStride(target);

	/** Offset of `hl_thread_info.break_rip` (immediately after `exc_stack_trace[HL_EXC_MAX_STACK]`). */
	public inline function threadInfoBreakRipOffset(hlVersion:Float, target:HlTargetAbi):Int
		return threadInfoExcStackOffset(hlVersion, target) + EXC_MAX_STACK * ptr;

	/** Offset of `hl_thread_info.break_regs[index]` relative to `break_rip`. */
	public inline function breakRegOffset(index:Int):Int
		return (index + 1) * ptr;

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
				prefix + "HL_THREAD_INFO_THREAD_NAME" => threadInfoName,
				prefix + "HL_THREAD_INFO_GC_REGS" => threadInfoGcRegs,
				prefix + "HL_TRAP_CTX_BUF" => trapCtxBuf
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
			"HX_DEBUG_ABI_THREAD_INVISIBLE" => THREAD_INVISIBLE,
			"HX_DEBUG_ABI_WIN64_JMP_BUF_SIZE" => WIN64_JMP_BUF_SIZE,
			"HX_DEBUG_ABI_WIN64_JMP_BUF_PC" => WIN64_JMP_BUF_PC,
			"HX_DEBUG_ABI_WIN32_JMP_BUF_SIZE" => WIN32_JMP_BUF_SIZE,
			"HX_DEBUG_ABI_WIN32_JMP_BUF_PC" => WIN32_JMP_BUF_PC,
			"HX_DEBUG_ABI_LINUX_X64_JMP_BUF_SIZE" => LINUX_X64_JMP_BUF_SIZE,
			"HX_DEBUG_ABI_LINUX_ARM64_JMP_BUF_SIZE" => LINUX_ARM64_JMP_BUF_SIZE,
			"HX_DEBUG_ABI_MAC_X64_JMP_BUF_SIZE" => MAC_X64_JMP_BUF_SIZE,
			"HX_DEBUG_ABI_MAC_X64_JMP_BUF_PC" => MAC_X64_JMP_BUF_PC,
			"HX_DEBUG_ABI_MAC_ARM64_JMP_BUF_SIZE" => MAC_ARM64_JMP_BUF_SIZE
		];
}
