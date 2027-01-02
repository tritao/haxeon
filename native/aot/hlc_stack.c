/* Haxe stack traces for a program Haxeon compiled to C (docs/design/AOT_BACKEND.md). The generated functions are in their own
 * section (`hlc_text` in ELF, `__TEXT,__hlc_text` in Mach-O, `.text$hlc.2` in PE), so a captured frame is the program's exactly when its return address is in
 * that section, as a JIT frame is when it is in the module's code. A frame is named as the JIT names it: the function's identity
 * from the module image, and the Haxe file and line the C compiler's line table gives for the call (`#line` in the generated
 * code). The line table is read from the executable's own DWARF `.debug_line` the first time a frame is resolved (inflated
 * first where a release build compressed its DWARF, SHF_COMPRESSED with zlib): an ELF
 * executable's on Linux, or a PE executable's that MinGW built on Windows (GCC writes DWARF there too; the return addresses come
 * from the system unwinder, which reads the SEH unwind tables GCC writes for every function). Where the C compiler inlined
 * generated functions into each other (release builds; development builds define HLC_EXACT_FRAMES and inline none), the DWARF
 * inline records restore their frames. On macOS the linker leaves the DWARF in the object files, so the build runs `dsymutil`
 * after linking, and the same reader reads the dSYM beside the executable. With MSVC's compilers (cl, clang-cl) the line tables and inline records are in the PDB
 * beside the executable, read through DbgHelp.
 *
 * Calls the Haxe compiler inlined itself are in none of those records, as their code is the caller's C. image.c's
 * `hlc_inline_table` names them by the function and the Haxe file, line and C column of the code (ADR 0026, decision 4;
 * `compiler.backend.c.CInlineTable`), which restores their frames too, in every build mode. PDB line tables have no columns,
 * so with MSVC a line inlined twice into one function reads as the first of the two.
 *
 * This file holds public runtime hook registration (`hlc_stack_init`, `hlc_expand_exception_stack`), generated-function address
 * and name lookup, and stack-frame formatting. Binary/DWARF/PDB symbolication and the IR inline table live in
 * `hlc_stack_symbols.c` and `hlc_stack_dwarf.c`; stack capture and frame expansion live in `hlc_stack_unwind.c`. */
#include "hlc_stack_internal.h"

#if defined(HLC_STACK_DWARF) || defined(HLC_STACK_PDB)
#include <stdlib.h>
#include <string.h>

/* The generated code's section on Windows is `.text$hlc.2`; the linker sorts `.text$` sections by the name after `$` (GNU ld's
 * SORT(.text$*), as link.exe groups them), so these two bound it. `.` is in no C symbol name, so no COMDAT section of a
 * function sorts between them. */
#ifdef HLC_STACK_PE
__attribute__((section(".text$hlc.1"), used, noinline)) void hlc_text_first( void ) {}
__attribute__((section(".text$hlc.3"), used, noinline)) void hlc_text_last( void ) {}
#elif defined(HLC_STACK_PDB)
// The link folds no identical functions (`/OPT:NOICF`, HlcBuild), so the two stay apart.
__declspec(code_seg(".text$hlc.1")) __declspec(noinline) void hlc_text_first( void ) {}
__declspec(code_seg(".text$hlc.3")) __declspec(noinline) void hlc_text_last( void ) {}
#endif

typedef struct {
	uintptr_t start;
	int slot;
} hlc_function_start;

static hl_module *hlc_module;
/* The generated functions by slot, and their starts in address order, which the first frame named sorts: a program has tens of
 * thousands, and most never name one. */
static void **hlc_slot_functions;
static int hlc_slot_function_count;
static hlc_function_start *hlc_starts;
static int hlc_start_count;

HLC_STACK_INTERNAL bool hlc_in_text( void *address ) {
	char *a = (char*)address - 1; // a return address can be just past a call that does not return
	return a >= hlc_text_begin && a < hlc_text_end;
}

static int hlc_compare_starts( const void *a, const void *b ) {
	uintptr_t x = ((const hlc_function_start*)a)->start, y = ((const hlc_function_start*)b)->start;
	return x < y ? -1 : x > y ? 1 : 0;
}

static void hlc_sort_starts( void ) {
	hlc_starts = (hlc_function_start*)malloc(sizeof(hlc_function_start) * (size_t)(hlc_slot_function_count ? hlc_slot_function_count : 1));
	if( hlc_starts == NULL ) return;
	for(int i=0;i<hlc_slot_function_count;i++)
		if( hlc_slot_functions[i] ) {
			hlc_starts[hlc_start_count].start = (uintptr_t)hlc_slot_functions[i];
			hlc_starts[hlc_start_count].slot = i;
			hlc_start_count++;
		}
	qsort(hlc_starts, (size_t)hlc_start_count, sizeof(hlc_function_start), hlc_compare_starts);
}

/* The slot of the generated function whose code holds the call before return address `address`, or -1. Called under the lock that
 * serializes the naming of frames. */
HLC_STACK_INTERNAL int hlc_function_at( void *address ) {
	if( hlc_starts == NULL ) hlc_sort_starts();
	uintptr_t target = (uintptr_t)address - 1;
	int low = 0, high = hlc_start_count - 1, found = -1;
	while( low <= high ) {
		int middle = (low + high) >> 1;
		if( hlc_starts[middle].start <= target ) { found = middle; low = middle + 1; } else high = middle - 1;
	}
	return found < 0 ? -1 : hlc_starts[found].slot;
}

#if !defined(HLC_EXACT_FRAMES) || defined(HLC_STACK_PDB)
/* The slot of the generated function of C name `name`, or -1. */
HLC_STACK_INTERNAL int hlc_function_named( const char *name ) {
	int low = 0, high = hlc_function_name_count - 1;
	while( low <= high ) {
		int middle = (low + high) >> 1, order = strcmp((const char*)hlc_c_names + hlc_function_names[middle].name, name);
		if( order == 0 ) return hlc_function_names[middle].slot;
		if( order < 0 ) low = middle + 1; else high = middle - 1;
	}
	return -1;
}
#endif

/* `qualified(file:line)` into `out`; without `qualified`, the name of function `f`. */
HLC_STACK_INTERNAL uchar *hlc_format_frame( const char *qualified, hl_function *f, const char *file, int line, uchar *out,
	int *outSize ) {
	int size = *outSize, pos = 0;
	if( size <= 0 ) return NULL;
	// `size` counts the terminator, which hl_from_utf8 writes after its `outLen` characters: a name longer than the buffer is
	// cut, not written past it.
	int written = 0;
	if( qualified ) written = hl_from_utf8(out, size - 1, qualified);
	else if( f->obj ) written = usprintf(out, size, USTR("%s.%s"), f->obj->name, f->field.name);
	else written = usprintf(out, size, USTR("fun$%d"), f->findex);
	if( written < 0 || written >= size ) {
		pos = size - 1;
		out[pos] = 0;
	} else {
		pos = written;
	}
	if( file && pos < size - 1 ) {
		written = usprintf(out + pos, size - pos, USTR("("));
		pos = (written < 0 || pos + written >= size) ? size - 1 : pos + written;
		if( pos < size - 1 ) {
			written = hl_from_utf8(out + pos, size - pos - 1, file);
			pos = (written < 0 || pos + written >= size) ? size - 1 : pos + written;
		}
		if( pos < size - 1 ) {
			written = usprintf(out + pos, size - pos, USTR(":%d)"), line);
			pos = (written < 0 || pos + written >= size) ? size - 1 : pos + written;
		}
		out[pos] = 0;
	}
	*outSize = pos;
	return out;
}

HLC_STACK_INTERNAL uchar *hlc_frame_name( int slot, const char *file, int line, uchar *out, int *outSize ) {
	hl_function *f = hlc_module->code->functions + hlc_module->functions_indexes[slot];
	int name = hlc_qualified_name_starts[slot];
	return hlc_format_frame(name < 0 ? NULL : (const char*)hlc_qualified_names + name, f, file, line, out, outSize);
}

HLC_STACK_INTERNAL void hlc_push_frame( void **stack, int size, int *count, void *frame ) {
	if( stack && *count < size ) stack[*count] = frame;
	(*count)++;
}

void hlc_stack_init( hl_module *m, void **functions, int count ) {
	hlc_module = m;
	hlc_slot_functions = functions;
	hlc_slot_function_count = count;
	hl_setup.resolve_symbol = hlc_resolve_symbol;
	hl_setup.capture_stack = hlc_capture_stack;
	hlc_inline_open();
#ifdef HLC_EXACT_FRAMES
	if( hlc_inline_is_present() ) // nothing else to restore
#endif
		hx_set_frame_expander(hlc_expand_frames);
}

/* Restores the inlined frames of the calling thread's last throw in place, for HashLink's report of an uncaught exception, which
 * names the thread's frames one by one. Called once, as the program ends on that exception. */
void hlc_expand_exception_stack( void ) {
#ifdef HLC_EXACT_FRAMES
	if( !hlc_inline_is_present() ) return;
#endif
	hl_thread_info *t = hl_get_thread();
	void *raw[HL_EXC_MAX_STACK];
	int count = t->exc_stack_count;
	memcpy(raw, t->exc_stack_trace, sizeof(void*) * (size_t)count);
	t->exc_stack_count = hlc_expand_frames(raw, count, t->exc_stack_trace, HL_EXC_MAX_STACK);
}

#else

static uchar *hlc_resolve_symbol_stub( void *address, uchar *out, int *outSize ) {
	(void)address; (void)out; (void)outSize;
	return NULL;
}

static int hlc_capture_stack_stub( void **stack, int size ) {
	(void)stack; (void)size;
	return 0;
}

/* Elsewhere frames are not captured: exceptions carry no stack. */
void hlc_stack_init( hl_module *m, void **functions, int count ) {
	(void)m; (void)functions; (void)count;
	hl_setup.resolve_symbol = hlc_resolve_symbol_stub;
	hl_setup.capture_stack = hlc_capture_stack_stub;
}

void hlc_expand_exception_stack( void ) {}

#endif
