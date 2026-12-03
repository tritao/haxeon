#include "runtime.h"

/* A direct C call reads a Bytes argument's data pointer at this offset (HlLoweringDecisions.BYTES_DATA_OFFSET), as compiled
   code reads a String's characters. */
_Static_assert(sizeof(void*) != 8 || offsetof(realtime_bytes, data) == 8,
	"realtime_bytes.data moved: update HlLoweringDecisions.BYTES_DATA_OFFSET");

// The object, zeroed: no data, no owner, no UTF-8 copies.
static realtime_bytes *realtime_bytes_alloc( void ) {
	return (realtime_bytes *)hl_gc_alloc_gen(&hlt_abstract,sizeof(realtime_bytes),MEM_KIND_RAW | MEM_ZERO);
}

realtime_bytes *realtime_bytes_make( int length ) {
	if( length < 0 ) hl_error("Negative byte length");
	// the data first: the object is then the last allocation, and its stores need no barrier
	vbyte *data = length == 0 ? NULL : (vbyte *)hl_gc_alloc_gen(&hlt_bytes,length,MEM_KIND_NOPTR | MEM_ZERO);
	realtime_bytes *bytes = realtime_bytes_alloc();
	bytes->data = data;
	bytes->length = length;
	return bytes;
}

realtime_bytes *realtime_bytes_wrap( vbyte *data, int length ) {
	realtime_bytes *bytes = realtime_bytes_alloc();
	bytes->data = data;
	bytes->length = length;
	return bytes;
}

void realtime_bytes_bounds( realtime_bytes *bytes, int position, int length ) {
	if( bytes == NULL || position < 0 || length < 0 || position > bytes->length - length )
		hl_error("Bytes access out of bounds");
}

HL_PRIM realtime_bytes *HL_NAME(__bytes_view)( realtime_bytes *bytes, int offset, int length ) {
	realtime_bytes_bounds(bytes,offset,length);
	realtime_bytes *result = realtime_bytes_alloc();
	result->data = length == 0 ? NULL : bytes->data + offset;
	result->length = length;
	result->owner = bytes;
	return result;
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),__bytes_view,_ABSTRACT(realtime_bytes) _I32 _I32);

HL_PRIM realtime_bytes *HL_NAME(structWithRoots)( realtime_bytes *bytes, varray *roots ) {
	if( bytes == NULL || roots == NULL || roots->size < 1 || hl_type_size(roots->at) != (int)sizeof(void *) )
		hl_error("HXI structure root storage is invalid");
	realtime_bytes *result = HL_NAME(__bytes_view)(bytes,0,bytes->length);
	hl_gc_store_ref(&result->roots,roots,&hlt_array);
	return result;
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),structWithRoots,_ABSTRACT(realtime_bytes) _ARR);

HL_PRIM varray *HL_NAME(structGetRoots)( realtime_bytes *bytes ) {
	if( bytes == NULL || bytes->roots == NULL ) hl_error("HXI structure has no managed root storage");
	return bytes->roots;
}
DEFINE_PRIM(_ARR,structGetRoots,_ABSTRACT(realtime_bytes));

HL_PRIM realtime_bytes *HL_NAME(__bytes_alloc)( int length ) {
	return realtime_bytes_make(length);
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),__bytes_alloc,_I32);

vstring *realtime_string_from_utf8( const char *utf8 ) {
	int chars = hl_utf8_length((const vbyte *)utf8, 0);
	uchar *output;
	vstring *result = realtime_string_alloc(chars,&output);
	result->length = hl_from_utf8(output, chars, utf8);
	return result;
}

/* Read once per native-library instance; concurrent first calls may cache the same value. */
static atomic_int realtime_bytes_ascii_mode = -1;
static bool realtime_bytes_ascii_enabled( void ) {
	int mode = atomic_load_explicit(&realtime_bytes_ascii_mode,memory_order_relaxed);
	if( mode < 0 ) {
		const char *option = getenv("HL_TEXT_ASCII");
		mode = option == NULL || strcmp(option,"0") != 0;
		atomic_store_explicit(&realtime_bytes_ascii_mode,mode,memory_order_relaxed);
	}
	return mode != 0;
}

/* Decodes `length` UTF-8 bytes, which must not contain NUL. */
static vstring *realtime_string_from_utf8_bytes( const vbyte *data, int length ) {
	if( length > 0 && memchr(data,0,(size_t)length) != NULL )
		hl_error("HashLink String cannot contain NUL; use Bytes for binary data");
	if( length <= 128 && realtime_bytes_ascii_enabled() ) {
		// Snapshot before allocating: GC/finalizers and allocation callbacks may invalidate or mutate the source.
		vbyte snapshot[128];
		if( length > 0 ) memcpy(snapshot,data,(size_t)length);
		unsigned int bits = 0;
		for( int i = 0; i < length; i++ ) bits |= snapshot[i];
		if( (bits & 0x80) == 0 ) {
			uchar *output;
			vstring *result = realtime_string_alloc(length,&output);
			for( int i = 0; i < length; i++ ) output[i] = (uchar)snapshot[i];
			return result;
		}
	}
	char *utf8 = (char *)malloc((size_t)length + 1);
	if( utf8 == NULL ) hl_error("Could not allocate byte string");
	if( length > 0 ) memcpy(utf8, data, (size_t)length);
	utf8[length] = 0;
	vstring *result = realtime_string_from_utf8(utf8);
	free(utf8);
	return result;
}

/* The UTF-8 size of `value`, encoded as HashLink's hl_utf16_to_utf8 (and so Bytes.ofString) encodes it. */
static int realtime_string_utf8_size( vstring *value ) {
	const uchar *c = value->bytes, *end = c + value->length;
	int size = 0;
	while( c < end ) {
		unsigned int v = (unsigned int)*c++;
		if( v < 0x80 ) size++;
		else if( v < 0x800 ) size += 2;
		else if( v >= 0xD800 && v <= 0xDFFF ) { size += 4; c++; }
		else size += 3;
	}
	return size;
}

HL_PRIM int HL_NAME(__string_utf8_length)( vstring *value ) {
	return value == NULL ? 0 : realtime_string_utf8_size(value);
}
DEFINE_PRIM(_I32,__string_utf8_length,_STRING);

/* Writes the UTF-8 of `value` into `bytes` at `pos`, with no intermediate copy; __string_utf8_length gives its size. */
HL_PRIM void HL_NAME(__bytes_set_utf8)( realtime_bytes *bytes, int pos, vstring *value ) {
	if( value == NULL ) return;
	int size = realtime_string_utf8_size(value);
	realtime_bytes_bounds(bytes, pos, size);
	vbyte *out = bytes->data + pos;
	const uchar *c = value->bytes, *end = c + value->length;
	while( c < end ) {
		unsigned int v = (unsigned int)*c++;
		if( v < 0x80 ) *out++ = (vbyte)v;
		else if( v < 0x800 ) {
			*out++ = (vbyte)(0xC0 | (v >> 6));
			*out++ = (vbyte)(0x80 | (v & 63));
		} else if( v >= 0xD800 && v <= 0xDFFF ) {
			int k = ((((int)v - 0xD800) << 10) | (((int)*c++) - 0xDC00)) + 0x10000;
			*out++ = (vbyte)(0xF0 | (k >> 18));
			*out++ = (vbyte)(0x80 | ((k >> 12) & 63));
			*out++ = (vbyte)(0x80 | ((k >> 6) & 63));
			*out++ = (vbyte)(0x80 | (k & 63));
		} else {
			*out++ = (vbyte)(0xE0 | (v >> 12));
			*out++ = (vbyte)(0x80 | ((v >> 6) & 63));
			*out++ = (vbyte)(0x80 | (v & 63));
		}
	}
}
DEFINE_PRIM(_VOID,__bytes_set_utf8,_ABSTRACT(realtime_bytes) _I32 _STRING);

HL_PRIM realtime_bytes *HL_NAME(__bytes_of_string)( vstring *value ) {
	const char *utf8 = value == NULL ? "" : realtime_string_utf8(value);
	int length = (int)strlen(utf8);
	realtime_bytes *bytes = realtime_bytes_make(length);
	if( length > 0 ) memcpy(bytes->data, utf8, (size_t)length);
	return bytes;
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),__bytes_of_string,_STRING);

HL_PRIM realtime_bytes *HL_NAME(structUtf8Copy)( vstring *value ) {
	if( value == NULL ) hl_error("Cannot pack a NULL HXI UTF-8 array element");
	const char *utf8 = realtime_string_utf8(value);
	size_t length = strlen(utf8);
	if( length >= 0x7FFFFFFF ) hl_error("HXI UTF-8 array element is too large");
	realtime_bytes *bytes = realtime_bytes_make((int)length + 1);
	memcpy(bytes->data,utf8,length);
	bytes->data[length] = 0;
	return bytes;
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),structUtf8Copy,_STRING);

HL_PRIM int HL_NAME(__bytes_length)( realtime_bytes *bytes ) { return bytes == NULL ? 0 : bytes->length; }
DEFINE_PRIM(_I32,__bytes_length,_ABSTRACT(realtime_bytes));
HL_PRIM vbyte *HL_NAME(__bytes_get_data)( realtime_bytes *bytes ) { return bytes == NULL ? NULL : bytes->data; }
DEFINE_PRIM(_BYTES,__bytes_get_data,_ABSTRACT(realtime_bytes));
/* Whether `length` bytes at `position` are inside `bytes`, which Haxe's accessors read or write. */
static bool realtime_bytes_in_range( realtime_bytes *bytes, int position, int length ) {
	if( bytes == NULL ) hl_null_access();
	return position >= 0 && length >= 0 && position <= bytes->length - length;
}

/* The byte at `position`, or -1 outside the bytes, which no byte is: std.bytes.BytesBounds.get throws on it. */
HL_PRIM int HL_NAME(__bytes_get)( realtime_bytes *bytes, int position ) {
	return realtime_bytes_in_range(bytes, position, 1) ? bytes->data[position] : -1;
}
DEFINE_PRIM(_I32,__bytes_get,_ABSTRACT(realtime_bytes) _I32);

/* Writes nothing and returns false outside the bytes; the caller throws Haxe's OutsideBounds. */
HL_PRIM bool HL_NAME(__bytes_try_blit)( realtime_bytes *destination, int position,
    realtime_bytes *source, int source_position, int length ) {
	if( !realtime_bytes_in_range(destination, position, length)
		|| !realtime_bytes_in_range(source, source_position, length) ) return false;
	if( length > 0 ) memmove(destination->data + position,
		source->data + source_position, (size_t)length);
	return true;
}
DEFINE_PRIM(_BOOL,__bytes_try_blit,_ABSTRACT(realtime_bytes) _I32 _ABSTRACT(realtime_bytes) _I32 _I32);

HL_PRIM int HL_NAME(getI8)( realtime_bytes *bytes, int offset ) { int8_t value; realtime_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I32,getI8,_ABSTRACT(realtime_bytes) _I32);
HL_PRIM int HL_NAME(getU8)( realtime_bytes *bytes, int offset ) { uint8_t value; realtime_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I32,getU8,_ABSTRACT(realtime_bytes) _I32);
HL_PRIM int HL_NAME(getI16)( realtime_bytes *bytes, int offset ) { int16_t value; realtime_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I32,getI16,_ABSTRACT(realtime_bytes) _I32);
HL_PRIM int HL_NAME(getU16)( realtime_bytes *bytes, int offset ) { uint16_t value; realtime_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I32,getU16,_ABSTRACT(realtime_bytes) _I32);
HL_PRIM int HL_NAME(getI32)( realtime_bytes *bytes, int offset ) { int32_t value; realtime_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I32,getI32,_ABSTRACT(realtime_bytes) _I32);
HL_PRIM int64_t HL_NAME(getI64)( realtime_bytes *bytes, int offset ) { int64_t value; realtime_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I64,getI64,_ABSTRACT(realtime_bytes) _I32);
HL_PRIM double HL_NAME(getF32)( realtime_bytes *bytes, int offset ) { float value; realtime_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_F64,getF32,_ABSTRACT(realtime_bytes) _I32);
HL_PRIM double HL_NAME(getF64)( realtime_bytes *bytes, int offset ) { double value; realtime_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_F64,getF64,_ABSTRACT(realtime_bytes) _I32);

#define HAXEON_STRUCT_SET_INT(NAME,TYPE) HL_PRIM void HL_NAME(NAME)( realtime_bytes *bytes, int offset, int value ) { TYPE converted = (TYPE)value; realtime_bytes_bounds(bytes,offset,sizeof(converted)); memcpy(bytes->data + offset,&converted,sizeof(converted)); }
HAXEON_STRUCT_SET_INT(setI8,int8_t)
HAXEON_STRUCT_SET_INT(setU8,uint8_t)
HAXEON_STRUCT_SET_INT(setI16,int16_t)
HAXEON_STRUCT_SET_INT(setU16,uint16_t)
HAXEON_STRUCT_SET_INT(setI32,int32_t)
HL_PRIM void HL_NAME(setI64)( realtime_bytes *bytes, int offset, int64_t value ) { realtime_bytes_bounds(bytes,offset,sizeof(value)); memcpy(bytes->data + offset,&value,sizeof(value)); }
DEFINE_PRIM(_VOID,setI64,_ABSTRACT(realtime_bytes) _I32 _I64);
HL_PRIM void HL_NAME(setF32)( realtime_bytes *bytes, int offset, double value ) { float converted = (float)value; realtime_bytes_bounds(bytes,offset,sizeof(converted)); memcpy(bytes->data + offset,&converted,sizeof(converted)); }
DEFINE_PRIM(_VOID,setF32,_ABSTRACT(realtime_bytes) _I32 _F64);
HL_PRIM void HL_NAME(setF64)( realtime_bytes *bytes, int offset, double value ) { realtime_bytes_bounds(bytes,offset,sizeof(value)); memcpy(bytes->data + offset,&value,sizeof(value)); }
DEFINE_PRIM(_VOID,setF64,_ABSTRACT(realtime_bytes) _I32 _F64);

HL_PRIM int HL_NAME(__bytes_get_i32)( realtime_bytes *bytes, int position ) {
	if( !realtime_bytes_in_range(bytes, position, 4) ) return 0;
	return (int)((unsigned int)bytes->data[position]
		| ((unsigned int)bytes->data[position + 1] << 8)
		| ((unsigned int)bytes->data[position + 2] << 16)
		| ((unsigned int)bytes->data[position + 3] << 24));
}
DEFINE_PRIM(_I32,__bytes_get_i32,_ABSTRACT(realtime_bytes) _I32);
HL_PRIM double HL_NAME(__bytes_get_float)( realtime_bytes *bytes, int position ) {
	float value;
	if( !realtime_bytes_in_range(bytes, position, sizeof(value)) ) return 0;
	memcpy(&value, bytes->data + position, sizeof(value));
	return value;
}
DEFINE_PRIM(_F64,__bytes_get_float,_ABSTRACT(realtime_bytes) _I32);
HL_PRIM double HL_NAME(__bytes_get_double)( realtime_bytes *bytes, int position ) {
	double value;
	if( !realtime_bytes_in_range(bytes, position, sizeof(value)) ) return 0;
	memcpy(&value, bytes->data + position, sizeof(value));
	return value;
}
DEFINE_PRIM(_F64,__bytes_get_double,_ABSTRACT(realtime_bytes) _I32);
HL_PRIM bool HL_NAME(__bytes_try_set)( realtime_bytes *bytes, int position, int value ) {
	if( !realtime_bytes_in_range(bytes, position, 1) ) return false;
	bytes->data[position] = (vbyte)value;
	return true;
}
DEFINE_PRIM(_BOOL,__bytes_try_set,_ABSTRACT(realtime_bytes) _I32 _I32);
HL_PRIM bool HL_NAME(__bytes_try_set_i32)( realtime_bytes *bytes, int position, int value ) {
	if( !realtime_bytes_in_range(bytes, position, 4) ) return false;
	for( int i = 0; i < 4; i++ ) bytes->data[position + i] = (vbyte)(value >> (i * 8));
	return true;
}
DEFINE_PRIM(_BOOL,__bytes_try_set_i32,_ABSTRACT(realtime_bytes) _I32 _I32);
HL_PRIM bool HL_NAME(__bytes_try_set_float)( realtime_bytes *bytes, int position, double value ) {
	float converted = (float)value;
	if( !realtime_bytes_in_range(bytes, position, sizeof(converted)) ) return false;
	memcpy(bytes->data + position, &converted, sizeof(converted));
	return true;
}
DEFINE_PRIM(_BOOL,__bytes_try_set_float,_ABSTRACT(realtime_bytes) _I32 _F64);
HL_PRIM bool HL_NAME(__bytes_try_set_double)( realtime_bytes *bytes, int position, double value ) {
	if( !realtime_bytes_in_range(bytes, position, sizeof(value)) ) return false;
	memcpy(bytes->data + position, &value, sizeof(value));
	return true;
}
DEFINE_PRIM(_BOOL,__bytes_try_set_double,_ABSTRACT(realtime_bytes) _I32 _F64);
/* The unchecked forms of the __bytes_try_* writers, which bytecode compiled before them still imports. */
HL_PRIM void HL_NAME(__bytes_blit)( realtime_bytes *destination, int position,
    realtime_bytes *source, int source_position, int length ) {
	realtime_bytes_bounds(destination, position, length);
	realtime_bytes_bounds(source, source_position, length);
	if( length > 0 ) memmove(destination->data + position,
		source->data + source_position, (size_t)length);
}
DEFINE_PRIM(_VOID,__bytes_blit,_ABSTRACT(realtime_bytes) _I32 _ABSTRACT(realtime_bytes) _I32 _I32);

HL_PRIM void HL_NAME(__bytes_set)( realtime_bytes *bytes, int position, int value ) {
	realtime_bytes_bounds(bytes, position, 1);
	bytes->data[position] = (vbyte)value;
}
DEFINE_PRIM(_VOID,__bytes_set,_ABSTRACT(realtime_bytes) _I32 _I32);
HL_PRIM void HL_NAME(__bytes_set_i32)( realtime_bytes *bytes, int position, int value ) {
	realtime_bytes_bounds(bytes, position, 4);
	for( int i = 0; i < 4; i++ ) bytes->data[position + i] = (vbyte)(value >> (i * 8));
}
DEFINE_PRIM(_VOID,__bytes_set_i32,_ABSTRACT(realtime_bytes) _I32 _I32);

static bool realtime_bytes_owned_utf8_overlaps( int field_offset, int offset, int length ) {
	return field_offset < offset + length && field_offset + (int)sizeof(void *) > offset;
}

static void realtime_bytes_owned_utf8_check_range( realtime_bytes *bytes, int offset, int length ) {
	for( int index = 0; index < bytes->owned_utf8_count; index++ ) {
		int field_offset = bytes->owned_utf8[index].offset;
		if( realtime_bytes_owned_utf8_overlaps(field_offset,offset,length)
			&& (field_offset < offset || field_offset + (int)sizeof(void *) > offset + length) )
			hl_error("HXI structure operation splits an owned UTF-8 field");
	}
}

// The list of UTF-8 copies, grown to hold `capacity`: a raw block, so the copies it points to stay alive.
static void realtime_bytes_owned_utf8_reserve( realtime_bytes *bytes, int capacity ) {
	if( capacity <= bytes->owned_utf8_capacity ) return;
	if( capacity < bytes->owned_utf8_capacity * 2 ) capacity = bytes->owned_utf8_capacity * 2;
	realtime_bytes_owned_utf8 *grown = (realtime_bytes_owned_utf8 *)hl_gc_alloc_gen(&hlt_abstract,
		(int)((size_t)capacity * sizeof(*grown)),MEM_KIND_RAW | MEM_ZERO);
	if( bytes->owned_utf8_count > 0 ) memcpy(grown,bytes->owned_utf8,(size_t)bytes->owned_utf8_count * sizeof(*grown));
	hl_gc_store_ref(&bytes->owned_utf8,grown,&hlt_abstract);
	bytes->owned_utf8_capacity = capacity;
}

// A copy of the `length` bytes at `value` and a NUL, in a block of the collector's without pointers (NULL for NULL).
static char *realtime_bytes_owned_utf8_clone( const char *value, int length ) {
	if( value == NULL ) return NULL;
	char *copy = (char *)hl_gc_alloc_gen(&hlt_bytes,length + 1,MEM_KIND_NOPTR);
	memcpy(copy,value,(size_t)length);
	copy[length] = 0;
	return copy;
}

static void realtime_bytes_owned_utf8_remove_range( realtime_bytes *bytes, int offset, int length ) {
	int write = 0;
	for( int index = 0; index < bytes->owned_utf8_count; index++ ) {
		realtime_bytes_owned_utf8 entry = bytes->owned_utf8[index];
		if( realtime_bytes_owned_utf8_overlaps(entry.offset,offset,length) ) continue;
		bytes->owned_utf8[write++] = entry;
	}
	bytes->owned_utf8_count = write;
}

// Points the field at `offset` at `copy`, a copy of the collector's, and keeps it, in place of the one there was.
static void realtime_bytes_owned_utf8_keep( realtime_bytes *bytes, int offset, char *copy ) {
	for( int index = 0; index < bytes->owned_utf8_count; index++ ) {
		if( bytes->owned_utf8[index].offset != offset ) continue;
		hl_gc_store_ref(&bytes->owned_utf8[index].value,copy,&hlt_bytes);
		memcpy(bytes->data + offset,&copy,sizeof(copy));
		return;
	}
	realtime_bytes_owned_utf8_reserve(bytes,bytes->owned_utf8_count + 1);
	bytes->owned_utf8[bytes->owned_utf8_count].offset = offset;
	hl_gc_store_ref(&bytes->owned_utf8[bytes->owned_utf8_count].value,copy,&hlt_bytes);
	bytes->owned_utf8_count++;
	memcpy(bytes->data + offset,&copy,sizeof(copy));
}

void realtime_bytes_owned_utf8_set( realtime_bytes *bytes, int offset, const char *value, int length ) {
	realtime_bytes_owned_utf8_keep(bytes,offset,realtime_bytes_owned_utf8_clone(value,length));
}

HL_PRIM realtime_bytes *HL_NAME(__bytes_sub)( realtime_bytes *bytes, int position, int length ) {
	realtime_bytes_bounds(bytes, position, length);
	realtime_bytes *result = realtime_bytes_make(length);
	if( length > 0 ) memcpy(result->data, bytes->data + position, (size_t)length);
	return result;
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),__bytes_sub,_ABSTRACT(realtime_bytes) _I32 _I32);

HL_PRIM realtime_bytes *HL_NAME(structSlice)( realtime_bytes *bytes, int offset, int length ) {
	realtime_bytes_bounds(bytes,offset,length);
	realtime_bytes_owned_utf8_check_range(bytes,offset,length);
	realtime_bytes *result = realtime_bytes_make(length);
	if( length > 0 ) memcpy(result->data,bytes->data + offset,(size_t)length);
	for( int index = 0; index < bytes->owned_utf8_count; index++ ) {
		realtime_bytes_owned_utf8 entry = bytes->owned_utf8[index];
		if( entry.offset < offset || entry.offset + (int)sizeof(void *) > offset + length ) continue;
		// the copies are the collector's and never written: the slice shares them
		realtime_bytes_owned_utf8_keep(result,entry.offset - offset,entry.value);
	}
	return result;
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),structSlice,_ABSTRACT(realtime_bytes) _I32 _I32);

HL_PRIM void HL_NAME(structCopy)( realtime_bytes *bytes, int offset, realtime_bytes *value, int length ) {
	realtime_bytes_bounds(bytes,offset,length);
	realtime_bytes_bounds(value,0,length);
	realtime_bytes_owned_utf8_check_range(bytes,offset,length);
	// Plain records need no ownership snapshot. Views may share backing storage.
	if( bytes->owned_utf8_count == 0 && value->owned_utf8_count == 0 ) {
		if( length > 0 ) memmove(bytes->data + offset,value->data,(size_t)length);
		return;
	}
	realtime_bytes *snapshot = HL_NAME(structSlice)(value,0,length);
	realtime_bytes_owned_utf8_reserve(bytes,bytes->owned_utf8_count + snapshot->owned_utf8_count);
	realtime_bytes_owned_utf8_remove_range(bytes,offset,length);
	if( length > 0 ) memcpy(bytes->data + offset,snapshot->data,(size_t)length);
	for( int index = 0; index < snapshot->owned_utf8_count; index++ ) {
		realtime_bytes_owned_utf8 *entry = &snapshot->owned_utf8[index];
		int target_offset = offset + entry->offset;
		realtime_bytes_owned_utf8_keep(bytes,target_offset,entry->value);
	}
}
DEFINE_PRIM(_VOID,structCopy,_ABSTRACT(realtime_bytes) _I32 _ABSTRACT(realtime_bytes) _I32);

HL_PRIM realtime_bytes *HL_NAME(structCopyPointer)( realtime_bytes *bytes, int pointer_offset, int length_offset, int length_bytes ) {
	realtime_bytes_bounds(bytes,pointer_offset,sizeof(void *));
	realtime_bytes_bounds(bytes,length_offset,length_bytes);
	void *pointer = NULL;
	uint64_t length = 0;
	memcpy(&pointer,bytes->data + pointer_offset,sizeof(pointer));
	if( length_bytes == 4 ) {
		uint32_t value;
		memcpy(&value,bytes->data + length_offset,sizeof(value));
		length = value;
	} else if( length_bytes == 8 ) {
		memcpy(&length,bytes->data + length_offset,sizeof(length));
	} else {
		hl_error("HXI borrowed buffer length must be 32 or 64 bits");
	}
	if( length > 268435456 ) hl_error("HXI borrowed buffer exceeds the safety limit");
	if( pointer == NULL && length != 0 ) hl_error("HXI borrowed buffer contains NULL with a non-zero length");
	realtime_bytes *result = realtime_bytes_make((int)length);
	if( length != 0 ) memcpy(result->data,pointer,(size_t)length);
	return result;
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),structCopyPointer,_ABSTRACT(realtime_bytes) _I32 _I32 _I32);
HL_PRIM int HL_NAME(__bytes_compare)( realtime_bytes *left, realtime_bytes *right ) {
	int common = left->length < right->length ? left->length : right->length;
	int compared = common == 0 ? 0 : memcmp(left->data, right->data, (size_t)common);
	return compared != 0 ? compared : left->length - right->length;
}
DEFINE_PRIM(_I32,__bytes_compare,_ABSTRACT(realtime_bytes) _ABSTRACT(realtime_bytes));
HL_PRIM vstring *HL_NAME(__bytes_to_string)( realtime_bytes *bytes ) {
	return realtime_string_from_utf8_bytes(bytes->data, bytes->length);
}
DEFINE_PRIM(_STRING,__bytes_to_string,_ABSTRACT(realtime_bytes));

HL_PRIM vstring *HL_NAME(__bytes_get_string)( realtime_bytes *bytes, int position, int length ) {
	realtime_bytes_bounds(bytes, position, length);
	return realtime_string_from_utf8_bytes(bytes->data + position, length);
}
DEFINE_PRIM(_STRING,__bytes_get_string,_ABSTRACT(realtime_bytes) _I32 _I32);

HL_PRIM varray *HL_NAME(__sys_args)( void ) {
	varray *result = hl_alloc_array(hl_string_type, hl_setup.sys_nargs);
	vstring **arguments = hl_aptr(result, vstring *);
	for( int index = 0; index < hl_setup.sys_nargs; index++ ) {
#ifdef HL_WIN
		hl_gc_store_ref(&arguments[index],realtime_string_of_ustr((const uchar *)hl_setup.sys_args[index]),hl_string_type);
#else
		hl_gc_store_ref(&arguments[index],realtime_string_from_utf8(hl_setup.sys_args[index]),hl_string_type);
#endif
	}
	return result;
}
DEFINE_PRIM(_ARR,__sys_args,_NO_ARG);

DEFINE_PRIM(_VOID,setI8,_ABSTRACT(realtime_bytes) _I32 _I32);
DEFINE_PRIM(_VOID,setU8,_ABSTRACT(realtime_bytes) _I32 _I32);
DEFINE_PRIM(_VOID,setI16,_ABSTRACT(realtime_bytes) _I32 _I32);
DEFINE_PRIM(_VOID,setU16,_ABSTRACT(realtime_bytes) _I32 _I32);
DEFINE_PRIM(_VOID,setI32,_ABSTRACT(realtime_bytes) _I32 _I32);
