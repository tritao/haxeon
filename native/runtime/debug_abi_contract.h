/*
 * HashLink runtime struct ABI contract shared with the debugger (`src/editor/debug/HlRuntimeAbi.hx`).
 *
 * The debugger inspects target process memory directly through OS debug APIs using the struct sizes, field offsets,
 * and runtime flags defined in `HlRuntimeAbi.hx`. Every constant below is verified at C compile time against
 * `vendor/hashlink/src/hl.h` via `_Static_assert`, and `tests/compiler/RuntimeNativeContractMain.hx` verifies that
 * every `HX_DEBUG_ABI*` constant here agrees with `HlRuntimeAbi.hx`.
 *
 * If a HashLink runtime struct layout changes (for example, adding a field to `struct hl_type`), the native build
 * fails immediately here instead of silently breaking debugger expression evaluation or thread inspection.
 */
#ifndef HX_DEBUG_ABI_CONTRACT_H
#define HX_DEBUG_ABI_CONTRACT_H

#include <stddef.h>
#include <hl.h>

/* 64-bit target layout (`Align.ptr == 8`) */
#define HX_DEBUG_ABI64_HL_TYPE_SIZE 40
#define HX_DEBUG_ABI64_HL_TYPE_KIND 0
#define HX_DEBUG_ABI64_HL_TYPE_PAYLOAD 8
#define HX_DEBUG_ABI64_HL_TYPE_FUN_PARENT 24
#define HX_DEBUG_ABI64_HL_TYPE_OBJ_RT 72
#define HX_DEBUG_ABI64_HL_RUNTIME_OBJ_METHODS 32
#define HX_DEBUG_ABI64_VDYNAMIC_SIZE 16
#define HX_DEBUG_ABI64_VDYNAMIC_VALUE 8
#define HX_DEBUG_ABI64_VOBJ_SIZE 8
#define HX_DEBUG_ABI64_VVIRTUAL_SIZE 24
#define HX_DEBUG_ABI64_VVIRTUAL_VALUE 8
#define HX_DEBUG_ABI64_VARRAY_SIZE 32
#define HX_DEBUG_ABI64_VARRAY_AT 8
#define HX_DEBUG_ABI64_VARRAY_LENGTH 16
#define HX_DEBUG_ABI64_VARRAY_DATA 24
#define HX_DEBUG_ABI64_VCLOSURE_SIZE 32
#define HX_DEBUG_ABI64_VCLOSURE_FUN 8
#define HX_DEBUG_ABI64_VCLOSURE_HAS_VALUE 16
#define HX_DEBUG_ABI64_VCLOSURE_STACK_COUNT 20
#define HX_DEBUG_ABI64_VCLOSURE_VALUE 24
#define HX_DEBUG_ABI64_HL_FIELD_LOOKUP_SIZE 16
#define HX_DEBUG_ABI64_HL_FIELD_LOOKUP_HASHED_NAME 8
#define HX_DEBUG_ABI64_HL_FIELD_LOOKUP_FIELD_INDEX 12
#define HX_DEBUG_ABI64_VDYNOBJ_LOOKUP 8
#define HX_DEBUG_ABI64_VDYNOBJ_RAW_DATA 16
#define HX_DEBUG_ABI64_VDYNOBJ_VALUES 24
#define HX_DEBUG_ABI64_VDYNOBJ_NFIELDS 32
#define HX_DEBUG_ABI64_VENUM_INDEX 8
#define HX_DEBUG_ABI64_VSTRING_SIZE 24
#define HX_DEBUG_ABI64_VSTRING_BYTES 8
#define HX_DEBUG_ABI64_VSTRING_LENGTH 16
#define HX_DEBUG_ABI64_HL_THREADS_INFO_COUNT 0
#define HX_DEBUG_ABI64_HL_THREADS_INFO_THREADS 8
#define HX_DEBUG_ABI64_HL_THREADS_INFO_GUID_MAP 32
#define HX_DEBUG_ABI64_HL_THREAD_INFO_ID 0
#define HX_DEBUG_ABI64_HL_THREAD_INFO_STACK_TOP 8
#define HX_DEBUG_ABI64_HL_THREAD_INFO_TRAP_CURRENT 24
#define HX_DEBUG_ABI64_HL_THREAD_INFO_EXC_VALUE 48
#define HX_DEBUG_ABI64_HL_THREAD_INFO_FLAGS 56
#define HX_DEBUG_ABI64_HL_THREAD_INFO_EXC_STACK_COUNT 60
#define HX_DEBUG_ABI64_HL_THREAD_INFO_THREAD_NAME 64
#define HX_DEBUG_ABI64_HL_THREAD_INFO_GC_REGS 192
#define HX_DEBUG_ABI64_HL_TRAP_CTX_BUF 0

/* 32-bit target layout (`Align.ptr == 4`) */
#define HX_DEBUG_ABI32_HL_TYPE_SIZE 24
#define HX_DEBUG_ABI32_HL_TYPE_KIND 0
#define HX_DEBUG_ABI32_HL_TYPE_PAYLOAD 8
#define HX_DEBUG_ABI32_HL_TYPE_FUN_PARENT 12
#define HX_DEBUG_ABI32_HL_TYPE_OBJ_RT 40
#define HX_DEBUG_ABI32_HL_RUNTIME_OBJ_METHODS 28
#define HX_DEBUG_ABI32_VDYNAMIC_SIZE 16
#define HX_DEBUG_ABI32_VDYNAMIC_VALUE 8
#define HX_DEBUG_ABI32_VOBJ_SIZE 4
#define HX_DEBUG_ABI32_VVIRTUAL_SIZE 12
#define HX_DEBUG_ABI32_VVIRTUAL_VALUE 4
#define HX_DEBUG_ABI32_VARRAY_SIZE 20
#define HX_DEBUG_ABI32_VARRAY_AT 4
#define HX_DEBUG_ABI32_VARRAY_LENGTH 8
#define HX_DEBUG_ABI32_VARRAY_DATA 16
#define HX_DEBUG_ABI32_VCLOSURE_SIZE 16
#define HX_DEBUG_ABI32_VCLOSURE_FUN 4
#define HX_DEBUG_ABI32_VCLOSURE_HAS_VALUE 8
#define HX_DEBUG_ABI32_VCLOSURE_VALUE 12
#define HX_DEBUG_ABI32_HL_FIELD_LOOKUP_SIZE 12
#define HX_DEBUG_ABI32_HL_FIELD_LOOKUP_HASHED_NAME 4
#define HX_DEBUG_ABI32_HL_FIELD_LOOKUP_FIELD_INDEX 8
#define HX_DEBUG_ABI32_VDYNOBJ_LOOKUP 4
#define HX_DEBUG_ABI32_VDYNOBJ_RAW_DATA 8
#define HX_DEBUG_ABI32_VDYNOBJ_VALUES 12
#define HX_DEBUG_ABI32_VDYNOBJ_NFIELDS 16
#define HX_DEBUG_ABI32_VENUM_INDEX 4
#define HX_DEBUG_ABI32_VSTRING_SIZE 16
#define HX_DEBUG_ABI32_VSTRING_BYTES 4
#define HX_DEBUG_ABI32_VSTRING_LENGTH 8
#define HX_DEBUG_ABI32_HL_THREADS_INFO_COUNT 0
#define HX_DEBUG_ABI32_HL_THREADS_INFO_THREADS 8
#define HX_DEBUG_ABI32_HL_THREADS_INFO_GUID_MAP 20
#define HX_DEBUG_ABI32_HL_THREAD_INFO_ID 0
#define HX_DEBUG_ABI32_HL_THREAD_INFO_STACK_TOP 8
#define HX_DEBUG_ABI32_HL_THREAD_INFO_TRAP_CURRENT 16
#define HX_DEBUG_ABI32_HL_THREAD_INFO_EXC_VALUE 28
#define HX_DEBUG_ABI32_HL_THREAD_INFO_FLAGS 32
#define HX_DEBUG_ABI32_HL_THREAD_INFO_EXC_STACK_COUNT 36
#define HX_DEBUG_ABI32_HL_THREAD_INFO_THREAD_NAME 40
#define HX_DEBUG_ABI32_HL_THREAD_INFO_GC_REGS 168
#define HX_DEBUG_ABI32_HL_TRAP_CTX_BUF 0

/* Word-size-independent runtime constants */
#define HX_DEBUG_ABI_DYNOBJ_INDEX_SHIFT 17
#define HX_DEBUG_ABI_EXC_MAX_STACK 256
#define HX_DEBUG_ABI_BREAK_REGS 32
#define HX_DEBUG_ABI_THREAD_NAME_SIZE 128
#define HX_DEBUG_ABI_EXC_RETHROW 1
#define HX_DEBUG_ABI_EXC_CATCH_ALL 2
#define HX_DEBUG_ABI_EXC_IS_THROW 4
#define HX_DEBUG_ABI_THREAD_INVISIBLE 16

/* Target-platform jmp_buf sizes and unmangled saved-PC offsets (`hl_trap_ctx.buf`, `hl_thread_info.gc_regs`). */
#define HX_DEBUG_ABI_WIN64_JMP_BUF_SIZE 256
#define HX_DEBUG_ABI_WIN64_JMP_BUF_PC 80
#define HX_DEBUG_ABI_WIN32_JMP_BUF_SIZE 64
#define HX_DEBUG_ABI_WIN32_JMP_BUF_PC 20
#define HX_DEBUG_ABI_LINUX_X64_JMP_BUF_SIZE 200
#define HX_DEBUG_ABI_LINUX_ARM64_JMP_BUF_SIZE 312
#define HX_DEBUG_ABI_MAC_X64_JMP_BUF_SIZE 148
#define HX_DEBUG_ABI_MAC_X64_JMP_BUF_PC 56
#define HX_DEBUG_ABI_MAC_ARM64_JMP_BUF_SIZE 192

_Static_assert(HL_DYNOBJ_INDEX_SHIFT == HX_DEBUG_ABI_DYNOBJ_INDEX_SHIFT,
	"HL_DYNOBJ_INDEX_SHIFT drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(HL_EXC_MAX_STACK == HX_DEBUG_ABI_EXC_MAX_STACK,
	"HL_EXC_MAX_STACK drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(HL_BREAK_REGS == HX_DEBUG_ABI_BREAK_REGS,
	"HL_BREAK_REGS drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(((hl_thread_info *)0)->thread_name) == HX_DEBUG_ABI_THREAD_NAME_SIZE,
	"hl_thread_info.thread_name size drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(HL_EXC_RETHROW == HX_DEBUG_ABI_EXC_RETHROW
	&& HL_EXC_CATCH_ALL == HX_DEBUG_ABI_EXC_CATCH_ALL
	&& HL_EXC_IS_THROW == HX_DEBUG_ABI_EXC_IS_THROW
	&& HL_THREAD_INVISIBLE == HX_DEBUG_ABI_THREAD_INVISIBLE,
	"hl_thread_info flag bits drifted from src/editor/debug/HlRuntimeAbi.hx");

#ifdef HL_64
_Static_assert(sizeof(void *) == 8 && HL_WSIZE == 8, "HL_64 pointer width mismatch");
_Static_assert(sizeof(hl_type) == HX_DEBUG_ABI64_HL_TYPE_SIZE,
	"sizeof(hl_type) drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_type, kind) == HX_DEBUG_ABI64_HL_TYPE_KIND
	&& offsetof(hl_type, obj) == HX_DEBUG_ABI64_HL_TYPE_PAYLOAD
	&& offsetof(hl_type, fun) == HX_DEBUG_ABI64_HL_TYPE_PAYLOAD
	&& offsetof(hl_type, tparam) == HX_DEBUG_ABI64_HL_TYPE_PAYLOAD
	&& offsetof(hl_type, tenum) == HX_DEBUG_ABI64_HL_TYPE_PAYLOAD
	&& offsetof(hl_type, virt) == HX_DEBUG_ABI64_HL_TYPE_PAYLOAD
	&& offsetof(hl_type, abs_name) == HX_DEBUG_ABI64_HL_TYPE_PAYLOAD,
	"hl_type field offsets drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_type_fun, parent) == HX_DEBUG_ABI64_HL_TYPE_FUN_PARENT,
	"hl_type_fun.parent offset drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_type_obj, rt) == HX_DEBUG_ABI64_HL_TYPE_OBJ_RT,
	"hl_type_obj.rt offset drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_runtime_obj, methods) == HX_DEBUG_ABI64_HL_RUNTIME_OBJ_METHODS,
	"hl_runtime_obj.methods offset drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(vdynamic) == HX_DEBUG_ABI64_VDYNAMIC_SIZE
	&& offsetof(vdynamic, v) == HX_DEBUG_ABI64_VDYNAMIC_VALUE,
	"vdynamic layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(vobj) == HX_DEBUG_ABI64_VOBJ_SIZE,
	"vobj header size drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(vvirtual) == HX_DEBUG_ABI64_VVIRTUAL_SIZE
	&& offsetof(vvirtual, value) == HX_DEBUG_ABI64_VVIRTUAL_VALUE,
	"vvirtual layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(varray) == HX_DEBUG_ABI64_VARRAY_SIZE
	&& offsetof(varray, at) == HX_DEBUG_ABI64_VARRAY_AT
	&& offsetof(varray, size) == HX_DEBUG_ABI64_VARRAY_LENGTH
	&& offsetof(varray, data) == HX_DEBUG_ABI64_VARRAY_DATA,
	"varray layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(vclosure) == HX_DEBUG_ABI64_VCLOSURE_SIZE
	&& offsetof(vclosure, fun) == HX_DEBUG_ABI64_VCLOSURE_FUN
	&& offsetof(vclosure, hasValue) == HX_DEBUG_ABI64_VCLOSURE_HAS_VALUE
	&& offsetof(vclosure, stackCount) == HX_DEBUG_ABI64_VCLOSURE_STACK_COUNT
	&& offsetof(vclosure, value) == HX_DEBUG_ABI64_VCLOSURE_VALUE,
	"vclosure layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(hl_field_lookup) == HX_DEBUG_ABI64_HL_FIELD_LOOKUP_SIZE
	&& offsetof(hl_field_lookup, hashed_name) == HX_DEBUG_ABI64_HL_FIELD_LOOKUP_HASHED_NAME
	&& offsetof(hl_field_lookup, field_index) == HX_DEBUG_ABI64_HL_FIELD_LOOKUP_FIELD_INDEX,
	"hl_field_lookup layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(vdynobj, lookup) == HX_DEBUG_ABI64_VDYNOBJ_LOOKUP
	&& offsetof(vdynobj, raw_data) == HX_DEBUG_ABI64_VDYNOBJ_RAW_DATA
	&& offsetof(vdynobj, values) == HX_DEBUG_ABI64_VDYNOBJ_VALUES
	&& offsetof(vdynobj, nfields) == HX_DEBUG_ABI64_VDYNOBJ_NFIELDS,
	"vdynobj layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(venum, index) == HX_DEBUG_ABI64_VENUM_INDEX,
	"venum layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(vstring) == HX_DEBUG_ABI64_VSTRING_SIZE
	&& offsetof(vstring, bytes) == HX_DEBUG_ABI64_VSTRING_BYTES
	&& offsetof(vstring, length) == HX_DEBUG_ABI64_VSTRING_LENGTH,
	"vstring layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_threads_info, count) == HX_DEBUG_ABI64_HL_THREADS_INFO_COUNT
	&& offsetof(hl_threads_info, threads) == HX_DEBUG_ABI64_HL_THREADS_INFO_THREADS
	&& offsetof(hl_threads_info, guid_map) == HX_DEBUG_ABI64_HL_THREADS_INFO_GUID_MAP,
	"hl_threads_info layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_thread_info, thread_id) == HX_DEBUG_ABI64_HL_THREAD_INFO_ID
	&& offsetof(hl_thread_info, stack_top) == HX_DEBUG_ABI64_HL_THREAD_INFO_STACK_TOP
	&& offsetof(hl_thread_info, trap_current) == HX_DEBUG_ABI64_HL_THREAD_INFO_TRAP_CURRENT
	&& offsetof(hl_thread_info, exc_value) == HX_DEBUG_ABI64_HL_THREAD_INFO_EXC_VALUE
	&& offsetof(hl_thread_info, flags) == HX_DEBUG_ABI64_HL_THREAD_INFO_FLAGS
	&& offsetof(hl_thread_info, exc_stack_count) == HX_DEBUG_ABI64_HL_THREAD_INFO_EXC_STACK_COUNT
	&& offsetof(hl_thread_info, thread_name) == HX_DEBUG_ABI64_HL_THREAD_INFO_THREAD_NAME
	&& offsetof(hl_thread_info, gc_regs) == HX_DEBUG_ABI64_HL_THREAD_INFO_GC_REGS
	&& offsetof(hl_thread_info, break_rip) == offsetof(hl_thread_info, exc_stack_trace) + HX_DEBUG_ABI_EXC_MAX_STACK * sizeof(void *)
	&& offsetof(hl_thread_info, break_regs) == offsetof(hl_thread_info, break_rip) + sizeof(void *),
	"hl_thread_info layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_trap_ctx, buf) == HX_DEBUG_ABI64_HL_TRAP_CTX_BUF,
	"hl_trap_ctx.buf offset drifted from src/editor/debug/HlRuntimeAbi.hx");
#else
_Static_assert(sizeof(void *) == 4 && HL_WSIZE == 4, "32-bit pointer width mismatch");
_Static_assert(sizeof(hl_type) == HX_DEBUG_ABI32_HL_TYPE_SIZE,
	"sizeof(hl_type) drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_type, kind) == HX_DEBUG_ABI32_HL_TYPE_KIND
	&& offsetof(hl_type, obj) == HX_DEBUG_ABI32_HL_TYPE_PAYLOAD
	&& offsetof(hl_type, fun) == HX_DEBUG_ABI32_HL_TYPE_PAYLOAD
	&& offsetof(hl_type, tparam) == HX_DEBUG_ABI32_HL_TYPE_PAYLOAD
	&& offsetof(hl_type, tenum) == HX_DEBUG_ABI32_HL_TYPE_PAYLOAD
	&& offsetof(hl_type, virt) == HX_DEBUG_ABI32_HL_TYPE_PAYLOAD
	&& offsetof(hl_type, abs_name) == HX_DEBUG_ABI32_HL_TYPE_PAYLOAD,
	"hl_type field offsets drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_type_fun, parent) == HX_DEBUG_ABI32_HL_TYPE_FUN_PARENT,
	"hl_type_fun.parent offset drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_type_obj, rt) == HX_DEBUG_ABI32_HL_TYPE_OBJ_RT,
	"hl_type_obj.rt offset drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_runtime_obj, methods) == HX_DEBUG_ABI32_HL_RUNTIME_OBJ_METHODS,
	"hl_runtime_obj.methods offset drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(vdynamic) == HX_DEBUG_ABI32_VDYNAMIC_SIZE
	&& offsetof(vdynamic, v) == HX_DEBUG_ABI32_VDYNAMIC_VALUE,
	"vdynamic layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(vobj) == HX_DEBUG_ABI32_VOBJ_SIZE,
	"vobj header size drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(vvirtual) == HX_DEBUG_ABI32_VVIRTUAL_SIZE
	&& offsetof(vvirtual, value) == HX_DEBUG_ABI32_VVIRTUAL_VALUE,
	"vvirtual layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(varray) == HX_DEBUG_ABI32_VARRAY_SIZE
	&& offsetof(varray, at) == HX_DEBUG_ABI32_VARRAY_AT
	&& offsetof(varray, size) == HX_DEBUG_ABI32_VARRAY_LENGTH
	&& offsetof(varray, data) == HX_DEBUG_ABI32_VARRAY_DATA,
	"varray layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(vclosure) == HX_DEBUG_ABI32_VCLOSURE_SIZE
	&& offsetof(vclosure, fun) == HX_DEBUG_ABI32_VCLOSURE_FUN
	&& offsetof(vclosure, hasValue) == HX_DEBUG_ABI32_VCLOSURE_HAS_VALUE
	&& offsetof(vclosure, value) == HX_DEBUG_ABI32_VCLOSURE_VALUE,
	"vclosure layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(hl_field_lookup) == HX_DEBUG_ABI32_HL_FIELD_LOOKUP_SIZE
	&& offsetof(hl_field_lookup, hashed_name) == HX_DEBUG_ABI32_HL_FIELD_LOOKUP_HASHED_NAME
	&& offsetof(hl_field_lookup, field_index) == HX_DEBUG_ABI32_HL_FIELD_LOOKUP_FIELD_INDEX,
	"hl_field_lookup layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(vdynobj, lookup) == HX_DEBUG_ABI32_VDYNOBJ_LOOKUP
	&& offsetof(vdynobj, raw_data) == HX_DEBUG_ABI32_VDYNOBJ_RAW_DATA
	&& offsetof(vdynobj, values) == HX_DEBUG_ABI32_VDYNOBJ_VALUES
	&& offsetof(vdynobj, nfields) == HX_DEBUG_ABI32_VDYNOBJ_NFIELDS,
	"vdynobj layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(venum, index) == HX_DEBUG_ABI32_VENUM_INDEX,
	"venum layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(sizeof(vstring) == HX_DEBUG_ABI32_VSTRING_SIZE
	&& offsetof(vstring, bytes) == HX_DEBUG_ABI32_VSTRING_BYTES
	&& offsetof(vstring, length) == HX_DEBUG_ABI32_VSTRING_LENGTH,
	"vstring layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_threads_info, count) == HX_DEBUG_ABI32_HL_THREADS_INFO_COUNT
	&& offsetof(hl_threads_info, threads) == HX_DEBUG_ABI32_HL_THREADS_INFO_THREADS
	&& offsetof(hl_threads_info, guid_map) == HX_DEBUG_ABI32_HL_THREADS_INFO_GUID_MAP,
	"hl_threads_info layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_thread_info, thread_id) == HX_DEBUG_ABI32_HL_THREAD_INFO_ID
	&& offsetof(hl_thread_info, stack_top) == HX_DEBUG_ABI32_HL_THREAD_INFO_STACK_TOP
	&& offsetof(hl_thread_info, trap_current) == HX_DEBUG_ABI32_HL_THREAD_INFO_TRAP_CURRENT
	&& offsetof(hl_thread_info, exc_value) == HX_DEBUG_ABI32_HL_THREAD_INFO_EXC_VALUE
	&& offsetof(hl_thread_info, flags) == HX_DEBUG_ABI32_HL_THREAD_INFO_FLAGS
	&& offsetof(hl_thread_info, exc_stack_count) == HX_DEBUG_ABI32_HL_THREAD_INFO_EXC_STACK_COUNT
	&& offsetof(hl_thread_info, thread_name) == HX_DEBUG_ABI32_HL_THREAD_INFO_THREAD_NAME
	&& offsetof(hl_thread_info, gc_regs) == HX_DEBUG_ABI32_HL_THREAD_INFO_GC_REGS
	&& offsetof(hl_thread_info, break_rip) == offsetof(hl_thread_info, exc_stack_trace) + HX_DEBUG_ABI_EXC_MAX_STACK * sizeof(void *)
	&& offsetof(hl_thread_info, break_regs) == offsetof(hl_thread_info, break_rip) + sizeof(void *),
	"hl_thread_info layout drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_trap_ctx, buf) == HX_DEBUG_ABI32_HL_TRAP_CTX_BUF,
	"hl_trap_ctx.buf offset drifted from src/editor/debug/HlRuntimeAbi.hx");
#endif

/* Platform-specific jmp_buf layout assertions (matches HlRuntimeAbi.jmpBufStride / trapCtxPcOffset). */
#if defined(HL_WIN) && defined(HL_64) && (defined(_M_X64) || defined(__x86_64__))
_Static_assert(sizeof(jmp_buf) == HX_DEBUG_ABI_WIN64_JMP_BUF_SIZE,
	"Win64 sizeof(jmp_buf) drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(_JUMP_BUFFER, Rip) == HX_DEBUG_ABI_WIN64_JMP_BUF_PC,
	"Win64 _JUMP_BUFFER.Rip offset drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_thread_info, exc_stack_trace)
	== HX_DEBUG_ABI64_HL_THREAD_INFO_GC_REGS + HX_DEBUG_ABI_WIN64_JMP_BUF_SIZE,
	"Win64 hl_thread_info.exc_stack_trace offset drifted from src/editor/debug/HlRuntimeAbi.hx");
#elif defined(HL_WIN) && !defined(HL_64) && (defined(_M_IX86) || defined(__i386__))
_Static_assert(sizeof(jmp_buf) == HX_DEBUG_ABI_WIN32_JMP_BUF_SIZE,
	"Win32 sizeof(jmp_buf) drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(__JUMP_BUFFER, Eip) == HX_DEBUG_ABI_WIN32_JMP_BUF_PC,
	"Win32 __JUMP_BUFFER.Eip offset drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_thread_info, exc_stack_trace)
	== HX_DEBUG_ABI32_HL_THREAD_INFO_GC_REGS + HX_DEBUG_ABI_WIN32_JMP_BUF_SIZE,
	"Win32 hl_thread_info.exc_stack_trace offset drifted from src/editor/debug/HlRuntimeAbi.hx");
#elif defined(HL_LINUX) && defined(__x86_64__) && defined(__GLIBC__)
_Static_assert(sizeof(jmp_buf) == HX_DEBUG_ABI_LINUX_X64_JMP_BUF_SIZE,
	"Linux x86-64 sizeof(jmp_buf) drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_thread_info, exc_stack_trace)
	== HX_DEBUG_ABI64_HL_THREAD_INFO_GC_REGS + HX_DEBUG_ABI_LINUX_X64_JMP_BUF_SIZE,
	"Linux x86-64 hl_thread_info.exc_stack_trace offset drifted from src/editor/debug/HlRuntimeAbi.hx");
#elif defined(HL_LINUX) && defined(__aarch64__) && defined(__GLIBC__)
_Static_assert(sizeof(jmp_buf) == HX_DEBUG_ABI_LINUX_ARM64_JMP_BUF_SIZE,
	"Linux ARM64 sizeof(jmp_buf) drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_thread_info, exc_stack_trace)
	== HX_DEBUG_ABI64_HL_THREAD_INFO_GC_REGS + HX_DEBUG_ABI_LINUX_ARM64_JMP_BUF_SIZE,
	"Linux ARM64 hl_thread_info.exc_stack_trace offset drifted from src/editor/debug/HlRuntimeAbi.hx");
#elif defined(HL_MAC) && defined(__x86_64__)
_Static_assert(sizeof(jmp_buf) == HX_DEBUG_ABI_MAC_X64_JMP_BUF_SIZE,
	"macOS x86-64 sizeof(jmp_buf) drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_thread_info, exc_stack_trace)
	== HX_DEBUG_ABI64_HL_THREAD_INFO_GC_REGS + ((HX_DEBUG_ABI_MAC_X64_JMP_BUF_SIZE + 7) & ~7),
	"macOS x86-64 hl_thread_info.exc_stack_trace offset drifted from src/editor/debug/HlRuntimeAbi.hx");
#elif defined(HL_MAC) && defined(__aarch64__)
_Static_assert(sizeof(jmp_buf) == HX_DEBUG_ABI_MAC_ARM64_JMP_BUF_SIZE,
	"macOS ARM64 sizeof(jmp_buf) drifted from src/editor/debug/HlRuntimeAbi.hx");
_Static_assert(offsetof(hl_thread_info, exc_stack_trace)
	== HX_DEBUG_ABI64_HL_THREAD_INFO_GC_REGS + HX_DEBUG_ABI_MAC_ARM64_JMP_BUF_SIZE,
	"macOS ARM64 hl_thread_info.exc_stack_trace offset drifted from src/editor/debug/HlRuntimeAbi.hx");
#endif

#endif
