#define HL_GC_WRITE_FAMILY "runtime/native_call"
#include "native_call_internal.h"

char *haxeon_native_string( const vbyte *bytes, int length ) {
	if( bytes == NULL || length < 0 ) return NULL;
	if( memchr(bytes,0,(size_t)length) != NULL ) return NULL;
	char *result = (char *)malloc((size_t)length + 1);
	if( result == NULL ) return NULL;
	if( length > 0 ) memcpy(result,bytes,(size_t)length);
	result[length] = 0;
	return result;
}

int haxeon_native_utf8_size( const char *value ) {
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

void haxeon_native_pointer_finalize( void *value ) {
	haxeon_native_pointer *pointer = (haxeon_native_pointer *)value;
	if( pointer->value != NULL && pointer->release != NULL ) pointer->release(pointer->value);
	pointer->value = NULL;
	pointer->release = NULL;
	haxeon_native_release_control(pointer->control);
	pointer->control = NULL;
}

haxeon_native_pointer *haxeon_native_pointer_wrap_owned( void *value, haxeon_native_cached_call *entry, const char *release_name ) {
	if( value == NULL || entry == NULL || release_name == NULL || release_name[0] == 0 )
		hl_error("Owned ordinary C pointer has an invalid slot or release descriptor");
	void (*release)(void *);
	release = (void (*)(void *))haxeon_native_symbol(entry->function->control->handle,release_name);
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

HL_PRIM haxeon_native_pointer *HL_NAME(structGetPointer)( hx_bytes *bytes, int offset, bool nullable ) {
	hx_bytes_bounds(bytes,offset,sizeof(void *));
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
DEFINE_PRIM(_ABSTRACT(native_pointer),structGetPointer,_ABSTRACT(hx_bytes) _I32 _BOOL);

HL_PRIM void HL_NAME(structSetPointer)( hx_bytes *bytes, int offset, haxeon_native_pointer *pointer, bool nullable ) {
	hx_bytes_bounds(bytes,offset,sizeof(void *));
	void *value = NULL;
	if( pointer == NULL ) {
		if( !nullable ) hl_error("Cannot assign NULL to a non-null HXI structure pointer field");
	} else {
		if( pointer->value == NULL ) hl_error("Cannot assign a closed native pointer to an HXI structure field");
		value = pointer->value;
	}
	memcpy(bytes->data + offset,&value,sizeof(value));
}
DEFINE_PRIM(_VOID,structSetPointer,_ABSTRACT(hx_bytes) _I32 _ABSTRACT(native_pointer) _BOOL);

HL_PRIM void HL_NAME(structSetBorrowedBytes)( hx_bytes *bytes, int offset, hx_bytes *value ) {
	hx_bytes_bounds(bytes,offset,sizeof(void *));
	if( value == NULL ) hl_error("Cannot assign NULL to a borrowed HXI structure array");
	hx_bytes_borrow_set(bytes,offset,value);
}
DEFINE_PRIM(_VOID,structSetBorrowedBytes,_ABSTRACT(hx_bytes) _I32 _ABSTRACT(hx_bytes));

HL_PRIM vstring *HL_NAME(structGetUtf8)( hx_bytes *bytes, int offset, bool nullable ) {
	hx_bytes_bounds(bytes,offset,sizeof(void *));
	const char *value = NULL;
	memcpy(&value,bytes->data + offset,sizeof(value));
	if( value == NULL ) {
		if( nullable ) return NULL;
		hl_error("Non-null HXI UTF-8 structure field contains NULL");
	}
	if( haxeon_native_utf8_size(value) < 0 ) hl_error("HXI structure field contains invalid UTF-8");
	return hx_string_from_utf8(value);
}
DEFINE_PRIM(_STRING,structGetUtf8,_ABSTRACT(hx_bytes) _I32 _BOOL);

HL_PRIM void HL_NAME(structSetUtf8)( hx_bytes *bytes, int offset, vstring *input, bool nullable ) {
	hx_bytes_bounds(bytes,offset,sizeof(void *));
	if( input == NULL && !nullable ) hl_error("Cannot assign NULL to a non-null HXI UTF-8 structure field");
	const char *value = NULL;
	int length = 0;
	if( input != NULL ) {
		value = hx_string_utf8(input);
		length = haxeon_native_utf8_size(value);
		if( length < 0 || memchr(value,0,(size_t)length) != NULL ) hl_error("HXI UTF-8 structure field is invalid");
	}
	hx_bytes_owned_utf8_set(bytes,offset,value,length);
}
DEFINE_PRIM(_VOID,structSetUtf8,_ABSTRACT(hx_bytes) _I32 _STRING _BOOL);

HL_PRIM haxeon_native_pointer *HL_NAME(native_pointer_owned_from_slot)( hx_bytes *bytes, int offset, vstring *library, vstring *symbol,
	vstring *signature, vstring *release, bool nullable ) {
	if( bytes == NULL || library == NULL || symbol == NULL || signature == NULL || release == NULL )
		hl_error("Owned ordinary C pointer slot has an invalid descriptor");
	hx_bytes_bounds(bytes,offset,sizeof(void *));
	void *value;
	memcpy(&value,bytes->data + offset,sizeof(value));
	if( value == NULL ) {
		if( nullable ) return NULL;
		hl_error("Non-null ordinary C output pointer returned NULL");
	}
	const char *converted = hx_string_utf8(library);
	char *library_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = hx_string_utf8(symbol);
	char *symbol_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = hx_string_utf8(signature);
	char *signature_text = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	converted = hx_string_utf8(release);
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
DEFINE_PRIM(_ABSTRACT(native_pointer),native_pointer_owned_from_slot,_ABSTRACT(hx_bytes) _I32 _STRING _STRING _STRING _STRING _BOOL);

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

bool haxeon_native_pointer_close_internal( haxeon_native_pointer *pointer ) {
	if( pointer == NULL || pointer->value == NULL || pointer->release == NULL ) return false;
	pointer->release(pointer->value);
	pointer->value = NULL;
	pointer->release = NULL;
	haxeon_native_release_control(pointer->control);
	pointer->control = NULL;
	return true;
}

HL_PRIM bool HL_NAME(native_pointer_close)( haxeon_native_pointer *pointer ) {
	return haxeon_native_pointer_close_internal(pointer);
}
DEFINE_PRIM(_BOOL,native_pointer_close,_ABSTRACT(native_pointer));

HL_PRIM bool HL_NAME(native_pointer_is_closed)( haxeon_native_pointer *pointer ) {
	return pointer == NULL || pointer->value == NULL;
}
DEFINE_PRIM(_BOOL,native_pointer_is_closed,_ABSTRACT(native_pointer));
