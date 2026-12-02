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

/* Strings. A Haxe String is a HashLink String object: UTF-16 data plus its length in code units. The data stays
   NUL-terminated so C consumers such as hl_to_utf8 can read it directly. */
static inline int realtime_string_length( vstring *value ) {
	return value == NULL ? 0 : value->length;
}

static inline const uchar *realtime_string_data( vstring *value ) {
	return value == NULL ? NULL : value->bytes;
}

/* A String's text as `+` and join write it: Haxe writes a null String as "null". */
extern const uchar realtime_null_text[5];

static inline int realtime_text_length( vstring *value ) {
	return value == NULL ? 4 : value->length;
}

static inline const uchar *realtime_text_data( vstring *value ) {
	return value == NULL ? realtime_null_text : value->bytes;
}

static inline bool realtime_is_string( vdynamic *value ) {
	return value != NULL && hl_is_string_type(value->t);
}

static inline const char *realtime_string_utf8( vstring *value ) {
	return value == NULL ? NULL : hl_to_utf8(value->bytes);
}

/* Wraps already NUL-terminated data without copying it. */
REALTIME_INTERNAL vstring *realtime_string_wrap( uchar *data, int length );

/* A new String with `length` uninitialized code units, returned through `data`. */
REALTIME_INTERNAL vstring *realtime_string_alloc( int length, uchar **data );

REALTIME_INTERNAL vstring *realtime_string_copy( const uchar *data, int length );

/* Copies a NUL-terminated UTF-16 buffer; NULL stays NULL. */
REALTIME_INTERNAL vstring *realtime_string_of_ustr( const uchar *data );

/* Wraps an array of NUL-terminated UTF-16 buffers, as HashLink's own natives return, as Strings. */
REALTIME_INTERNAL varray *realtime_string_array( varray *buffers );

/* A String of UTF-8 text (bytes.c). */
REALTIME_INTERNAL vstring *realtime_string_from_utf8( const char *utf8 );

/* Bytes: a Haxe Bytes object. Its data is a block of the collector's without pointers, or views another Bytes' (`owner`),
   or is memory it does not own (an FFI callback's argument). The UTF-8 copies that HXI structure fields point to are blocks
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
	struct realtime_bytes *owner;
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
