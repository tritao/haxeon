/* Internal contract shared by the ahead-of-time stack trace modules (`hlc_stack.c`, `hlc_stack_symbols.c`,
 * `hlc_stack_dwarf.c`, `hlc_stack_unwind.c`). */
#ifndef HLC_STACK_INTERNAL_H
#define HLC_STACK_INTERNAL_H

#include <hl.h>
#include <hlmodule.h>

void hlc_stack_init( hl_module *m, void **functions, int count );
void hlc_expand_exception_stack( void );

/* The runtime names captured frames (native/runtime/strings.c); it restores the inlined ones through the expander set here. */
void hx_set_frame_expander( int (*expand)( void **frames, int count, void **out, int size ) );

#if defined(_WIN32)
#define HLC_STACK_INTERNAL
#else
#define HLC_STACK_INTERNAL __attribute__((visibility("hidden")))
#endif

/* The names of the generated functions, sorted, with their slots (image.c): an inlined scope is a frame when its function is one.
 * A name is where it begins in `hlc_c_names`, as a pointer would be a relocation at every start. */
typedef struct {
	int name;
	int slot;
} hlc_function_name;
extern const hlc_function_name hlc_function_names[];
extern const int hlc_function_name_count;
extern const unsigned long long hlc_c_names[];

/* The qualified name of each slot's function, as the JIT's stack traces show it (image.c): where it begins in the names, which end
 * in a zero each, or -1. Read where they lie, so a program that names no frame pays nothing for them. */
extern const unsigned long long hlc_qualified_names[];
extern const int hlc_qualified_name_starts[];

/* The source paths the generated `#line` directives name, as written (image.c). */
extern const char *const hlc_source_paths[];
extern const int hlc_source_path_count;

#if defined(HLC_TEST_MACHO)
#define HLC_STACK_MACHO // tests/aot/test-macho-stack.sh reads a Mach-O image's dSYM on Linux
#elif defined(__linux__) && defined(__ELF__)
#define HLC_STACK_ELF
#elif defined(__APPLE__) && defined(__LP64__)
#define HLC_STACK_MACHO
#elif defined(_WIN32) && defined(__GNUC__)
#define HLC_STACK_PE
#elif defined(_WIN32) && defined(_MSC_VER)
#define HLC_STACK_PDB
#endif
#if defined(HLC_STACK_ELF) || defined(HLC_STACK_MACHO)
#define HLC_STACK_POSIX // `backtrace` and a pthread lock
#endif
#if defined(HLC_STACK_POSIX) || defined(HLC_STACK_PE)
#define HLC_STACK_DWARF
#endif

#if defined(HLC_STACK_DWARF) || defined(HLC_STACK_PDB)
#ifdef HLC_STACK_POSIX
#ifdef HLC_STACK_ELF
extern char __start_hlc_text[], __stop_hlc_text[];
#define hlc_text_begin __start_hlc_text
#define hlc_text_end __stop_hlc_text
#else
#include <mach-o/loader.h>

/* The bounds of the generated code's section, which the linker defines. */
extern char hlc_section_start[] __asm__("section$start$__TEXT$__hlc_text");
extern char hlc_section_end[] __asm__("section$end$__TEXT$__hlc_text");
#define hlc_text_begin hlc_section_start
#define hlc_text_end hlc_section_end
/* The executable's own Mach-O header, where the loader mapped it. */
extern const struct mach_header_64 _mh_execute_header;
#endif
#else
#include <windows.h>
#ifdef HLC_STACK_PDB
#include <dbghelp.h>
#endif

extern void hlc_text_first( void );
extern void hlc_text_last( void );
#define hlc_text_begin ((char*)hlc_text_first)
#define hlc_text_end ((char*)hlc_text_last)
#endif

/* A frame of an inlined call, or of the function around the inlined calls at the line of its call: what a captured frame
 * points at in their place. `name` NULL is the function of `slot`. */
typedef struct {
	const char *name, *file;
	int slot, line;
} hlc_virtual;

/* Core function-address/name tables and frame formatting (`hlc_stack.c`). */
HLC_STACK_INTERNAL bool hlc_in_text( void *address );
HLC_STACK_INTERNAL int hlc_function_at( void *address );
#if !defined(HLC_EXACT_FRAMES) || defined(HLC_STACK_PDB)
HLC_STACK_INTERNAL int hlc_function_named( const char *name );
#endif
HLC_STACK_INTERNAL uchar *hlc_format_frame( const char *qualified, hl_function *f, const char *file, int line, uchar *out,
	int *outSize );
HLC_STACK_INTERNAL uchar *hlc_frame_name( int slot, const char *file, int line, uchar *out, int *outSize );
HLC_STACK_INTERNAL void hlc_push_frame( void **stack, int size, int *count, void *frame );

/* IR-inlined frame table (`hlc_stack_symbols.c`). */
HLC_STACK_INTERNAL bool hlc_inline_is_present( void );
HLC_STACK_INTERNAL void hlc_inline_open( void );
HLC_STACK_INTERNAL void hlc_push_level( void **out, int size, int *count, int slot, const char *file, int line, int column,
	void *frame );
HLC_STACK_INTERNAL const hlc_virtual *hlc_virtual_at( void *address );
HLC_STACK_INTERNAL uchar *hlc_virtual_name( const hlc_virtual *v, uchar *out, int *outSize );

#ifdef HLC_STACK_DWARF
typedef struct {
	const unsigned char *line,
		*info, *abbrev, *rnglists, *ranges, *addr, *str, *str_offsets, *line_str;
	size_t line_size, info_size, abbrev_size, rnglists_size, ranges_size, addr_size, str_size, str_offsets_size, line_str_size;
} hlc_debug_sections;

extern HLC_STACK_INTERNAL hlc_debug_sections hlc_debug;
extern HLC_STACK_INTERNAL uintptr_t hlc_bias;

/* DWARF image mapping and `.debug_line` reader (`hlc_stack_symbols.c`). */
HLC_STACK_INTERNAL uint64 hlc_uleb( const unsigned char **p, const unsigned char *end );
HLC_STACK_INTERNAL int64 hlc_sleb( const unsigned char **p, const unsigned char *end );
HLC_STACK_INTERNAL uint64 hlc_fixed( const unsigned char **p, int size );
HLC_STACK_INTERNAL const char *hlc_section_string( const unsigned char *section, size_t size, uint64 offset );
HLC_STACK_INTERNAL bool hlc_open_image( void );
HLC_STACK_INTERNAL bool hlc_line_of( void *address, const char **file, int *line, int *column );
HLC_STACK_INTERNAL const char *hlc_line_unit_file( uint64 stmt_list, int call_file );
#ifdef HLC_STACK_MACHO
HLC_STACK_INTERNAL const void *hlc_macho_command( const struct mach_header_64 *header, size_t size, uint32_t type,
	size_t least, const char *segment );
#endif

#ifndef HLC_EXACT_FRAMES
/* DWARF `.debug_info` / `.debug_abbrev` / `.debug_ranges` inline scopes (`hlc_stack_dwarf.c`). */
typedef struct {
	int parent; // -1 for a subprogram
	int next; // the index past this scope's subtree
	int first_range, range_count;
	const char *name; // the C name of the function this is the body of
	uint64 stmt_list; // the unit's line program, whose file table call_file indexes
	int call_file, call_line, call_column; // where the parent calls it, for an inlined scope
	int slot; // the generated function's slot, -1 if it is not one, -2 not looked up yet
} hlc_scope;

#define HLC_SCOPE_CHUNK 4096
extern HLC_STACK_INTERNAL hlc_scope **hlc_scope_chunks;
#define HLC_SCOPE(i) (hlc_scope_chunks[(i) / HLC_SCOPE_CHUNK] + (i) % HLC_SCOPE_CHUNK)

HLC_STACK_INTERNAL int hlc_scope_at( void *address );
HLC_STACK_INTERNAL int hlc_scope_of_frame( void *address );
HLC_STACK_INTERNAL int hlc_scope_slot( int scope );
HLC_STACK_INTERNAL const char *hlc_call_file( hlc_scope *s );
#endif
#endif

#ifdef HLC_STACK_PDB
/* MSVC PDB / DbgHelp symbolication (`hlc_stack_symbols.c`). */
HLC_STACK_INTERNAL bool hlc_dbghelp( void );
HLC_STACK_INTERNAL DWORD hlc_inline_chain( DWORD64 pc, DWORD *context );
HLC_STACK_INTERNAL int hlc_slot_in_chain( DWORD64 pc, DWORD inlined, DWORD context, DWORD depth );
HLC_STACK_INTERNAL const char *hlc_line_in_chain( DWORD64 pc, DWORD inlined, DWORD context, DWORD depth, int *line );
#endif

/* Stack capture, frame expansion and symbol resolution (`hlc_stack_unwind.c`). */
HLC_STACK_INTERNAL uchar *hlc_resolve_symbol( void *address, uchar *out, int *outSize );
HLC_STACK_INTERNAL int hlc_capture_stack( void **stack, int size );
HLC_STACK_INTERNAL int hlc_expand_frames( void **frames, int count, void **out, int size );

#endif

#endif
