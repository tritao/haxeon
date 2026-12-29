/* A single-buffer inflater of a zlib stream (RFC 1950, RFC 1951), with which the stack traces read the compressed DWARF of
 * release executables (hlc_stack.c): the whole input and the whole output are in memory, so there is no window, no streaming
 * state and no allocation. Small before fast: it runs on a few sections, once. Every read of the input and write of the output
 * is checked, so a damaged or truncated stream fails. It accepts what zlib's inflate accepts, preset dictionaries aside,
 * including bytes after the stream. Tested by tests/native/test-hlc-inflate.py. */
#ifndef HLC_INFLATE_H
#define HLC_INFLATE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* Codes up to this long are decoded by one table lookup; longer ones, which are rare, a bit at a time. */
#define HLC_FAST_BITS 9

typedef struct {
	const unsigned char *in, *in_end;
	uint64_t bits;	// the next bits of the stream, the first one lowest; zero above the `count` that are valid
	int count;
} hlc_bit_reader;

/* A canonical Huffman code: how many codes have each length, the symbols in code order, and the lookup of the short codes by
 * their next HLC_FAST_BITS bits, `length << 9 | symbol`, or 0. */
typedef struct {
	uint16_t lengths[16];
	uint16_t symbols[288];
	uint16_t fast[1 << HLC_FAST_BITS];
} hlc_huffman;

static void hlc_refill( hlc_bit_reader *r ) {
	while( r->count <= 56 && r->in < r->in_end ) {
		r->bits |= (uint64_t)*r->in++ << r->count;
		r->count += 8;
	}
}

static void hlc_consume( hlc_bit_reader *r, int n ) {
	r->bits >>= n;
	r->count -= n;
}

/* The next `n` bits (at most 16), or -1 past the end of the input. */
static int hlc_bits( hlc_bit_reader *r, int n ) {
	if( r->count < n ) {
		hlc_refill(r);
		if( r->count < n ) return -1;
	}
	int value = (int)(r->bits & (((uint64_t)1 << n) - 1));
	hlc_consume(r, n);
	return value;
}

/* Drops the bits up to the next byte boundary and gives back the whole bytes read ahead. */
static void hlc_align( hlc_bit_reader *r ) {
	r->in -= r->count >> 3;
	r->bits = 0;
	r->count = 0;
}

/* Builds the code from each symbol's length (0: unused). False where zlib refuses the lengths: more codes than the lengths
 * allow, or unused ones left over, unless `partial` and no code is longer than one bit. */
static bool hlc_build_huffman( hlc_huffman *h, const unsigned char *lengths, int count, bool partial ) {
	memset(h->lengths, 0, sizeof(h->lengths));
	memset(h->fast, 0, sizeof(h->fast));
	for(int i=0;i<count;i++) h->lengths[lengths[i]]++;
	int left = 1, longest = 0;
	for(int length=1;length<16;length++) {
		left = (left << 1) - h->lengths[length];
		if( left < 0 ) return false;
		if( h->lengths[length] ) longest = length;
	}
	h->lengths[0] = 0;
	if( left > 0 && !(partial && longest <= 1) ) return false;
	int offsets[16], next[16], code = 0, offset = 0;
	for(int length=1;length<16;length++) {
		code = (code + h->lengths[length - 1]) << 1;
		next[length] = code;
		offsets[length] = offset;
		offset += h->lengths[length];
	}
	for(int symbol=0;symbol<count;symbol++) {
		int length = lengths[symbol];
		if( !length ) continue;
		h->symbols[offsets[length]++] = (uint16_t)symbol;
		int value = next[length]++;
		if( length > HLC_FAST_BITS ) continue;
		int reversed = 0; // the stream has a code's first bit lowest
		for(int i=0;i<length;i++) reversed |= ((value >> i) & 1) << (length - 1 - i);
		for(int i=reversed;i<(1 << HLC_FAST_BITS);i+=1 << length) h->fast[i] = (uint16_t)(length << 9 | symbol);
	}
	return true;
}

/* The next symbol, or -1 for bits that are no code or end short. */
static int hlc_decode( hlc_bit_reader *r, const hlc_huffman *h ) {
	if( r->count < 15 ) hlc_refill(r);
	int entry = h->fast[r->bits & ((1 << HLC_FAST_BITS) - 1)];
	if( entry ) {
		if( (entry >> 9) > r->count ) return -1;
		hlc_consume(r, entry >> 9);
		return entry & 511;
	}
	int code = 0, first = 0, index = 0;
	for(int length=1;length<16 && length<=r->count;length++) {
		code |= (int)(r->bits >> (length - 1)) & 1;
		int count = h->lengths[length];
		if( code - first < count ) {
			hlc_consume(r, length);
			return h->symbols[index + code - first];
		}
		index += count;
		first = (first + count) << 1;
		code <<= 1;
	}
	return -1;
}

/* Reads a dynamic block's code lengths, themselves Huffman coded, and builds its two codes. */
static bool hlc_read_codes( hlc_bit_reader *r, hlc_huffman *literals, hlc_huffman *distances ) {
	static const unsigned char order[19] = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
	int literal_count = hlc_bits(r, 5) + 257, distance_count = hlc_bits(r, 5) + 1, code_count = hlc_bits(r, 4) + 4;
	if( literal_count < 257 || literal_count > 286 || distance_count < 1 || distance_count > 30 || code_count < 4 ) return false;
	unsigned char lengths[286 + 30] = { 0 };
	for(int i=0;i<code_count;i++) {
		int length = hlc_bits(r, 3);
		if( length < 0 ) return false;
		lengths[order[i]] = (unsigned char)length;
	}
	// The code of the lengths is built where the literals' will be, which it is read before.
	if( !hlc_build_huffman(literals, lengths, 19, false) ) return false;
	int total = literal_count + distance_count;
	for(int i=0;i<total;) {
		int symbol = hlc_decode(r, literals), value = 0, repeat = 1;
		if( symbol < 0 ) return false;
		if( symbol < 16 ) value = symbol;
		else if( symbol == 16 ) {
			if( i == 0 ) return false;
			value = lengths[i - 1];
			repeat = hlc_bits(r, 2) + 3;
		} else if( symbol == 17 ) repeat = hlc_bits(r, 3) + 3;
		else repeat = hlc_bits(r, 7) + 11;
		// Past the end of the input, hlc_bits' -1 makes `repeat` less than the least it can be.
		if( repeat < (symbol < 16 ? 1 : symbol == 18 ? 11 : 3) || repeat > total - i ) return false;
		while( repeat-- ) lengths[i++] = (unsigned char)value;
	}
	if( lengths[256] == 0 ) return false; // no end of block
	return hlc_build_huffman(literals, lengths, literal_count, true)
		&& hlc_build_huffman(distances, lengths + literal_count, distance_count, true);
}

static bool hlc_fixed_codes( hlc_huffman *literals, hlc_huffman *distances ) {
	unsigned char lengths[288];
	memset(lengths, 8, 288);
	memset(lengths + 144, 9, 256 - 144);
	memset(lengths + 256, 7, 280 - 256);
	if( !hlc_build_huffman(literals, lengths, 288, false) ) return false;
	memset(lengths, 5, 32); // 30 and 31 have codes but no distance: hlc_inflate_block refuses them
	return hlc_build_huffman(distances, lengths, 32, false);
}

/* A Huffman coded block, up to its end symbol. */
static bool hlc_inflate_block( hlc_bit_reader *r, const hlc_huffman *literals, const hlc_huffman *distances, unsigned char *out,
	size_t size, size_t *position ) {
	static const uint16_t length_base[29] = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83,
		99, 115, 131, 163, 195, 227, 258 };
	static const unsigned char length_extra[29] = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4,
		5, 5, 5, 5, 0 };
	static const uint16_t distance_base[30] = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
		1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
	static const unsigned char distance_extra[30] = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10,
		11, 11, 12, 12, 13, 13 };
	size_t at = *position;
	for(;;) {
		int symbol = hlc_decode(r, literals);
		if( symbol < 0 ) return false;
		if( symbol < 256 ) {
			if( at == size ) return false;
			out[at++] = (unsigned char)symbol;
			continue;
		}
		if( symbol == 256 ) break;
		symbol -= 257;
		if( symbol >= 29 ) return false;
		int extra = hlc_bits(r, length_extra[symbol]);
		if( extra < 0 ) return false;
		size_t length = (size_t)length_base[symbol] + (size_t)extra;
		symbol = hlc_decode(r, distances);
		if( symbol < 0 || symbol >= 30 ) return false;
		extra = hlc_bits(r, distance_extra[symbol]);
		if( extra < 0 ) return false;
		size_t distance = (size_t)distance_base[symbol] + (size_t)extra;
		if( distance > at || length > size - at ) return false;
		if( distance >= length ) {
			memcpy(out + at, out + at - distance, length);
			at += length;
		} else {
			// The copy overlaps what it writes, repeating the last `distance` bytes.
			for(;length;length--,at++) out[at] = out[at - distance];
		}
	}
	*position = at;
	return true;
}

static uint32_t hlc_adler32( const unsigned char *data, size_t size ) {
	uint32_t a = 1, b = 0;
	while( size ) {
		size_t chunk = size < 5552 ? size : 5552; // the most sums 32 bits hold before the modulo
		size -= chunk;
		while( chunk-- ) { a += *data++; b += a; }
		a %= 65521;
		b %= 65521;
	}
	return b << 16 | a;
}

/* Inflates the zlib stream in `data` into `out`. True when the stream is whole, its checksum matches and it inflates to
 * exactly `out_size` bytes; `out` holds nothing to use otherwise. */
static bool hlc_inflate_zlib( const unsigned char *data, size_t size, unsigned char *out, size_t out_size ) {
	if( size < 6 || (data[0] & 0x0F) != 8 || (data[0] >> 4) > 7 || (data[0] * 256 + data[1]) % 31 != 0 || (data[1] & 0x20) )
		return false;
	hlc_bit_reader r = { data + 2, data + size, 0, 0 };
	hlc_huffman literals, distances;
	size_t at = 0;
	int final;
	do {
		final = hlc_bits(&r, 1);
		int type = hlc_bits(&r, 2);
		if( final < 0 || type < 0 || type == 3 ) return false;
		if( type == 0 ) {
			hlc_align(&r);
			if( r.in_end - r.in < 4 ) return false;
			size_t length = r.in[0] | (size_t)r.in[1] << 8;
			if( (length ^ (r.in[2] | (size_t)r.in[3] << 8)) != 0xFFFF ) return false;
			r.in += 4;
			if( length > (size_t)(r.in_end - r.in) || length > out_size - at ) return false;
			if( length ) memcpy(out + at, r.in, length);
			r.in += length;
			at += length;
		} else {
			if( !(type == 1 ? hlc_fixed_codes(&literals, &distances) : hlc_read_codes(&r, &literals, &distances)) ) return false;
			if( !hlc_inflate_block(&r, &literals, &distances, out, out_size, &at) ) return false;
		}
	} while( !final );
	hlc_align(&r);
	if( at != out_size || r.in_end - r.in < 4 ) return false;
	uint32_t expected = (uint32_t)r.in[0] << 24 | (uint32_t)r.in[1] << 16 | (uint32_t)r.in[2] << 8 | r.in[3];
	return hlc_adler32(out, out_size) == expected;
}

#endif
