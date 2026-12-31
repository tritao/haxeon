#define HL_GC_WRITE_FAMILY "runtime/strings"
#include "runtime.h"
#include "../include/rapidhash/rapidhash.h"

/* The storage and its conversions. Strings store NUL-terminated UTF-8 bytes in `bytes` with `length` bytes
   (ADR 0012). Every position a primitive takes or answers counts those bytes; UTF-16 is only a conversion for what
   speaks it (hx_string_ustr), and `std.text.Utf16` counts its units in Haxe. */

const hx_unit hx_null_text[5] = { 'n', 'u', 'l', 'l', 0 };

static inline int hx_utf8_seq_len( vbyte lead ) {
	return lead < 0x80 ? 1 : lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : lead < 0xF8 ? 4 : 1;
}

/* The first byte of `data` from `pos` that is not ASCII, or `byte_len`; eight bytes are tested at a time. */
static int hx_utf8_ascii_end( const vbyte *data, int pos, int byte_len ) {
	while( byte_len - pos >= 8 ) {
		uint64_t word;
		memcpy(&word, data + pos, 8);
		if( word & 0x8080808080808080ull ) break;
		pos += 8;
	}
	while( pos < byte_len && data[pos] < 0x80 ) pos++;
	return pos;
}

/*
 * The bytes of `data` before its first malformed sequence: a byte that cannot lead one (a continuation byte, C0, C1 or
 * F5 and above), a lead without its continuation bytes, or one cut short by the end. Text made from bytes stops there, as
 * stock HashLink's decoder does, so a String holds well-formed UTF-8 (ADR 0012) and every decode stays inside it.
 */
static int hx_utf8_valid_prefix( const vbyte *data, int byte_len ) {
	int pos = 0;
	while( pos < byte_len ) {
		vbyte lead = data[pos];
		if( lead < 0x80 ) {
			pos = hx_utf8_ascii_end(data, pos + 1, byte_len);
			continue;
		}
		if( lead < 0xC2 || lead > 0xF4 ) return pos;
		int w = hx_utf8_seq_len(lead);
		if( pos + w > byte_len ) return pos;
		for( int i = 1; i < w; i++ )
			if( (data[pos + i] & 0xC0) != 0x80 ) return pos;
		pos += w;
	}
	return pos;
}

/* Decodes one UTF-8 sequence starting at `pos`, advancing `*next_pos`. */
static int hx_utf8_decode_at( const vbyte *data, int byte_len, int pos, int *next_pos ) {
	vbyte lead = data[pos];
	if( lead < 0x80 ) {
		*next_pos = pos + 1;
		return (int)lead;
	}
	int w = hx_utf8_seq_len(lead);
	if( w == 1 || pos + w > byte_len ) {
		*next_pos = pos + 1;
		return (int)lead;
	}
	int code = (int)(lead & (0xFFu >> (w + 1)));
	for( int i = 1; i < w; i++ )
		code = (code << 6) | (int)(data[pos + i] & 0x3F);
	*next_pos = pos + w;
	return code;
}

/* Encodes a Unicode code point (or lone surrogate in WTF-8) into `out` (at least 4 bytes), returning byte count. */
static inline int hx_utf8_encode_cp( int code, vbyte *out ) {
	unsigned int c = (unsigned int)code;
	if( c < 0x80u ) {
		out[0] = (vbyte)c;
		return 1;
	}
	if( c < 0x800u ) {
		out[0] = (vbyte)(0xC0u | (c >> 6));
		out[1] = (vbyte)(0x80u | (c & 0x3Fu));
		return 2;
	}
	if( c < 0x10000u ) {
		out[0] = (vbyte)(0xE0u | (c >> 12));
		out[1] = (vbyte)(0x80u | ((c >> 6) & 0x3Fu));
		out[2] = (vbyte)(0x80u | (c & 0x3Fu));
		return 3;
	}
	out[0] = (vbyte)(0xF0u | (c >> 18));
	out[1] = (vbyte)(0x80u | ((c >> 12) & 0x3Fu));
	out[2] = (vbyte)(0x80u | ((c >> 6) & 0x3Fu));
	out[3] = (vbyte)(0x80u | (c & 0x3Fu));
	return 4;
}

/* Wraps NUL-terminated UTF-8 storage without copying it. */
static vstring *hx_string_wrap( hx_unit *data, int byte_len ) {
	vstring *result = hl_alloc_string_utf8(data, byte_len);
	if( result == NULL ) hl_fatal("HashLink UTF-8 String type is not registered");
	hl_gc_record_write(result, sizeof(vstring));
	return result;
}

vstring *hx_string_alloc( int units, hx_unit **data ) {
	if( units < 0 || units >= 0x7FFFFFFF )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "String is too large");
	hx_unit *output = (hx_unit *)hl_alloc_bytes(units + 1);
	output[units] = 0;
	if( data != NULL ) *data = output;
	return hx_string_wrap(output, units);
}

static vstring *hx_string_copy_utf8( const vbyte *data, int byte_len ) {
	hx_unit *output;
	vstring *result = hx_string_alloc(byte_len, &output);
	if( byte_len > 0 ) memcpy(output, data, (size_t)byte_len);
	return result;
}

const char *hx_string_utf8( vstring *value ) {
	return value == NULL ? NULL : (const char *)value->bytes;
}

int hx_string_utf8_size( vstring *value ) {
	return value == NULL ? 0 : value->length;
}

void hx_string_write_utf8( vstring *value, vbyte *out ) {
	if( value != NULL && value->length > 0 )
		memcpy(out, value->bytes, (size_t)value->length);
}

vstring *hx_string_from_utf8( const char *utf8 ) {
	if( utf8 == NULL ) return NULL;
	size_t len = strlen(utf8);
	if( len >= 0x7FFFFFFF ) hl_error_kind(HL_ERROR_INVALID_LENGTH, "String is too large");
	return hx_string_copy_utf8((const vbyte *)utf8, (int)len);
}

vstring *hx_string_of_utf8( const vbyte *data, int length ) {
	if( length < 0 ) hl_error_kind(HL_ERROR_INVALID_LENGTH, "Negative string length");
	if( length > 0 && data == NULL ) hl_error_kind(HL_ERROR_NULL_ACCESS, "Null string bytes");
	if( length > 0 && memchr(data, 0, (size_t)length) != NULL )
		hl_error("HashLink String cannot contain NUL; use Bytes for binary data");
	if( length <= 128 ) {
		// Snapshot before allocating: GC/finalizers and allocation callbacks may invalidate or mutate the source.
		vbyte snapshot[128];
		if( length > 0 ) memcpy(snapshot, data, (size_t)length);
		hx_stack_zero(snapshot + length, sizeof(snapshot) - (size_t)length);
		length = hx_utf8_valid_prefix(snapshot, length);
		return hx_string_copy_utf8(snapshot, length);
	}
	vbyte *copy = (vbyte *)malloc((size_t)length);
	if( copy == NULL ) hl_error("Could not allocate byte string");
	memcpy(copy, data, (size_t)length);
	length = hx_utf8_valid_prefix(copy, length);
	vstring *result = hx_string_copy_utf8(copy, length);
	free(copy);
	return result;
}

const uchar *hx_string_ustr( vstring *value ) {
	if( value == NULL ) return NULL;
	/* A code point takes no more UTF-16 units than it takes bytes. */
	uchar *out = (uchar *)hl_alloc_bytes((value->length + 1) * (int)sizeof(uchar));
	const vbyte *src = (const vbyte *)value->bytes;
	int pos = 0, out_pos = 0;
	while( pos < value->length ) {
		int cp = hx_utf8_decode_at(src, value->length, pos, &pos);
		if( cp < 0x10000 ) {
			out[out_pos++] = (uchar)cp;
		} else {
			int offset = cp - 0x10000;
			out[out_pos++] = (uchar)(0xD800 + (offset >> 10));
			out[out_pos++] = (uchar)(0xDC00 + (offset & 0x3FF));
		}
	}
	out[out_pos] = 0;
	return out;
}

vstring *hx_string_of_ustr_units( const uchar *data, int length ) {
	if( length <= 0 ) return hx_string_copy_utf8(NULL, 0);
	int byte_len = 0;
	for( int i = 0; i < length; i++ ) {
		unsigned int v = (unsigned int)data[i];
		if( v < 0x80u ) byte_len += 1;
		else if( v < 0x800u ) byte_len += 2;
		else if( v >= 0xD800u && v <= 0xDBFFu && i + 1 < length && data[i + 1] >= 0xDC00u && data[i + 1] <= 0xDFFFu ) {
			byte_len += 4;
			i++;
		} else byte_len += 3;
	}
	hx_unit *output;
	vstring *result = hx_string_alloc(byte_len, &output);
	int out_pos = 0;
	for( int i = 0; i < length; i++ ) {
		unsigned int v = (unsigned int)data[i];
		if( v >= 0xD800u && v <= 0xDBFFu && i + 1 < length && data[i + 1] >= 0xDC00u && data[i + 1] <= 0xDFFFu ) {
			int cp = ((((int)v - 0xD800) << 10) | ((int)data[i + 1] - 0xDC00)) + 0x10000;
			out_pos += hx_utf8_encode_cp(cp, output + out_pos);
			i++;
		} else {
			out_pos += hx_utf8_encode_cp((int)v, output + out_pos);
		}
	}
	return result;
}

vstring *hx_string_of_ustr( const uchar *data ) {
	return data == NULL ? NULL : hx_string_of_ustr_units(data, (int)ustrlen(data));
}

HL_PRIM int HL_NAME(__string_byte_at)( vstring *value, int offset ) {
	if( value == NULL || offset < 0 || offset >= value->length ) return 0;
	return (int)((const vbyte *)value->bytes)[offset];
}
DEFINE_PRIM(_I32,__string_byte_at,_STRING _I32);

/* std.text.Storage.isAscii: the decoder's eight-byte scan over the whole string; a null or empty one is ASCII. */
HL_PRIM bool HL_NAME(__string_is_ascii)( vstring *value ) {
	int length = hx_string_units(value);
	return length == 0 || hx_utf8_ascii_end(hx_string_data(value), 0, length) == length;
}
DEFINE_PRIM(_BOOL,__string_is_ascii,_STRING);

/*
 * Where `search` (`length` bytes, at least one) first starts in the `total` bytes of `data` at `from` or after it; -1 when it
 * does not. memchr finds each first byte a match could start at; a needle of one byte is found by that alone.
 */
static int hx_bytes_next( const vbyte *data, int total, const vbyte *search, int length, int from ) {
	if( from > total - length ) return -1;
	const vbyte *at = data + from, *last = data + (total - length);
	while( at <= last ) {
		at = memchr(at, search[0], (size_t)(last - at) + 1);
		if( at == NULL ) break;
		/* The second byte is compared here: most first bytes start no match, and memcmp costs a call. */
		if( length == 1 || (at[1] == search[1] && (length == 2 || memcmp(at + 2, search + 2, (size_t)length - 2) == 0)) )
			return (int)(at - data);
		at++;
	}
	return -1;
}

/*
 * std.text.Storage's searches, over a String's bytes (a null one has none). An offset below 0 counts as 0, one past the end
 * of the text as the end.
 */
HL_PRIM int HL_NAME(__string_byte_find)( vstring *text, vstring *needle, int from ) {
	int total = hx_string_units(text), length = hx_string_units(needle);
	if( from < 0 ) from = 0;
	if( from > total - length ) return -1;
	if( length == 0 ) return from;
	return hx_bytes_next(hx_string_data(text), total, hx_string_data(needle), length, from);
}
DEFINE_PRIM(_I32,__string_byte_find,_STRING _STRING _I32);

/* Where the last `needle` that ends at `before` or earlier starts; -1 when there is none. */
HL_PRIM int HL_NAME(__string_byte_find_last)( vstring *text, vstring *needle, int before ) {
	int total = hx_string_units(text), length = hx_string_units(needle);
	if( before > total ) before = total;
	if( before < length ) return -1;
	if( length == 0 ) return before;
	const vbyte *data = hx_string_data(text), *search = hx_string_data(needle);
	for( int at = before - length; at >= 0; at-- )
		if( data[at] == search[0] && memcmp(data + at, search, (size_t)length) == 0 ) return at;
	return -1;
}
DEFINE_PRIM(_I32,__string_byte_find_last,_STRING _STRING _I32);

/* Whether the first `length` bytes of `needle` are at byte `at` of `text`; false where either has not that many. */
HL_PRIM bool HL_NAME(__string_byte_matches_at)( vstring *text, vstring *needle, int at, int length ) {
	if( length <= 0 ) return true;
	if( at < 0 || length > hx_string_units(needle) || at > hx_string_units(text) - length ) return false;
	return memcmp(hx_string_data(text) + at, hx_string_data(needle), (size_t)length) == 0;
}
DEFINE_PRIM(_BOOL,__string_byte_matches_at,_STRING _STRING _I32 _I32);

HL_PRIM vstring *HL_NAME(__string_byte_slice)( vstring *value, int start, int end ) {
	int total = hx_string_units(value);
	if( start < 0 ) start = 0;
	if( end < 0 ) end = 0;
	if( start > total ) start = total;
	if( end > total ) end = total;
	if( end <= start ) return hx_string_copy_utf8(NULL, 0);
	int slice_bytes = end - start;
	return hx_string_copy_utf8(hx_string_data(value) + start, slice_bytes);
}
DEFINE_PRIM(_STRING,__string_byte_slice,_STRING _I32 _I32);

HL_PRIM vstring *HL_NAME(__string_concat)( vstring *left, vstring *right ) {
	int left_bytes = hx_text_units(left);
	int right_bytes = hx_text_units(right);
	int64_t total_bytes64 = (int64_t)left_bytes + (int64_t)right_bytes;
	if( total_bytes64 >= 0x7FFFFFFF )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "String is too large");
	int total_bytes = (int)total_bytes64;
	hx_unit *output;
	vstring *result = hx_string_alloc(total_bytes, &output);
	if( left_bytes > 0 )
		memcpy(output, hx_text_data(left), (size_t)left_bytes);
	if( right_bytes > 0 )
		memcpy(output + left_bytes, hx_text_data(right), (size_t)right_bytes);
	return result;
}
DEFINE_PRIM(_STRING,__string_concat,_STRING _STRING);

/* Concatenates `count` strings with a single allocation. NULL operands are written as "null", like __string_concat. */
static vstring *hx_string_concat_many( vstring **parts, int count ) {
	int64_t total_bytes64 = 0;
	for( int index = 0; index < count; index++ ) {
		total_bytes64 += hx_text_units(parts[index]);
	}
	if( total_bytes64 >= 0x7FFFFFFF )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "String is too large");
	hx_unit *output;
	vstring *result = hx_string_alloc((int)total_bytes64, &output);
	for( int index = 0; index < count; index++ ) {
		int bytes = hx_text_units(parts[index]);
		if( bytes > 0 ) {
			memcpy(output, hx_text_data(parts[index]), (size_t)bytes);
			output += bytes;
		}
	}
	return result;
}

/* std.text.StringBuilder: a growable buffer of UTF-8 bytes.
   The handle is scanned (it points at its storage); the storage holds no pointers. */
typedef struct hx_string_buffer {
	vbyte *data;
	int byte_length;
	int capacity;
} hx_string_buffer;

static void hx_string_buffer_reserve( hx_string_buffer *buffer, int needed ) {
	if( needed <= buffer->capacity )
		return;
	int capacity = buffer->capacity < 64 ? 64 : buffer->capacity;
	while( capacity < needed ) {
		if( capacity > 0x3FFFFFFF )
			hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuilder is too large");
		capacity *= 2;
	}
	vbyte *data = (vbyte *)hl_gc_alloc_noptr((size_t)capacity);
	if( buffer->byte_length > 0 )
		memcpy(data, buffer->data, (size_t)buffer->byte_length);
	hl_gc_store_ref(&buffer->data, data, &hlt_bytes);
	buffer->capacity = capacity;
}

HL_PRIM hx_string_buffer *HL_NAME(__string_buffer_new)( void ) {
	hx_string_buffer *buffer = (hx_string_buffer *)hl_gc_alloc_raw(sizeof(hx_string_buffer));
	memset(buffer, 0, sizeof(hx_string_buffer));
	return buffer;
}
DEFINE_PRIM(_ABSTRACT(hx_string_buffer),__string_buffer_new,_NO_ARG);

HL_PRIM void HL_NAME(__string_buffer_add)( hx_string_buffer *buffer, vstring *value ) {
	int bytes = hx_string_units(value);
	if( bytes <= 0 )
		return;
	if( bytes > 0x7FFFFFFF - buffer->byte_length )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuilder is too large");
	hx_string_buffer_reserve(buffer, buffer->byte_length + bytes);
	const vbyte *src = hx_string_data(value);
	if( bytes == 1 )
		buffer->data[buffer->byte_length] = src[0];
	else
		memcpy(buffer->data + buffer->byte_length, src, (size_t)bytes);
	buffer->byte_length += bytes;
}
DEFINE_PRIM(_VOID,__string_buffer_add,_ABSTRACT(hx_string_buffer) _STRING);

/* Appends the bytes of `value` from `start` to `end`. */
HL_PRIM void HL_NAME(__string_buffer_add_bytes)( hx_string_buffer *buffer, vstring *value, int start, int end ) {
	int total = hx_string_units(value);
	if( start < 0 ) start = 0;
	if( end > total ) end = total;
	int bytes = end - start;
	if( bytes <= 0 )
		return;
	if( bytes > 0x7FFFFFFF - buffer->byte_length )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuilder is too large");
	hx_string_buffer_reserve(buffer, buffer->byte_length + bytes);
	memcpy(buffer->data + buffer->byte_length, hx_string_data(value) + start, (size_t)bytes);
	buffer->byte_length += bytes;
}
DEFINE_PRIM(_VOID,__string_buffer_add_bytes,_ABSTRACT(hx_string_buffer) _STRING _I32 _I32);

HL_PRIM void HL_NAME(__string_buffer_add_char)( hx_string_buffer *buffer, int code ) {
	if( code == 0 ) hl_error("HashLink String cannot contain NUL; use Bytes for binary data");
	if( (code >= 0xD800 && code <= 0xDFFF) || code >= 0x110000 ) {
		char message[48];
		snprintf(message, sizeof(message), "Invalid unicode char %d", code);
		hl_throw((vdynamic *)hx_string_from_utf8(message));
	}
	vbyte encoded[4];
	int bytes = 0;
	if( code > 0 && code < 0x10000 ) {
		bytes = hx_utf8_encode_cp(code, encoded);
	} else {
		/* Match Haxe/HashLink: a negative code point produces a surrogate pair, as an astral one does. */
		if( code >= 0x10000 ) {
			bytes = hx_utf8_encode_cp(code, encoded);
		} else {
			int offset = (int)((unsigned int)code - 0x10000u);
			int hi = ((offset >> 10) & 1023) + 0xD800;
			int lo = (offset & 1023) + 0xDC00;
			vbyte pair_buf[8];
			int b0 = hx_utf8_encode_cp(hi, pair_buf);
			int b1 = hx_utf8_encode_cp(lo, pair_buf + b0);
			int total = b0 + b1;
			if( total > 0x7FFFFFFF - buffer->byte_length )
				hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuilder is too large");
			hx_string_buffer_reserve(buffer, buffer->byte_length + total);
			memcpy(buffer->data + buffer->byte_length, pair_buf, (size_t)total);
			buffer->byte_length += total;
			return;
		}
	}
	if( bytes > 0x7FFFFFFF - buffer->byte_length )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuilder is too large");
	hx_string_buffer_reserve(buffer, buffer->byte_length + bytes);
	if( bytes == 1 )
		buffer->data[buffer->byte_length] = encoded[0];
	else
		memcpy(buffer->data + buffer->byte_length, encoded, (size_t)bytes);
	buffer->byte_length += bytes;
}
DEFINE_PRIM(_VOID,__string_buffer_add_char,_ABSTRACT(hx_string_buffer) _I32);

/* What JSON writes after the backslash for a byte of a string: 'u' for the \u00xx form, 0 for a byte written as it is. */
static const vbyte hx_json_escapes[256] = {
	'u','u','u','u','u','u','u','u','b','t','n','u','f','r','u','u','u','u','u','u','u','u','u','u','u','u','u','u','u','u','u','u',
	['"'] = '"', ['\\'] = '\\'
};

/* The first of the `length` bytes at `data` from `at` that JSON escapes in a string, or `length`. Eight bytes at a time: the
   sums carry into a byte's top bit from the lowest one found on, so a word with none is passed over whole. */
static int hx_json_plain_end( const vbyte *data, int at, int length ) {
	const uint64_t ones = 0x0101010101010101ull, tops = 0x8080808080808080ull;
	for( ; at + 8 <= length; at += 8 ) {
		uint64_t word;
		memcpy(&word, data + at, 8);
		uint64_t quotes = word ^ (ones * '"'), slashes = word ^ (ones * '\\');
		uint64_t found = ((word - ones * 0x20) & ~word) | ((quotes - ones) & ~quotes) | ((slashes - ones) & ~slashes);
		if( found & tops ) break;
	}
	while( at < length && hx_json_escapes[data[at]] == 0 ) at++;
	return at;
}

/* Appends `value` as a JSON string, in quotes; \u00xx has upper-case digits with `upper`. Every byte JSON escapes is a
   character of its own in UTF-8, so the text between two of them is copied whole. */
HL_PRIM void HL_NAME(__string_buffer_add_json)( hx_string_buffer *buffer, vstring *value, bool upper ) {
	const char *digits = upper ? "0123456789ABCDEF" : "0123456789abcdef";
	int length = hx_string_units(value);
	const vbyte *source = hx_string_data(value);
	int64_t added = 2;
	for( int at = hx_json_plain_end(source, 0, length); at < length; at = hx_json_plain_end(source, at + 1, length) )
		added += hx_json_escapes[source[at]] == 'u' ? 5 : 1;
	if( added + length > 0x7FFFFFFF - buffer->byte_length )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuilder is too large");
	hx_string_buffer_reserve(buffer, buffer->byte_length + length + (int)added);
	source = hx_string_data(value);
	vbyte *output = buffer->data + buffer->byte_length;
	*output++ = '"';
	if( added == 2 ) {
		if( length > 0 ) memcpy(output, source, (size_t)length);
		output += length;
	} else {
		for( int start = 0; start < length; ) {
			int end = hx_json_plain_end(source, start, length);
			memcpy(output, source + start, (size_t)(end - start));
			output += end - start;
			start = end + 1;
			if( end == length ) break;
			vbyte escape = hx_json_escapes[source[end]];
			*output++ = '\\';
			*output++ = escape;
			if( escape == 'u' ) {
				*output++ = '0';
				*output++ = '0';
				*output++ = (vbyte)digits[source[end] >> 4];
				*output++ = (vbyte)digits[source[end] & 15];
			}
		}
	}
	*output = '"';
	buffer->byte_length += length + (int)added;
}
DEFINE_PRIM(_VOID,__string_buffer_add_json,_ABSTRACT(hx_string_buffer) _STRING _BOOL);

/* Appends `length` ASCII characters. */
static void hx_string_buffer_append_ascii( hx_string_buffer *buffer, const vbyte *text, int length ) {
	if( length > 0x7FFFFFFF - buffer->byte_length )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "StringBuilder is too large");
	hx_string_buffer_reserve(buffer, buffer->byte_length + length);
	memcpy(buffer->data + buffer->byte_length, text, (size_t)length);
	buffer->byte_length += length;
}

/* Appends an integer's decimal digits, as its text has them. */
HL_PRIM void HL_NAME(__string_buffer_add_i64)( hx_string_buffer *buffer, int64_t value ) {
	vbyte digits[20];
	int position = 20;
	uint64_t magnitude = value < 0 ? 0u - (uint64_t)value : (uint64_t)value;
	do {
		digits[--position] = (vbyte)('0' + magnitude % 10);
		magnitude /= 10;
	} while( magnitude != 0 );
	if( value < 0 ) digits[--position] = (vbyte)'-';
	hx_string_buffer_append_ascii(buffer, digits + position, 20 - position);
}
DEFINE_PRIM(_VOID,__string_buffer_add_i64,_ABSTRACT(hx_string_buffer) _I64);

extern int hl_format_double( uchar *output, double value );

/* Appends a Float as its text has it (__string_from_f64). */
HL_PRIM void HL_NAME(__string_buffer_add_f64)( hx_string_buffer *buffer, double value ) {
	uchar text[40] = {0};
	vbyte ascii[40] = {0};
	int length = hl_format_double(text, value);
	for( int i = 0; i < length; i++ ) ascii[i] = (vbyte)text[i];
	hx_string_buffer_append_ascii(buffer, ascii, length);
}
DEFINE_PRIM(_VOID,__string_buffer_add_f64,_ABSTRACT(hx_string_buffer) _F64);

HL_PRIM int HL_NAME(__string_buffer_byte_length)( hx_string_buffer *buffer ) {
	return buffer->byte_length;
}
DEFINE_PRIM(_I32,__string_buffer_byte_length,_ABSTRACT(hx_string_buffer));

HL_PRIM vstring *HL_NAME(__string_buffer_to_string)( hx_string_buffer *buffer ) {
	return hx_string_copy_utf8(buffer->data, buffer->byte_length);
}
DEFINE_PRIM(_STRING,__string_buffer_to_string,_ABSTRACT(hx_string_buffer));

HL_PRIM vstring *HL_NAME(__string_concat3)( vstring *s0, vstring *s1, vstring *s2 ) {
	vstring *parts[3] = { s0, s1, s2 };
	return hx_string_concat_many(parts, 3);
}
DEFINE_PRIM(_STRING,__string_concat3,_STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_concat4)( vstring *s0, vstring *s1, vstring *s2, vstring *s3 ) {
	vstring *parts[4] = { s0, s1, s2, s3 };
	return hx_string_concat_many(parts, 4);
}
DEFINE_PRIM(_STRING,__string_concat4,_STRING _STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_concat5)( vstring *s0, vstring *s1, vstring *s2, vstring *s3, vstring *s4 ) {
	vstring *parts[5] = { s0, s1, s2, s3, s4 };
	return hx_string_concat_many(parts, 5);
}
DEFINE_PRIM(_STRING,__string_concat5,_STRING _STRING _STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_concat6)( vstring *s0, vstring *s1, vstring *s2, vstring *s3, vstring *s4, vstring *s5 ) {
	vstring *parts[6] = { s0, s1, s2, s3, s4, s5 };
	return hx_string_concat_many(parts, 6);
}
DEFINE_PRIM(_STRING,__string_concat6,_STRING _STRING _STRING _STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_concat7)( vstring *s0, vstring *s1, vstring *s2, vstring *s3, vstring *s4, vstring *s5, vstring *s6 ) {
	vstring *parts[7] = { s0, s1, s2, s3, s4, s5, s6 };
	return hx_string_concat_many(parts, 7);
}
DEFINE_PRIM(_STRING,__string_concat7,_STRING _STRING _STRING _STRING _STRING _STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_concat8)( vstring *s0, vstring *s1, vstring *s2, vstring *s3, vstring *s4, vstring *s5, vstring *s6, vstring *s7 ) {
	vstring *parts[8] = { s0, s1, s2, s3, s4, s5, s6, s7 };
	return hx_string_concat_many(parts, 8);
}
DEFINE_PRIM(_STRING,__string_concat8,_STRING _STRING _STRING _STRING _STRING _STRING _STRING _STRING);

/* Formats a Float like Std.string, without boxing it. */
HL_PRIM vstring *HL_NAME(__string_from_f64)( double value ) {
	uchar buffer[40] = {0};
	int length = hl_format_double(buffer, value);
	hx_unit *output;
	vstring *result = hx_string_alloc(length, &output);
	for( int i = 0; i < length; i++ ) output[i] = (vbyte)buffer[i];
	return result;
}
DEFINE_PRIM(_STRING,__string_from_f64,_F64);

/* Formats an Int without boxing it or going through a temporary buffer. */
HL_PRIM vstring *HL_NAME(__string_from_int)( int value ) {
	vbyte buffer[12];
	int position = 12;
	unsigned int magnitude = value < 0 ? 0u - (unsigned int)value : (unsigned int)value;
	do {
		buffer[--position] = (vbyte)('0' + magnitude % 10);
		magnitude /= 10;
	} while( magnitude != 0 );
	if( value < 0 ) buffer[--position] = (vbyte)'-';
	int len = 12 - position;
	return hx_string_copy_utf8(buffer + position, len);
}
DEFINE_PRIM(_STRING,__string_from_int,_I32);

static inline bool hx_bytes_equal( const vbyte *pa, const vbyte *pb, int len ) {
	if( pa == pb || len == 0 ) return true;
	size_t n = (size_t)len;
	if( n <= 8 ) {
		if( n >= 4 ) {
			uint32_t a0, b0, a1, b1;
			memcpy(&a0, pa, 4); memcpy(&b0, pb, 4);
			memcpy(&a1, pa + n - 4, 4); memcpy(&b1, pb + n - 4, 4);
			return ((a0 ^ b0) | (a1 ^ b1)) == 0;
		}
		if( n >= 2 ) {
			uint16_t a0, b0, a1, b1;
			memcpy(&a0, pa, 2); memcpy(&b0, pb, 2);
			memcpy(&a1, pa + n - 2, 2); memcpy(&b1, pb + n - 2, 2);
			return ((a0 ^ b0) | (a1 ^ b1)) == 0;
		}
		return pa[0] == pb[0];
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
	if( left == right ) return true;
	if( left == NULL || right == NULL ) return false;
	if( left->length != right->length ) return false;
	if( left->bytes == right->bytes ) return true;
	if( left->t == hl_string_type && right->t == hl_string_type ) {
		int lh = left->hash, rh = right->hash;
		if( lh != 0 && rh != 0 && lh != rh ) return false;
	}
	return hx_bytes_equal((const vbyte *)left->bytes, (const vbyte *)right->bytes, left->length);
}
DEFINE_PRIM(_BOOL,__string_equal,_STRING _STRING);

/*
	The hash of a String's text, kept in the String (vstring.hash) once computed: matches hl_hshash in std/maps.c.
	0 means "not computed yet", so a text whose hash is 0 keeps 1.
*/
HL_PRIM int HL_NAME(__string_hash)( vstring *value ) {
	if( value == NULL ) return 0;
	bool keeps = value->t == hl_string_type;
	if( keeps && value->hash != 0 ) return value->hash;
	uint64_t wide = value->length < 0 ? 0 : rapidhash(value->bytes, (size_t)value->length);
	unsigned hash = (unsigned)(wide ^ (wide >> 32));
	if( !keeps ) return (int)hash;
	if( hash == 0u ) hash = 1u;
	value->hash = (int)hash;
	return (int)hash;
}
DEFINE_PRIM(_I32,__string_hash,_STRING);

/* One-character strings for the code points below 256 are shared. */
#define HX_SINGLE_CHAR_CACHE 256
static vstring hx_single_chars[HX_SINGLE_CHAR_CACHE];
static vbyte hx_single_char_bytes[HX_SINGLE_CHAR_CACHE][3];
static _Atomic(hl_type *) hx_single_chars_type;
static atomic_flag hx_single_chars_lock = ATOMIC_FLAG_INIT;

static vstring *hx_single_char_string( int code ) {
	if( code >= 0 && code < HX_SINGLE_CHAR_CACHE ) {
		hl_type *current = hl_string_type;
		if( atomic_load_explicit(&hx_single_chars_type, memory_order_acquire) != current ) {
			while( atomic_flag_test_and_set_explicit(&hx_single_chars_lock, memory_order_acquire) ) {}
			if( atomic_load_explicit(&hx_single_chars_type, memory_order_relaxed) != current ) {
				for( int c = 0; c < HX_SINGLE_CHAR_CACHE; c++ ) {
					if( hx_single_chars[c].bytes == NULL ) {
						int b = hx_utf8_encode_cp(c, hx_single_char_bytes[c]);
						hx_single_char_bytes[c][b] = 0;
						hx_single_chars[c].bytes = (uchar *)hx_single_char_bytes[c];
						hx_single_chars[c].length = b;
						hx_single_chars[c].hash = 0;
					}
					hx_single_chars[c].t = current;
				}
				atomic_store_explicit(&hx_single_chars_type, current, memory_order_release);
			}
			atomic_flag_clear_explicit(&hx_single_chars_lock, memory_order_release);
		}
		return &hx_single_chars[code];
	}
	vbyte buf[4];
	int b = hx_utf8_encode_cp(code, buf);
	return hx_string_copy_utf8(buf, b);
}

HL_PRIM varray *HL_NAME(__string_split)( vstring *value, vstring *separator ) {
	const vbyte *text = hx_string_data(value);
	const vbyte *delimiter = hx_string_data(separator);
	int text_bytes = hx_string_units(value);
	int delimiter_bytes = hx_string_units(separator);
	if( delimiter_bytes == 0 ) {
		/* An empty delimiter gives the code points. */
		int points = 0;
		for( int pos = 0; pos < text_bytes; points++ )
			hx_utf8_decode_at(text, text_bytes, pos, &pos);
		varray *result = hl_alloc_array(hl_string_type, points);
		vstring **parts = hl_aptr(result, vstring *);
		for( int pos = 0, out = 0; pos < text_bytes; out++ ) {
			int cp = hx_utf8_decode_at(text, text_bytes, pos, &pos);
			hl_gc_store_ref(&parts[out], hx_single_char_string(cp), hl_string_type);
		}
		return result;
	}
	int count = 1;
	for( int index = 0; (index = hx_bytes_next(text, text_bytes, delimiter, delimiter_bytes, index)) >= 0; index += delimiter_bytes )
		count++;
	varray *result = hl_alloc_array(hl_string_type, count);
	vstring **parts = hl_aptr(result, vstring *);
	int start = 0;
	for( int part = 0; part < count - 1; part++ ) {
		int index = hx_bytes_next(text, text_bytes, delimiter, delimiter_bytes, start);
		hl_gc_store_ref(&parts[part], hx_string_copy_utf8(text + start, index - start), hl_string_type);
		start = index + delimiter_bytes;
	}
	hl_gc_store_ref(&parts[count - 1], hx_string_copy_utf8(text + start, text_bytes - start), hl_string_type);
	return result;
}
DEFINE_PRIM(_ARR,__string_split,_STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_ltrim)( vstring *value ) {
	const vbyte *text = hx_string_data(value);
	int bytes = hx_string_units(value), start = 0;
	while( start < bytes && text[start] <= 32 ) start++;
	return hx_string_copy_utf8(text + start, bytes - start);
}
DEFINE_PRIM(_STRING,__string_ltrim,_STRING);

HL_PRIM vstring *HL_NAME(__string_trim)( vstring *value ) {
	const vbyte *text = hx_string_data(value);
	int bytes = hx_string_units(value), start = 0, end = bytes;
	while( start < end && text[start] <= 32 ) start++;
	while( end > start && text[end - 1] <= 32 ) end--;
	return hx_string_copy_utf8(text + start, end - start);
}
DEFINE_PRIM(_STRING,__string_trim,_STRING);

HL_PRIM vstring *HL_NAME(__string_to_lower_case)( vstring *value ) {
	const vbyte *text = hx_string_data(value);
	int bytes = hx_string_units(value);
	hx_unit *output;
	vstring *result = hx_string_alloc(bytes, &output);
	for( int index = 0; index < bytes; index++ ) {
		vbyte code = text[index];
		output[index] = code >= 'A' && code <= 'Z' ? (vbyte)(code + ('a' - 'A')) : code;
	}
	return result;
}
DEFINE_PRIM(_STRING,__string_to_lower_case,_STRING);

HL_PRIM vstring *HL_NAME(__string_to_upper_case)( vstring *value ) {
	const vbyte *text = hx_string_data(value);
	int bytes = hx_string_units(value);
	hx_unit *output;
	vstring *result = hx_string_alloc(bytes, &output);
	for( int index = 0; index < bytes; index++ ) {
		vbyte code = text[index];
		output[index] = code >= 'a' && code <= 'z' ? (vbyte)(code - ('a' - 'A')) : code;
	}
	return result;
}
DEFINE_PRIM(_STRING,__string_to_upper_case,_STRING);

HL_PRIM bool HL_NAME(__string_is_space)( vstring *value, int position ) {
	int code = position >= 0 && position < hx_string_units(value) ? hx_string_data(value)[position] : -1;
	return (code > 8 && code < 14) || code == 32;
}
DEFINE_PRIM(_BOOL,__string_is_space,_STRING _I32);

/* Orders strings by code point over the common prefix, then by length. Valid UTF-8 unsigned byte order
   is identical to Unicode code-point order, matching the Wasm backends. */
HL_PRIM int HL_NAME(__string_compare_full)( vstring *left, vstring *right ) {
	int left_bytes = hx_string_units(left), right_bytes = hx_string_units(right);
	int min_bytes = left_bytes < right_bytes ? left_bytes : right_bytes;
	if( min_bytes > 0 ) {
		int cmp = memcmp(hx_string_data(left), hx_string_data(right), (size_t)min_bytes);
		if( cmp != 0 ) return cmp;
	}
	return left_bytes - right_bytes;
}
DEFINE_PRIM(_I32,__string_compare_full,_STRING _STRING);

/* As Haxe's String.fromCharCode on HashLink: a code point above U+FFFF is encoded as UTF-8,
   and a surrogate or a code past U+10FFFF is an error (a negative code produces a surrogate pair, as Haxe does). */
HL_PRIM vstring *HL_NAME(__string_from_char_code)( int code ) {
	if( code == 0 ) hl_error("HashLink String cannot contain NUL; use Bytes for binary data");
	if( code > 0 && code < 0x10000 && (code < 0xD800 || code > 0xDFFF) )
		return hx_single_char_string(code);
	if( (code >= 0xD800 && code <= 0xDFFF) || code >= 0x110000 ) {
		char message[48];
		snprintf(message, sizeof(message), "Invalid unicode char %d", code);
		hl_throw((vdynamic *)hx_string_from_utf8(message));
	}
	if( code >= 0x10000 )
		return hx_single_char_string(code);
	int offset = (int)((unsigned int)code - 0x10000u);
	vbyte pair_buf[8];
	int b0 = hx_utf8_encode_cp(((offset >> 10) & 1023) + 0xD800, pair_buf);
	int b1 = hx_utf8_encode_cp((offset & 1023) + 0xDC00, pair_buf + b0);
	return hx_string_copy_utf8(pair_buf, b0 + b1);
}
DEFINE_PRIM(_STRING,__string_from_char_code,_I32);

HL_PRIM vstring *HL_NAME(__string_from_bytes)( vbyte *value, int length ) {
	return hx_string_of_utf8(value, length);
}
DEFINE_PRIM(_STRING,__string_from_bytes,_BYTES _I32);

HL_PRIM vbyte *HL_NAME(__string_bytes)( vstring *value ) {
	return (vbyte *)hx_string_data(value);
}
DEFINE_PRIM(_BYTES,__string_bytes,_STRING);

extern double hl_parse_double( const uchar *text, int length, int *consumed );

/* The start of a text of at most 128 bytes, up to its first non-ASCII one, parsed. A function of its own: its buffer must not
   be in the frame of __std_parse_float, which allocates for longer texts. */
static HX_NOINLINE double hx_parse_short_float( const vbyte *text, int length ) {
	uchar wide[128];
	int wlen = 0, consumed = 0;
	for( int i = 0; i < length; i++ ) {
		vbyte b = text[i];
		if( b >= 0x80 ) break;
		wide[wlen++] = (uchar)b;
	}
	if( wlen == 0 ) return NAN;
	double result = hl_parse_double(wide, wlen, &consumed);
	return consumed == 0 ? NAN : result;
}

/* Std.parseFloat: leading whitespace, then the longest number hl_parse_double reads, else NaN. */
HL_PRIM double HL_NAME(__std_parse_float)( vstring *value ) {
	if( value == NULL ) return NAN;
	const vbyte *text = hx_string_data(value);
	int bytes = value->length;
	int position = 0, consumed = 0;
	while( position < bytes && (text[position] == ' ' || (text[position] >= 9 && text[position] <= 13)) )
		position++;
	int rem = bytes - position;
	if( rem <= 0 ) return NAN;
	if( rem <= 128 ) return hx_parse_short_float(text + position, rem);
	const uchar *wide = hx_string_ustr(value);
	int length = (int)ustrlen(wide), wpos = 0;
	while( wpos < length && (wide[wpos] == ' ' || (wide[wpos] >= 9 && wide[wpos] <= 13)) )
		wpos++;
	double result = hl_parse_double(wide + wpos, length - wpos, &consumed);
	return consumed == 0 ? NAN : result;
}
DEFINE_PRIM(_F64,__std_parse_float,_STRING);

/* `__std_parse_float` of the ASCII text in `length` bytes at `text`, outside the collector's heap whatever its length. */
static double hx_parse_ascii_float( const vbyte *text, int length ) {
	uchar fixed[128], *wide = fixed;
	int consumed = 0;
	if( length > 128 ) {
		wide = (uchar *)malloc((size_t)length * sizeof(uchar));
		if( wide == NULL ) hl_error("Out of memory reading a number");
	}
	for( int i = 0; i < length; i++ )
		wide[i] = (uchar)text[i];
	double result = hl_parse_double(wide, length, &consumed);
	if( wide != fixed ) free(wide);
	return consumed == 0 ? NAN : result;
}

HL_PRIM double HL_NAME(__bytes_parse_float)( hx_bytes *bytes, int offset, int length ) {
	hx_bytes_bounds(bytes, offset, length);
	return hx_parse_ascii_float(bytes->data + offset, length);
}
DEFINE_PRIM(_F64,__bytes_parse_float,_ABSTRACT(hx_bytes) _I32 _I32);

/* The same of a range of a String's UTF-8. */
HL_PRIM double HL_NAME(__string_parse_float_range)( vstring *value, int offset, int length ) {
	if( offset < 0 || length < 0 || length > hx_string_units(value) - offset )
		hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "String access out of bounds");
	return length == 0 ? NAN : hx_parse_ascii_float((const vbyte *)hx_string_data(value) + offset, length);
}
DEFINE_PRIM(_F64,__string_parse_float_range,_STRING _I32 _I32);

HL_PRIM int HL_NAME(__std_int_f64)( double value ) { return float_to_int(value); }
DEFINE_PRIM(_I32,__std_int_f64,_F64);
HL_PRIM int HL_NAME(__std_int_dynamic)( vdynamic *value ) {
	return value == NULL ? 0 : hl_dyn_casti(&value, &hlt_dyn, &hlt_i32);
}
DEFINE_PRIM(_I32,__std_int_dynamic,_DYN);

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
	if( hx_is_string(value) ) return (vstring *)value;
	return hx_string_of_ustr(hl_to_string(value));
}
DEFINE_PRIM(_STRING,__std_string,_DYN);

HL_PRIM int HL_NAME(__reflect_compare)( vdynamic *left, vdynamic *right ) {
	/* Enums have no ordering; their allocation address is not part of their value. */
	if( (left != NULL && left->t->kind == HENUM) || (right != NULL && right->t->kind == HENUM) )
		return (int)0xAABBCCDD;
	if( hx_is_string(left) && hx_is_string(right) ) {
		int cmp = HL_NAME(__string_compare_full)((vstring *)left, (vstring *)right);
		return cmp < 0 ? -1 : cmp > 0 ? 1 : 0;
	}
	return hl_dyn_compare(left, right);
}
DEFINE_PRIM(_I32,__reflect_compare,_DYN _DYN);

/* Generated dispatch supplies declared enum equality. Unknown foreign enums must
   never fall back to comparing their allocation addresses. Entirely nullary
   enums have tag equality even without a generated conformance helper. */
HL_PRIM bool HL_NAME(__dynamic_equal)(vdynamic *left, vdynamic *right) {
	if( left != NULL && right != NULL && left->t->kind == HABSTRACT && right->t->kind == HABSTRACT
		&& ucmp(left->t->abs_name, USTR("native_callback")) == 0
		&& ucmp(right->t->abs_name, USTR("native_callback")) == 0 )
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
	if( !hx_is_string(left) || !hx_is_string(right) )
		if( (left != NULL && left->t->kind == HOBJ) || (right != NULL && right->t->kind == HOBJ) ) return left == right;
	return HL_NAME(__reflect_compare)(left, right) == 0;
}
DEFINE_PRIM(_BOOL,__dynamic_equal,_DYN _DYN);

HL_PRIM bool HL_NAME(__string_starts_with)( vstring *value, vstring *prefix ) {
	int value_bytes = hx_string_units(value);
	int prefix_bytes = hx_string_units(prefix);
	return prefix_bytes <= value_bytes
		&& (prefix_bytes == 0 || memcmp(hx_string_data(value), hx_string_data(prefix), (size_t)prefix_bytes) == 0);
}
DEFINE_PRIM(_BOOL,__string_starts_with,_STRING _STRING);

HL_PRIM bool HL_NAME(__string_ends_with)( vstring *value, vstring *suffix ) {
	int value_bytes = hx_string_units(value);
	int suffix_bytes = hx_string_units(suffix);
	return suffix_bytes <= value_bytes
		&& (suffix_bytes == 0 || memcmp(hx_string_data(value) + (value_bytes - suffix_bytes), hx_string_data(suffix), (size_t)suffix_bytes) == 0);
}
DEFINE_PRIM(_BOOL,__string_ends_with,_STRING _STRING);

HL_PRIM vstring *HL_NAME(__string_replace)( vstring *value, vstring *sub, vstring *by ) {
	const vbyte *text = hx_string_data(value);
	const vbyte *search = hx_string_data(sub);
	const vbyte *replacement = hx_string_data(by);
	int value_bytes = hx_string_units(value);
	int sub_bytes = hx_string_units(sub);
	int by_bytes = hx_string_units(by);
	if( sub_bytes == 0 ) {
		/* Replacing an empty text puts `by` between the code points. */
		hx_string_buffer *buffer = HL_NAME(__string_buffer_new)();
		for( int pos = 0; pos < value_bytes; ) {
			int start = pos;
			hx_utf8_decode_at(text, value_bytes, pos, &pos);
			if( start > 0 ) HL_NAME(__string_buffer_add)(buffer, by);
			HL_NAME(__string_buffer_add_bytes)(buffer, value, start, pos);
		}
		return HL_NAME(__string_buffer_to_string)(buffer);
	}
	int matches = 0;
	for( int offset = 0; offset <= value_bytes - sub_bytes; ) {
		if( memcmp(text + offset, search, (size_t)sub_bytes) == 0 ) {
			matches++;
			offset += sub_bytes;
		} else
			offset++;
	}
	int64_t out_bytes64 = (int64_t)value_bytes + (int64_t)matches * ((int64_t)by_bytes - (int64_t)sub_bytes);
	if( out_bytes64 < 0 || out_bytes64 >= 0x7FFFFFFF )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "String is too large");
	hx_unit *output;
	vstring *result = hx_string_alloc((int)out_bytes64, &output);
	int source_offset = 0, output_offset = 0;
	while( source_offset < value_bytes ) {
		if( source_offset <= value_bytes - sub_bytes
			&& memcmp(text + source_offset, search, (size_t)sub_bytes) == 0 ) {
			if( by_bytes > 0 )
				memcpy(output + output_offset, replacement, (size_t)by_bytes);
			output_offset += by_bytes;
			source_offset += sub_bytes;
		} else {
			output[output_offset++] = text[source_offset++];
		}
	}
	return result;
}
DEFINE_PRIM(_STRING,__string_replace,_STRING _STRING _STRING);

/*
 * What restores the frames a capture leaves out, before frames are named.
 */
static int (*frame_expander)( void **frames, int count, void **out, int size ) = NULL;

void hx_set_frame_expander( int (*expand)( void **frames, int count, void **out, int size ) ) {
	frame_expander = expand;
}

/* The frames `count` captured addresses stand for, into `out` (`size` at most): a C-compiled host's inlined frames restored. */
int hx_expand_frames( void **frames, int count, void **out, int size ) {
	if( frame_expander != NULL ) return frame_expander(frames, count, out, size);
	if( count > size ) count = size;
	memcpy(out, frames, count * sizeof(void*));
	return count;
}

/* The symbols of `count` captured frame addresses, in order; a frame with no symbol is left out. */
static varray *frame_symbols( void **frames, int count ) {
	// both are live while the names are allocated: what the calls below do not write is zeroed
	void *expanded[HX_MAX_STACK_FRAMES];
	uchar symbol[512];
	int expanded_count = 0;
	if( frame_expander != NULL ) {
		count = expanded_count = frame_expander(frames, count, expanded, HX_MAX_STACK_FRAMES);
		frames = expanded;
	}
	hx_stack_zero(expanded + expanded_count, sizeof(expanded) - (size_t)expanded_count * sizeof(void*));
	hx_stack_zero(symbol, sizeof(symbol));
	int size = 0;
	varray *result = hl_alloc_array(hl_string_type, count);
	vstring **target = hl_aptr(result, vstring *);
	for( int i = 0; i < count; i++ ) {
		int length = 512;
		uchar *text = hl_setup.resolve_symbol == NULL ? NULL : hl_setup.resolve_symbol(frames[i], symbol, &length);
		if( text != NULL )
			hl_gc_store_ref(&target[size++], hx_string_of_ustr(text), hl_string_type);
	}
	result->size = size;
	return result;
}

HL_PRIM varray *HL_NAME(__exception_stack)( void ) {
	hl_thread_info *thread = hl_get_thread();
	return frame_symbols(thread->exc_stack_trace, thread->exc_stack_count);
}
DEFINE_PRIM(_ARR,__exception_stack,_NO_ARG);

HL_PRIM varray *HL_NAME(__call_stack)( void ) {
	void *frames[0x400];
	int count = hl_setup.capture_stack == NULL ? 0 : hl_setup.capture_stack(frames, 0x400);
	hx_stack_zero(frames + count, sizeof(frames) - (size_t)count * sizeof(void*));
	return frame_symbols(frames, count);
}
DEFINE_PRIM(_ARR,__call_stack,_NO_ARG);

static vbyte *frames_copy( void **frames, int count ) {
	void **block = (void**)hl_gc_alloc_noptr(sizeof(void*) * (count + 1));
	block[0] = (void*)(int_val)count;
	memcpy(block + 1, frames, sizeof(void*) * count);
	return (vbyte*)block;
}

HL_PRIM vbyte *HL_NAME(__call_stack_frames)( void ) {
	void *frames[0x400];
	int count = hl_setup.capture_stack == NULL ? 0 : hl_setup.capture_stack(frames, 0x400);
	hx_stack_zero(frames + count, sizeof(frames) - (size_t)count * sizeof(void*));
	return frames_copy(frames, count);
}
DEFINE_PRIM(_BYTES,__call_stack_frames,_NO_ARG);

HL_PRIM vbyte *HL_NAME(__exception_stack_frames)( void ) {
	hl_thread_info *thread = hl_get_thread();
	return frames_copy(thread->exc_stack_trace, thread->exc_stack_count);
}
DEFINE_PRIM(_BYTES,__exception_stack_frames,_NO_ARG);

HL_PRIM varray *HL_NAME(__stack_frame_symbols)( vbyte *frames ) {
	void **block = (void**)frames;
	return frame_symbols(block + 1, (int)(int_val)block[0]);
}
DEFINE_PRIM(_ARR,__stack_frame_symbols,_BYTES);
