/* Platform stack capture, thread synchronization, frame expansion and symbol resolution for ahead-of-time stack traces
 * (`hlc_stack.c`). */
#include "hlc_stack_internal.h"

#ifdef HLC_STACK_DWARF
#ifdef HLC_STACK_POSIX
#include <execinfo.h>
#include <pthread.h>
#endif

/* Names a frame `hlc_expand_frames` gave, under the lock: a return address names the innermost generated function at the call, with the
 * line of the call; an inlined scope names its caller, with the line where the caller calls it. */
static uchar *hlc_resolve_symbol_unlocked( void *address, uchar *out, int *outSize ) {
	if( !out ) return NULL;
#ifndef HLC_EXACT_FRAMES
	int inlined = hlc_scope_of_frame(address);
	if( inlined >= 0 ) {
		hlc_scope *s = HLC_SCOPE(inlined);
		int slot = hlc_scope_slot(s->parent);
		return slot < 0 ? NULL : hlc_frame_name(slot, hlc_call_file(s), s->call_line, out, outSize);
	}
#endif
	const hlc_virtual *v = hlc_virtual_at(address);
	if( v ) return hlc_virtual_name(v, out, outSize);
	if( !hlc_in_text(address) ) return NULL;
	const char *file = NULL;
	int line = 0, column = 0;
	if( !hlc_line_of(address, &file, &line, &column) ) file = NULL;
	int slot = -1;
#ifndef HLC_EXACT_FRAMES
	int scope = hlc_scope_at(address);
	if( scope >= 0 ) slot = hlc_scope_slot(scope);
#endif
	if( slot < 0 ) slot = hlc_function_at(address);
	if( slot < 0 ) return NULL;
	return hlc_frame_name(slot, file, line, out, outSize);
}

/* The return address of each generated function's frame on the stack, innermost first. Nothing is read from the DWARF: every
 * thrown exception and every haxe.Exception captures a stack, and few are named, so the inlined frames are restored only when
 * a stack is named (hlc_expand_frames). */
HLC_STACK_INTERNAL int hlc_capture_stack( void **stack, int size ) {
	void *frames[HL_EXC_MAX_STACK + 64];
#ifdef HLC_STACK_POSIX
	int captured = backtrace(frames, HL_EXC_MAX_STACK + 64), count = 0;
#else
	int captured = RtlCaptureStackBackTrace(0, HL_EXC_MAX_STACK + 64, frames, NULL), count = 0;
#endif
	for(int i=0;i<captured;i++)
		if( hlc_in_text(frames[i]) ) hlc_push_frame(stack, size, &count, frames[i]);
	return stack && count > size ? size : count;
}

/* The DWARF tables are read on first use, and units and scopes as frames in them are first met, into shared arrays; threads
 * expand and name frames concurrently, so one lock serializes both, as the lock around DbgHelp does with MSVC. */
#ifdef HLC_STACK_POSIX
static pthread_mutex_t hlc_dwarf_lock = PTHREAD_MUTEX_INITIALIZER;
#	define HLC_DWARF_LOCK() pthread_mutex_lock(&hlc_dwarf_lock)
#	define HLC_DWARF_UNLOCK() pthread_mutex_unlock(&hlc_dwarf_lock)
#else
static SRWLOCK hlc_dwarf_lock = SRWLOCK_INIT;
#	define HLC_DWARF_LOCK() AcquireSRWLockExclusive(&hlc_dwarf_lock)
#	define HLC_DWARF_UNLOCK() ReleaseSRWLockExclusive(&hlc_dwarf_lock)
#endif

/* The frames `hlc_capture_stack` captured as the JIT names its own, into `out`: each return address preceded by the frames of the
 * generated functions the C compiler inlined at the call (their scopes), and each function's by those of the calls the Haxe
 * compiler inlined into it. A level of the chain that is not a generated function (an inlined runtime helper) has no frame of
 * its own: the generated level around it is named at the line where it calls the helper. */
HLC_STACK_INTERNAL int hlc_expand_frames( void **frames, int count, void **out, int size ) {
	int expanded = 0;
	HLC_DWARF_LOCK();
	for(int i=0;i<count;i++) {
		if( !hlc_in_text(frames[i]) ) { hlc_push_frame(out, size, &expanded, frames[i]); continue; } // already expanded
		const char *file = NULL;
		int line = 0, column = 0, pushed = 0;
#ifndef HLC_EXACT_FRAMES
		int chain[64], depth = 0;
		for(int scope = hlc_scope_at(frames[i]);scope >= 0 && depth < 64;scope = HLC_SCOPE(scope)->parent)
			chain[depth++] = scope;
		for(int level=0;level<depth;level++) {
			int slot = hlc_scope_slot(chain[level]);
			if( slot < 0 ) continue;
			file = NULL;
			if( hlc_inline_is_present() ) {
				if( level == 0 ) {
					if( !hlc_line_of(frames[i], &file, &line, &column) ) file = NULL;
				} else {
					hlc_scope *s = HLC_SCOPE(chain[level - 1]);
					file = hlc_call_file(s);
					line = s->call_line;
					column = s->call_column;
				}
			}
			hlc_push_level(out, size, &expanded, slot, file, line, column, level == 0 ? frames[i] : (void*)HLC_SCOPE(chain[level - 1]));
			pushed++;
		}
#endif
		if( pushed ) continue;
		int slot = -1;
		if( hlc_inline_is_present() && hlc_line_of(frames[i], &file, &line, &column) ) slot = hlc_function_at(frames[i]);
		hlc_push_level(out, size, &expanded, slot, file, line, column, frames[i]);
	}
	HLC_DWARF_UNLOCK();
	return expanded > size ? size : expanded;
}

HLC_STACK_INTERNAL uchar *hlc_resolve_symbol( void *address, uchar *out, int *outSize ) {
	HLC_DWARF_LOCK();
	uchar *name = hlc_resolve_symbol_unlocked(address, out, outSize);
	HLC_DWARF_UNLOCK();
	return name;
}

#elif defined(HLC_STACK_PDB)
static SRWLOCK hlc_dbghelp_lock = SRWLOCK_INIT;

/* A frame of a function inlined at a return address is that address with its depth in the inline chain (1 for the innermost
 * inlined function's caller, and so on) in the top byte, which no user-space address has. */
#define HLC_DEPTH_SHIFT 56
#define HLC_ADDRESS_MASK (((uintptr_t)1 << HLC_DEPTH_SHIFT) - 1)

/* Names a frame `hlc_expand_frames` gave: the generated function at its depth in the inline chain of its return address,
 * with the line of the call. */
HLC_STACK_INTERNAL uchar *hlc_resolve_symbol( void *frame, uchar *out, int *outSize ) {
	if( !out ) return NULL;
	AcquireSRWLockExclusive(&hlc_dbghelp_lock);
	const hlc_virtual *v = hlc_virtual_at(frame);
	ReleaseSRWLockExclusive(&hlc_dbghelp_lock);
	if( v ) return hlc_virtual_name(v, out, outSize);
	void *address = (void*)((uintptr_t)frame & HLC_ADDRESS_MASK);
	DWORD depth = (DWORD)((uintptr_t)frame >> HLC_DEPTH_SHIFT);
	if( !hlc_in_text(address) ) return NULL;
	DWORD64 pc = (DWORD64)(uintptr_t)address - 1;
	const char *file = NULL;
	int line = 0, slot = -1;
	AcquireSRWLockExclusive(&hlc_dbghelp_lock);
	if( hlc_dbghelp() ) {
		DWORD context, inlined = hlc_inline_chain(pc, &context);
		if( depth <= inlined ) {
			slot = hlc_slot_in_chain(pc, inlined, context, depth);
			file = hlc_line_in_chain(pc, inlined, context, depth, &line);
		}
	}
	if( slot < 0 && depth == 0 ) slot = hlc_function_at(address);
	ReleaseSRWLockExclusive(&hlc_dbghelp_lock);
	if( slot < 0 ) return NULL;
	return hlc_frame_name(slot, file, line, out, outSize);
}

/* The return address of each generated function's frame on the stack, innermost first; DbgHelp is not initialized for it (see
 * the ELF variant): the inlined frames are restored when a stack is named (hlc_expand_frames). */
HLC_STACK_INTERNAL int hlc_capture_stack( void **stack, int size ) {
	void *frames[HL_EXC_MAX_STACK + 64];
	int captured = RtlCaptureStackBackTrace(0, HL_EXC_MAX_STACK + 64, frames, NULL), count = 0;
	for(int i=0;i<captured;i++)
		if( hlc_in_text(frames[i]) ) hlc_push_frame(stack, size, &count, frames[i]);
	return stack && count > size ? size : count;
}

/* The frames `hlc_capture_stack` captured as the JIT names its own, into `out`: each return address preceded by the frames of the
 * generated functions the C compiler inlined at the call, and each function's by those of the calls the Haxe compiler inlined
 * into it. A level of the chain that is not a generated function (an inlined runtime helper) has no frame of its own. */
HLC_STACK_INTERNAL int hlc_expand_frames( void **frames, int count, void **out, int size ) {
	int expanded = 0;
	AcquireSRWLockExclusive(&hlc_dbghelp_lock);
	bool symbols = hlc_dbghelp();
	for(int i=0;i<count;i++) {
		if( !hlc_in_text(frames[i]) ) { hlc_push_frame(out, size, &expanded, frames[i]); continue; } // already expanded
		DWORD64 pc = (DWORD64)(uintptr_t)frames[i] - 1;
		DWORD context, inlined = symbols ? hlc_inline_chain(pc, &context) : 0;
		const char *file = NULL;
		int line = 0, pushed = 0;
		for(DWORD depth=0;inlined && depth<=inlined && depth<64;depth++) {
			int slot = hlc_slot_in_chain(pc, inlined, context, depth);
			if( slot < 0 ) continue;
			file = hlc_inline_is_present() ? hlc_line_in_chain(pc, inlined, context, depth, &line) : NULL;
			hlc_push_level(out, size, &expanded, slot, file, line, 0, (void*)((uintptr_t)frames[i] | ((uintptr_t)depth << HLC_DEPTH_SHIFT)));
			pushed++;
		}
		if( pushed ) continue;
		file = symbols && hlc_inline_is_present() ? hlc_line_in_chain(pc, 0, 0, 0, &line) : NULL;
		hlc_push_level(out, size, &expanded, file ? hlc_function_at(frames[i]) : -1, file, line, 0, frames[i]);
	}
	ReleaseSRWLockExclusive(&hlc_dbghelp_lock);
	return expanded > size ? size : expanded;
}

#else
typedef int hlc_stack_unwind_unused;
#endif
