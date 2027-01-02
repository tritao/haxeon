/* Shared internal definitions for the dynamic C FFI modules under native/ffi/. */
#ifndef HX_NATIVE_CALL_INTERNAL_H
#define HX_NATIVE_CALL_INTERNAL_H

#ifndef HL_GC_WRITE_FAMILY
#define HL_GC_WRITE_FAMILY "runtime/native_call"
#endif

#include "../runtime/runtime.h"
#include "native_call.h"
#include "../runtime/static_library.h"
#include <ffi.h>

#define HAXEON_NATIVE_MAX_ARGUMENTS 16
#define HAXEON_NATIVE_SLOT_SIZE 8

enum haxeon_native_type {
	HAXEON_NATIVE_VOID = 0,
	HAXEON_NATIVE_I8 = 1,
	HAXEON_NATIVE_U8 = 2,
	HAXEON_NATIVE_I16 = 3,
	HAXEON_NATIVE_U16 = 4,
	HAXEON_NATIVE_I32 = 5,
	HAXEON_NATIVE_U32 = 6,
	HAXEON_NATIVE_I64 = 7,
	HAXEON_NATIVE_U64 = 8,
	HAXEON_NATIVE_F32 = 9,
	HAXEON_NATIVE_F64 = 10,
	HAXEON_NATIVE_POINTER = 11,
	HAXEON_NATIVE_AGGREGATE = 12,
	HAXEON_NATIVE_UTF8 = 13,
	HAXEON_NATIVE_UTF8_NULLABLE = 14
};

/* A loaded native library, shared by the calls into it while any holds a reference. */
typedef struct haxeon_native_control {
	void *handle;
	_Atomic int references;
} haxeon_native_control;

typedef struct haxeon_native_library {
	void (*finalize)( void * );
	haxeon_native_control *control;
} haxeon_native_library;

typedef struct haxeon_native_function {
	void (*finalize)( void * );
	haxeon_native_control *control;
	void *symbol;
	ffi_cif cif;
	ffi_type *argument_types[HAXEON_NATIVE_MAX_ARGUMENTS];
	int argument_count;
	int result_type;
} haxeon_native_function;

typedef struct haxeon_native_pointer {
	void (*finalize)( void * );
	haxeon_native_control *control;
	void *value;
	void (*release)( void * );
} haxeon_native_pointer;

typedef struct haxeon_native_callback {
	void (*finalize)( void * );
	haxeon_native_control *control;
	ffi_cif cif;
	ffi_closure *closure_memory;
	void *code;
	vclosure *closure;
	hl_thread *thread;
	ffi_type *argument_types[HAXEON_NATIVE_MAX_ARGUMENTS];
	unsigned char argument_codes[HAXEON_NATIVE_MAX_ARGUMENTS];
	int argument_sizes[HAXEON_NATIVE_MAX_ARGUMENTS];
	int argument_aligns[HAXEON_NATIVE_MAX_ARGUMENTS];
	int pointer_sizes[HAXEON_NATIVE_MAX_ARGUMENTS];
	bool pointer_nullable[HAXEON_NATIVE_MAX_ARGUMENTS];
	int argument_count;
	int result_code;
	int result_size;
	int result_align;
	ffi_type *result_type;
	char *utf8_result;
	atomic_flag error_lock;
	int error_kind;
	char error[512];
} haxeon_native_callback;

enum haxeon_native_callback_error {
	HAXEON_CALLBACK_ERROR_NONE = 0,
	HAXEON_CALLBACK_ERROR_EXCEPTION = 1,
	HAXEON_CALLBACK_ERROR_WRONG_THREAD = 2,
	HAXEON_CALLBACK_ERROR_POINTER_CONTRACT = 3,
	HAXEON_CALLBACK_ERROR_AGGREGATE_CONTRACT = 4,
	HAXEON_CALLBACK_ERROR_STRING_CONTRACT = 5
};

typedef struct haxeon_native_cached_call {
	struct haxeon_native_cached_call *next;
	char *library;
	char *symbol;
	char *signature;
	haxeon_native_function *function;
	unsigned char argument_codes[HAXEON_NATIVE_MAX_ARGUMENTS];
	int argument_count;
	int result_code;
	int argument_sizes[HAXEON_NATIVE_MAX_ARGUMENTS];
	int argument_aligns[HAXEON_NATIVE_MAX_ARGUMENTS];
	ffi_type *argument_types[HAXEON_NATIVE_MAX_ARGUMENTS];
	int result_size;
	int result_align;
	ffi_type *result_type;
} haxeon_native_cached_call;

/* Library loader, symbol lookup, refcount control, and TLS error state (ffi_loader.c). */
HX_INTERNAL const char *haxeon_native_get_error( void );
HX_INTERNAL void haxeon_native_set_error( const char *message );
HX_INTERNAL void haxeon_native_clear_error( void );
HX_INTERNAL void *haxeon_native_symbol( void *handle, const char *name );
HX_INTERNAL void haxeon_native_release_control( haxeon_native_control *control );
HX_INTERNAL haxeon_native_library *haxeon_native_open_internal( vbyte *path_bytes, int path_length );
HX_INTERNAL bool haxeon_native_close_internal( haxeon_native_library *library );
HX_INTERNAL haxeon_native_function *haxeon_native_resolve_internal( haxeon_native_library *library, vbyte *symbol_bytes,
	int symbol_length, vbyte *argument_codes, int argument_count, int result_type );

/* UTF-8/string helpers, struct accessors, and pointer lifetime helpers (ffi_struct.c). */
HX_INTERNAL char *haxeon_native_string( const vbyte *bytes, int length );
HX_INTERNAL int haxeon_native_utf8_size( const char *value );
HX_INTERNAL void haxeon_native_pointer_finalize( void *value );
HX_INTERNAL haxeon_native_pointer *haxeon_native_pointer_wrap_owned( void *value, haxeon_native_cached_call *entry,
	const char *release_name );
HX_INTERNAL bool haxeon_native_pointer_close_internal( haxeon_native_pointer *pointer );

/* Signature parsing, call caching, and FFI dispatch (native_call.c). */
HX_INTERNAL ffi_type *haxeon_native_ffi_type( int type, bool result );
HX_INTERNAL bool haxeon_native_parse_signature( const char *signature, unsigned char *arguments, ffi_type **argument_types,
	int *argument_sizes, int *argument_aligns, int *argument_count, int *result, ffi_type **result_type, int *result_size,
	int *result_align, ffi_abi *abi );
HX_INTERNAL haxeon_native_cached_call *haxeon_native_cached_resolve( const char *library_name, const char *symbol,
	const char *signature );
HX_INTERNAL vdynamic *haxeon_native_invoke_prepared( unsigned char *argument_codes, int *argument_sizes, int argument_count,
	int result_code, int result_size, ffi_cif *cif, void *symbol, vdynamic **arguments, int dynamic_argument_count,
	void *synthetic_this, bool synthetic_first, hx_bytes **aggregate_output );
HX_INTERNAL vdynamic *haxeon_native_invoke_aggregate( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic **arguments,
	int argument_count, hx_bytes **aggregate_output );
HX_INTERNAL vdynamic *haxeon_native_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic **arguments,
	int argument_count );
HX_INTERNAL vdynamic *haxeon_native_virtual_invoke( vstring *signature, haxeon_native_pointer *object, int vtable_index,
	int this_adjustment, vdynamic **arguments, int argument_count );
HX_INTERNAL haxeon_native_pointer *haxeon_native_pointer_invoke( vbyte *library, vbyte *symbol, vbyte *signature,
	vbyte *ownership, vbyte *release, bool nullable, vdynamic **arguments, int argument_count );
HX_INTERNAL hx_bytes *haxeon_native_bytes_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership,
	vbyte *release, vbyte *length_symbol, bool nullable, vdynamic **arguments, int argument_count );
HX_INTERNAL vstring *haxeon_native_utf8_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership,
	vbyte *release, bool nullable, vdynamic **arguments, int argument_count );

#endif
