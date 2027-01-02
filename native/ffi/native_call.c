#define HL_GC_WRITE_FAMILY "runtime/native_call"
#include "native_call_internal.h"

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

ffi_type *haxeon_native_ffi_type( int type, bool result ) {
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

bool haxeon_native_parse_signature( const char *signature, unsigned char *arguments, ffi_type **argument_types, int *argument_sizes,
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
	haxeon_native_clear_error();
	return 0;
}
DEFINE_PRIM(_I32,native_call,_ABSTRACT(native_function) _BYTES _I32 _BYTES _I32);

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

haxeon_native_cached_call *haxeon_native_cached_resolve( const char *library_name, const char *symbol, const char *signature ) {
	haxeon_native_cached_call *cached = haxeon_native_call_cache_find(library_name,symbol,signature);
	if( cached != NULL ) return cached;
	// Resolved outside the lock, since resolving can throw; another thread may resolve the same call meanwhile.
	haxeon_native_cached_call *entry = (haxeon_native_cached_call *)calloc(1,sizeof(haxeon_native_cached_call));
	if( entry == NULL ) hl_error("Could not allocate ordinary C call cache entry");
	ffi_abi call_abi;
	if( !haxeon_native_parse_signature(signature,entry->argument_codes,entry->argument_types,entry->argument_sizes,entry->argument_aligns,
		&entry->argument_count,&entry->result_code,&entry->result_type,&entry->result_size,&entry->result_align,&call_abi) )
		hl_error("Invalid ordinary C call signature");
	haxeon_native_library *library = haxeon_native_open_internal((vbyte *)library_name,(int)strlen(library_name));
	if( library == NULL ) hl_error("Could not open ordinary C library: %s",hl_to_utf16(haxeon_native_get_error()));
	entry->function = haxeon_native_resolve_internal(library,(vbyte *)symbol,(int)strlen(symbol),entry->argument_codes,entry->argument_count,entry->result_code);
	haxeon_native_close_internal(library);
	if( entry->function == NULL ) hl_error("Could not resolve ordinary C symbol: %s",hl_to_utf16(haxeon_native_get_error()));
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

vdynamic *haxeon_native_invoke_prepared( unsigned char *argument_codes, int *argument_sizes, int argument_count, int result_code,
	int result_size, ffi_cif *cif, void *symbol, vdynamic **arguments, int dynamic_argument_count, void *synthetic_this, bool synthetic_first,
	hx_bytes **aggregate_output ) {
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
				} else if( strcmp(abstract_name,"hx_bytes") == 0 ) {
					hx_bytes *bytes = (hx_bytes *)value->v.ptr;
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
			if( value->t->kind != HABSTRACT || strcmp(hl_to_utf8(value->t->abs_name),"hx_bytes") != 0 )
				hl_error("Ordinary C aggregate argument requires a struct value");
			hx_bytes *bytes = (hx_bytes *)value->v.ptr;
			if( bytes == NULL || bytes->length != argument_sizes[index] )
				hl_error("Ordinary C aggregate argument has the wrong size");
			values[index] = bytes->data;
			if( bytes->data != NULL ) pinned[pinned_count++] = bytes->data;
			continue;
		}
		case HAXEON_NATIVE_UTF8: case HAXEON_NATIVE_UTF8_NULLABLE: {
			if( !hx_is_string(value) ) hl_error("Ordinary C UTF-8 argument requires a String");
			const char *converted = hx_string_utf8((vstring *)value);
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
		hx_bytes *bytes = hx_bytes_make(result_size);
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

vdynamic *haxeon_native_invoke_aggregate( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic **arguments, int argument_count,
	hx_bytes **aggregate_output ) {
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

vdynamic *haxeon_native_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vdynamic **arguments, int argument_count ) {
	return haxeon_native_invoke_aggregate(library,symbol,signature,arguments,argument_count,NULL);
}

vdynamic *haxeon_native_virtual_invoke( vstring *signature, haxeon_native_pointer *object, int vtable_index, int this_adjustment,
	vdynamic **arguments, int argument_count ) {
	if( signature == NULL || object == NULL || object->value == NULL ) hl_error("C++ virtual call requires an open native object");
	if( vtable_index < 0 || vtable_index > 255 ) hl_error("C++ virtual call has an invalid vtable index");
	const char *converted = hx_string_utf8(signature);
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

haxeon_native_pointer *haxeon_native_pointer_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership,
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

hx_bytes *haxeon_native_bytes_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership,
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
	hx_bytes *bytes = hx_bytes_make((int)length);
	haxeon_native_pointer *pointer = haxeon_native_pointer_invoke(library,symbol,signature,ownership,release,nullable,arguments,argument_count);
	if( pointer == NULL ) return NULL;
	if( length > 0 ) memcpy(bytes->data,pointer->value,(size_t)length);
	haxeon_native_pointer_close_internal(pointer);
	return bytes;
}

vstring *haxeon_native_utf8_invoke( vbyte *library, vbyte *symbol, vbyte *signature, vbyte *ownership,
	vbyte *release, bool nullable, vdynamic **arguments, int argument_count ) {
	vdynamic *raw = haxeon_native_invoke(library,symbol,signature,arguments,argument_count);
	if( raw == NULL || raw->t != &hlt_bytes ) hl_error("Ordinary C UTF-8 call returned an invalid value");
	char *pointer = (char *)raw->v.bytes;
	if( pointer == NULL ) {
		if( nullable ) return NULL;
		hl_error("Non-null ordinary C UTF-8 result returned NULL");
	}
	bool valid_utf8 = haxeon_native_utf8_size(pointer) >= 0;
	vstring *result = valid_utf8 ? hx_string_from_utf8(pointer) : NULL;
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
		release_function = (void (*)(void *))haxeon_native_symbol(entry->function->control->handle,release_name);
		if( release_function == NULL ) hl_error("Could not resolve ordinary C UTF-8 release symbol");
		release_function(pointer);
	} else if( strcmp(ownership_text,"borrowed") != 0 )
		hl_error("Ordinary C UTF-8 result has no ownership policy");
	free(ownership_text);
	free(release_name);
	if( !valid_utf8 ) hl_error("Ordinary C UTF-8 result is invalid or exceeds 16 MiB");
	return result;
}
