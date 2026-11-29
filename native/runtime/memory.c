#include "runtime.h"

HL_PRIM vbyte *HL_NAME(native_alloc)( int size ) {
	if( size <= 0 ) hl_error("Native memory allocation size must be positive");
	void *memory = malloc((size_t)size);
	if( memory == NULL ) hl_error("Native memory allocation failed");
	return (vbyte *)memory;
}
DEFINE_PRIM(_BYTES,native_alloc,_I32);

HL_PRIM void HL_NAME(native_free)( vbyte *pointer ) {
	free(pointer);
}
DEFINE_PRIM(_VOID,native_free,_BYTES);
