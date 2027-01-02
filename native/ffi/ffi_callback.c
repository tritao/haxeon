#define HL_GC_WRITE_FAMILY "runtime/native_call"
#include "native_call_internal.h"

static void haxeon_native_callback_finalize( void *value );

static bool haxeon_native_parse_callback_metadata( hx_bytes *bytes, int count, int *values ) {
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

static haxeon_native_callback *haxeon_native_callback_prepare( hx_bytes *signature_bytes, hx_bytes *pointer_sizes,
	hx_bytes *pointer_nullable ) {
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
		if( strcmp(name,"hx_bytes") == 0 && callback->pointer_sizes[index] > 0 ) {
			hx_bytes *wrapped = hx_bytes_wrap((vbyte *)pointer,callback->pointer_sizes[index]);
			hl_gc_store_ref(&result->v.ptr,wrapped,result->t);
			return result;
		}
		*valid = false;
		return NULL;
	}
	case HAXEON_NATIVE_AGGREGATE: {
		hl_type *expected = callback->closure->t->fun->args[index];
		if( expected->kind != HABSTRACT || strcmp(hl_to_utf8(expected->abs_name),"hx_bytes") != 0 ) {
			*valid = false;
			return NULL;
		}
		hx_bytes *wrapped = hx_bytes_wrap((vbyte *)value,callback->argument_sizes[index]);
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
		return (vdynamic *)hx_string_from_utf8(pointer);
	}
	default: return NULL;
	}
}

static void haxeon_native_callback_invalidate( vdynamic *argument ) {
	if( argument == NULL || argument->t == NULL || argument->t->kind != HABSTRACT ) return;
	const char *name = hl_to_utf8(argument->t->abs_name);
	if( strcmp(name,"native_pointer") == 0 )
		((haxeon_native_pointer *)argument->v.ptr)->value = NULL;
	else if( strcmp(name,"hx_bytes") == 0 ) {
		((hx_bytes *)argument->v.ptr)->data = NULL;
		((hx_bytes *)argument->v.ptr)->length = 0;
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
		if( result->t == NULL || result->t->kind != HABSTRACT || strcmp(hl_to_utf8(result->t->abs_name),"hx_bytes") != 0 ) {
			haxeon_native_callback_set_error(callback,HAXEON_CALLBACK_ERROR_AGGREGATE_CONTRACT,"Native callback returned a value that violates its HXI aggregate contract");
			haxeon_native_callback_zero(callback,output);
		} else {
			hx_bytes *bytes = (hx_bytes *)result->v.ptr;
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
		} else if( !hx_is_string(result) )
			haxeon_native_callback_set_error(callback,HAXEON_CALLBACK_ERROR_STRING_CONTRACT,"Native callback returned a non-string UTF-8 result");
		else {
			const char *converted = hx_string_utf8((vstring *)result);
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

HL_PRIM haxeon_native_callback *HL_NAME(native_callback_create)( hx_bytes *signature_bytes, hx_bytes *pointer_sizes,
	hx_bytes *pointer_nullable, vdynamic *value ) {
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
DEFINE_PRIM(_ABSTRACT(native_callback),native_callback_create,_ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _DYN);

HL_PRIM haxeon_native_callback *HL_NAME(native_callback_from_pointer)( hx_bytes *signature_bytes, hx_bytes *pointer_sizes,
	hx_bytes *pointer_nullable, haxeon_native_pointer *pointer ) {
	if( pointer == NULL || pointer->value == NULL ) hl_error("Native callback pointer is NULL or closed");
	haxeon_native_callback *callback = haxeon_native_callback_prepare(signature_bytes,pointer_sizes,pointer_nullable);
	callback->code = pointer->value;
	callback->control = pointer->control;
	if( callback->control != NULL ) atomic_fetch_add_explicit(&callback->control->references, 1, memory_order_relaxed);
	return callback;
}
DEFINE_PRIM(_ABSTRACT(native_callback),native_callback_from_pointer,_ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _ABSTRACT(native_pointer));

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

HL_PRIM hx_bytes *HL_NAME(native_callback_take_error)( haxeon_native_callback *callback ) {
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
	hx_bytes *result = hx_bytes_make(length);
	if( length > 0 ) memcpy(result->data,copy,(size_t)length);
	return result;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),native_callback_take_error,_ABSTRACT(native_callback));

static vdynamic *haxeon_native_callback_invoke( haxeon_native_callback *callback, vdynamic **arguments, int argument_count ) {
	if( callback == NULL || callback->code == NULL ) hl_error("Closed native callback");
	hx_bytes *aggregate = NULL;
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
		return (vdynamic *)hx_string_from_utf8(value);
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
