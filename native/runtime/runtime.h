/* What every file of the Haxeon runtime includes first: the platform and HashLink headers, and how its natives are named. */
#ifndef HX_RUNTIME_H
#define HX_RUNTIME_H
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#define HL_NAME(n) hx_##n
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <io.h>
#include <fcntl.h>
#else
#include <dlfcn.h>
#endif
#include <stddef.h>
#include <hl.h>
#include <hlmodule.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <stdint.h>
#include <errno.h>
#include <stdatomic.h>
#include "../shared/float_to_int.h"
#include "../shared/hx_bytes_header.h"

/* A function one file of the runtime defines for others: not exported from the runtime library. */
#if defined(_WIN32)
#define HX_INTERNAL
#else
#define HX_INTERNAL __attribute__((visibility("hidden")))
#endif

/*
 * The collector scans native stacks conservatively: every word of a live frame is a possible root, written or not. A slot a
 * native has not written holds what earlier calls left there, which may be a pointer to an object the program has released,
 * kept for as long as the frame is live while the collector can run: while the native allocates (hl_alloc_*, hl_gc_alloc*,
 * a String or Bytes constructor, hl_error), calls Haxe code, walks the heap, or blocks (hl_blocking, when another thread
 * collects). An array is part of its function's frame from entry to return, whatever block declares it and whether or not
 * that block has run: ending its use before an allocation does not take it out of the scan.
 *
 * So no array of more than a few words may hold unwritten bytes in a frame that is live at any of those points. Either
 *  - write all of it first (`= {0}`, or hx_stack_zero on the part nothing else wrote), before the first such point;
 *  - keep it in an HX_NOINLINE function that returns before that point; or
 *  - keep it off the stack.
 * HX_UTF8_BEGIN writes all of its buffer, and must come before the function's first allocation.
 */
#if defined(_MSC_VER)
#define HX_NOINLINE __declspec(noinline)
#else
#define HX_NOINLINE __attribute__((noinline))
#endif

/* Keeps the compiler from dropping stores to `memory` that nothing in the program reads: the collector does. */
static inline void hx_stack_keep( const void *memory ) {
#if defined(_MSC_VER) && !defined(__clang__)
	(void)memory;
	_ReadWriteBarrier();
#else
	__asm__ __volatile__("" : : "r"(memory) : "memory");
#endif
}

/* Zeroes `size` bytes of a buffer on the stack, so the collector's scan finds nothing stale in them. */
static inline void hx_stack_zero( void *memory, size_t size ) {
	memset(memory,0,size);
	hx_stack_keep(memory);
}

/* Zeroes the stack below the caller's frame, so values returned calls left there keep nothing alive (collector.c). */
HX_INTERNAL void hx_clear_dead_stack( void );

/* Strings. A Haxe String is a HashLink String object: its UTF-8 storage, NUL-terminated so C can read it directly,
   its UTF-8 byte count (`length`) and its cached hash (`hash`), so it starts as `hx_bytes` does: the header word, the
   data, the length (ADR 0012).
   Only strings.c reads or writes the storage as text; the rest of the runtime copies it whole (as join and equality do,
   through hx_unit) or converts it through the functions below, which say the encoding they give or take. */
typedef vbyte hx_unit;

_Static_assert(sizeof(void*) != 8 || (sizeof(vstring) == 24 && offsetof(vstring, bytes) == 8
	&& offsetof(vstring, length) == 16 && offsetof(vstring, hash) == 20), "String layout");

/* The count of `value`'s storage units (UTF-8 bytes). */
static inline int hx_string_units( vstring *value ) {
	return value == NULL ? 0 : value->length;
}

static inline const hx_unit *hx_string_data( vstring *value ) {
	return value == NULL ? NULL : (const hx_unit *)value->bytes;
}

/* A String's text as `+` and join write it: Haxe writes a null String as "null". */
extern const hx_unit hx_null_text[5];

static inline int hx_text_units( vstring *value ) {
	return value == NULL ? 4 : value->length;
}

static inline const hx_unit *hx_text_data( vstring *value ) {
	return value == NULL ? hx_null_text : (const hx_unit *)value->bytes;
}

static inline bool hx_is_string( vdynamic *value ) {
	return value != NULL && hl_is_string_type(value->t);
}

/* A new String of `units` uninitialized storage units, returned through `data`. */
HX_INTERNAL vstring *hx_string_alloc( int units, hx_unit **data );

/* `value`'s text as NUL-terminated UTF-8, which the collector owns; NULL for null (strings.c). */
HX_INTERNAL const char *hx_string_utf8( vstring *value );

/* The size in bytes of `value`'s text as UTF-8, a lone surrogate written as Bytes.ofString writes it (strings.c). */
HX_INTERNAL int hx_string_utf8_size( vstring *value );

/* Writes `value`'s text as UTF-8 to `out`, hx_string_utf8_size bytes, without a NUL (strings.c). */
HX_INTERNAL void hx_string_write_utf8( vstring *value, vbyte *out );

/* A String of NUL-terminated UTF-8 (strings.c). */
HX_INTERNAL vstring *hx_string_from_utf8( const char *utf8 );

/* A String of `size` bytes of UTF-8, which must not contain NUL (strings.c). */
HX_INTERNAL vstring *hx_string_of_utf8( const vbyte *data, int size );

/* `value`'s text as NUL-terminated UTF-16, as HashLink's own natives and Windows take text; NULL for null (strings.c).
   The collector owns it, unless it is the String's own storage. */
HX_INTERNAL const uchar *hx_string_ustr( vstring *value );

/* A String of `length` UTF-16 units, as HashLink's own natives and Windows give text (strings.c). */
HX_INTERNAL vstring *hx_string_of_ustr_units( const uchar *data, int length );

/* A String of NUL-terminated UTF-16; NULL stays NULL (strings.c). */
HX_INTERNAL vstring *hx_string_of_ustr( const uchar *data );

/* Most frames a captured stack holds (strings.c, module_runtime.c). */
#define HX_MAX_STACK_FRAMES 0x400

/* Sets what restores the frames a capture leaves out before captured frames are named (strings.c): native/aot/hlc_stack.c's,
   in a program compiled ahead of time. */
void hx_set_frame_expander( int (*expand)( void **frames, int count, void **out, int size ) );
int hx_expand_frames( void **frames, int count, void **out, int size );

/* Bytes: a Haxe Bytes object. Its data is a block of the collector's without pointers, or views another Bytes' or a String's (`owner`),
   or is memory it does not own (an FFI callback's argument), or a mapped file's, which a finalized object it keeps (`owner`)
   unmaps (store.c). What HXI structure fields point to, UTF-8 copies and borrowed Bytes'
   data, is listed in `kept`, as the data the pointers are written into is not scanned. The object is a typed
   block whose references the collector knows (`hx_bytes_type` in bytes.c), so its fields keep all of these alive, a Bytes
   needs no finalizer, and a compaction can move its data: read word by word, every Bytes would hold its data where it lies,
   and the pages that data is spread over could never be emptied. */
typedef struct {
	int offset;
	char *value;
} hx_bytes_kept_pointer;

typedef struct hx_bytes {
	// the object's type for the collector (`hx_bytes_type`): `data` and `length` then lie at the words compiled code reads
	// them from, as in a String (HlSymbolRequest)
	void *header;
	vbyte *data;
	int length;
	hx_bytes_kept_pointer *kept;
	int kept_count;
	int kept_capacity;
	// what keeps `data` alive, never read: the Bytes or the String this one views, or the mapping its data lies in (store.c)
	void *owner;
	varray *roots;
} hx_bytes;

_Static_assert(offsetof(hx_bytes, header) == offsetof(hx_bytes_header, header)
	&& offsetof(hx_bytes, data) == offsetof(hx_bytes_header, data)
	&& offsetof(hx_bytes, length) == offsetof(hx_bytes_header, length),
	"hx_bytes prefix must match hx_bytes_header");

/* The data of `bytes`, pinned for a native that reads or writes it while blocking (`hl_blocking`): the collector may move a
   Bytes' data while its thread blocks, which would leave the native writing to memory the data no longer lies in. Call it before
   `hl_blocking(true)`, and `hx_bytes_unpin` with what it returned once the native no longer touches the data. */
static inline vbyte *hx_bytes_pin( hx_bytes *bytes ) {
	hl_gc_pin(bytes->data);
	return bytes->data;
}

static inline void hx_bytes_unpin( vbyte *data ) {
	hl_gc_unpin(data);
}

/* A new Bytes of `length` zero bytes (bytes.c). */
HX_INTERNAL hx_bytes *hx_bytes_make( int length );

/* A new Bytes of `length` bytes of any content: the caller writes every one of them before the Bytes can be seen (bytes.c). */
HX_INTERNAL hx_bytes *hx_bytes_make_uninitialized( int length );

/* A new Bytes with a copy of the `length` bytes at `src`, which is read after the allocation: for memory the collector does not
   move or free. A source inside a collected object is read from that object after `hx_bytes_make_uninitialized` instead
   (bytes.c). */
HX_INTERNAL hx_bytes *hx_bytes_copy( const void *src, int length );

/* A Bytes over `length` bytes at `data`, which it does not own: nothing frees them (bytes.c). */
HX_INTERNAL hx_bytes *hx_bytes_wrap( vbyte *data, int length );

/* Points the HXI structure field at `offset` of `bytes` at a copy of `value` (NULL: at NULL), which `bytes` keeps (bytes.c). */
HX_INTERNAL void hx_bytes_owned_utf8_set( hx_bytes *bytes, int offset, const char *value, int length );

/* Points the HXI structure field at `offset` of `bytes` at the data of `value`, which stays alive and where it is while
   `bytes` has the field (bytes.c). */
HX_INTERNAL void hx_bytes_borrow_set( hx_bytes *bytes, int offset, hx_bytes *value );

/* Throws unless `length` bytes from `position` are inside `bytes` (bytes.c). */
HX_INTERNAL void hx_bytes_bounds( hx_bytes *bytes, int position, int length );

/* Text for C (files.c): a malloc'd UTF-8 copy of `value` ("" for null), which the caller frees. */
HX_INTERNAL char *hx_utf8_copy( vstring *value );

/* Stack-backed NUL-terminated UTF-8 copy for blocking syscalls (falls back to malloc above capacity). Writes all `capacity`
   bytes of `stack`, the ones past the text as zeros, whichever it returns (see the stack-scanning rule above). */
static inline char *hx_utf8_copy_into( vstring *value, char *stack, size_t capacity ) {
	size_t length = value == NULL || value->bytes == NULL ? 0 : (size_t)value->length;
	size_t held = length < capacity ? length : 0;
	hx_stack_zero(stack + held,capacity - held);
	char *result = length < capacity ? stack : (char *)malloc(length + 1);
	if( result == NULL ) hl_error("Could not allocate UTF-8 string");
	if( length > 0 ) memcpy(result,value->bytes,length);
	result[length] = 0;
	return result;
}

static inline void hx_utf8_copy_free( char *value, char *stack ) {
	if( value != stack ) free(value);
}

/* Every HX_UTF8_BEGIN zeroes what its text leaves of the buffer, so it is kept small: enough for usual paths and host
   names, with longer ones on the heap. */
#define HX_UTF8_STACK_BYTES 256
#define HX_UTF8_BEGIN( name, value ) \
	char name##_stack_[HX_UTF8_STACK_BYTES]; \
	char *name = hx_utf8_copy_into(value,name##_stack_,sizeof(name##_stack_))
#define HX_UTF8_END( name ) hx_utf8_copy_free(name,name##_stack_)

/* `value` as the system's calls take a path or an argument: UTF-16 on Windows, else UTF-8 in `owned`, which the caller frees. */
HX_INTERNAL vbyte *hx_platform_argument( vstring *value, char **owned );

/* A String of text the system gave back, in its encoding (UTF-16 on Windows, UTF-8 elsewhere). */
HX_INTERNAL vstring *hx_string_from_platform( vbyte *value );

#if !defined(_WIN32)
/* Holds off std.process.Environment's writes while native code reads `environ` (system.c). Do not allocate on the
   collector's heap while holding it. */
HX_INTERNAL void hx_environment_lock_shared( void );
HX_INTERNAL void hx_environment_unlock_shared( void );
#endif

/* Grows a directory listing's array to hold `needed` entries, of which `used` are filled (files.c). */
HX_INTERNAL void hx_directory_entries_reserve( varray **array, vstring ***current, int *capacity, int needed,
	int used );

/* Why an operation on an open stream failed: std.io.IoError's cases, in their order, as fs.c and net.c classify a failure. */
enum { HX_IO_CLOSED, HX_IO_TIMED_OUT, HX_IO_UNSUPPORTED, HX_IO_OTHER };
#endif
