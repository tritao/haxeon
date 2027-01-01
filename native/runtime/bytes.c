#define HL_GC_WRITE_FAMILY "runtime/bytes"
#include "runtime.h"

/* A direct C call reads a Bytes argument's data pointer at this offset (HlLoweringDecisions.BYTES_DATA_OFFSET), as compiled
   code reads a String's characters. */
_Static_assert(sizeof(void*) != 8 || offsetof(hx_bytes, data) == 8,
	"hx_bytes.data moved: update HlLoweringDecisions.BYTES_DATA_OFFSET");

/* The words of the object that hold references, for the collector: it reads these alone, and rewrites them when it moves
   what they point to. `data` may point inside a block (a view) or at memory that is not the collector's; it follows a
   moved block either way, and the collector leaves the rest alone. */
static unsigned int hx_bytes_mark_bits[1] = {
	(1u << (offsetof(hx_bytes,data) / sizeof(void*))) |
	(1u << (offsetof(hx_bytes,kept) / sizeof(void*))) |
	(1u << (offsetof(hx_bytes,owner) / sizeof(void*))) |
	(1u << (offsetof(hx_bytes,roots) / sizeof(void*)))
};
static hl_type hx_bytes_type = { .kind = HABSTRACT, .abs_name = USTR("bytes"), .mark_bits = hx_bytes_mark_bits };

// The object, zeroed: no data, no owner, no UTF-8 copies.
static hx_bytes *hx_bytes_alloc( void ) {
	hx_bytes *bytes = (hx_bytes *)hl_gc_alloc_gen(&hx_bytes_type,sizeof(hx_bytes),MEM_KIND_DYNAMIC | MEM_ZERO);
	bytes->header = &hx_bytes_type;
	return bytes;
}

// A new Bytes of `length` bytes, its data allocated with `flags`.
static HL_INLINE hx_bytes *hx_bytes_new( int length, int flags ) {
	if( length < 0 ) hl_error_kind(HL_ERROR_INVALID_LENGTH, "Negative byte length");
	// the data first: the object is then the last allocation, and its stores need no barrier
	vbyte *data = length == 0 ? NULL : (vbyte *)hl_gc_alloc_gen(&hlt_bytes,length,flags);
	hx_bytes *bytes = hx_bytes_alloc();
	bytes->data = data;
	bytes->length = length;
	return bytes;
}

hx_bytes *hx_bytes_make( int length ) {
	return hx_bytes_new(length,MEM_KIND_NOPTR | MEM_ZERO);
}

/* From this size (the collector's page) data stays zeroed although it is about to be overwritten: only for a zeroed block this
   large does the collector ask for its memory at once (gc_zero_block), where filling one it did not would fault on every page,
   which costs more than the zeroing. A block of 1 MiB or more has a new mapping and is then not even filled. */
#define HX_BYTES_PREFAULTED (1 << 16)

hx_bytes *hx_bytes_make_uninitialized( int length ) {
	return hx_bytes_new(length,length >= HX_BYTES_PREFAULTED ? MEM_KIND_NOPTR | MEM_ZERO : MEM_KIND_NOPTR);
}

hx_bytes *hx_bytes_copy( const void *src, int length ) {
	hx_bytes *bytes = hx_bytes_make_uninitialized(length);
	if( length > 0 ) memcpy(bytes->data,src,(size_t)length);
	return bytes;
}

hx_bytes *hx_bytes_wrap( vbyte *data, int length ) {
	hx_bytes *bytes = hx_bytes_alloc();
	bytes->data = data;
	bytes->length = length;
	return bytes;
}

void hx_bytes_bounds( hx_bytes *bytes, int position, int length ) {
	if( bytes == NULL || position < 0 || length < 0 || position > bytes->length - length )
		hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "Bytes access out of bounds");
}

HL_PRIM hx_bytes *HL_NAME(__bytes_view)( hx_bytes *bytes, int offset, int length ) {
	hx_bytes_bounds(bytes,offset,length);
	hx_bytes *result = hx_bytes_alloc();
	result->data = length == 0 ? NULL : bytes->data + offset;
	result->length = length;
	result->owner = bytes;
	return result;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__bytes_view,_ABSTRACT(hx_bytes) _I32 _I32);

/* A structure's storage, which can keep the managed values its pointer fields borrow: here the bytes themselves, whose object
   has the slot (`roots`). It starts without them; generated code makes them when it first stores one. */
HL_PRIM hx_bytes *HL_NAME(structStorage)( hx_bytes *bytes ) {
	if( bytes == NULL ) hl_error("HXI structure storage is missing");
	return bytes;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),structStorage,_ABSTRACT(hx_bytes));

/* The managed values a structure's pointer fields borrow, by pointer-sized slot plus one, or null before it holds any. */
HL_PRIM varray *HL_NAME(structGetRoots)( hx_bytes *bytes ) {
	if( bytes == NULL ) hl_error("HXI structure storage is missing");
	return bytes->roots;
}
DEFINE_PRIM(_ARR,structGetRoots,_ABSTRACT(hx_bytes));

HL_PRIM void HL_NAME(structSetRoots)( hx_bytes *bytes, varray *roots ) {
	if( bytes == NULL || roots == NULL || hl_type_size(roots->at) != (int)sizeof(void *) )
		hl_error("HXI structure root storage is invalid");
	hl_gc_store_ref(&bytes->roots,roots,&hlt_array);
}
DEFINE_PRIM(_VOID,structSetRoots,_ABSTRACT(hx_bytes) _ARR);

HL_PRIM hx_bytes *HL_NAME(__bytes_alloc)( int length ) {
	return hx_bytes_make(length);
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__bytes_alloc,_I32);

HL_PRIM int HL_NAME(__string_utf8_length)( vstring *value ) {
	return hx_string_units(value);
}
DEFINE_PRIM(_I32,__string_utf8_length,_STRING);

/* Writes the UTF-8 of `value` into `bytes` at `pos`, with no intermediate copy; __string_utf8_length gives its size. */
HL_PRIM void HL_NAME(__bytes_set_utf8)( hx_bytes *bytes, int pos, vstring *value ) {
	if( value == NULL ) return;
	int length = hx_string_units(value);
	hx_bytes_bounds(bytes, pos, length);
	if( length > 0 ) memcpy(bytes->data + pos, hx_string_data(value), (size_t)length);
}
DEFINE_PRIM(_VOID,__bytes_set_utf8,_ABSTRACT(hx_bytes) _I32 _STRING);

HL_PRIM hx_bytes *HL_NAME(__bytes_of_string)( vstring *value ) {
	int length = hx_string_units(value);
	hx_bytes *bytes = hx_bytes_make_uninitialized(length);
	if( length > 0 ) memcpy(bytes->data, hx_string_data(value), (size_t)length);
	return bytes;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__bytes_of_string,_STRING);

/* The text's own UTF-8, in place: for reading alone, as a write would change the text. */
HL_PRIM hx_bytes *HL_NAME(__bytes_over_string)( vstring *value ) {
	hx_bytes *bytes = hx_bytes_alloc();
	bytes->length = hx_string_units(value);
	bytes->data = bytes->length == 0 ? NULL : (vbyte *)hx_string_data(value);
	bytes->owner = value;
	return bytes;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__bytes_over_string,_STRING);

HL_PRIM hx_bytes *HL_NAME(structUtf8Copy)( vstring *value ) {
	if( value == NULL ) hl_error("Cannot pack a NULL HXI UTF-8 array element");
	int length = hx_string_units(value);
	if( length < 0 || length >= 0x7FFFFFFF ) hl_error("HXI UTF-8 array element is too large");
	hx_bytes *bytes = hx_bytes_make_uninitialized(length + 1);
	if( length > 0 ) memcpy(bytes->data, hx_string_data(value), (size_t)length);
	bytes->data[length] = 0;
	return bytes;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),structUtf8Copy,_STRING);

HL_PRIM int HL_NAME(__bytes_length)( hx_bytes *bytes ) { return bytes == NULL ? 0 : bytes->length; }
DEFINE_PRIM(_I32,__bytes_length,_ABSTRACT(hx_bytes));
HL_PRIM vbyte *HL_NAME(__bytes_get_data)( hx_bytes *bytes ) { return bytes == NULL ? NULL : bytes->data; }
DEFINE_PRIM(_BYTES,__bytes_get_data,_ABSTRACT(hx_bytes));
/*
 * The memory of `bytes` while it still has its first `end` bytes, else NULL: an arena's chunk is empty once given back
 * (`__arena_release`). It asks each time, where the compiler takes `__bytes_length` of one Bytes to stay as it is.
 * Only for memory outside the collector's heap, which no compaction moves.
 */
HL_PRIM vbyte *HL_NAME(__bytes_held)( hx_bytes *bytes, int end ) {
	return bytes == NULL || end > bytes->length ? NULL : bytes->data;
}
DEFINE_PRIM(_BYTES,__bytes_held,_ABSTRACT(hx_bytes) _I32);
/* Whether `length` bytes at `position` are inside `bytes`, which Haxe's accessors read or write. */
static bool hx_bytes_in_range( hx_bytes *bytes, int position, int length ) {
	if( bytes == NULL ) hl_null_access();
	return position >= 0 && length >= 0 && position <= bytes->length - length;
}

/* The byte at `position`, or -1 outside the bytes, which no byte is: std.bytes.BytesBounds.get throws on it. */
HL_PRIM int HL_NAME(__bytes_get)( hx_bytes *bytes, int position ) {
	return hx_bytes_in_range(bytes, position, 1) ? bytes->data[position] : -1;
}
DEFINE_PRIM(_I32,__bytes_get,_ABSTRACT(hx_bytes) _I32);

/* Writes nothing and returns false outside the bytes; the caller throws Haxe's OutsideBounds. */
HL_PRIM bool HL_NAME(__bytes_try_blit)( hx_bytes *destination, int position,
    hx_bytes *source, int source_position, int length ) {
	if( !hx_bytes_in_range(destination, position, length)
		|| !hx_bytes_in_range(source, source_position, length) ) return false;
	if( length > 0 ) memmove(destination->data + position,
		source->data + source_position, (size_t)length);
	return true;
}
DEFINE_PRIM(_BOOL,__bytes_try_blit,_ABSTRACT(hx_bytes) _I32 _ABSTRACT(hx_bytes) _I32 _I32);

HL_PRIM int HL_NAME(getI8)( hx_bytes *bytes, int offset ) { int8_t value; hx_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I32,getI8,_ABSTRACT(hx_bytes) _I32);
HL_PRIM int HL_NAME(getU8)( hx_bytes *bytes, int offset ) { uint8_t value; hx_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I32,getU8,_ABSTRACT(hx_bytes) _I32);
HL_PRIM int HL_NAME(getI16)( hx_bytes *bytes, int offset ) { int16_t value; hx_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I32,getI16,_ABSTRACT(hx_bytes) _I32);
HL_PRIM int HL_NAME(getU16)( hx_bytes *bytes, int offset ) { uint16_t value; hx_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I32,getU16,_ABSTRACT(hx_bytes) _I32);
HL_PRIM int HL_NAME(getI32)( hx_bytes *bytes, int offset ) { int32_t value; hx_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I32,getI32,_ABSTRACT(hx_bytes) _I32);
HL_PRIM int64_t HL_NAME(getI64)( hx_bytes *bytes, int offset ) { int64_t value; hx_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_I64,getI64,_ABSTRACT(hx_bytes) _I32);
HL_PRIM double HL_NAME(getF32)( hx_bytes *bytes, int offset ) { float value; hx_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_F64,getF32,_ABSTRACT(hx_bytes) _I32);
HL_PRIM double HL_NAME(getF64)( hx_bytes *bytes, int offset ) { double value; hx_bytes_bounds(bytes,offset,sizeof(value)); memcpy(&value,bytes->data + offset,sizeof(value)); return value; }
DEFINE_PRIM(_F64,getF64,_ABSTRACT(hx_bytes) _I32);

#define HAXEON_STRUCT_SET_INT(NAME,TYPE) HL_PRIM void HL_NAME(NAME)( hx_bytes *bytes, int offset, int value ) { TYPE converted = (TYPE)value; hx_bytes_bounds(bytes,offset,sizeof(converted)); memcpy(bytes->data + offset,&converted,sizeof(converted)); }
HAXEON_STRUCT_SET_INT(setI8,int8_t)
HAXEON_STRUCT_SET_INT(setU8,uint8_t)
HAXEON_STRUCT_SET_INT(setI16,int16_t)
HAXEON_STRUCT_SET_INT(setU16,uint16_t)
HAXEON_STRUCT_SET_INT(setI32,int32_t)
HL_PRIM void HL_NAME(setI64)( hx_bytes *bytes, int offset, int64_t value ) { hx_bytes_bounds(bytes,offset,sizeof(value)); memcpy(bytes->data + offset,&value,sizeof(value)); }
DEFINE_PRIM(_VOID,setI64,_ABSTRACT(hx_bytes) _I32 _I64);
HL_PRIM void HL_NAME(setF32)( hx_bytes *bytes, int offset, double value ) { float converted = (float)value; hx_bytes_bounds(bytes,offset,sizeof(converted)); memcpy(bytes->data + offset,&converted,sizeof(converted)); }
DEFINE_PRIM(_VOID,setF32,_ABSTRACT(hx_bytes) _I32 _F64);
HL_PRIM void HL_NAME(setF64)( hx_bytes *bytes, int offset, double value ) { hx_bytes_bounds(bytes,offset,sizeof(value)); memcpy(bytes->data + offset,&value,sizeof(value)); }
DEFINE_PRIM(_VOID,setF64,_ABSTRACT(hx_bytes) _I32 _F64);

HL_PRIM int HL_NAME(__bytes_get_i32)( hx_bytes *bytes, int position ) {
	if( !hx_bytes_in_range(bytes, position, 4) ) return 0;
	return (int)((unsigned int)bytes->data[position]
		| ((unsigned int)bytes->data[position + 1] << 8)
		| ((unsigned int)bytes->data[position + 2] << 16)
		| ((unsigned int)bytes->data[position + 3] << 24));
}
DEFINE_PRIM(_I32,__bytes_get_i32,_ABSTRACT(hx_bytes) _I32);
HL_PRIM double HL_NAME(__bytes_get_float)( hx_bytes *bytes, int position ) {
	float value;
	if( !hx_bytes_in_range(bytes, position, sizeof(value)) ) return 0;
	memcpy(&value, bytes->data + position, sizeof(value));
	return value;
}
DEFINE_PRIM(_F64,__bytes_get_float,_ABSTRACT(hx_bytes) _I32);
HL_PRIM double HL_NAME(__bytes_get_double)( hx_bytes *bytes, int position ) {
	double value;
	if( !hx_bytes_in_range(bytes, position, sizeof(value)) ) return 0;
	memcpy(&value, bytes->data + position, sizeof(value));
	return value;
}
DEFINE_PRIM(_F64,__bytes_get_double,_ABSTRACT(hx_bytes) _I32);
HL_PRIM bool HL_NAME(__bytes_try_set)( hx_bytes *bytes, int position, int value ) {
	if( !hx_bytes_in_range(bytes, position, 1) ) return false;
	bytes->data[position] = (vbyte)value;
	return true;
}
DEFINE_PRIM(_BOOL,__bytes_try_set,_ABSTRACT(hx_bytes) _I32 _I32);
HL_PRIM bool HL_NAME(__bytes_try_set_i32)( hx_bytes *bytes, int position, int value ) {
	if( !hx_bytes_in_range(bytes, position, 4) ) return false;
	for( int i = 0; i < 4; i++ ) bytes->data[position + i] = (vbyte)(value >> (i * 8));
	return true;
}
DEFINE_PRIM(_BOOL,__bytes_try_set_i32,_ABSTRACT(hx_bytes) _I32 _I32);
HL_PRIM bool HL_NAME(__bytes_try_set_float)( hx_bytes *bytes, int position, double value ) {
	float converted = (float)value;
	if( !hx_bytes_in_range(bytes, position, sizeof(converted)) ) return false;
	memcpy(bytes->data + position, &converted, sizeof(converted));
	return true;
}
DEFINE_PRIM(_BOOL,__bytes_try_set_float,_ABSTRACT(hx_bytes) _I32 _F64);
HL_PRIM bool HL_NAME(__bytes_try_set_double)( hx_bytes *bytes, int position, double value ) {
	if( !hx_bytes_in_range(bytes, position, sizeof(value)) ) return false;
	memcpy(bytes->data + position, &value, sizeof(value));
	return true;
}
DEFINE_PRIM(_BOOL,__bytes_try_set_double,_ABSTRACT(hx_bytes) _I32 _F64);
/* The unchecked forms of the __bytes_try_* writers, which bytecode compiled before them still imports. */
HL_PRIM void HL_NAME(__bytes_blit)( hx_bytes *destination, int position,
    hx_bytes *source, int source_position, int length ) {
	hx_bytes_bounds(destination, position, length);
	hx_bytes_bounds(source, source_position, length);
	if( length > 0 ) memmove(destination->data + position,
		source->data + source_position, (size_t)length);
}
DEFINE_PRIM(_VOID,__bytes_blit,_ABSTRACT(hx_bytes) _I32 _ABSTRACT(hx_bytes) _I32 _I32);

HL_PRIM void HL_NAME(__bytes_set)( hx_bytes *bytes, int position, int value ) {
	hx_bytes_bounds(bytes, position, 1);
	bytes->data[position] = (vbyte)value;
}
DEFINE_PRIM(_VOID,__bytes_set,_ABSTRACT(hx_bytes) _I32 _I32);
HL_PRIM void HL_NAME(__bytes_set_i32)( hx_bytes *bytes, int position, int value ) {
	hx_bytes_bounds(bytes, position, 4);
	for( int i = 0; i < 4; i++ ) bytes->data[position + i] = (vbyte)(value >> (i * 8));
}
DEFINE_PRIM(_VOID,__bytes_set_i32,_ABSTRACT(hx_bytes) _I32 _I32);

static bool hx_bytes_kept_overlaps( int field_offset, int offset, int length ) {
	return field_offset < offset + length && field_offset + (int)sizeof(void *) > offset;
}

static void hx_bytes_kept_check_range( hx_bytes *bytes, int offset, int length ) {
	for( int index = 0; index < bytes->kept_count; index++ ) {
		int field_offset = bytes->kept[index].offset;
		if( hx_bytes_kept_overlaps(field_offset,offset,length)
			&& (field_offset < offset || field_offset + (int)sizeof(void *) > offset + length) )
			hl_error("HXI structure operation splits an owned UTF-8 field");
	}
}

/* The list of the pointers given to the structure's fields, grown to hold `capacity`: a raw block, which the collector
   reads conservatively, so what it points to stays alive and is never moved. The words written into the structure's data
   are not scanned, and a compaction could not rewrite them. */
static void hx_bytes_kept_reserve( hx_bytes *bytes, int capacity ) {
	if( capacity <= bytes->kept_capacity ) return;
	if( capacity < bytes->kept_capacity * 2 ) capacity = bytes->kept_capacity * 2;
	hx_bytes_kept_pointer *grown = (hx_bytes_kept_pointer *)hl_gc_alloc_gen(&hlt_abstract,
		(int)((size_t)capacity * sizeof(*grown)),MEM_KIND_RAW | MEM_ZERO);
	if( bytes->kept_count > 0 ) memcpy(grown,bytes->kept,(size_t)bytes->kept_count * sizeof(*grown));
	hl_gc_store_ref(&bytes->kept,grown,&hlt_abstract);
	bytes->kept_capacity = capacity;
}

// A copy of the `length` bytes at `value` and a NUL, in a block of the collector's without pointers (NULL for NULL).
static char *hx_bytes_utf8_clone( const char *value, int length ) {
	if( value == NULL ) return NULL;
	char *copy = (char *)hl_gc_alloc_gen(&hlt_bytes,length + 1,MEM_KIND_NOPTR);
	memcpy(copy,value,(size_t)length);
	copy[length] = 0;
	return copy;
}

static void hx_bytes_kept_remove_range( hx_bytes *bytes, int offset, int length ) {
	int write = 0;
	for( int index = 0; index < bytes->kept_count; index++ ) {
		hx_bytes_kept_pointer entry = bytes->kept[index];
		if( hx_bytes_kept_overlaps(entry.offset,offset,length) ) continue;
		if( write != index ) {
			bytes->kept[write].offset = entry.offset;
			hl_gc_store_ref(&bytes->kept[write].value,entry.value,&hlt_bytes);
		}
		write++;
	}
	bytes->kept_count = write;
}

// Points the field at `offset` at `copy` and keeps it, in place of what there was.
static void hx_bytes_kept_keep( hx_bytes *bytes, int offset, char *copy ) {
	for( int index = 0; index < bytes->kept_count; index++ ) {
		if( bytes->kept[index].offset != offset ) continue;
		hl_gc_store_ref(&bytes->kept[index].value,copy,&hlt_bytes);
		memcpy(bytes->data + offset,&copy,sizeof(copy));
		return;
	}
	hx_bytes_kept_reserve(bytes,bytes->kept_count + 1);
	bytes->kept[bytes->kept_count].offset = offset;
	hl_gc_store_ref(&bytes->kept[bytes->kept_count].value,copy,&hlt_bytes);
	bytes->kept_count++;
	memcpy(bytes->data + offset,&copy,sizeof(copy));
}

void hx_bytes_owned_utf8_set( hx_bytes *bytes, int offset, const char *value, int length ) {
	hx_bytes_kept_keep(bytes,offset,hx_bytes_utf8_clone(value,length));
}

void hx_bytes_borrow_set( hx_bytes *bytes, int offset, hx_bytes *value ) {
	hx_bytes_kept_keep(bytes,offset,(char *)value->data);
}

HL_PRIM hx_bytes *HL_NAME(__bytes_sub)( hx_bytes *bytes, int position, int length ) {
	hx_bytes_bounds(bytes, position, length);
	hx_bytes *result = hx_bytes_make_uninitialized(length);
	if( length > 0 ) memcpy(result->data, bytes->data + position, (size_t)length);
	return result;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__bytes_sub,_ABSTRACT(hx_bytes) _I32 _I32);

HL_PRIM hx_bytes *HL_NAME(structSlice)( hx_bytes *bytes, int offset, int length ) {
	hx_bytes_bounds(bytes,offset,length);
	hx_bytes_kept_check_range(bytes,offset,length);
	hx_bytes *result = hx_bytes_make_uninitialized(length);
	if( length > 0 ) memcpy(result->data,bytes->data + offset,(size_t)length);
	for( int index = 0; index < bytes->kept_count; index++ ) {
		hx_bytes_kept_pointer entry = bytes->kept[index];
		if( entry.offset < offset || entry.offset + (int)sizeof(void *) > offset + length ) continue;
		// what the fields point to stays where it is: the slice shares it
		hx_bytes_kept_keep(result,entry.offset - offset,entry.value);
	}
	return result;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),structSlice,_ABSTRACT(hx_bytes) _I32 _I32);

HL_PRIM void HL_NAME(structCopy)( hx_bytes *bytes, int offset, hx_bytes *value, int length ) {
	hx_bytes_bounds(bytes,offset,length);
	hx_bytes_bounds(value,0,length);
	hx_bytes_kept_check_range(bytes,offset,length);
	// Plain records need no ownership snapshot. Views may share backing storage.
	if( bytes->kept_count == 0 && value->kept_count == 0 ) {
		if( length > 0 ) memmove(bytes->data + offset,value->data,(size_t)length);
		return;
	}
	hx_bytes *snapshot = HL_NAME(structSlice)(value,0,length);
	hx_bytes_kept_reserve(bytes,bytes->kept_count + snapshot->kept_count);
	hx_bytes_kept_remove_range(bytes,offset,length);
	if( length > 0 ) memcpy(bytes->data + offset,snapshot->data,(size_t)length);
	for( int index = 0; index < snapshot->kept_count; index++ ) {
		hx_bytes_kept_pointer *entry = &snapshot->kept[index];
		int target_offset = offset + entry->offset;
		hx_bytes_kept_keep(bytes,target_offset,entry->value);
	}
}
DEFINE_PRIM(_VOID,structCopy,_ABSTRACT(hx_bytes) _I32 _ABSTRACT(hx_bytes) _I32);

HL_PRIM hx_bytes *HL_NAME(structCopyPointer)( hx_bytes *bytes, int pointer_offset, int length_offset, int length_bytes ) {
	hx_bytes_bounds(bytes,pointer_offset,sizeof(void *));
	hx_bytes_bounds(bytes,length_offset,length_bytes);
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
	return hx_bytes_copy(pointer,(int)length);
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),structCopyPointer,_ABSTRACT(hx_bytes) _I32 _I32 _I32);
HL_PRIM int HL_NAME(__bytes_compare)( hx_bytes *left, hx_bytes *right ) {
	int common = left->length < right->length ? left->length : right->length;
	int compared = common == 0 ? 0 : memcmp(left->data, right->data, (size_t)common);
	return compared != 0 ? compared : left->length - right->length;
}
DEFINE_PRIM(_I32,__bytes_compare,_ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes));
HL_PRIM vstring *HL_NAME(__bytes_to_string)( hx_bytes *bytes ) {
	return hx_string_of_utf8(bytes->data, bytes->length);
}
DEFINE_PRIM(_STRING,__bytes_to_string,_ABSTRACT(hx_bytes));

HL_PRIM vstring *HL_NAME(__bytes_get_string)( hx_bytes *bytes, int position, int length ) {
	hx_bytes_bounds(bytes, position, length);
	return hx_string_of_utf8(bytes->data + position, length);
}
DEFINE_PRIM(_STRING,__bytes_get_string,_ABSTRACT(hx_bytes) _I32 _I32);

HL_PRIM varray *HL_NAME(__sys_args)( void ) {
	varray *result = hl_alloc_array(hl_string_type, hl_setup.sys_nargs);
	vstring **arguments = hl_aptr(result, vstring *);
	for( int index = 0; index < hl_setup.sys_nargs; index++ ) {
#ifdef HL_WIN
		hl_gc_store_ref(&arguments[index],hx_string_of_ustr((const uchar *)hl_setup.sys_args[index]),hl_string_type);
#else
		hl_gc_store_ref(&arguments[index],hx_string_from_utf8(hl_setup.sys_args[index]),hl_string_type);
#endif
	}
	return result;
}
DEFINE_PRIM(_ARR,__sys_args,_NO_ARG);

DEFINE_PRIM(_VOID,setI8,_ABSTRACT(hx_bytes) _I32 _I32);
DEFINE_PRIM(_VOID,setU8,_ABSTRACT(hx_bytes) _I32 _I32);
DEFINE_PRIM(_VOID,setI16,_ABSTRACT(hx_bytes) _I32 _I32);
DEFINE_PRIM(_VOID,setU16,_ABSTRACT(hx_bytes) _I32 _I32);
DEFINE_PRIM(_VOID,setI32,_ABSTRACT(hx_bytes) _I32 _I32);
