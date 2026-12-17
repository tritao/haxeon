/* What every file of the Haxeon runtime includes first: the platform and HashLink headers, and how its natives are named. */
#ifndef REALTIME_RUNTIME_H
#define REALTIME_RUNTIME_H
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#define HL_NAME(n) realtime_##n
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <io.h>
#include <fcntl.h>
#else
#include <dlfcn.h>
#endif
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
#include <ffi.h>
#include "../shared/float_to_int.h"

/* A function one file of the runtime defines for others: not exported from the runtime library. */
#if defined(_WIN32)
#define REALTIME_INTERNAL
#else
#define REALTIME_INTERNAL __attribute__((visibility("hidden")))
#endif

/* Zeroes the stack below the caller's frame, so values returned calls left there keep nothing alive (collector.c). */
REALTIME_INTERNAL void realtime_clear_dead_stack( void );

/* Strings. A Haxe String is a HashLink String object: its UTF-8 storage, NUL-terminated so C can read it directly,
   its length in UTF-16 code units (`length`), its cached hash (`hash`), and its UTF-8 byte count (`byte_length`).
   Only strings.c reads or writes the storage as text; the rest of the runtime copies it whole (as join and equality do,
   through realtime_unit) or converts it through the functions below, which say the encoding they give or take. */
typedef vbyte realtime_unit;

/* The count of `value`'s storage units (UTF-8 bytes). */
static inline int realtime_string_units( vstring *value ) {
	return value == NULL ? 0 : value->byte_length;
}

/* `value`'s length in UTF-16 units, which every String holds. */
static inline int realtime_string_length( vstring *value ) {
	return value == NULL ? 0 : value->length;
}

static inline const realtime_unit *realtime_string_data( vstring *value ) {
	return value == NULL ? NULL : (const realtime_unit *)value->bytes;
}

/* A String's text as `+` and join write it: Haxe writes a null String as "null". */
extern const realtime_unit realtime_null_text[5];

static inline int realtime_text_units( vstring *value ) {
	return value == NULL ? 4 : value->byte_length;
}

static inline int realtime_text_length( vstring *value ) {
	return value == NULL ? 4 : value->length;
}

static inline const realtime_unit *realtime_text_data( vstring *value ) {
	return value == NULL ? realtime_null_text : (const realtime_unit *)value->bytes;
}

static inline bool realtime_is_string( vdynamic *value ) {
	return value != NULL && hl_is_string_type(value->t);
}

/* A new String of `units` uninitialized storage units, returned through `data`. `length` is its length in UTF-16
   units, or -1 when the caller does not know it: realtime_string_finish then counts it once the data is written. */
REALTIME_INTERNAL vstring *realtime_string_alloc( int units, int length, realtime_unit **data );

/* Completes a String allocated with an unknown length (strings.c). */
REALTIME_INTERNAL void realtime_string_finish( vstring *value );

/* `value`'s text as NUL-terminated UTF-8, which the collector owns; NULL for null (strings.c). */
REALTIME_INTERNAL const char *realtime_string_utf8( vstring *value );

/* The size in bytes of `value`'s text as UTF-8, a lone surrogate written as Bytes.ofString writes it (strings.c). */
REALTIME_INTERNAL int realtime_string_utf8_size( vstring *value );

/* Writes `value`'s text as UTF-8 to `out`, realtime_string_utf8_size bytes, without a NUL (strings.c). */
REALTIME_INTERNAL void realtime_string_write_utf8( vstring *value, vbyte *out );

/* A String of NUL-terminated UTF-8 (strings.c). */
REALTIME_INTERNAL vstring *realtime_string_from_utf8( const char *utf8 );

/* A String of `size` bytes of UTF-8, which must not contain NUL (strings.c). */
REALTIME_INTERNAL vstring *realtime_string_of_utf8( const vbyte *data, int size );

/* `value`'s text as NUL-terminated UTF-16, as HashLink's own natives and Windows take text; NULL for null (strings.c).
   The collector owns it, unless it is the String's own storage. */
REALTIME_INTERNAL const uchar *realtime_string_ustr( vstring *value );

/* A String of `length` UTF-16 units, as HashLink's own natives and Windows give text (strings.c). */
REALTIME_INTERNAL vstring *realtime_string_of_ustr_units( const uchar *data, int length );

/* A String of NUL-terminated UTF-16; NULL stays NULL (strings.c). */
REALTIME_INTERNAL vstring *realtime_string_of_ustr( const uchar *data );

/* Most frames a captured stack holds (strings.c, module_runtime.c). */
#define REALTIME_MAX_STACK_FRAMES 0x400

/* Sets what restores the frames a capture leaves out before captured frames are named (strings.c): native/aot/hlc_stack.c's,
   in a program compiled ahead of time. */
void realtime_set_frame_expander( int (*expand)( void **frames, int count, void **out, int size ) );
int realtime_expand_frames( void **frames, int count, void **out, int size );

/* Bytes: a Haxe Bytes object. Its data is a block of the collector's without pointers, or views another Bytes' or a String's (`owner`),
   or is memory it does not own (an FFI callback's argument), or a mapped file's, which a finalized object it keeps (`owner`)
   unmaps (store.c). The UTF-8 copies that HXI structure fields point to are blocks
   of the collector's too, listed in `owned_utf8`, as the data they are written into is not scanned. The object itself is a
   raw block, scanned conservatively, so its fields keep all of these alive: a Bytes needs no finalizer. */
typedef struct {
	int offset;
	char *value;
} realtime_bytes_owned_utf8;

typedef struct realtime_bytes {
	// unused: keeps `data` and `length` at the words compiled code reads them from, as in a String (HlSymbolRequest)
	void *header;
	vbyte *data;
	int length;
	realtime_bytes_owned_utf8 *owned_utf8;
	int owned_utf8_count;
	int owned_utf8_capacity;
	// what keeps `data` alive, never read: the Bytes or the String this one views, or the mapping its data lies in (store.c)
	void *owner;
	varray *roots;
} realtime_bytes;

/* A new Bytes of `length` zero bytes (bytes.c). */
REALTIME_INTERNAL realtime_bytes *realtime_bytes_make( int length );

/* A Bytes over `length` bytes at `data`, which it does not own: nothing frees them (bytes.c). */
REALTIME_INTERNAL realtime_bytes *realtime_bytes_wrap( vbyte *data, int length );

/* Points the HXI structure field at `offset` of `bytes` at a copy of `value` (NULL: at NULL), which `bytes` keeps (bytes.c). */
REALTIME_INTERNAL void realtime_bytes_owned_utf8_set( realtime_bytes *bytes, int offset, const char *value, int length );

/* Throws unless `length` bytes from `position` are inside `bytes` (bytes.c). */
REALTIME_INTERNAL void realtime_bytes_bounds( realtime_bytes *bytes, int position, int length );

/* Text for C (files.c): a malloc'd UTF-8 copy of `value` ("" for null), which the caller frees. */
REALTIME_INTERNAL char *realtime_utf8_copy( vstring *value );

/* `value` as the system's calls take a path or an argument: UTF-16 on Windows, else UTF-8 in `owned`, which the caller frees. */
REALTIME_INTERNAL vbyte *realtime_platform_argument( vstring *value, char **owned );

/* A String of text the system gave back, in its encoding (UTF-16 on Windows, UTF-8 elsewhere). */
REALTIME_INTERNAL vstring *realtime_string_from_platform( vbyte *value );

/* Grows a directory listing's array to hold `needed` entries, of which `used` are filled (files.c). */
REALTIME_INTERNAL void realtime_directory_entries_reserve( varray **array, vstring ***current, int *capacity, int needed,
	int used );

/* Why an operation on an open stream failed: std.io.IoError's cases, in their order, as fs.c and net.c classify a failure. */
enum { REALTIME_IO_CLOSED, REALTIME_IO_TIMED_OUT, REALTIME_IO_UNSUPPORTED, REALTIME_IO_OTHER };
#endif
