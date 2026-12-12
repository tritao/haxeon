#define HL_GC_WRITE_FAMILY "runtime/strings"
#include "runtime.h"
#include "../include/rapidhash/rapidhash.h"

/* The storage and its conversions. Every other file of the runtime reaches a String's text through these. */

const realtime_unit realtime_null_text[5] = { 'n', 'u', 'l', 'l', 0 };

/* Wraps NUL-terminated storage without copying it. */
static vstring *realtime_string_wrap( realtime_unit *data, int units ) {
	vstring *result = hl_alloc_string(data,units);
	if( result == NULL ) hl_fatal("HashLink String type is not registered");
	// hl_alloc_string initializes its managed backing pointer outside these helpers.
	hl_gc_record_write(result,sizeof(vstring));
	return result;
}

vstring *realtime_string_alloc( int units, int length, realtime_unit **data ) {
	(void)length; // UTF-16 storage: the length is the count of units.
	realtime_unit *output = (realtime_unit *)hl_alloc_bytes((units + 1) * (int)sizeof(realtime_unit));
	output[units] = 0;
	if( data != NULL ) *data = output;
	return realtime_string_wrap(output,units);
}

void realtime_string_finish( vstring *value ) {
	(void)value;
}

static vstring *realtime_string_copy( const realtime_unit *data, int units ) {
	realtime_unit *output;
	vstring *result = realtime_string_alloc(units,units,&output);
	if( units > 0 ) memcpy(output,data,units * sizeof(realtime_unit));
	return result;
}

const char *realtime_string_utf8( vstring *value ) {
	return value == NULL ? NULL : hl_to_utf8(value->bytes);
}

int realtime_string_utf8_size( vstring *value ) {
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

void realtime_string_write_utf8( vstring *value, vbyte *out ) {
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

vstring *realtime_string_from_utf8( const char *utf8 ) {
	int chars = hl_utf8_length((const vbyte *)utf8, 0);
	uchar *output;
	vstring *result = realtime_string_alloc(chars,chars,&output);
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

vstring *realtime_string_of_utf8( const vbyte *data, int length ) {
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
			vstring *result = realtime_string_alloc(length,length,&output);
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

const uchar *realtime_string_ustr( vstring *value ) {
	return value == NULL ? NULL : value->bytes;
}

vstring *realtime_string_of_ustr_units( const uchar *data, int length ) {
	return realtime_string_copy(data,length);
}

vstring *realtime_string_of_ustr( const uchar *data ) {
	return data == NULL ? NULL : realtime_string_copy(data,(int)ustrlen(data));
}

HL_PRIM vstring *HL_NAME(__string_concat)( vstring *left, vstring *right ) {
	int left_length = realtime_text_length(left);
	int right_length = realtime_text_length(right);
	uchar *output;
	int units = left_length + right_length;
	vstring *result = realtime_string_alloc(units,units,&output);
	if( left_length > 0 )
		memcpy(output, realtime_text_data(left), left_length * sizeof(uchar));
	if( right_length > 0 )
		memcpy(output + left_length, realtime_text_data(right), right_length * sizeof(uchar));
	return result;
}
DEFINE_PRIM(_STRING,__string_concat,_STRING _STRING);

/* Concatenates `count` strings with a single allocation. NULL operands are written as "null", like __string_concat. */
static vstring *realtime_string_concat_many( vstring **parts, int count ) {
	int total = 0;
	for( int index = 0; index < count; index++ )
		total += realtime_text_length(parts[index]);
	uchar *output;
	vstring *result = realtime_string_alloc(total,total,&output);
	for( int index = 0; index < count; index++ ) {
		int length = realtime_text_length(parts[index]);
		if( length > 0 ) {
			memcpy(output,realtime_text_data(parts[index]),length * sizeof(uchar));
			output += length;
		}
	}
	return result;
}

/* StringBuf: a growable buffer of UTF-16 code units. `add` copies characters in, so the pieces appended do not
   stay alive until toString the way a list of parts would. The handle is scanned (it points at its storage);
   the storage holds no pointers. */
typedef struct realtime_string_buffer {
	uchar *data;
	int length;
	int capacity;
} realtime_string_buffer;

static void realtime_string_buffer_reserve( realtime_string_buffer *buffer, int needed ) {
	if( needed <= buffer->capacity )
		return;
	int capacity = buffer->capacity < 64 ? 64 : buffer->capacity;
	while( capacity < needed ) {
		if( capacity > 0x3FFFFFFF )
			hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuf is too large");
		capacity *= 2;
	}
	uchar *data = (uchar *)hl_gc_alloc_noptr((size_t)capacity * sizeof(uchar));
	if( buffer->length > 0 )
		memcpy(data, buffer->data, (size_t)buffer->length * sizeof(uchar));
	hl_gc_store_ref(&buffer->data,data,&hlt_bytes);
	buffer->capacity = capacity;
}

HL_PRIM realtime_string_buffer *HL_NAME(__string_buffer_new)( void ) {
	realtime_string_buffer *buffer = (realtime_string_buffer *)hl_gc_alloc_raw(sizeof(realtime_string_buffer));
	memset(buffer, 0, sizeof(realtime_string_buffer));
	return buffer;
}
DEFINE_PRIM(_ABSTRACT(realtime_string_buffer),__string_buffer_new,_NO_ARG);

HL_PRIM void HL_NAME(__string_buffer_add)( realtime_string_buffer *buffer, vstring *value ) {
	int length = realtime_string_length(value);
	if( length <= 0 )
		return;
	if( length > 0x7FFFFFFF - buffer->length )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuf is too large");
	realtime_string_buffer_reserve(buffer, buffer->length + length);
	if( length == 1 )
		buffer->data[buffer->length] = value->bytes[0];
	else
		memcpy(buffer->data + buffer->length, value->bytes, (size_t)length * sizeof(uchar));
	buffer->length += length;
}
DEFINE_PRIM(_VOID,__string_buffer_add,_ABSTRACT(realtime_string_buffer) _STRING);

HL_PRIM void HL_NAME(__string_buffer_add_char)( realtime_string_buffer *buffer, int code ) {
	if( code == 0 ) hl_error("HashLink String cannot contain NUL; use Bytes for binary data");
	if( code > 0 && code < 0x10000 && (code < 0xD800 || code > 0xDFFF) ) {
		if( 1 > 0x7FFFFFFF - buffer->length )
			hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuf is too large");
		realtime_string_buffer_reserve(buffer, buffer->length + 1);
		buffer->data[buffer->length++] = (uchar)code;
		return;
	}
	if( (code >= 0xD800 && code <= 0xDFFF) || code >= 0x110000 ) {
		char message[48];
		snprintf(message, sizeof(message), "Invalid unicode char %d", code);
		hl_throw((vdynamic *)realtime_string_from_utf8(message));
	}
	int offset = (int)((unsigned int)code - 0x10000u);
	if( 2 > 0x7FFFFFFF - buffer->length )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuf is too large");
	realtime_string_buffer_reserve(buffer, buffer->length + 2);
	buffer->data[buffer->length] = (uchar)((offset >> 10) + 0xD800);
	buffer->data[buffer->length + 1] = (uchar)((offset & 1023) + 0xDC00);
	buffer->length += 2;
}
DEFINE_PRIM(_VOID,__string_buffer_add_char,_ABSTRACT(realtime_string_buffer) _I32);

HL_PRIM void HL_NAME(__string_buffer_add_sub)( realtime_string_buffer *buffer, vstring *value, int pos, int len ) {
	int total = realtime_string_length(value);
	if( pos < 0 ) {
		pos += total;
		if( pos < 0 ) pos = 0;
	}
	if( pos >= total || len <= 0 )
		return;
	int count = total - pos;
	if( len < count )
		count = len;
	if( count > 0x7FFFFFFF - buffer->length )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuf is too large");
	realtime_string_buffer_reserve(buffer, buffer->length + count);
	if( count == 1 )
		buffer->data[buffer->length] = value->bytes[pos];
	else
		memcpy(buffer->data + buffer->length, value->bytes + pos, (size_t)count * sizeof(uchar));
	buffer->length += count;
}
DEFINE_PRIM(_VOID,__string_buffer_add_sub,_ABSTRACT(realtime_string_buffer) _STRING _I32 _I32);

HL_PRIM int HL_NAME(__string_buffer_length)( realtime_string_buffer *buffer ) {
	return buffer->length;
}
DEFINE_PRIM(_I32,__string_buffer_length,_ABSTRACT(realtime_string_buffer));

HL_PRIM vstring *HL_NAME(__string_buffer_to_string)( realtime_string_buffer *buffer ) {
	uchar *output;
	vstring *result = realtime_string_alloc(buffer->length,buffer->length,&output);
	if( buffer->length > 0 )
		memcpy(output, buffer->data, (size_t)buffer->length * sizeof(uchar));
	return result;
}
DEFINE_PRIM(_STRING,__string_buffer_to_string,_ABSTRACT(realtime_string_buffer));

HL_PRIM vstring *HL_NAME(__string_concat3)( vstring *s0, vstring *s1, vstring *s2 ) {
	vstring *parts[3] = { s0, s1, s2 };
	return realtime_string_concat_many(parts,3);
}
DEFINE_PRIM(_STRING,__string_concat3,_STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_concat4)( vstring *s0, vstring *s1, vstring *s2, vstring *s3 ) {
	vstring *parts[4] = { s0, s1, s2, s3 };
	return realtime_string_concat_many(parts,4);
}
DEFINE_PRIM(_STRING,__string_concat4,_STRING _STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_concat5)( vstring *s0, vstring *s1, vstring *s2, vstring *s3, vstring *s4 ) {
	vstring *parts[5] = { s0, s1, s2, s3, s4 };
	return realtime_string_concat_many(parts,5);
}
DEFINE_PRIM(_STRING,__string_concat5,_STRING _STRING _STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_concat6)( vstring *s0, vstring *s1, vstring *s2, vstring *s3, vstring *s4, vstring *s5 ) {
	vstring *parts[6] = { s0, s1, s2, s3, s4, s5 };
	return realtime_string_concat_many(parts,6);
}
DEFINE_PRIM(_STRING,__string_concat6,_STRING _STRING _STRING _STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_concat7)( vstring *s0, vstring *s1, vstring *s2, vstring *s3, vstring *s4, vstring *s5, vstring *s6 ) {
	vstring *parts[7] = { s0, s1, s2, s3, s4, s5, s6 };
	return realtime_string_concat_many(parts,7);
}
DEFINE_PRIM(_STRING,__string_concat7,_STRING _STRING _STRING _STRING _STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_concat8)( vstring *s0, vstring *s1, vstring *s2, vstring *s3, vstring *s4, vstring *s5, vstring *s6, vstring *s7 ) {
	vstring *parts[8] = { s0, s1, s2, s3, s4, s5, s6, s7 };
	return realtime_string_concat_many(parts,8);
}
DEFINE_PRIM(_STRING,__string_concat8,_STRING _STRING _STRING _STRING _STRING _STRING _STRING _STRING);

extern int hl_format_double( uchar *output, double value );

/* Formats a Float like Std.string, without boxing it. */
HL_PRIM vstring *HL_NAME(__string_from_f64)( double value ) {
	uchar buffer[40];
	int length = hl_format_double(buffer,value);
	return realtime_string_copy(buffer,length);
}
DEFINE_PRIM(_STRING,__string_from_f64,_F64);

/* Formats an Int without boxing it or going through a temporary UTF-8 buffer. */
HL_PRIM vstring *HL_NAME(__string_from_int)( int value ) {
	uchar buffer[12];
	int position = 12;
	unsigned int magnitude = value < 0 ? 0u - (unsigned int)value : (unsigned int)value;
	do {
		buffer[--position] = (uchar)('0' + magnitude % 10);
		magnitude /= 10;
	} while( magnitude != 0 );
	if( value < 0 ) buffer[--position] = (uchar)'-';
	return realtime_string_copy(buffer + position,12 - position);
}
DEFINE_PRIM(_STRING,__string_from_int,_I32);

HL_PRIM int HL_NAME(__string_length)( vstring *value ) {
	return realtime_string_length(value);
}
DEFINE_PRIM(_I32,__string_length,_STRING);

static inline bool realtime_ustr_equal( const uchar *a, const uchar *b, int len ) {
	if( a == b || len == 0 ) return true;
	size_t n = (size_t)len * sizeof(uchar);
	const unsigned char *pa = (const unsigned char*)a;
	const unsigned char *pb = (const unsigned char*)b;
	if( n <= 8 ) {
		if( n >= 4 ) {
			uint32_t a0, b0, a1, b1;
			memcpy(&a0, pa, 4); memcpy(&b0, pb, 4);
			memcpy(&a1, pa + n - 4, 4); memcpy(&b1, pb + n - 4, 4);
			return ((a0 ^ b0) | (a1 ^ b1)) == 0;
		}
		return a[0] == b[0];
	}
	if( n <= 16 ) {
		uint64_t a0, b0, a1, b1;
		memcpy(&a0, pa, 8); memcpy(&b0, pb, 8);
		memcpy(&a1, pa + n - 8, 8); memcpy(&b1, pb + n - 8, 8);
		return ((a0 ^ b0) | (a1 ^ b1)) == 0;
	}
	if( n <= 32 ) {
		uint64_t a0, b0, a1, b1;
		memcpy(&a0, pa, 8); memcpy(&b0, pb, 8);
		memcpy(&a1, pa + 8, 8); memcpy(&b1, pb + 8, 8);
		if( ((a0 ^ b0) | (a1 ^ b1)) != 0 ) return false;
		memcpy(&a0, pa + n - 16, 8); memcpy(&b0, pb + n - 16, 8);
		memcpy(&a1, pa + n - 8, 8); memcpy(&b1, pb + n - 8, 8);
		return ((a0 ^ b0) | (a1 ^ b1)) == 0;
	}
	uint64_t a0, b0, a1, b1;
	memcpy(&a0, pa, 8); memcpy(&b0, pb, 8);
	memcpy(&a1, pa + n - 8, 8); memcpy(&b1, pb + n - 8, 8);
	if( ((a0 ^ b0) | (a1 ^ b1)) != 0 ) return false;
	return memcmp(pa + 8, pb + 8, n - 16) == 0;
}

HL_PRIM bool HL_NAME(__string_equal)( vstring *left, vstring *right ) {
	// The same text, held by one String or by two that share their code units (map keys), is equal without being read.
	if( left == right ) return true;
	if( left == NULL || right == NULL ) return false;
	if( left->length != right->length ) return false;
	if( left->bytes == right->bytes ) return true;
	if( left->t == hl_string_type && right->t == hl_string_type && hl_string_type->obj->nfields == 3 ) {
		int lh = left->hash, rh = right->hash;
		if( lh != 0 && rh != 0 && lh != rh ) return false;
	}
	return realtime_ustr_equal(left->bytes, right->bytes, left->length);
}
DEFINE_PRIM(_BOOL,__string_equal,_STRING _STRING);

/*
	The hash of a String's text, kept in the String (vstring.hash) once computed: what HashLink's string maps compute and keep
	(hl_hshash in std/maps.c), so a String shared by a map of each kind is hashed once and both read the same value. 0 is
	"not computed yet", so a text whose hash is 0 keeps 1. A String type without the field (stock Haxe) hashes every time.
*/
HL_PRIM int HL_NAME(__string_hash)( vstring *value ) {
	if( value == NULL ) return 0;
	bool keeps = value->t == hl_string_type && hl_string_hashes();
	if( keeps && value->hash != 0 ) return value->hash;
	uint64_t wide = value->length < 0 ? 0 : rapidhash(value->bytes,(size_t)value->length * sizeof(uchar));
	unsigned hash = (unsigned)(wide ^ (wide >> 32));
	if( !keeps ) return (int)hash;
	if( hash == 0u ) hash = 1u;
	value->hash = (int)hash;
	return (int)hash;
}
DEFINE_PRIM(_I32,__string_hash,_STRING);

static int realtime_string_find( vstring *value, vstring *needle, int start ) {
	int value_length = realtime_string_length(value);
	int needle_length = realtime_string_length(needle);
	if( start < 0 ) start = 0;
	if( start > value_length ) return -1;
	if( needle_length == 0 ) return start;
	if( needle_length > value_length - start ) return -1;
	for( int i = start; i <= value_length - needle_length; i++ )
		if( memcmp(value->bytes + i, needle->bytes, needle_length * sizeof(uchar)) == 0 ) return i;
	return -1;
}

HL_PRIM int HL_NAME(__string_index_of)( vstring *value, vstring *needle ) {
	return realtime_string_find(value, needle, 0);
}
DEFINE_PRIM(_I32,__string_index_of,_STRING _STRING);

HL_PRIM int HL_NAME(__string_index_of_from)( vstring *value, vstring *needle, int start ) {
	return realtime_string_find(value, needle, start);
}
DEFINE_PRIM(_I32,__string_index_of_from,_STRING _STRING _I32);

static vstring *realtime_string_slice( const uchar *value, int start, int end ) {
	return realtime_string_copy(value + start, end > start ? end - start : 0);
}

HL_PRIM varray *HL_NAME(__string_split)( vstring *value, vstring *separator ) {
	const uchar *text = realtime_string_data(value);
	const uchar *delimiter = realtime_string_data(separator);
	int text_length = realtime_string_length(value);
	int delimiter_length = realtime_string_length(separator);
	int count = 1;
	if( delimiter_length == 0 ) {
		count = text_length;
	} else {
		for( int index = 0; index <= text_length - delimiter_length; ) {
			if( memcmp(text + index,delimiter,delimiter_length * sizeof(uchar)) == 0 ) {
				count++;
				index += delimiter_length;
			} else
				index++;
		}
	}
	varray *result = hl_alloc_array(hl_string_type,count);
	vstring **parts = hl_aptr(result,vstring *);
	if( delimiter_length == 0 ) {
		for( int index = 0; index < text_length; index++ )
			hl_gc_store_ref(&parts[index],realtime_string_slice(text,index,index + 1),hl_string_type);
		return result;
	}
	int part = 0, start = 0;
	for( int index = 0; index <= text_length - delimiter_length; ) {
		if( memcmp(text + index,delimiter,delimiter_length * sizeof(uchar)) == 0 ) {
			hl_gc_store_ref(&parts[part++],realtime_string_slice(text,start,index),hl_string_type);
			index += delimiter_length;
			start = index;
		} else
			index++;
	}
	hl_gc_store_ref(&parts[part],realtime_string_slice(text,start,text_length),hl_string_type);
	return result;
}
DEFINE_PRIM(_ARR,__string_split,_STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_ltrim)( vstring *value ) {
	const uchar *text = realtime_string_data(value);
	int length = realtime_string_length(value), start = 0;
	while( start < length && text[start] <= 32 ) start++;
	return realtime_string_slice(text,start,length);
}
DEFINE_PRIM(_STRING,__string_ltrim,_STRING);

HL_PRIM vstring *HL_NAME(__string_trim)( vstring *value ) {
	const uchar *text = realtime_string_data(value);
	int length = realtime_string_length(value), start = 0, end = length;
	while( start < end && text[start] <= 32 ) start++;
	while( end > start && text[end - 1] <= 32 ) end--;
	return realtime_string_slice(text,start,end);
}
DEFINE_PRIM(_STRING,__string_trim,_STRING);

HL_PRIM vstring *HL_NAME(__string_to_lower_case)( vstring *value ) {
	const uchar *text = realtime_string_data(value);
	int length = realtime_string_length(value);
	uchar *output;
	vstring *result = realtime_string_alloc(length,length,&output);
	for( int index = 0; index < length; index++ ) {
		uchar code = text[index];
		output[index] = code >= 'A' && code <= 'Z' ? code + ('a' - 'A') : code;
	}
	return result;
}
DEFINE_PRIM(_STRING,__string_to_lower_case,_STRING);

HL_PRIM vstring *HL_NAME(__string_to_upper_case)( vstring *value ) {
	const uchar *text = realtime_string_data(value);
	int length = realtime_string_length(value);
	uchar *output;
	vstring *result = realtime_string_alloc(length,length,&output);
	for( int index = 0; index < length; index++ ) {
		uchar code = text[index];
		output[index] = code >= 'a' && code <= 'z' ? code - ('a' - 'A') : code;
	}
	return result;
}
DEFINE_PRIM(_STRING,__string_to_upper_case,_STRING);

HL_PRIM bool HL_NAME(__string_is_space)( vstring *value, int position ) {
	if( position < 0 || position >= realtime_string_length(value) ) return false;
	uchar code = value->bytes[position];
	return (code > 8 && code < 14) || code == 32;
}
DEFINE_PRIM(_BOOL,__string_is_space,_STRING _I32);

HL_PRIM int HL_NAME(__string_last_index_of)( vstring *value, vstring *needle ) {
	if( value == NULL || needle == NULL ) return -1;
	int text_length = value->length, search_length = needle->length;
	if( search_length == 0 ) return text_length;
	for( int index = text_length - search_length; index >= 0; index-- )
		if( memcmp(value->bytes + index,needle->bytes,search_length * sizeof(uchar)) == 0 ) return index;
	return -1;
}
DEFINE_PRIM(_I32,__string_last_index_of,_STRING _STRING);

HL_PRIM int HL_NAME(__string_last_index_of_from)( vstring *value, vstring *needle, int start ) {
	if( value == NULL || needle == NULL || start < 0 ) return -1;
	int text_length = value->length, search_length = needle->length;
	if( start > text_length ) start = text_length;
	if( search_length == 0 ) return start;
	if( search_length > text_length ) return -1;
	if( start > text_length - search_length ) start = text_length - search_length;
	for( int index = start; index >= 0; index-- )
		if( memcmp(value->bytes + index,needle->bytes,search_length * sizeof(uchar)) == 0 ) return index;
	return -1;
}
DEFINE_PRIM(_I32,__string_last_index_of_from,_STRING _STRING _I32);

/* Sort key of a UTF-16 code unit such that comparing keys orders strings by code point, as the Wasm backends do
 * over UTF-8: surrogates (code points above U+FFFF) must sort above the units U+E000..U+FFFF. */
static int realtime_unit_order( uchar unit ) {
	return unit >= 0xE000 ? unit - 0x800 : unit >= 0xD800 ? unit + 0x2000 : unit;
}

/* Orders strings by code point over the common prefix, then by length. A bytewise compare of the UTF-16 data
 * would order by the low byte of each little-endian unit first, putting U+00FF after U+0100. */
HL_PRIM int HL_NAME(__string_compare_full)( vstring *left, vstring *right ) {
	int left_length = realtime_string_length(left), right_length = realtime_string_length(right);
	int length = left_length < right_length ? left_length : right_length;
	for( int index = 0; index < length; index++ ) {
		uchar a = left->bytes[index], b = right->bytes[index];
		if( a != b ) return realtime_unit_order(a) - realtime_unit_order(b);
	}
	return left_length - right_length;
}
DEFINE_PRIM(_I32,__string_compare_full,_STRING _STRING);

HL_PRIM int HL_NAME(__string_char_code_at)( vstring *value, int index ) {
	if( index < 0 || index >= realtime_string_length(value) ) return -1;
	return value->bytes[index];
}
DEFINE_PRIM(_I32,__string_char_code_at,_STRING _I32);

/* One-character strings for the code units below 256 are shared. Strings are never modified in place, so sharing is
   invisible, and `s.charAt(i)` in a loop stops allocating a String and its buffer per call. They live outside the collected
   heap and are all set up together, the first time any is asked for: made in the heap one by one, which ones a program had
   made, on which thread and when, would follow its data (the hexadecimal digits of a random token) and its threads' timing,
   and so would where everything it allocates after them lands. */
#define REALTIME_SINGLE_CHAR_CACHE 256
static vstring realtime_single_chars[REALTIME_SINGLE_CHAR_CACHE];
static uchar realtime_single_char_units[REALTIME_SINGLE_CHAR_CACHE][2];
static _Atomic(int) realtime_single_chars_ready;

static vstring *realtime_single_char_string( uchar unit ) {
	if( unit >= REALTIME_SINGLE_CHAR_CACHE )
		return realtime_string_copy(&unit,1);
	if( !atomic_load_explicit(&realtime_single_chars_ready,memory_order_acquire) ) {
		/* Writes the same values whichever thread gets here first, so concurrent first calls agree. */
		for( int code = 0; code < REALTIME_SINGLE_CHAR_CACHE; code++ ) {
			realtime_single_char_units[code][0] = (uchar)code;
			realtime_single_chars[code].t = hl_string_type;
			realtime_single_chars[code].bytes = realtime_single_char_units[code];
			realtime_single_chars[code].length = 1;
		}
		atomic_store_explicit(&realtime_single_chars_ready,1,memory_order_release);
	}
	return &realtime_single_chars[unit];
}

HL_PRIM vstring *HL_NAME(__string_char_at)( vstring *value, int index ) {
	bool present = index >= 0 && index < realtime_string_length(value);
	return present ? realtime_single_char_string(value->bytes[index]) : realtime_string_copy(NULL,0);
}
DEFINE_PRIM(_STRING,__string_char_at,_STRING _I32);

/* As Haxe's String.fromCharCode on HashLink: a code point above U+FFFF is a surrogate pair, and a surrogate or a code past
 * U+10FFFF is an error (a negative code is made a pair the same way, as Haxe does). */
HL_PRIM vstring *HL_NAME(__string_from_char_code)( int code ) {
	if( code == 0 ) hl_error("HashLink String cannot contain NUL; use Bytes for binary data");
	if( code > 0 && code < 0x10000 && (code < 0xD800 || code > 0xDFFF) )
		return realtime_single_char_string((uchar)code);
	if( (code >= 0xD800 && code <= 0xDFFF) || code >= 0x110000 ) {
		// Thrown as a String, as Haxe's `throw "Invalid unicode char " + code`, so `catch (e:String)` catches it.
		char message[48];
		snprintf(message, sizeof(message), "Invalid unicode char %d", code);
		hl_throw((vdynamic *)realtime_string_from_utf8(message));
	}
	int offset = (int)((unsigned int)code - 0x10000u);
	uchar pair[2] = { (uchar)((offset >> 10) + 0xD800), (uchar)((offset & 1023) + 0xDC00) };
	return realtime_string_copy(pair,2);
}
DEFINE_PRIM(_STRING,__string_from_char_code,_I32);

HL_PRIM vstring *HL_NAME(__string_from_bytes)( vbyte *value, int length ) {
	if( length < 0 ) hl_error_kind(HL_ERROR_INVALID_LENGTH, "Negative string length");
	if( value == NULL && length != 0 ) hl_error_kind(HL_ERROR_NULL_ACCESS, "Null string bytes");
	for( int index = 0; index < length; index++ )
		if( ((const uchar *)value)[index] == 0 ) hl_error("HashLink String cannot contain NUL; use Bytes for binary data");
	return realtime_string_copy((const uchar *)value,length);
}
DEFINE_PRIM(_STRING,__string_from_bytes,_BYTES _I32);

HL_PRIM vbyte *HL_NAME(__string_bytes)( vstring *value ) {
	return (vbyte *)realtime_string_data(value);
}
DEFINE_PRIM(_BYTES,__string_bytes,_STRING);

extern double hl_parse_double( const uchar *text, int length, int *consumed );

/* Std.parseFloat: leading whitespace, then the longest number hl_parse_double reads, else NaN. Allocates nothing. */
HL_PRIM double HL_NAME(__std_parse_float)( vstring *value ) {
	int position = 0, consumed;
	double result;
	if( value == NULL ) return NAN;
	while( position < value->length && (value->bytes[position] == ' ' || (value->bytes[position] >= 9 && value->bytes[position] <= 13)) )
		position++;
	result = hl_parse_double(value->bytes + position,value->length - position,&consumed);
	return consumed == 0 ? NAN : result;
}
DEFINE_PRIM(_F64,__std_parse_float,_STRING);

HL_PRIM int HL_NAME(__std_int_f64)( double value ) { return float_to_int(value); }
DEFINE_PRIM(_I32,__std_int_f64,_F64);
HL_PRIM int HL_NAME(__std_int_dynamic)( vdynamic *value ) {
	return value == NULL ? 0 : hl_dyn_casti(&value, &hlt_dyn, &hlt_i32);
}
DEFINE_PRIM(_I32,__std_int_dynamic,_DYN);
// Std.random as Haxe's HashLink standard library does it: the VM's generator, seeded from the time and the process id
// (hl_rnd_init_system) when first used. The C library's rand() was never seeded, so every run drew the same numbers.
typedef struct _rnd rnd;
HL_API rnd *hl_rnd_init_system( void );
HL_API unsigned int hl_rnd_int( rnd *r );
static rnd *std_random_state;
HL_PRIM int HL_NAME(__std_random)( int limit ) {
	if( limit <= 0 ) return 0;
	if( std_random_state == NULL ) {
		hl_add_root(&std_random_state);
		std_random_state = hl_rnd_init_system();
	}
	return (int)((hl_rnd_int(std_random_state) & 0x3FFFFFFF) % (unsigned int)limit);
}
DEFINE_PRIM(_I32,__std_random,_I32);

HL_PRIM vstring *HL_NAME(__std_string)( vdynamic *value ) {
	if( realtime_is_string(value) ) return (vstring *)value;
	return realtime_string_of_ustr(hl_to_string(value));
}
DEFINE_PRIM(_STRING,__std_string,_DYN);

HL_PRIM int HL_NAME(__reflect_compare)( vdynamic *left, vdynamic *right ) {
	/* Enums have no ordering; their allocation address is not part of their value. */
	if( (left != NULL && left->t->kind == HENUM) || (right != NULL && right->t->kind == HENUM) )
		return (int)0xAABBCCDD;
	if( realtime_is_string(left) && realtime_is_string(right) ) {
		vstring *left_value = (vstring *)left, *right_value = (vstring *)right;
		int length = left_value->length < right_value->length ? left_value->length : right_value->length;
		for( int index = 0; index < length; index++ )
			if( left_value->bytes[index] != right_value->bytes[index] )
				return left_value->bytes[index] < right_value->bytes[index] ? -1 : 1;
		return left_value->length < right_value->length ? -1 : left_value->length > right_value->length ? 1 : 0;
	}
	return hl_dyn_compare(left,right);
}
DEFINE_PRIM(_I32,__reflect_compare,_DYN _DYN);

/* Generated dispatch supplies declared enum equality. Unknown foreign enums must
   never fall back to comparing their allocation addresses. Entirely nullary
   enums have tag equality even without a generated conformance helper. */
HL_PRIM bool HL_NAME(__dynamic_equal)(vdynamic *left, vdynamic *right) {
	/* Abstract handles are boxed when erased. Compare callback handles, not the
	   addresses of the independently allocated Dynamic wrappers. */
	if( left != NULL && right != NULL && left->t->kind == HABSTRACT && right->t->kind == HABSTRACT
		&& ucmp(left->t->abs_name,USTR("native_callback")) == 0
		&& ucmp(right->t->abs_name,USTR("native_callback")) == 0 )
		return left->v.ptr == right->v.ptr;
	bool left_enum = left != NULL && left->t->kind == HENUM;
	bool right_enum = right != NULL && right->t->kind == HENUM;
	if( left_enum || right_enum ) {
		if( !left_enum || !right_enum || left->t != right->t ) return false;
		for( int index = 0; index < left->t->tenum->nconstructs; index++ )
			if( left->t->tenum->constructs[index].nparams != 0 )
				hl_error("Enum equality requires a concrete declared conformance");
		return ((venum *)left)->index == ((venum *)right)->index;
	}
	/* Classes have identity even when foreign/native metadata provides a comparison hook. Strings remain values. */
	if( !realtime_is_string(left) || !realtime_is_string(right) )
		if( (left != NULL && left->t->kind == HOBJ) || (right != NULL && right->t->kind == HOBJ) ) return left == right;
	return HL_NAME(__reflect_compare)(left, right) == 0;
}
DEFINE_PRIM(_BOOL,__dynamic_equal,_DYN _DYN);

HL_PRIM bool HL_NAME(__string_starts_with)( vstring *value, vstring *prefix ) {
	int value_length = realtime_string_length(value);
	int prefix_length = realtime_string_length(prefix);
	return prefix_length <= value_length
		&& (prefix_length == 0 || memcmp(value->bytes, prefix->bytes, prefix_length * sizeof(uchar)) == 0);
}
DEFINE_PRIM(_BOOL,__string_starts_with,_STRING _STRING);

HL_PRIM bool HL_NAME(__string_ends_with)( vstring *value, vstring *suffix ) {
	int value_length = realtime_string_length(value);
	int suffix_length = realtime_string_length(suffix);
	return suffix_length <= value_length
		&& (suffix_length == 0 || memcmp(value->bytes + (value_length - suffix_length), suffix->bytes, suffix_length * sizeof(uchar)) == 0);
}
DEFINE_PRIM(_BOOL,__string_ends_with,_STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_replace)( vstring *value, vstring *sub, vstring *by ) {
	const uchar *text = realtime_string_data(value);
	const uchar *search = realtime_string_data(sub);
	const uchar *replacement = realtime_string_data(by);
	int value_length = realtime_string_length(value);
	int sub_length = realtime_string_length(sub);
	int by_length = realtime_string_length(by);
	int matches = 0;
	if( sub_length == 0 ) {
		matches = value_length > 0 ? value_length - 1 : 0;
	} else {
		for( int offset = 0; offset <= value_length - sub_length; ) {
			if( memcmp(text + offset, search, sub_length * sizeof(uchar)) == 0 ) {
				matches++;
				offset += sub_length;
			} else
				offset++;
		}
	}
	uchar *output;
	int units = value_length + matches * (by_length - sub_length);
	vstring *result = realtime_string_alloc(units,units,&output);
	int source_offset = 0, output_offset = 0;
	while( source_offset < value_length ) {
		bool matched = sub_length == 0 ? source_offset > 0
			: source_offset <= value_length - sub_length
				&& memcmp(text + source_offset, search, sub_length * sizeof(uchar)) == 0;
		if( matched ) {
			if( by_length > 0 )
				memcpy(output + output_offset, replacement, by_length * sizeof(uchar));
			output_offset += by_length;
			if( sub_length > 0 ) {
				source_offset += sub_length;
				continue;
			}
		}
		output[output_offset++] = text[source_offset++];
	}
	return result;
}
DEFINE_PRIM(_STRING,__string_replace,_STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_substring)( vstring *value, int start, int end ) {
	int length = realtime_string_length(value);
	// Both indexes clamp into the string, then a reversed pair is swapped, as in Haxe.
	if( start < 0 ) start = 0;
	if( end < 0 ) end = 0;
	if( start > length ) start = length;
	if( end > length ) end = length;
	if( end < start ) {
		int swap = start;
		start = end;
		end = swap;
	}
	return realtime_string_slice(realtime_string_data(value), start, end);
}
DEFINE_PRIM(_STRING,__string_substring,_STRING _I32 _I32);

/*
 * What restores the frames a capture leaves out, before frames are named: a program compiled ahead of time captures only the
 * return addresses of its generated functions, and the functions the C compiler inlined at each call are found in the
 * executable's DWARF (native/aot/hlc_stack.c), which only a stack someone names reads. Unset on the VM, whose captures are
 * complete.
 */
static int (*frame_expander)( void **frames, int count, void **out, int size ) = NULL;

void realtime_set_frame_expander( int (*expand)( void **frames, int count, void **out, int size ) ) {
	frame_expander = expand;
}

/* The symbols of `count` captured frame addresses, in order; a frame with no symbol is left out. */
static varray *frame_symbols( void **frames, int count ) {
	void *expanded[0x400];
	if( frame_expander != NULL ) {
		count = frame_expander(frames, count, expanded, 0x400);
		frames = expanded;
	}
	int size = 0;
	varray *result = hl_alloc_array(hl_string_type, count);
	vstring **target = hl_aptr(result, vstring *);
	for( int i = 0; i < count; i++ ) {
		uchar symbol[512];
		int length = 512;
		uchar *text = hl_setup.resolve_symbol == NULL ? NULL : hl_setup.resolve_symbol(frames[i], symbol, &length);
		if( text != NULL )
			hl_gc_store_ref(&target[size++],realtime_string_of_ustr(text),hl_string_type);
	}
	result->size = size;
	return result;
}

/* The symbols of the frames of the last throw, innermost first, as hl_exception_stack names them. */
HL_PRIM varray *HL_NAME(__exception_stack)( void ) {
	hl_thread_info *thread = hl_get_thread();
	return frame_symbols(thread->exc_stack_trace, thread->exc_stack_count);
}
DEFINE_PRIM(_ARR,__exception_stack,_NO_ARG);

/* The symbols of the HashLink frames now on the stack, innermost first, as hl_exception_stack names the frames of a throw. */
HL_PRIM varray *HL_NAME(__call_stack)( void ) {
	void *frames[0x400];
	int count = hl_setup.capture_stack == NULL ? 0 : hl_setup.capture_stack(frames, 0x400);
	return frame_symbols(frames, count);
}
DEFINE_PRIM(_ARR,__call_stack,_NO_ARG);

/*
 * A stack taken now and named later: haxe.Exception takes one each time it is made, and naming a frame resolves its symbol,
 * which is most of the cost, so only a stack someone reads is named (__stack_frame_symbols). The block holds the frame count,
 * then the frame addresses, innermost first.
 */
static vbyte *frames_copy( void **frames, int count ) {
	void **block = (void**)hl_gc_alloc_noptr(sizeof(void*) * (count + 1));
	block[0] = (void*)(int_val)count;
	memcpy(block + 1, frames, sizeof(void*) * count);
	return (vbyte*)block;
}

/* The HashLink frames now on the stack, unnamed. */
HL_PRIM vbyte *HL_NAME(__call_stack_frames)( void ) {
	void *frames[0x400];
	int count = hl_setup.capture_stack == NULL ? 0 : hl_setup.capture_stack(frames, 0x400);
	return frames_copy(frames, count);
}
DEFINE_PRIM(_BYTES,__call_stack_frames,_NO_ARG);

/* The frames of the last throw, as hl_exception_stack reads them, unnamed. */
HL_PRIM vbyte *HL_NAME(__exception_stack_frames)( void ) {
	hl_thread_info *thread = hl_get_thread();
	return frames_copy(thread->exc_stack_trace, thread->exc_stack_count);
}
DEFINE_PRIM(_BYTES,__exception_stack_frames,_NO_ARG);

/* The symbols of the frames __call_stack_frames or __exception_stack_frames took. */
HL_PRIM varray *HL_NAME(__stack_frame_symbols)( vbyte *frames ) {
	void **block = (void**)frames;
	return frame_symbols(block + 1, (int)(int_val)block[0]);
}
DEFINE_PRIM(_ARR,__stack_frame_symbols,_BYTES);
