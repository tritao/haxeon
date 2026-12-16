#define HL_GC_WRITE_FAMILY "runtime/native_call"
#include "runtime.h"
#include "native_call.h"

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

#ifdef _WIN32
#define HAXEON_NATIVE_TLS __declspec(thread)
#else
#define HAXEON_NATIVE_TLS _Thread_local
#endif

static HAXEON_NATIVE_TLS char haxeon_native_error[512];

/*
 * Calls native code in the GC's blocking mode: a native call can run long (a solver, I/O), and a
 * collection on another thread then proceeds instead of waiting for this one to return. The call's
 * managed arguments stay reachable from the caller's frames, which the saved context covers.
 */
static void haxeon_native_ffi_call( ffi_cif *cif, void (*function)(void), void *result, void **values ) {
	hl_blocking(true);
	ffi_call(cif,function,result,values);
	hl_blocking(false);
}

static void haxeon_native_set_error( const char *message ) {
	if( message == NULL ) message = "Unknown native loader error";
	snprintf(haxeon_native_error,sizeof(haxeon_native_error),"%s",message);
}

#ifdef _WIN32
static void haxeon_native_set_windows_load_error( const char *path ) {
	DWORD code = GetLastError();
	char system_message[256];
	DWORD length = FormatMessageA(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,NULL,code,0,system_message,
		(DWORD)sizeof(system_message),NULL);
	if( length > 0 ) {
		while( length > 0 && (system_message[length - 1] == '\r' || system_message[length - 1] == '\n' || system_message[length - 1] == ' ') )
			system_message[--length] = 0;
		snprintf(haxeon_native_error,sizeof(haxeon_native_error),"LoadLibraryExW failed for %s (error %lu): %s",path,(unsigned long)code,system_message);
	} else
		snprintf(haxeon_native_error,sizeof(haxeon_native_error),"LoadLibraryExW failed for %s (error %lu)",path,(unsigned long)code);
}
#endif

static char *haxeon_native_string( const vbyte *bytes, int length ) {
	if( bytes == NULL || length < 0 ) return NULL;
	if( memchr(bytes,0,(size_t)length) != NULL ) return NULL;
	char *result = (char *)malloc((size_t)length + 1);
	if( result == NULL ) return NULL;
	if( length > 0 ) memcpy(result,bytes,(size_t)length);
	result[length] = 0;
	return result;
}

#ifndef _WIN32
/* `name` in the library `handle`, or null with the loader's message in `error`. */
static void *haxeon_native_dlsym( void *handle, const char *name, const char **error ) {
	dlerror();
	void *symbol = dlsym(handle,name);
	const char *loader_error = dlerror();
#ifdef __APPLE__
	/* The native-call metadata path may add Mach-O's object-file underscore
	   to an Itanium name that already begins with the ABI's _Z prefix. */
	if( symbol == NULL && name != NULL && name[0] == '_' && name[1] == '_' && name[2] == 'Z' ) {
		dlerror();
		symbol = dlsym(handle,name + 1);
		loader_error = dlerror();
	}
#endif
	if( error != NULL ) *error = loader_error;
	return symbol;
}
#endif

static int haxeon_native_utf8_size( const char *value );

static void haxeon_native_unload( void *handle ) {
	if( handle == NULL ) return;
#ifdef _WIN32
	FreeLibrary((HMODULE)handle);
#else
	dlclose(handle);
#endif
}

static void haxeon_native_release_control( haxeon_native_control *control ) {
	if( control == NULL ) return;
	if( atomic_fetch_sub_explicit(&control->references, 1, memory_order_acq_rel) == 1 ) {
		haxeon_native_unload(control->handle);
		control->handle = NULL;
		free(control);
	}
}

static void haxeon_native_library_finalize( void *value ) {
	haxeon_native_library *library = (haxeon_native_library *)value;
	haxeon_native_release_control(library->control);
	library->control = NULL;
}

static void haxeon_native_function_finalize( void *value ) {
	haxeon_native_function *function = (haxeon_native_function *)value;
	haxeon_native_release_control(function->control);
	function->control = NULL;
	function->symbol = NULL;
}

static void haxeon_native_pointer_finalize( void *value ) {
	haxeon_native_pointer *pointer = (haxeon_native_pointer *)value;
	if( pointer->value != NULL && pointer->release != NULL ) pointer->release(pointer->value);
	pointer->value = NULL;
	pointer->release = NULL;
	haxeon_native_release_control(pointer->control);
	pointer->control = NULL;
}

HL_PRIM haxeon_native_pointer *HL_NAME(structGetPointer)( realtime_bytes *bytes, int offset, bool nullable ) {
	realtime_bytes_bounds(bytes,offset,sizeof(void *));
	void *value;
	memcpy(&value,bytes->data + offset,sizeof(value));
	if( value == NULL ) {
		if( nullable ) return NULL;
		hl_error("Non-null HXI structure pointer field contains NULL");
	}
	haxeon_native_pointer *pointer = (haxeon_native_pointer *)hl_gc_alloc_finalizer(sizeof(haxeon_native_pointer));
	memset(pointer,0,sizeof(*pointer));
	pointer->finalize = haxeon_native_pointer_finalize;
	pointer->value = value;
	return pointer;
}
DEFINE_PRIM(_ABSTRACT(native_pointer),structGetPointer,_ABSTRACT(realtime_bytes) _I32 _BOOL);

HL_PRIM void HL_NAME(structSetPointer)( realtime_bytes *bytes, int offset, haxeon_native_pointer *pointer, bool nullable ) {
	realtime_bytes_bounds(bytes,offset,sizeof(void *));
	void *value = NULL;
	if( pointer == NULL ) {
		if( !nullable ) hl_error("Cannot assign NULL to a non-null HXI structure pointer field");
	} else {
		if( pointer->value == NULL ) hl_error("Cannot assign a closed native pointer to an HXI structure field");
		value = pointer->value;
	}
	memcpy(bytes->data + offset,&value,sizeof(value));
}
DEFINE_PRIM(_VOID,structSetPointer,_ABSTRACT(realtime_bytes) _I32 _ABSTRACT(native_pointer) _BOOL);

HL_PRIM void HL_NAME(structSetBorrowedBytes)( realtime_bytes *bytes, int offset, realtime_bytes *value ) {
	realtime_bytes_bounds(bytes,offset,sizeof(void *));
	if( value == NULL ) hl_error("Cannot assign NULL to a borrowed HXI structure array");
	void *pointer = value->data;
	memcpy(bytes->data + offset,&pointer,sizeof(pointer));
}
DEFINE_PRIM(_VOID,structSetBorrowedBytes,_ABSTRACT(realtime_bytes) _I32 _ABSTRACT(realtime_bytes));

HL_PRIM vstring *HL_NAME(structGetUtf8)( realtime_bytes *bytes, int offset, bool nullable ) {
	realtime_bytes_bounds(bytes,offset,sizeof(void *));
	const char *value = NULL;
	memcpy(&value,bytes->data + offset,sizeof(value));
	if( value == NULL ) {
		if( nullable ) return NULL;
		hl_error("Non-null HXI UTF-8 structure field contains NULL");
	}
	if( haxeon_native_utf8_size(value) < 0 ) hl_error("HXI structure field contains invalid UTF-8");
	return realtime_string_from_utf8(value);
}
DEFINE_PRIM(_STRING,structGetUtf8,_ABSTRACT(realtime_bytes) _I32 _BOOL);

HL_PRIM void HL_NAME(structSetUtf8)( realtime_bytes *bytes, int offset, vstring *input, bool nullable ) {
	realtime_bytes_bounds(bytes,offset,sizeof(void *));
	if( input == NULL && !nullable ) hl_error("Cannot assign NULL to a non-null HXI UTF-8 structure field");
	const char *value = NULL;
	int length = 0;
	if( input != NULL ) {
		value = realtime_string_utf8(input);
		length = haxeon_native_utf8_size(value);
		if( length < 0 || memchr(value,0,(size_t)length) != NULL ) hl_error("HXI UTF-8 structure field is invalid");
	}
	realtime_bytes_owned_utf8_set(bytes,offset,value,length);
}
DEFINE_PRIM(_VOID,structSetUtf8,_ABSTRACT(realtime_bytes) _I32 _STRING _BOOL);

static ffi_type *haxeon_native_ffi_type( int type, bool result ) {
	switch( type ) {
	case HAXEON_NATIVE_VOID: return result ? &ffi_type_void : NULL;
	case HAXEON_NATIVE_I8: return &ffi_type_sint8;
	case HAXEON_NATIVE_U8: return &ffi_type_uint8;
	case HAXEON_NATIVE_I16: return &ffi_type_sint16;
	case HAXEON_NATIVE_U16: return &ffi_type_uint16;
	case HAXEON_NATIVE_I32: return &ffi_type_sint32;
	case HAXEON_NATIVE_U32: return &ffi_type_uint32;
	case HAXEON_NATIVE_I64: return &ffi_type_sint64;
	case HAXEON_NATIVE_U64: return &ffi_type_uint64;
	case HAXEON_NATIVE_F32: return &ffi_type_float;
	case HAXEON_NATIVE_F64: return &ffi_type_double;
	case HAXEON_NATIVE_POINTER: return &ffi_type_pointer;
	case HAXEON_NATIVE_AGGREGATE: return &ffi_type_pointer;
	case HAXEON_NATIVE_UTF8: return &ffi_type_pointer;
	case HAXEON_NATIVE_UTF8_NULLABLE: return &ffi_type_pointer;
	default: return NULL;
	}
}

static void haxeon_native_callback_finalize( void *value );
static bool haxeon_native_parse_signature( const char *signature, unsigned char *arguments, ffi_type **argument_types, int *argument_sizes,
	int *argument_aligns, int *argument_count, int *result, ffi_type **result_type, int *result_size, int *result_align, ffi_abi *abi );
static bool haxeon_native_parse_callback_metadata( realtime_bytes *bytes, int count, int *values );

static haxeon_native_callback *haxeon_native_callback_prepare( realtime_bytes *signature_bytes, realtime_bytes *pointer_sizes,
	realtime_bytes *pointer_nullable ) {
	char *signature = signature_bytes == NULL ? NULL : haxeon_native_string(signature_bytes->data,signature_bytes->length);
	if( signature == NULL ) hl_error("Native callback requires a valid signature");
	haxeon_native_callback *callback = (haxeon_native_callback *)hl_gc_alloc_finalizer(sizeof(haxeon_native_callback));
	memset(callback,0,sizeof(*callback));
	callback->finalize = haxeon_native_callback_finalize;
	atomic_flag_clear(&callback->error_lock);
	ffi_abi call_abi;
	if( !haxeon_native_parse_signature(signature,callback->argument_codes,callback->argument_types,callback->argument_sizes,callback->argument_aligns,
		&callback->argument_count,&callback->result_code,&callback->result_type,&callback->result_size,&callback->result_align,&call_abi) ) {
		free(signature);
		hl_error("Invalid native callback signature");
	}
	free(signature);
	int nullable_values[HAXEON_NATIVE_MAX_ARGUMENTS];
	if( !haxeon_native_parse_callback_metadata(pointer_sizes,callback->argument_count,callback->pointer_sizes)
		|| !haxeon_native_parse_callback_metadata(pointer_nullable,callback->argument_count,nullable_values) )
		hl_error("Invalid native callback pointer metadata");
	for( int index = 0; index < callback->argument_count; index++ ) callback->pointer_nullable[index] = nullable_values[index] != 0;
	if( callback->result_code == HAXEON_NATIVE_POINTER ) hl_error("Pointer callback results are not supported yet");
	if( callback->result_type == NULL || ffi_prep_cif(&callback->cif,call_abi,(unsigned int)callback->argument_count,callback->result_type,callback->argument_types) != FFI_OK )
		hl_error("Could not prepare native callback signature");
	for( int index = 0; index < callback->argument_count; index++ )
		if( callback->argument_codes[index] == HAXEON_NATIVE_AGGREGATE
			&& ((int)callback->argument_types[index]->size != callback->argument_sizes[index]
				|| (int)callback->argument_types[index]->alignment != callback->argument_aligns[index]) )
			hl_error("Native callback aggregate argument layout does not match the platform ABI");
	if( callback->result_code == HAXEON_NATIVE_AGGREGATE
		&& ((int)callback->result_type->size != callback->result_size || (int)callback->result_type->alignment != callback->result_align) )
		hl_error("Native callback aggregate result layout does not match the platform ABI");
	return callback;
}

static void haxeon_native_callback_release( haxeon_native_callback *callback ) {
	free(callback->utf8_result);
	callback->utf8_result = NULL;
	if( callback->closure != NULL ) {
		hl_remove_root(&callback->closure);
		callback->closure = NULL;
	}
	if( callback->closure_memory != NULL ) {
		ffi_closure_free(callback->closure_memory);
		callback->closure_memory = NULL;
	}
	callback->code = NULL;
	haxeon_native_release_control(callback->control);
	callback->control = NULL;
}

static void haxeon_native_callback_finalize( void *value ) {
	haxeon_native_callback_release((haxeon_native_callback *)value);
}

static void haxeon_native_callback_set_error( haxeon_native_callback *callback, int kind, const char *message ) {
	while( atomic_flag_test_and_set_explicit(&callback->error_lock,memory_order_acquire) ) {}
	if( callback->error_kind == HAXEON_CALLBACK_ERROR_NONE ) {
		callback->error_kind = kind;
		snprintf(callback->error,sizeof(callback->error),"%s",message == NULL ? "Unknown callback failure" : message);
	}
	atomic_flag_clear_explicit(&callback->error_lock,memory_order_release);
}

static int haxeon_native_utf8_size( const char *value ) {
	if( value == NULL ) return -1;
	const unsigned char *cursor = (const unsigned char *)value;
	int length = 0;
	while( *cursor != 0 ) {
		if( length == 16777216 ) return -1;
		unsigned char first = *cursor++;
		int remaining;
		uint32_t codepoint;
		if( first < 0x80 ) { remaining = 0; codepoint = first; }
		else if( first >= 0xC2 && first <= 0xDF ) { remaining = 1; codepoint = first & 0x1F; }
		else if( first >= 0xE0 && first <= 0xEF ) { remaining = 2; codepoint = first & 0x0F; }
		else if( first >= 0xF0 && first <= 0xF4 ) { remaining = 3; codepoint = first & 0x07; }
		else return -1;
		for( int index = 0; index < remaining; index++ ) {
			unsigned char next = *cursor++;
			if( (next & 0xC0) != 0x80 ) return -1;
			codepoint = (codepoint << 6) | (next & 0x3F);
		}
		if( (remaining == 2 && (codepoint < 0x800 || (codepoint >= 0xD800 && codepoint <= 0xDFFF)))
			|| (remaining == 3 && (codepoint < 0x10000 || codepoint > 0x10FFFF)) ) return -1;
		length += remaining + 1;
	}
	return length;
}

static vdynamic *haxeon_native_callback_argument( haxeon_native_callback *callback, int index, void *value, bool *valid ) {
	vdynamic *result;
	int code = callback->argument_codes[index];
	switch( code ) {
	case HAXEON_NATIVE_I8: result = hl_alloc_dynamic(&hlt_i32); result->v.i = *(int8_t *)value; return result;
	case HAXEON_NATIVE_U8: result = hl_alloc_dynamic(&hlt_i32); result->v.i = *(uint8_t *)value; return result;
	case HAXEON_NATIVE_I16: result = hl_alloc_dynamic(&hlt_i32); result->v.i = *(int16_t *)value; return result;
	case HAXEON_NATIVE_U16: result = hl_alloc_dynamic(&hlt_i32); result->v.i = *(uint16_t *)value; return result;
	case HAXEON_NATIVE_I32: case HAXEON_NATIVE_U32: result = hl_alloc_dynamic(&hlt_i32); result->v.i = *(int32_t *)value; return result;
	case HAXEON_NATIVE_I64: case HAXEON_NATIVE_U64: result = hl_alloc_dynamic(&hlt_i64); result->v.i64 = *(int64_t *)value; return result;
	case HAXEON_NATIVE_F32: result = hl_alloc_dynamic(&hlt_f64); result->v.d = *(float *)value; return result;
	case HAXEON_NATIVE_F64: result = hl_alloc_dynamic(&hlt_f64); result->v.d = *(double *)value; return result;
	case HAXEON_NATIVE_POINTER: {
		void *pointer = *(void **)value;
		if( pointer == NULL ) {
			if( !callback->pointer_nullable[index] ) *valid = false;
			return NULL;
		}
		hl_type *expected = callback->closure->t->fun->args[index];
		if( expected->kind != HABSTRACT ) { *valid = false; return NULL; }
		const char *name = hl_to_utf8(expected->abs_name);
		result = hl_alloc_dynamic(expected);
		if( strcmp(name,"native_pointer") == 0 ) {
			haxeon_native_pointer *wrapped = (haxeon_native_pointer *)hl_gc_alloc_finalizer(sizeof(haxeon_native_pointer));
			memset(wrapped,0,sizeof(*wrapped));
			wrapped->finalize = haxeon_native_pointer_finalize;
			wrapped->value = pointer;
			hl_gc_store_ref(&result->v.ptr,wrapped,result->t);
			return result;
		}
		if( strcmp(name,"realtime_bytes") == 0 && callback->pointer_sizes[index] > 0 ) {
			realtime_bytes *wrapped = realtime_bytes_wrap((vbyte *)pointer,callback->pointer_sizes[index]);
			hl_gc_store_ref(&result->v.ptr,wrapped,result->t);
			return result;
		}
		*valid = false;
		return NULL;
	}
	case HAXEON_NATIVE_AGGREGATE: {
		hl_type *expected = callback->closure->t->fun->args[index];
		if( expected->kind != HABSTRACT || strcmp(hl_to_utf8(expected->abs_name),"realtime_bytes") != 0 ) {
			*valid = false;
			return NULL;
		}
		realtime_bytes *wrapped = realtime_bytes_wrap((vbyte *)value,callback->argument_sizes[index]);
		result = hl_alloc_dynamic(expected);
		hl_gc_store_ref(&result->v.ptr,wrapped,result->t);
		return result;
	}
	case HAXEON_NATIVE_UTF8: case HAXEON_NATIVE_UTF8_NULLABLE: {
		char *pointer = *(char **)value;
		if( pointer == NULL ) {
			if( code == HAXEON_NATIVE_UTF8 ) *valid = false;
			return NULL;
		}
		if( haxeon_native_utf8_size(pointer) < 0 ) { *valid = false; return NULL; }
		return (vdynamic *)realtime_string_from_utf8(pointer);
	}
	default: return NULL;
	}
}

static void haxeon_native_callback_invalidate( vdynamic *argument ) {
	if( argument == NULL || argument->t == NULL || argument->t->kind != HABSTRACT ) return;
	const char *name = hl_to_utf8(argument->t->abs_name);
	if( strcmp(name,"native_pointer") == 0 )
		((haxeon_native_pointer *)argument->v.ptr)->value = NULL;
	else if( strcmp(name,"realtime_bytes") == 0 ) {
		((realtime_bytes *)argument->v.ptr)->data = NULL;
		((realtime_bytes *)argument->v.ptr)->length = 0;
	}
}

static void haxeon_native_callback_zero( haxeon_native_callback *callback, void *output ) {
	if( output == NULL || callback->result_code == HAXEON_NATIVE_VOID ) return;
	if( callback->result_code == HAXEON_NATIVE_AGGREGATE ) {
		memset(output,0,(size_t)callback->result_size);
		return;
	}
	if( callback->result_code == HAXEON_NATIVE_UTF8 || callback->result_code == HAXEON_NATIVE_UTF8_NULLABLE ) {
		*(void **)output = NULL;
		return;
	}
	switch( callback->result_code ) {
	case HAXEON_NATIVE_I8: case HAXEON_NATIVE_U8: *(uint8_t *)output = 0; break;
	case HAXEON_NATIVE_I16: case HAXEON_NATIVE_U16: *(uint16_t *)output = 0; break;
	case HAXEON_NATIVE_I32: case HAXEON_NATIVE_U32: case HAXEON_NATIVE_F32: *(uint32_t *)output = 0; break;
	case HAXEON_NATIVE_I64: case HAXEON_NATIVE_U64: case HAXEON_NATIVE_F64: *(uint64_t *)output = 0; break;
	default: break;
	}
}

static void haxeon_native_callback_dispatch( ffi_cif *cif, void *output, void **values, void *user_data ) {
	(void)cif;
	haxeon_native_callback *callback = (haxeon_native_callback *)user_data;
	if( callback->closure == NULL || callback->thread != hl_thread_current() ) {
		haxeon_native_callback_set_error(callback,HAXEON_CALLBACK_ERROR_WRONG_THREAD,"Native callback invoked on a different thread");
		haxeon_native_callback_zero(callback,output);
		return;
	}
	// The native code calling back may be in a blocking call: all GC allocations and Haxe code must run outside blocking mode.
	hl_thread_info *thread = hl_get_thread();
	int blocked = thread == NULL ? 0 : thread->gc_blocking;
	for( int level = 0; level < blocked; level++ ) hl_blocking(false);
	vdynamic *arguments[HAXEON_NATIVE_MAX_ARGUMENTS];
	bool valid = true;
	for( int index = 0; index < callback->argument_count; index++ )
		arguments[index] = haxeon_native_callback_argument(callback,index,values[index],&valid);
	if( !valid ) {
		bool string_failure = false;
		for( int index = 0; index < callback->argument_count; index++ )
			if( callback->argument_codes[index] == HAXEON_NATIVE_UTF8 || callback->argument_codes[index] == HAXEON_NATIVE_UTF8_NULLABLE ) string_failure = true;
		haxeon_native_callback_set_error(callback,string_failure ? HAXEON_CALLBACK_ERROR_STRING_CONTRACT : HAXEON_CALLBACK_ERROR_POINTER_CONTRACT,
			string_failure ? "Native callback received invalid UTF-8 or NULL for a non-null string" : "Native callback received a pointer that violates its HXI contract");
		for( int index = 0; index < callback->argument_count; index++ ) haxeon_native_callback_invalidate(arguments[index]);
		haxeon_native_callback_zero(callback,output);
		goto done;
	}
	bool raised = false;
	vdynamic *result = hl_dyn_call_safe(callback->closure,arguments,callback->argument_count,&raised);
	if( callback->result_code == HAXEON_NATIVE_AGGREGATE && !raised && result != NULL ) {
		if( result->t == NULL || result->t->kind != HABSTRACT || strcmp(hl_to_utf8(result->t->abs_name),"realtime_bytes") != 0 ) {
			haxeon_native_callback_set_error(callback,HAXEON_CALLBACK_ERROR_AGGREGATE_CONTRACT,"Native callback returned a value that violates its HXI aggregate contract");
			haxeon_native_callback_zero(callback,output);
		} else {
			realtime_bytes *bytes = (realtime_bytes *)result->v.ptr;
			if( bytes == NULL || bytes->data == NULL || bytes->length != callback->result_size ) {
				haxeon_native_callback_set_error(callback,HAXEON_CALLBACK_ERROR_AGGREGATE_CONTRACT,"Native callback returned an aggregate with the wrong size");
				haxeon_native_callback_zero(callback,output);
			} else
				memcpy(output,bytes->data,(size_t)callback->result_size);
		}
	}
	if( (callback->result_code == HAXEON_NATIVE_UTF8 || callback->result_code == HAXEON_NATIVE_UTF8_NULLABLE) && !raised ) {
		free(callback->utf8_result);
		callback->utf8_result = NULL;
		if( result == NULL ) {
			if( callback->result_code == HAXEON_NATIVE_UTF8 )
				haxeon_native_callback_set_error(callback,HAXEON_CALLBACK_ERROR_STRING_CONTRACT,"Native callback returned NULL for a non-null UTF-8 result");
		} else if( !realtime_is_string(result) )
			haxeon_native_callback_set_error(callback,HAXEON_CALLBACK_ERROR_STRING_CONTRACT,"Native callback returned a non-string UTF-8 result");
		else {
			const char *converted = realtime_string_utf8((vstring *)result);
			int length = haxeon_native_utf8_size(converted);
			if( length < 0 )
				haxeon_native_callback_set_error(callback,HAXEON_CALLBACK_ERROR_STRING_CONTRACT,"Native callback returned invalid UTF-8");
			else {
				callback->utf8_result = haxeon_native_string((const vbyte *)converted,length);
				if( callback->utf8_result == NULL )
					haxeon_native_callback_set_error(callback,HAXEON_CALLBACK_ERROR_STRING_CONTRACT,"Could not retain native callback UTF-8 result");
				else
					*(char **)output = callback->utf8_result;
			}
		}
	}
	for( int index = 0; index < callback->argument_count; index++ ) haxeon_native_callback_invalidate(arguments[index]);
	if( raised ) {
		const char *message = result == NULL ? "Haxe callback raised an exception" : hl_to_utf8(hl_to_string(result));
		haxeon_native_callback_set_error(callback,HAXEON_CALLBACK_ERROR_EXCEPTION,message);
	}
	if( callback->result_code == HAXEON_NATIVE_VOID ) goto done;
	if( raised || result == NULL ) { haxeon_native_callback_zero(callback,output); goto done; }
	if( callback->result_code == HAXEON_NATIVE_AGGREGATE || callback->result_code == HAXEON_NATIVE_UTF8
		|| callback->result_code == HAXEON_NATIVE_UTF8_NULLABLE ) goto done;
	switch( callback->result_code ) {
	case HAXEON_NATIVE_I8: *(int8_t *)output = (int8_t)result->v.i; break;
	case HAXEON_NATIVE_U8: *(uint8_t *)output = (uint8_t)result->v.i; break;
	case HAXEON_NATIVE_I16: *(int16_t *)output = (int16_t)result->v.i; break;
	case HAXEON_NATIVE_U16: *(uint16_t *)output = (uint16_t)result->v.i; break;
	case HAXEON_NATIVE_I32: case HAXEON_NATIVE_U32: *(int32_t *)output = result->v.i; break;
	case HAXEON_NATIVE_I64: case HAXEON_NATIVE_U64: *(int64_t *)output = result->v.i64; break;
	case HAXEON_NATIVE_F32: *(float *)output = (float)result->v.d; break;
	case HAXEON_NATIVE_F64: *(double *)output = result->v.d; break;
	default: haxeon_native_callback_zero(callback,output); break;
	}
done:
	for( int level = 0; level < blocked; level++ ) hl_blocking(true);
}

static char *haxeon_native_library_path( const char *name ) {
	if( strchr(name,'/') != NULL || strchr(name,'\\') != NULL || strchr(name,'.') != NULL )
		return haxeon_native_string((const vbyte *)name,(int)strlen(name));
#ifdef _WIN32
	const char *prefix = "", *suffix = ".dll";
#elif defined(__APPLE__)
	const char *prefix = "lib", *suffix = ".dylib";
#else
	const char *prefix = "lib", *suffix = ".so";
#endif
	size_t prefix_length = strlen(prefix), name_length = strlen(name), suffix_length = strlen(suffix);
	char *path = (char *)malloc(prefix_length + name_length + suffix_length + 1);
	if( path == NULL ) return NULL;
	memcpy(path,prefix,prefix_length);
	memcpy(path + prefix_length,name,name_length);
	memcpy(path + prefix_length + name_length,suffix,suffix_length + 1);
	return path;
}

void *haxeon_native_loaded_symbol( const char *library_name, const char *symbol ) {
	char *path = haxeon_native_library_path(library_name);
	if( path == NULL ) return NULL;
	void *found = NULL;
#ifdef _WIN32
	int wide_length = MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,path,-1,NULL,0);
	wchar_t *wide = wide_length > 0 ? (wchar_t *)malloc((size_t)wide_length * sizeof(wchar_t)) : NULL;
	if( wide != NULL ) {
		MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,path,-1,wide,wide_length);
		for( int index = 0; wide[index] != 0; index++ )
			if( wide[index] == L'/' ) wide[index] = L'\\';
		/* No reference is taken: the loader that opened the library keeps it. */
		HMODULE module = GetModuleHandleW(wide);
		if( module != NULL ) found = (void *)GetProcAddress(module,symbol);
		free(wide);
	}
#else
	void *handle = dlopen(path,RTLD_NOW | RTLD_LOCAL | RTLD_NOLOAD);
	if( handle != NULL ) {
		found = haxeon_native_dlsym(handle,symbol,NULL);
		/* Drops only this lookup's reference: the loader that opened the library keeps it. */
		dlclose(handle);
	}
#endif
	free(path);
	return found;
}

HL_PRIM haxeon_native_library *HL_NAME(native_open)( vbyte *path_bytes, int path_length ) {
	char *name = haxeon_native_string(path_bytes,path_length);
	if( name == NULL ) {
		haxeon_native_set_error("Invalid or out-of-memory library path");
		return NULL;
	}
	char *path = haxeon_native_library_path(name);
	free(name);
	if( path == NULL ) {
		haxeon_native_set_error("Could not resolve native library name");
		return NULL;
	}
	void *handle = NULL;
#ifdef _WIN32
	int wide_length = MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,path,-1,NULL,0);
	if( wide_length > 0 ) {
		wchar_t *wide = (wchar_t *)malloc((size_t)wide_length * sizeof(wchar_t));
		if( wide != NULL ) {
			MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,path,-1,wide,wide_length);
			for( int index = 0; wide[index] != 0; index++ )
				if( wide[index] == L'/' ) wide[index] = L'\\';
			DWORD flags = 0;
			/* Native packages commonly place a thunk and its CMake-built
			   dependency side by side. For an absolute path, search the loaded
			   module's directory first so dependent HDLLs resolve beside it. */
			if ((path[0] != 0 && path[1] == ':') || (path[0] == '\\' && path[1] == '\\'))
				flags = LOAD_WITH_ALTERED_SEARCH_PATH;
			handle = (void *)LoadLibraryExW(wide,NULL,flags);
			free(wide);
		}
	}
	if( handle == NULL ) haxeon_native_set_windows_load_error(path);
#else
	dlerror();
	handle = dlopen(path,RTLD_NOW | RTLD_LOCAL);
	if( handle == NULL ) haxeon_native_set_error(dlerror());
#endif
	free(path);
	if( handle == NULL ) return NULL;
	haxeon_native_control *control = (haxeon_native_control *)malloc(sizeof(haxeon_native_control));
	if( control == NULL ) {
		haxeon_native_unload(handle);
		haxeon_native_set_error("Could not allocate native library control");
		return NULL;
	}
	control->handle = handle;
	atomic_init(&control->references, 1);
	haxeon_native_library *library = (haxeon_native_library *)hl_gc_alloc_finalizer(sizeof(haxeon_native_library));
	library->finalize = haxeon_native_library_finalize;
	library->control = control;
	haxeon_native_error[0] = 0;
	return library;
}
DEFINE_PRIM(_ABSTRACT(native_library),native_open,_BYTES _I32);

HL_PRIM bool HL_NAME(native_close)( haxeon_native_library *library ) {
	if( library == NULL || library->control == NULL ) return false;
	haxeon_native_release_control(library->control);
	library->control = NULL;
	return true;
}
DEFINE_PRIM(_BOOL,native_close,_ABSTRACT(native_library));

HL_PRIM haxeon_native_function *HL_NAME(native_resolve)( haxeon_native_library *library, vbyte *symbol_bytes, int symbol_length,
	vbyte *argument_codes, int argument_count, int result_type ) {
	if( library == NULL || library->control == NULL || library->control->handle == NULL ) {
		haxeon_native_set_error("Native library is closed");
		return NULL;
	}
	if( argument_count < 0 || argument_count > HAXEON_NATIVE_MAX_ARGUMENTS || (argument_count > 0 && argument_codes == NULL) ) {
		haxeon_native_set_error("Invalid native call argument signature");
		return NULL;
	}
	char *symbol_name = haxeon_native_string(symbol_bytes,symbol_length);
	if( symbol_name == NULL ) {
		haxeon_native_set_error("Invalid or out-of-memory symbol name");
		return NULL;
	}
	void *symbol = NULL;
#ifdef _WIN32
	symbol = (void *)GetProcAddress((HMODULE)library->control->handle,symbol_name);
	if( symbol == NULL ) haxeon_native_set_error("GetProcAddress failed");
#else
	const char *loader_error = NULL;
	symbol = haxeon_native_dlsym(library->control->handle,symbol_name,&loader_error);
	if( loader_error != NULL ) {
		haxeon_native_set_error(loader_error);
		symbol = NULL;
	}
#endif
	free(symbol_name);
	if( symbol == NULL ) return NULL;
	haxeon_native_function *function = (haxeon_native_function *)hl_gc_alloc_finalizer(sizeof(haxeon_native_function));
	memset(function,0,sizeof(*function));
	function->finalize = haxeon_native_function_finalize;
	function->symbol = symbol;
	function->argument_count = argument_count;
	function->result_type = result_type;
	for( int index = 0; index < argument_count; index++ ) {
		function->argument_types[index] = haxeon_native_ffi_type(argument_codes[index],false);
		if( function->argument_types[index] == NULL ) {
			haxeon_native_set_error("Unsupported native call argument type");
			function->symbol = NULL;
			return NULL;
		}
	}
	ffi_type *ffi_result = haxeon_native_ffi_type(result_type,true);
	if( ffi_result == NULL || ffi_prep_cif(&function->cif,FFI_DEFAULT_ABI,(unsigned int)argument_count,ffi_result,function->argument_types) != FFI_OK ) {
		haxeon_native_set_error("Could not prepare native call signature");
		function->symbol = NULL;
		return NULL;
	}
	function->control = library->control;
	atomic_fetch_add_explicit(&function->control->references, 1, memory_order_relaxed);
	haxeon_native_error[0] = 0;
	return function;
}
DEFINE_PRIM(_ABSTRACT(native_function),native_resolve,_ABSTRACT(native_library) _BYTES _I32 _BYTES _I32 _I32);

HL_PRIM int HL_NAME(native_call)( haxeon_native_function *function, vbyte *arguments, int argument_length, vbyte *output, int output_length ) {
	if( function == NULL || function->symbol == NULL || function->control == NULL ) {
		haxeon_native_set_error("Invalid native call function");
		return -1;
	}
	if( argument_length != function->argument_count * HAXEON_NATIVE_SLOT_SIZE || (argument_length > 0 && arguments == NULL) ) {
		haxeon_native_set_error("Native argument buffer has the wrong size");
		return -2;
	}
	if( function->result_type != HAXEON_NATIVE_VOID && (output == NULL || output_length < HAXEON_NATIVE_SLOT_SIZE) ) {
		haxeon_native_set_error("Native result buffer is too small");
		return -3;
	}
	void *values[HAXEON_NATIVE_MAX_ARGUMENTS];
	for( int index = 0; index < function->argument_count; index++ )
		values[index] = arguments + index * HAXEON_NATIVE_SLOT_SIZE;
	union { uint64_t integer; double floating; void *pointer; } result;
	memset(&result,0,sizeof(result));
	hl_gc_pin(arguments);
	hl_gc_pin(output);
	haxeon_native_ffi_call(&function->cif,FFI_FN(function->symbol),function->result_type == HAXEON_NATIVE_VOID ? NULL : &result,values);
	hl_gc_unpin(output);
	hl_gc_unpin(arguments);
	if( function->result_type != HAXEON_NATIVE_VOID ) memcpy(output,&result,HAXEON_NATIVE_SLOT_SIZE);
	haxeon_native_error[0] = 0;
	return 0;
}
DEFINE_PRIM(_I32,native_call,_ABSTRACT(native_function) _BYTES _I32 _BYTES _I32);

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

static haxeon_native_cached_call *haxeon_native_call_cache;
/* Guards the cache list: native calls run on any thread. Never held across a call that can throw. */
static atomic_flag haxeon_native_call_cache_lock = ATOMIC_FLAG_INIT;

static void haxeon_native_call_cache_acquire( void ) {
	while( atomic_flag_test_and_set_explicit(&haxeon_native_call_cache_lock,memory_order_acquire) ) {}
}

static void haxeon_native_call_cache_release( void ) {
	atomic_flag_clear_explicit(&haxeon_native_call_cache_lock,memory_order_release);
}

static haxeon_native_cached_call *haxeon_native_call_cache_find( const char *library_name, const char *symbol, const char *signature ) {
	haxeon_native_call_cache_acquire();
	haxeon_native_cached_call *found = NULL;
	for( haxeon_native_cached_call *entry = haxeon_native_call_cache; entry != NULL; entry = entry->next )
		if( strcmp(entry->library,library_name) == 0 && strcmp(entry->symbol,symbol) == 0 && strcmp(entry->signature,signature) == 0 ) {
			found = entry;
			break;
		}
	haxeon_native_call_cache_release();
	return found;
}


static bool haxeon_native_calling_convention( const char *name, ffi_abi *abi ) {
	if( name == NULL || strcmp(name,"cdecl") == 0 ) { *abi = FFI_DEFAULT_ABI; return true; }
	if( strcmp(name,"system") == 0 ) {
#if defined(_WIN32) && (defined(__i386__) || defined(_M_IX86))
		*abi = FFI_STDCALL;
#else
		*abi = FFI_DEFAULT_ABI;
#endif
		return true;
	}
	if( strcmp(name,"stdcall") == 0 ) {
#if defined(_WIN32) && (defined(__i386__) || defined(_M_IX86))
		*abi = FFI_STDCALL;
#elif defined(_WIN32)
		*abi = FFI_DEFAULT_ABI;
#else
		return false;
#endif
		return true;
	}
	return false;
}

static bool haxeon_native_parse_ffi_type( const char **cursor, unsigned char *code, ffi_type **type, int *size, int *align ) {
	if( **cursor != '{' ) {
		char *end;
		long value = strtol(*cursor,&end,10);
		if( end == *cursor || value < HAXEON_NATIVE_VOID || value > HAXEON_NATIVE_UTF8_NULLABLE || value == HAXEON_NATIVE_AGGREGATE ) return false;
		*cursor = end;
		*code = (unsigned char)value;
		*type = haxeon_native_ffi_type((int)value,true);
		*size = value == HAXEON_NATIVE_VOID ? 0 : (int)(*type)->size;
		*align = value == HAXEON_NATIVE_VOID ? 1 : (int)(*type)->alignment;
		return *type != NULL;
	}
	(*cursor)++;
	char *end;
	long declared_size = strtol(*cursor,&end,10);
	if( end == *cursor || *end != ';' || declared_size <= 0 || declared_size > 0x7FFFFFFF ) return false;
	*cursor = end + 1;
	long declared_align = strtol(*cursor,&end,10);
	if( end == *cursor || *end != ';' || declared_align <= 0 || declared_align > 0x7FFFFFFF ) return false;
	*cursor = end + 1;
	ffi_type **elements = NULL;
	int count = 0;
	while( **cursor != '}' ) {
		ffi_type *element;
		unsigned char element_code;
		int element_size, element_align;
		if( !haxeon_native_parse_ffi_type(cursor,&element_code,&element,&element_size,&element_align) || element_code == HAXEON_NATIVE_VOID ) { free(elements); return false; }
		ffi_type **grown = (ffi_type **)realloc(elements,(size_t)(count + 2) * sizeof(ffi_type *));
		if( grown == NULL ) { free(elements); return false; }
		elements = grown;
		elements[count++] = element;
		if( **cursor == ',' ) (*cursor)++;
		else if( **cursor != '}' ) { free(elements); return false; }
	}
	(*cursor)++;
	if( count == 0 ) { free(elements); return false; }
	elements[count] = NULL;
	ffi_type *aggregate = (ffi_type *)calloc(1,sizeof(ffi_type));
	if( aggregate == NULL ) { free(elements); return false; }
	aggregate->type = FFI_TYPE_STRUCT;
	aggregate->elements = elements;
	*code = HAXEON_NATIVE_AGGREGATE;
	*type = aggregate;
	*size = (int)declared_size;
	*align = (int)declared_align;
	return true;
}

static bool haxeon_native_parse_signature( const char *signature, unsigned char *arguments, ffi_type **argument_types, int *argument_sizes,
	int *argument_aligns, int *argument_count, int *result, ffi_type **result_type, int *result_size, int *result_align, ffi_abi *abi ) {
	const char *cursor = signature;
	int count = 0;
	while( *cursor != '>' ) {
		if( *cursor == 0 || count == HAXEON_NATIVE_MAX_ARGUMENTS ) return false;
		ffi_type *parsed_type;
		int parsed_size, parsed_align;
		if( !haxeon_native_parse_ffi_type(&cursor,&arguments[count],&parsed_type,&parsed_size,&parsed_align) || arguments[count] == HAXEON_NATIVE_VOID ) return false;
		if( argument_types != NULL ) argument_types[count] = parsed_type;
		if( argument_sizes != NULL ) argument_sizes[count] = parsed_size;
		if( argument_aligns != NULL ) argument_aligns[count] = parsed_align;
		count++;
		if( *cursor == ',' ) cursor++;
		else if( *cursor != '>' ) return false;
	}
	cursor++;
	unsigned char result_code;
	ffi_type *parsed_result;
	int parsed_result_size, parsed_result_align;
	if( !haxeon_native_parse_ffi_type(&cursor,&result_code,&parsed_result,&parsed_result_size,&parsed_result_align) ) return false;
	const char *convention = NULL;
	if( *cursor == '@' ) convention = cursor + 1;
	else if( *cursor != 0 ) return false;
	if( !haxeon_native_calling_convention(convention,abi) ) return false;
	*argument_count = count;
	*result = result_code;
	if( result_type != NULL ) *result_type = parsed_result;
	if( result_size != NULL ) *result_size = parsed_result_size;
	if( result_align != NULL ) *result_align = parsed_result_align;
	return true;
}

static bool haxeon_native_parse_callback_metadata( realtime_bytes *bytes, int count, int *values ) {
	if( bytes == NULL ) return count == 0;
	char *text = haxeon_native_string(bytes->data,bytes->length), *cursor = text;
	if( text == NULL ) return false;
	for( int index = 0; index < count; index++ ) {
		char *end;
		long value = strtol(cursor,&end,10);
		if( end == cursor || value < 0 || value > 0x7FFFFFFF || (index + 1 < count && *end != ',') || (index + 1 == count && *end != 0) ) {
			free(text);
			return false;
		}
		values[index] = (int)value;
		cursor = *end == ',' ? end + 1 : end;
	}
	free(text);
	return count > 0 || bytes->length == 0;
}

HL_PRIM haxeon_native_callback *HL_NAME(native_callback_create)( realtime_bytes *signature_bytes, realtime_bytes *pointer_sizes,
	realtime_bytes *pointer_nullable, vdynamic *value ) {
	if( signature_bytes == NULL || value == NULL || value->t == NULL || value->t->kind != HFUN ) {
		hl_error("Native callback requires a valid signature and function");
	}
	haxeon_native_callback *callback = haxeon_native_callback_prepare(signature_bytes,pointer_sizes,pointer_nullable);
	callback->closure_memory = ffi_closure_alloc(sizeof(ffi_closure),&callback->code);
	if( callback->closure_memory == NULL || callback->code == NULL ) hl_error("Could not allocate executable native callback memory");
	hl_gc_store_ref(&callback->closure,value,value->t);
	callback->thread = hl_thread_current();
	hl_add_root(&callback->closure);
	if( ffi_prep_closure_loc(callback->closure_memory,&callback->cif,haxeon_native_callback_dispatch,callback,callback->code) != FFI_OK ) {
		haxeon_native_callback_release(callback);
		hl_error("Could not prepare executable native callback");
	}
	return callback;
}
DEFINE_PRIM(_ABSTRACT(native_callback),native_callback_create,_ABSTRACT(realtime_bytes) _ABSTRACT(realtime_bytes) _ABSTRACT(realtime_bytes) _DYN);

HL_PRIM haxeon_native_callback *HL_NAME(native_callback_from_pointer)( realtime_bytes *signature_bytes, realtime_bytes *pointer_sizes,
	realtime_bytes *pointer_nullable, haxeon_native_pointer *pointer ) {
	if( pointer == NULL || pointer->value == NULL ) hl_error("Native callback pointer is NULL or closed");
	haxeon_native_callback *callback = haxeon_native_callback_prepare(signature_bytes,pointer_sizes,pointer_nullable);
	callback->code = pointer->value;
	callback->control = pointer->control;
	if( callback->control != NULL ) atomic_fetch_add_explicit(&callback->control->references, 1, memory_order_relaxed);
	return callback;
}
DEFINE_PRIM(_ABSTRACT(native_callback),native_callback_from_pointer,_ABSTRACT(realtime_bytes) _ABSTRACT(realtime_bytes) _ABSTRACT(realtime_bytes) _ABSTRACT(native_pointer));

HL_PRIM bool HL_NAME(native_callback_close)( haxeon_native_callback *callback ) {
	if( callback == NULL || callback->code == NULL ) return false;
	haxeon_native_callback_release(callback);
	return true;
}
DEFINE_PRIM(_BOOL,native_callback_close,_ABSTRACT(native_callback));

/*
 * Callback entry functions (ADR 0017, decision 5). A generated Haxe entry function is what native code calls: its code
 * pointer follows the C convention for the arguments it takes, and `user_data` carries its closure's id.
 */

/* The code pointer of the static function `f`, which native code calls as a C function. */
HL_PRIM vbyte *HL_NAME(nativeFunctionPointer)( vclosure *f ) {
	if( f == NULL || f->hasValue ) hl_error("A native entry must be a static function");
	return (vbyte *)f->fun;
}
DEFINE_PRIM(_BYTES,nativeFunctionPointer,_DYN);

/* `value` as a pointer-sized word, as `user_data` carries an id. */
HL_PRIM vbyte *HL_NAME(wordPointer)( int value ) {
	return (vbyte *)(intptr_t)value;
}
DEFINE_PRIM(_BYTES,wordPointer,_I32);

/* The id a `user_data` word carries. */
HL_PRIM int HL_NAME(pointerWord)( vbyte *pointer ) {
	return (int)(intptr_t)pointer;
}
DEFINE_PRIM(_I32,pointerWord,_BYTES);

/* The calling thread, as a callback entry compares it with the thread that registered the closure. */
HL_PRIM vbyte *HL_NAME(callbackThread)() {
	return (vbyte *)hl_get_thread();
}
DEFINE_PRIM(_BYTES,callbackThread,_NO_ARG);

/*
 * Enters a callback on `owner`'s thread: leaves the blocking mode a native call on it is in, and answers how many levels
 * it left, which `callbackLeave` restores; -1, leaving nothing, on any other thread.
 */
HL_PRIM int HL_NAME(callbackEnter)( vbyte *owner ) {
	hl_thread_info *thread = hl_get_thread();
	if( thread == NULL || (vbyte *)thread != owner ) return -1;
	int blocked = thread->gc_blocking;
	for( int level = 0; level < blocked; level++ ) hl_blocking(false);
	return blocked;
}
DEFINE_PRIM(_I32,callbackEnter,_BYTES);

/* Restores the blocking levels `callbackEnter` left. */
HL_PRIM void HL_NAME(callbackLeave)( int levels ) {
	for( int level = 0; level < levels; level++ ) hl_blocking(true);
}
DEFINE_PRIM(_VOID,callbackLeave,_I32);

HL_PRIM int HL_NAME(native_callback_error_kind)( haxeon_native_callback *callback ) {
	if( callback == NULL ) return HAXEON_CALLBACK_ERROR_NONE;
	while( atomic_flag_test_and_set_explicit(&callback->error_lock,memory_order_acquire) ) {}
	int result = callback->error_kind;
	atomic_flag_clear_explicit(&callback->error_lock,memory_order_release);
	return result;
}
DEFINE_PRIM(_I32,native_callback_error_kind,_ABSTRACT(native_callback));

HL_PRIM realtime_bytes *HL_NAME(native_callback_take_error)( haxeon_native_callback *callback ) {
	if( callback == NULL ) return NULL;
	char copy[sizeof(callback->error)];
	int length = 0;
	while( atomic_flag_test_and_set_explicit(&callback->error_lock,memory_order_acquire) ) {}
	if( callback->error_kind == HAXEON_CALLBACK_ERROR_NONE ) {
		atomic_flag_clear_explicit(&callback->error_lock,memory_order_release);
		return NULL;
	}
	length = (int)strlen(callback->error);
	if( length > 0 ) memcpy(copy,callback->error,(size_t)length);
	callback->error_kind = HAXEON_CALLBACK_ERROR_NONE;
	callback->error[0] = 0;
	atomic_flag_clear_explicit(&callback->error_lock,memory_order_release);
	realtime_bytes *result = realtime_bytes_make(length);
	if( length > 0 ) memcpy(result->data,copy,(size_t)length);
	return result;
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_callback_take_error,_ABSTRACT(native_callback));

static haxeon_native_cached_call *haxeon_native_cached_resolve( const char *library_name, const char *symbol, const char *signature ) {
	haxeon_native_cached_call *cached = haxeon_native_call_cache_find(library_name,symbol,signature);
	if( cached != NULL ) return cached;
	// Resolved outside the lock, since resolving can throw; another thread may resolve the same call meanwhile.
	haxeon_native_cached_call *entry = (haxeon_native_cached_call *)calloc(1,sizeof(haxeon_native_cached_call));
	if( entry == NULL ) hl_error("Could not allocate ordinary C call cache entry");
	ffi_abi call_abi;
	if( !haxeon_native_parse_signature(signature,entry->argument_codes,entry->argument_types,entry->argument_sizes,entry->argument_aligns,
		&entry->argument_count,&entry->result_code,&entry->result_type,&entry->result_size,&entry->result_align,&call_abi) )
		hl_error("Invalid ordinary C call signature");
	haxeon_native_library *library = HL_NAME(native_open)((vbyte *)library_name,(int)strlen(library_name));
	if( library == NULL ) hl_error("Could not open ordinary C library: %s",hl_to_utf16(haxeon_native_error));
	entry->function = HL_NAME(native_resolve)(library,(vbyte *)symbol,(int)strlen(symbol),entry->argument_codes,entry->argument_count,entry->result_code);
	HL_NAME(native_close)(library);
	if( entry->function == NULL ) hl_error("Could not resolve ordinary C symbol: %s",hl_to_utf16(haxeon_native_error));
	for( int index = 0; index < entry->argument_count; index++ ) entry->function->argument_types[index] = entry->argument_types[index];
	if( ffi_prep_cif(&entry->function->cif,call_abi,(unsigned int)entry->argument_count,entry->result_type,entry->function->argument_types) != FFI_OK )
		hl_error("Could not prepare ordinary C calling convention");
	for( int index = 0; index < entry->argument_count; index++ )
		if( entry->argument_codes[index] == HAXEON_NATIVE_AGGREGATE
			&& ((int)entry->argument_types[index]->size != entry->argument_sizes[index]
				|| (int)entry->argument_types[index]->alignment != entry->argument_aligns[index]) )
			hl_error("Ordinary C aggregate argument layout does not match the platform ABI");
	if( entry->result_code == HAXEON_NATIVE_AGGREGATE
		&& ((int)entry->result_type->size != entry->result_size || (int)entry->result_type->alignment != entry->result_align) )
		hl_error("Ordinary C aggregate result layout does not match the platform ABI");
	entry->library = haxeon_native_string((const vbyte *)library_name,(int)strlen(library_name));
	entry->symbol = haxeon_native_string((const vbyte *)symbol,(int)strlen(symbol));
	entry->signature = haxeon_native_string((const vbyte *)signature,(int)strlen(signature));
	if( entry->library == NULL || entry->symbol == NULL || entry->signature == NULL ) hl_error("Could not retain ordinary C call descriptor");
	// Rooted before it is published, so no collection can free the function another thread finds.
	hl_add_root(&entry->function);
	haxeon_native_call_cache_acquire();
	for( haxeon_native_cached_call *other = haxeon_native_call_cache; other != NULL; other = other->next )
		if( strcmp(other->library,library_name) == 0 && strcmp(other->symbol,symbol) == 0 && strcmp(other->signature,signature) == 0 ) {
			// Another thread published the same call first: keep its entry and drop this one.
			haxeon_native_call_cache_release();
			hl_remove_root(&entry->function);
			free(entry->library);
			free(entry->symbol);
			free(entry->signature);
			free(entry);
			return other;
		}
	entry->next = haxeon_native_call_cache;
	haxeon_native_call_cache = entry;
	haxeon_native_call_cache_release();
	return entry;
}

static haxeon_native_pointer *haxeon_native_pointer_wrap_owned( void *value, haxeon_native_cached_call *entry, const char *release_name ) {
	if( value == NULL || entry == NULL || release_name == NULL || release_name[0] == 0 )
		hl_error("Owned ordinary C pointer has an invalid slot or release descriptor");
	void (*release)(void *);
#ifdef _WIN32
	release = (void (*)(void *))GetProcAddress((HMODULE)entry->function->control->handle,release_name);
#else
	release = (void (*)(void *))haxeon_native_dlsym(entry->function->control->handle,release_name,NULL);
#endif
	if( release == NULL ) hl_error("Could not resolve ordinary C pointer release symbol");
	haxeon_native_pointer *pointer = (haxeon_native_pointer *)hl_gc_alloc_finalizer(sizeof(haxeon_native_pointer));
	memset(pointer,0,sizeof(*pointer));
	pointer->finalize = haxeon_native_pointer_finalize;
	pointer->value = value;
	pointer->release = release;
	pointer->control = entry->function->control;
	atomic_fetch_add_explicit(&pointer->control->references, 1, memory_order_relaxed);
	return pointer;
}

HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_owned_from_slot)( realtime_bytes *bytes, int offset, vstring *library, vstring *symbol,
	vstring *signature, vstring *release, bool nullable ) {
	if( bytes == NULL || library == NULL || symbol == NULL || signature == NULL || release == NULL )
		hl_error("Owned ordinary C pointer slot has an invalid descriptor");
	realtime_bytes_bounds(bytes,offset,sizeof(void *));
	void *value;
	memcpy(&value,bytes->data + offset,sizeof(value));
	if( value == NULL ) {
		if( nullable ) return NULL;
		hl_error("Non-null ordinary C output pointer returned NULL");
	}
	const char *converted = realtime_string_utf8(library);
	char *library_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = realtime_string_utf8(symbol);
	char *symbol_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = realtime_string_utf8(signature);
	char *signature_text = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = realtime_string_utf8(release);
	char *release_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	if( library_name == NULL || symbol_name == NULL || signature_text == NULL || release_name == NULL )
		hl_error("Could not retain ordinary C output pointer descriptor");
	haxeon_native_cached_call *entry = haxeon_native_cached_resolve(library_name,symbol_name,signature_text);
	free(library_name);
	free(symbol_name);
	free(signature_text);
	haxeon_native_pointer *pointer = haxeon_native_pointer_wrap_owned(value,entry,release_name);
	free(release_name);
	return pointer;
}
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_owned_from_slot,_ABSTRACT(realtime_bytes) _I32 _STRING _STRING _STRING _STRING _BOOL);

static vdynamic *haxeon_native_invoke_prepared( unsigned char *argument_codes, int *argument_sizes, int argument_count, int result_code,
	int result_size, ffi_cif *cif, void *symbol, vdynamic **arguments, int dynamic_argument_count, void *synthetic_this, bool synthetic_first,
	realtime_bytes **aggregate_output ) {
	if( argument_count != dynamic_argument_count + (synthetic_first ? 1 : 0) ) hl_error("Native argument count does not match its signature");
	unsigned char slots[HAXEON_NATIVE_MAX_ARGUMENTS * HAXEON_NATIVE_SLOT_SIZE];
	void *values[HAXEON_NATIVE_MAX_ARGUMENTS];
	void *pinned[HAXEON_NATIVE_MAX_ARGUMENTS + 1];
	int pinned_count = 0;
	memset(slots,0,sizeof(slots));
	for( int index = 0; index < argument_count; index++ ) {
		if( synthetic_first && index == 0 ) {
			memcpy(slots,&synthetic_this,sizeof(synthetic_this));
			values[index] = slots;
			continue;
		}
		vdynamic *value = arguments[index - (synthetic_first ? 1 : 0)];
		if( value == NULL || value->t == NULL ) {
			if( argument_codes[index] == HAXEON_NATIVE_POINTER || argument_codes[index] == HAXEON_NATIVE_UTF8_NULLABLE ) {
				values[index] = slots + index * HAXEON_NATIVE_SLOT_SIZE;
				continue;
			}
			hl_error("Null ordinary C scalar argument");
		}
		switch( argument_codes[index] ) {
		case HAXEON_NATIVE_I8: case HAXEON_NATIVE_U8: case HAXEON_NATIVE_I16: case HAXEON_NATIVE_U16:
		case HAXEON_NATIVE_I32: case HAXEON_NATIVE_U32: memcpy(slots + index * HAXEON_NATIVE_SLOT_SIZE,&value->v.i,sizeof(int)); break;
		case HAXEON_NATIVE_I64: case HAXEON_NATIVE_U64: memcpy(slots + index * HAXEON_NATIVE_SLOT_SIZE,&value->v.i64,sizeof(int64_t)); break;
		case HAXEON_NATIVE_F32: { float converted = (float)value->v.d; memcpy(slots + index * HAXEON_NATIVE_SLOT_SIZE,&converted,sizeof(float)); break; }
		case HAXEON_NATIVE_F64: memcpy(slots + index * HAXEON_NATIVE_SLOT_SIZE,&value->v.d,sizeof(double)); break;
		case HAXEON_NATIVE_POINTER: {
			/* HashLink's ToDyn keeps the abstract type when boxing a typed null. */
			void *pointer;
			if( value->t->kind != HABSTRACT )
				pointer = value->v.bytes;
			else {
				const char *abstract_name = hl_to_utf8(value->t->abs_name);
				if( strcmp(abstract_name,"native_pointer") == 0 ) {
					haxeon_native_pointer *native_pointer = (haxeon_native_pointer *)value->v.ptr;
					if( native_pointer == NULL )
						pointer = NULL;
					else {
						if( native_pointer->value == NULL ) hl_error("Closed native pointer argument");
						pointer = native_pointer->value;
					}
				} else if( strcmp(abstract_name,"native_callback") == 0 ) {
					haxeon_native_callback *callback = (haxeon_native_callback *)value->v.ptr;
					if( callback == NULL )
						pointer = NULL;
					else {
						if( callback->code == NULL ) hl_error("Closed native callback argument");
						pointer = callback->code;
					}
				} else if( strcmp(abstract_name,"realtime_bytes") == 0 ) {
					realtime_bytes *bytes = (realtime_bytes *)value->v.ptr;
					pointer = bytes == NULL ? NULL : bytes->data;
				}
				else
					hl_error("Unsupported abstract ordinary C pointer argument");
			}
			memcpy(slots + index * HAXEON_NATIVE_SLOT_SIZE,&pointer,sizeof(void *));
			if( pointer != NULL ) pinned[pinned_count++] = pointer;
			break;
		}
		case HAXEON_NATIVE_AGGREGATE: {
			if( value->t->kind != HABSTRACT || strcmp(hl_to_utf8(value->t->abs_name),"realtime_bytes") != 0 )
				hl_error("Ordinary C aggregate argument requires a struct value");
			realtime_bytes *bytes = (realtime_bytes *)value->v.ptr;
			if( bytes == NULL || bytes->length != argument_sizes[index] )
				hl_error("Ordinary C aggregate argument has the wrong size");
			values[index] = bytes->data;
			if( bytes->data != NULL ) pinned[pinned_count++] = bytes->data;
			continue;
		}
		case HAXEON_NATIVE_UTF8: case HAXEON_NATIVE_UTF8_NULLABLE: {
			if( !realtime_is_string(value) ) hl_error("Ordinary C UTF-8 argument requires a String");
			const char *converted = realtime_string_utf8((vstring *)value);
			if( haxeon_native_utf8_size(converted) < 0 ) hl_error("Ordinary C UTF-8 argument is invalid");
			memcpy(slots + index * HAXEON_NATIVE_SLOT_SIZE,&converted,sizeof(converted));
			if( converted != NULL ) pinned[pinned_count++] = (void *)converted;
			break;
		}
		default: hl_error("Unsupported ordinary C argument type");
		}
		values[index] = slots + index * HAXEON_NATIVE_SLOT_SIZE;
	}
	unsigned char output[HAXEON_NATIVE_SLOT_SIZE] = {0};
	if( result_code == HAXEON_NATIVE_AGGREGATE ) {
		if( aggregate_output == NULL ) hl_error("Aggregate ordinary C result requires a typed destination");
		realtime_bytes *bytes = realtime_bytes_make(result_size);
		if( bytes->data != NULL ) pinned[pinned_count++] = bytes->data;
		for( int i = 0; i < pinned_count; i++ ) hl_gc_pin(pinned[i]);
		haxeon_native_ffi_call(cif,FFI_FN(symbol),bytes->data,values);
		for( int i = pinned_count - 1; i >= 0; i-- ) hl_gc_unpin(pinned[i]);
		*aggregate_output = bytes;
		return NULL;
	}
	for( int i = 0; i < pinned_count; i++ ) hl_gc_pin(pinned[i]);
	haxeon_native_ffi_call(cif,FFI_FN(symbol),result_code == HAXEON_NATIVE_VOID ? NULL : output,values);
	for( int i = pinned_count - 1; i >= 0; i-- ) hl_gc_unpin(pinned[i]);
	if( result_code == HAXEON_NATIVE_VOID ) return NULL;
	vdynamic *result;
	switch( result_code ) {
	case HAXEON_NATIVE_I8: case HAXEON_NATIVE_U8: case HAXEON_NATIVE_I16: case HAXEON_NATIVE_U16:
	case HAXEON_NATIVE_I32: case HAXEON_NATIVE_U32:
		result = hl_alloc_dynamic(&hlt_i32);
		switch( result_code ) {
		case HAXEON_NATIVE_I8: { int8_t value; memcpy(&value,output,sizeof(value)); result->v.i = value; break; }
		case HAXEON_NATIVE_U8: { uint8_t value; memcpy(&value,output,sizeof(value)); result->v.i = value; break; }
		case HAXEON_NATIVE_I16: { int16_t value; memcpy(&value,output,sizeof(value)); result->v.i = value; break; }
		case HAXEON_NATIVE_U16: { uint16_t value; memcpy(&value,output,sizeof(value)); result->v.i = value; break; }
		default: memcpy(&result->v.i,output,sizeof(int)); break;
		}
		return result;
	case HAXEON_NATIVE_F32: { float value; memcpy(&value,output,sizeof(float)); result = hl_alloc_dynamic(&hlt_f64); result->v.d = value; return result; }
	case HAXEON_NATIVE_F64:
		result = hl_alloc_dynamic(&hlt_f64); memcpy(&result->v.d,output,sizeof(double)); return result;
	case HAXEON_NATIVE_I64: case HAXEON_NATIVE_U64:
		result = hl_alloc_dynamic(&hlt_i64); memcpy(&result->v.i64,output,sizeof(int64_t)); return result;
	case HAXEON_NATIVE_POINTER:
	case HAXEON_NATIVE_UTF8: case HAXEON_NATIVE_UTF8_NULLABLE:
		result = hl_alloc_dynamic(&hlt_bytes); memcpy(&result->v.bytes,output,sizeof(void *)); return result;
	default: hl_error("Unsupported ordinary C result type"); return NULL;
	}
}

static vdynamic *haxeon_native_callback_invoke( haxeon_native_callback *callback, vdynamic **arguments, int argument_count ) {
	if( callback == NULL || callback->code == NULL ) hl_error("Closed native callback");
	realtime_bytes *aggregate = NULL;
	vdynamic *result = haxeon_native_invoke_prepared(callback->argument_codes,callback->argument_sizes,callback->argument_count,callback->result_code,
		callback->result_size,&callback->cif,callback->code,arguments,argument_count,NULL,false,&aggregate);
	if( aggregate != NULL ) {
		vdynamic *boxed = hl_alloc_dynamic(&hlt_bytes);
		hl_gc_store_ref(&boxed->v.bytes,hl_alloc_bytes(aggregate->length),&hlt_bytes);
		if( aggregate->length > 0 ) memcpy(boxed->v.bytes,aggregate->data,(size_t)aggregate->length);
		return boxed;
	}
	if( result != NULL && (callback->result_code == HAXEON_NATIVE_UTF8 || callback->result_code == HAXEON_NATIVE_UTF8_NULLABLE) ) {
		const char *value = (const char *)result->v.bytes;
		if( value == NULL ) {
			if( callback->result_code == HAXEON_NATIVE_UTF8 ) hl_error("Non-null native callback UTF-8 result returned NULL");
			return NULL;
		}
		if( haxeon_native_utf8_size(value) < 0 ) hl_error("Native callback UTF-8 result is invalid");
		return (vdynamic *)realtime_string_from_utf8(value);
	}
	return result;
}

#define HAXEON_NATIVE_CALLBACK_PARAMS(...) __VA_ARGS__
#define HAXEON_NATIVE_CALLBACK(n, params, count, ...) \
	HL_PRIM vdynamic *HL_NAME(native_callback_invoke_##n)( haxeon_native_callback *callback HAXEON_NATIVE_CALLBACK_PARAMS params ) { \
		vdynamic *arguments[] = {__VA_ARGS__}; \
		return haxeon_native_callback_invoke(callback,arguments,count); \
	}

HAXEON_NATIVE_CALLBACK(0,(),0,NULL)
HAXEON_NATIVE_CALLBACK(1,(, vdynamic *a0),1,a0)
HAXEON_NATIVE_CALLBACK(2,(, vdynamic *a0, vdynamic *a1),2,a0,a1)
HAXEON_NATIVE_CALLBACK(3,(, vdynamic *a0, vdynamic *a1, vdynamic *a2),3,a0,a1,a2)
HAXEON_NATIVE_CALLBACK(4,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3),4,a0,a1,a2,a3)
HAXEON_NATIVE_CALLBACK(5,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4),5,a0,a1,a2,a3,a4)
HAXEON_NATIVE_CALLBACK(6,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5),6,a0,a1,a2,a3,a4,a5)
HAXEON_NATIVE_CALLBACK(7,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6),7,a0,a1,a2,a3,a4,a5,a6)
HAXEON_NATIVE_CALLBACK(8,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7),8,a0,a1,a2,a3,a4,a5,a6,a7)
HAXEON_NATIVE_CALLBACK(9,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8),9,a0,a1,a2,a3,a4,a5,a6,a7,a8)
HAXEON_NATIVE_CALLBACK(10,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9),10,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9)
HAXEON_NATIVE_CALLBACK(11,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10),11,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10)
HAXEON_NATIVE_CALLBACK(12,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11),12,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11)
HAXEON_NATIVE_CALLBACK(13,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12),13,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12)
HAXEON_NATIVE_CALLBACK(14,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13),14,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13)
HAXEON_NATIVE_CALLBACK(15,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14),15,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14)
HAXEON_NATIVE_CALLBACK(16,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14, vdynamic *a15),16,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15)

#undef HAXEON_NATIVE_CALLBACK
#undef HAXEON_NATIVE_CALLBACK_PARAMS

static vdynamic *haxeon_native_invoke_aggregate( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic **arguments, int argument_count,
	realtime_bytes **aggregate_output ) {
	if( library == NULL || symbol == NULL || signature == NULL ) hl_error("Null ordinary C call descriptor");
	const char *converted = hl_to_utf8((const uchar *)library);
	char *library_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = hl_to_utf8((const uchar *)symbol);
	char *symbol_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = hl_to_utf8((const uchar *)signature);
	char *signature_text = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	if( library_name == NULL || symbol_name == NULL || signature_text == NULL ) hl_error("Could not convert ordinary C call descriptor");
	haxeon_native_cached_call *entry = haxeon_native_cached_resolve(library_name,symbol_name,signature_text);
	free(library_name);
	free(symbol_name);
	free(signature_text);
	return haxeon_native_invoke_prepared(entry->argument_codes,entry->argument_sizes,entry->argument_count,entry->result_code,entry->result_size,
		&entry->function->cif,entry->function->symbol,arguments,argument_count,NULL,false,aggregate_output);
}

static vdynamic *haxeon_native_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic **arguments, int argument_count ) {
	return haxeon_native_invoke_aggregate(library,symbol,signature,arguments,argument_count,NULL);
}

static vdynamic *haxeon_native_virtual_invoke( vstring *signature, haxeon_native_pointer *object, int vtable_index, int this_adjustment,
	vdynamic **arguments, int argument_count ) {
	if( signature == NULL || object == NULL || object->value == NULL ) hl_error("C++ virtual call requires an open native object");
	if( vtable_index < 0 || vtable_index > 255 ) hl_error("C++ virtual call has an invalid vtable index");
	const char *converted = realtime_string_utf8(signature);
	char *signature_text = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	if( signature_text == NULL ) hl_error("Could not convert C++ virtual call signature");
	unsigned char argument_codes[HAXEON_NATIVE_MAX_ARGUMENTS];
	ffi_type *argument_types[HAXEON_NATIVE_MAX_ARGUMENTS];
	int argument_sizes[HAXEON_NATIVE_MAX_ARGUMENTS], argument_aligns[HAXEON_NATIVE_MAX_ARGUMENTS], parsed_count, result_code, result_size, result_align;
	ffi_type *result_type;
	ffi_abi call_abi;
	if( !haxeon_native_parse_signature(signature_text,argument_codes,argument_types,argument_sizes,argument_aligns,&parsed_count,&result_code,&result_type,
		&result_size,&result_align,&call_abi) ) {
		free(signature_text);
		hl_error("Invalid C++ virtual call signature");
	}
	free(signature_text);
	if( parsed_count != argument_count + 1 || argument_count > HAXEON_NATIVE_MAX_ARGUMENTS - 1 )
		hl_error("C++ virtual call argument count does not match its signature");
	if( argument_codes[0] != HAXEON_NATIVE_POINTER ) hl_error("C++ virtual call signature must begin with a native object pointer");
	ffi_cif cif;
	if( result_code == HAXEON_NATIVE_AGGREGATE ) hl_error("C++ virtual aggregate results are unsupported");
	if( ffi_prep_cif(&cif,call_abi,(unsigned int)parsed_count,result_type,argument_types) != FFI_OK )
		hl_error("Could not prepare C++ virtual call signature");
	void **vtable = *(void ***)object->value;
	if( vtable == NULL || vtable[vtable_index] == NULL ) hl_error("C++ object has no callable vtable entry");
	void *adjusted_this = (void *)((char *)object->value + this_adjustment);
	return haxeon_native_invoke_prepared(argument_codes,argument_sizes,parsed_count,result_code,result_size,&cif,vtable[vtable_index],arguments,argument_count,
		adjusted_this,true,NULL);
}

#define HAXEON_NATIVE_VIRTUAL_PARAMS(...) __VA_ARGS__
#define HAXEON_NATIVE_VIRTUAL(n, params, count, ...) \
	HL_PRIM vdynamic *HL_NAME(native_virtual_invoke_##n)( vstring *signature, haxeon_native_pointer *object, int vtable_index, int this_adjustment HAXEON_NATIVE_VIRTUAL_PARAMS params ) { \
		vdynamic *arguments[] = {__VA_ARGS__}; \
		return haxeon_native_virtual_invoke(signature,object,vtable_index,this_adjustment,arguments,count); \
	}

HAXEON_NATIVE_VIRTUAL(0,(),0,NULL)
HAXEON_NATIVE_VIRTUAL(1,(, vdynamic *a0),1,a0)
HAXEON_NATIVE_VIRTUAL(2,(, vdynamic *a0, vdynamic *a1),2,a0,a1)
HAXEON_NATIVE_VIRTUAL(3,(, vdynamic *a0, vdynamic *a1, vdynamic *a2),3,a0,a1,a2)
HAXEON_NATIVE_VIRTUAL(4,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3),4,a0,a1,a2,a3)
HAXEON_NATIVE_VIRTUAL(5,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4),5,a0,a1,a2,a3,a4)
HAXEON_NATIVE_VIRTUAL(6,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5),6,a0,a1,a2,a3,a4,a5)
HAXEON_NATIVE_VIRTUAL(7,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6),7,a0,a1,a2,a3,a4,a5,a6)
HAXEON_NATIVE_VIRTUAL(8,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7),8,a0,a1,a2,a3,a4,a5,a6,a7)
HAXEON_NATIVE_VIRTUAL(9,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8),9,a0,a1,a2,a3,a4,a5,a6,a7,a8)
HAXEON_NATIVE_VIRTUAL(10,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9),10,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9)
HAXEON_NATIVE_VIRTUAL(11,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10),11,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10)
HAXEON_NATIVE_VIRTUAL(12,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11),12,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11)
HAXEON_NATIVE_VIRTUAL(13,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12),13,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12)
HAXEON_NATIVE_VIRTUAL(14,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13),14,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13)
HAXEON_NATIVE_VIRTUAL(15,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14),15,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14)
HAXEON_NATIVE_VIRTUAL(16,(, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14, vdynamic *a15),16,a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15)

#undef HAXEON_NATIVE_VIRTUAL
#undef HAXEON_NATIVE_VIRTUAL_PARAMS

static haxeon_native_pointer *haxeon_native_pointer_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership,
	vbyte *release, bool nullable, vdynamic **arguments, int argument_count ) {
	vdynamic *result = haxeon_native_invoke(library,symbol,signature,arguments,argument_count);
	if( result == NULL || result->t != &hlt_bytes ) hl_error("Ordinary C pointer call returned an invalid value");
	if( result->v.bytes == NULL ) {
		if( nullable ) return NULL;
		hl_error("Non-null ordinary C pointer result returned NULL");
	}
	const char *converted = hl_to_utf8((const uchar *)library);
	char *library_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = hl_to_utf8((const uchar *)symbol);
	char *symbol_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = hl_to_utf8((const uchar *)signature);
	char *signature_text = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	if( library_name == NULL || symbol_name == NULL || signature_text == NULL ) hl_error("Could not retain ordinary C pointer descriptor");
	haxeon_native_cached_call *entry = haxeon_native_cached_resolve(library_name,symbol_name,signature_text);
	free(library_name);
	free(symbol_name);
	free(signature_text);
	converted = hl_to_utf8((const uchar *)ownership);
	char *ownership_text = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = hl_to_utf8((const uchar *)release);
	char *release_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	if( ownership_text == NULL || release_name == NULL ) hl_error("Could not retain ordinary C pointer policy");
	haxeon_native_pointer *pointer;
	if( strcmp(ownership_text,"owned") == 0 ) {
		pointer = haxeon_native_pointer_wrap_owned(result->v.bytes,entry,release_name);
	} else if( strcmp(ownership_text,"borrowed") == 0 ) {
		pointer = (haxeon_native_pointer *)hl_gc_alloc_finalizer(sizeof(haxeon_native_pointer));
		memset(pointer,0,sizeof(*pointer));
		pointer->finalize = haxeon_native_pointer_finalize;
		pointer->value = result->v.bytes;
		pointer->control = entry->function->control;
		atomic_fetch_add_explicit(&pointer->control->references, 1, memory_order_relaxed);
	} else
		hl_error("Ordinary C pointer result has no ownership policy");
	free(ownership_text);
	free(release_name);
	return pointer;
}

HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_alloc)( int size ) {
	if( size <= 0 ) hl_error("Native pointer allocation requires a positive size");
	void *value = malloc((size_t)size);
	if( value == NULL ) hl_error("Native pointer allocation failed");
	haxeon_native_pointer *pointer = (haxeon_native_pointer *)hl_gc_alloc_finalizer(sizeof(haxeon_native_pointer));
	memset(pointer,0,sizeof(*pointer));
	pointer->finalize = haxeon_native_pointer_finalize;
	pointer->value = value;
	pointer->release = free;
	return pointer;
}
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_alloc,_I32);

HL_PRIM bool HL_NAME(native_pointer_close)( haxeon_native_pointer *pointer ) {
	if( pointer == NULL || pointer->value == NULL || pointer->release == NULL ) return false;
	pointer->release(pointer->value);
	pointer->value = NULL;
	pointer->release = NULL;
	haxeon_native_release_control(pointer->control);
	pointer->control = NULL;
	return true;
}
DEFINE_PRIM(_BOOL,native_pointer_close,_ABSTRACT(native_pointer));

HL_PRIM bool HL_NAME(native_pointer_is_closed)( haxeon_native_pointer *pointer ) {
	return pointer == NULL || pointer->value == NULL;
}
DEFINE_PRIM(_BOOL,native_pointer_is_closed,_ABSTRACT(native_pointer));

static realtime_bytes *haxeon_native_bytes_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership,
	vbyte *release, vbyte *length_symbol, bool nullable, vdynamic **arguments, int argument_count ) {
	const char *signature_utf8 = hl_to_utf8((const uchar *)signature);
	const char *separator = strchr(signature_utf8,'>');
	if( separator == NULL ) hl_error("Invalid ordinary C byte pointer signature");
	size_t prefix = (size_t)(separator - signature_utf8) + 1;
	const char *convention = strchr(separator,'@');
	size_t convention_length = convention == NULL ? 0 : strlen(convention);
	char length_signature[HAXEON_NATIVE_MAX_ARGUMENTS * 3 + 20];
	if( prefix + 2 + convention_length > sizeof(length_signature) ) hl_error("Ordinary C byte length signature is too large");
	memcpy(length_signature,signature_utf8,prefix);
	length_signature[prefix] = sizeof(size_t) == 8 ? '8' : '6';
	if( convention_length > 0 ) memcpy(length_signature + prefix + 1,convention,convention_length);
	length_signature[prefix + 1 + convention_length] = 0;
	vbyte *length_signature_value = (vbyte *)hl_to_utf16(length_signature);
	vdynamic *length_result = haxeon_native_invoke(library,length_symbol,length_signature_value,arguments,argument_count);
	uint64_t length;
	if( sizeof(size_t) == 8 ) {
		if( length_result == NULL || length_result->t != &hlt_i64 ) hl_error("Ordinary C byte length function returned an invalid value");
		length = (uint64_t)length_result->v.i64;
	} else {
		if( length_result == NULL || length_result->t != &hlt_i32 ) hl_error("Ordinary C byte length function returned an invalid value");
		length = (uint32_t)length_result->v.i;
	}
	if( length > UINT64_C(268435456) ) {
		hl_error("Ordinary C byte result exceeds the 256 MiB safety limit");
	}
	realtime_bytes *bytes = realtime_bytes_make((int)length);
	haxeon_native_pointer *pointer = haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,argument_count);
	if( pointer == NULL ) return NULL;
	if( length > 0 ) memcpy(bytes->data,pointer->value,(size_t)length);
	HL_NAME(native_pointer_close)(pointer);
	return bytes;
}

static vstring *haxeon_native_utf8_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership,
	vbyte *release, bool nullable, vdynamic **arguments, int argument_count ) {
	vdynamic *raw = haxeon_native_invoke(library,symbol,signature,arguments,argument_count);
	if( raw == NULL || raw->t != &hlt_bytes ) hl_error("Ordinary C UTF-8 call returned an invalid value");
	char *pointer = (char *)raw->v.bytes;
	if( pointer == NULL ) {
		if( nullable ) return NULL;
		hl_error("Non-null ordinary C UTF-8 result returned NULL");
	}
	bool valid_utf8 = haxeon_native_utf8_size(pointer) >= 0;
	vstring *result = valid_utf8 ? realtime_string_from_utf8(pointer) : NULL;
	const char *converted = hl_to_utf8((const uchar *)ownership);
	char *ownership_text = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = hl_to_utf8((const uchar *)release);
	char *release_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	if( ownership_text == NULL || release_name == NULL ) hl_error("Could not retain ordinary C UTF-8 policy");
	if( strcmp(ownership_text,"owned") == 0 ) {
		if( release_name[0] == 0 ) hl_error("Owned ordinary C UTF-8 result has no release symbol");
		converted = hl_to_utf8((const uchar *)library);
		char *library_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
		converted = hl_to_utf8((const uchar *)symbol);
		char *symbol_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
		converted = hl_to_utf8((const uchar *)signature);
		char *signature_text = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
		haxeon_native_cached_call *entry = haxeon_native_cached_resolve(library_name,symbol_name,signature_text);
		free(library_name); free(symbol_name); free(signature_text);
		void (*release_function)(void *);
#ifdef _WIN32
		release_function = (void (*)(void *))GetProcAddress((HMODULE)entry->function->control->handle,release_name);
#else
		release_function = (void (*)(void *))haxeon_native_dlsym(entry->function->control->handle,release_name,NULL);
#endif
		if( release_function == NULL ) hl_error("Could not resolve ordinary C UTF-8 release symbol");
		release_function(pointer);
	} else if( strcmp(ownership_text,"borrowed") != 0 )
		hl_error("Ordinary C UTF-8 result has no ownership policy");
	free(ownership_text);
	free(release_name);
	if( !valid_utf8 ) hl_error("Ordinary C UTF-8 result is invalid or exceeds 16 MiB");
	return result;
}

HL_PRIM vstring *HL_NAME(native_utf8_invoke_0)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable ) { return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,NULL,0); }
DEFINE_PRIM(_STRING,native_utf8_invoke_0,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_1)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0 ) { vdynamic *arguments[] = {a0}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,1); }
DEFINE_PRIM(_STRING,native_utf8_invoke_1,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_2)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1 ) { vdynamic *arguments[] = {a0,a1}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,2); }
DEFINE_PRIM(_STRING,native_utf8_invoke_2,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_3)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2 ) { vdynamic *arguments[] = {a0,a1,a2}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,3); }
DEFINE_PRIM(_STRING,native_utf8_invoke_3,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_4)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3 ) { vdynamic *arguments[] = {a0,a1,a2,a3}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,4); }
DEFINE_PRIM(_STRING,native_utf8_invoke_4,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_5)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,5); }
DEFINE_PRIM(_STRING,native_utf8_invoke_5,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_6)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,6); }
DEFINE_PRIM(_STRING,native_utf8_invoke_6,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_7)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,7); }
DEFINE_PRIM(_STRING,native_utf8_invoke_7,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_8)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,8); }
DEFINE_PRIM(_STRING,native_utf8_invoke_8,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_9)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,9); }
DEFINE_PRIM(_STRING,native_utf8_invoke_9,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_10)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,10); }
DEFINE_PRIM(_STRING,native_utf8_invoke_10,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_11)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,11); }
DEFINE_PRIM(_STRING,native_utf8_invoke_11,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_12)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,12); }
DEFINE_PRIM(_STRING,native_utf8_invoke_12,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_13)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,13); }
DEFINE_PRIM(_STRING,native_utf8_invoke_13,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_14)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,14); }
DEFINE_PRIM(_STRING,native_utf8_invoke_14,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_15)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,15); }
DEFINE_PRIM(_STRING,native_utf8_invoke_15,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vstring *HL_NAME(native_utf8_invoke_16)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14, vdynamic *a15 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15}; return haxeon_native_utf8_invoke(library,symbol,signature,ownership,release,nullable,arguments,16); }
DEFINE_PRIM(_STRING,native_utf8_invoke_16,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);

HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_0)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable ) { return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,NULL,0); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_0,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_1)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0 ) { vdynamic *arguments[] = {a0}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,1); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_1,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_2)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1 ) { vdynamic *arguments[] = {a0,a1}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,2); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_2,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_3)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2 ) { vdynamic *arguments[] = {a0,a1,a2}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,3); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_3,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_4)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3 ) { vdynamic *arguments[] = {a0,a1,a2,a3}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,4); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_4,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_5)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,5); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_5,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_6)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,6); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_6,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_7)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,7); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_7,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_8)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,8); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_8,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_9)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,9); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_9,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_10)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,10); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_10,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_11)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,11); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_11,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_12)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,12); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_12,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_13)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,13); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_13,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_14)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,14); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_14,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_15)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,15); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_15,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_bytes_invoke_16)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, vbyte *length_symbol, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14, vdynamic *a15 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15}; return haxeon_native_bytes_invoke(library,symbol,signature,ownership,release,length_symbol,nullable,arguments,16); }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_bytes_invoke_16,_BYTES _BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);

HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_0)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable ) { return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,NULL,0); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_0,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_1)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0 ) { vdynamic *arguments[] = {a0}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,1); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_1,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_2)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1 ) { vdynamic *arguments[] = {a0,a1}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,2); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_2,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_3)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2 ) { vdynamic *arguments[] = {a0,a1,a2}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,3); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_3,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_4)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3 ) { vdynamic *arguments[] = {a0,a1,a2,a3}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,4); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_4,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_5)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,5); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_5,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_6)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,6); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_6,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_7)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,7); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_7,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_8)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,8); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_8,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_9)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,9); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_9,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_10)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,10); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_10,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_11)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,11); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_11,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_12)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,12); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_12,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_13)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,13); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_13,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_14)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,14); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_14,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_15)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,15); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_15,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_invoke_16)( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership, vbyte *release, bool nullable, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14, vdynamic *a15 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15}; return haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,16); }
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_invoke_16,_BYTES _BYTES _BYTES _BYTES _BYTES _BOOL _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);

HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_0)( vbyte *library, vbyte *symbol, vbyte *signature ) { realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,NULL,0,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_0,_BYTES _BYTES _BYTES);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_1)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0 ) { vdynamic *arguments[] = {a0}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,1,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_1,_BYTES _BYTES _BYTES _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_2)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1 ) { vdynamic *arguments[] = {a0,a1}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,2,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_2,_BYTES _BYTES _BYTES _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_3)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2 ) { vdynamic *arguments[] = {a0,a1,a2}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,3,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_3,_BYTES _BYTES _BYTES _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_4)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3 ) { vdynamic *arguments[] = {a0,a1,a2,a3}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,4,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_4,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_5)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,5,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_5,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_6)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,6,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_6,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_7)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,7,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_7,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_8)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,8,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_8,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_9)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,9,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_9,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_10)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,10,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_10,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_11)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,11,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_11,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_12)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,12,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_12,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_13)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,13,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_13,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_14)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,14,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_14,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_15)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,15,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_15,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM realtime_bytes *HL_NAME(native_aggregate_invoke_16)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14, vdynamic *a15 ) { vdynamic *arguments[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15}; realtime_bytes *result = NULL; haxeon_native_invoke_aggregate(library,symbol,signature,arguments,16,&result); return result; }
DEFINE_PRIM(_ABSTRACT(realtime_bytes),native_aggregate_invoke_16,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);

HL_PRIM vdynamic *HL_NAME(native_invoke_0)( vbyte *library, vbyte *symbol, vbyte *signature ) { return haxeon_native_invoke(library,symbol,signature,NULL,0); }
DEFINE_PRIM(_DYN,native_invoke_0,_BYTES _BYTES _BYTES);
HL_PRIM vdynamic *HL_NAME(native_invoke_1)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0 ) { vdynamic *a[] = {a0}; return haxeon_native_invoke(library,symbol,signature,a,1); }
DEFINE_PRIM(_DYN,native_invoke_1,_BYTES _BYTES _BYTES _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_2)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1 ) { vdynamic *a[] = {a0,a1}; return haxeon_native_invoke(library,symbol,signature,a,2); }
DEFINE_PRIM(_DYN,native_invoke_2,_BYTES _BYTES _BYTES _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_3)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2 ) { vdynamic *a[] = {a0,a1,a2}; return haxeon_native_invoke(library,symbol,signature,a,3); }
DEFINE_PRIM(_DYN,native_invoke_3,_BYTES _BYTES _BYTES _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_4)( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3 ) { vdynamic *a[] = {a0,a1,a2,a3}; return haxeon_native_invoke(library,symbol,signature,a,4); }
DEFINE_PRIM(_DYN,native_invoke_4,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_5)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4 ) { vdynamic *a[] = {a0,a1,a2,a3,a4}; return haxeon_native_invoke(l,s,g,a,5); }
DEFINE_PRIM(_DYN,native_invoke_5,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_6)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5}; return haxeon_native_invoke(l,s,g,a,6); }
DEFINE_PRIM(_DYN,native_invoke_6,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_7)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5,a6}; return haxeon_native_invoke(l,s,g,a,7); }
DEFINE_PRIM(_DYN,native_invoke_7,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_8)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5,a6,a7}; return haxeon_native_invoke(l,s,g,a,8); }
DEFINE_PRIM(_DYN,native_invoke_8,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_9)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8}; return haxeon_native_invoke(l,s,g,a,9); }
DEFINE_PRIM(_DYN,native_invoke_9,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_10)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9}; return haxeon_native_invoke(l,s,g,a,10); }
DEFINE_PRIM(_DYN,native_invoke_10,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_11)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10}; return haxeon_native_invoke(l,s,g,a,11); }
DEFINE_PRIM(_DYN,native_invoke_11,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_12)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11}; return haxeon_native_invoke(l,s,g,a,12); }
DEFINE_PRIM(_DYN,native_invoke_12,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_13)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12}; return haxeon_native_invoke(l,s,g,a,13); }
DEFINE_PRIM(_DYN,native_invoke_13,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_14)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13}; return haxeon_native_invoke(l,s,g,a,14); }
DEFINE_PRIM(_DYN,native_invoke_14,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_15)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14}; return haxeon_native_invoke(l,s,g,a,15); }
DEFINE_PRIM(_DYN,native_invoke_15,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);
HL_PRIM vdynamic *HL_NAME(native_invoke_16)( vbyte *l, vbyte *s, vbyte *g, vdynamic *a0, vdynamic *a1, vdynamic *a2, vdynamic *a3, vdynamic *a4, vdynamic *a5, vdynamic *a6, vdynamic *a7, vdynamic *a8, vdynamic *a9, vdynamic *a10, vdynamic *a11, vdynamic *a12, vdynamic *a13, vdynamic *a14, vdynamic *a15 ) { vdynamic *a[] = {a0,a1,a2,a3,a4,a5,a6,a7,a8,a9,a10,a11,a12,a13,a14,a15}; return haxeon_native_invoke(l,s,g,a,16); }
DEFINE_PRIM(_DYN,native_invoke_16,_BYTES _BYTES _BYTES _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN);

/* Why the bridge's last call on this thread failed. */
HL_PRIM vstring *HL_NAME(native_last_error)( void ) {
	return haxeon_native_utf8_size(haxeon_native_error) < 0 ? realtime_string_from_utf8("Native call failed with an invalid diagnostic") : realtime_string_from_utf8(haxeon_native_error);
}
DEFINE_PRIM(_STRING,native_last_error,_NO_ARG);

HL_PRIM vstring *HL_NAME(native_cxx_last_error)( vstring *library ) {
	if( library == NULL ) hl_error("C++ thunk error lookup requires a library");
	const char *converted = realtime_string_utf8(library);
	char *library_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	if( library_name == NULL ) hl_error("Invalid C++ thunk library name");
	typedef const char *(*haxeon_cxx_last_error_function)( void );
	haxeon_cxx_last_error_function get_error =
		(haxeon_cxx_last_error_function)haxeon_native_loaded_symbol(library_name,"haxeon_cxx_thunk_last_error");
	free(library_name);
	if( get_error == NULL ) hl_error("Could not find haxeon_cxx_thunk_last_error in a loaded C++ thunk library");
	const char *message = get_error();
	vstring *result = NULL;
	if( message != NULL && message[0] != 0 )
		result = haxeon_native_utf8_size(message) < 0 ? realtime_string_from_utf8("C++ thunk returned an invalid diagnostic") : realtime_string_from_utf8(message);
	return result;
}
DEFINE_PRIM(_STRING,native_cxx_last_error,_STRING);


#define HAXEON_NATIVE_VIRTUAL_BINDING(n, args) DEFINE_PRIM(_DYN,native_virtual_invoke_##n,_STRING _ABSTRACT(native_pointer) _I32 _I32 args);
HAXEON_NATIVE_VIRTUAL_BINDING(0,)
HAXEON_NATIVE_VIRTUAL_BINDING(1,_DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(2,_DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(3,_DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(4,_DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(5,_DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(6,_DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(7,_DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(8,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(9,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(10,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(11,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(12,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(13,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(14,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(15,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_VIRTUAL_BINDING(16,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
#undef HAXEON_NATIVE_VIRTUAL_BINDING

#define HAXEON_NATIVE_CALLBACK_BINDING(n, args) DEFINE_PRIM(_DYN,native_callback_invoke_##n,_ABSTRACT(native_callback) args);
HAXEON_NATIVE_CALLBACK_BINDING(0,)
HAXEON_NATIVE_CALLBACK_BINDING(1,_DYN)
HAXEON_NATIVE_CALLBACK_BINDING(2,_DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(3,_DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(4,_DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(5,_DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(6,_DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(7,_DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(8,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(9,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(10,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(11,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(12,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(13,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(14,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(15,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
HAXEON_NATIVE_CALLBACK_BINDING(16,_DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN _DYN)
#undef HAXEON_NATIVE_CALLBACK_BINDING