#include "runtime.h"

/*
 * The checksum of a query store segment (compiler.query.QueryStore.SegmentChecksum, which mirrors it for runtimes without these
 * natives): eight lanes of 32-bit multiply-rotate rounds over little-endian words, folded into two words. It detects a damaged or
 * truncated segment; it is not a digest of what the segment holds.
 */
#define STORE_P1 2654435761u
#define STORE_P2 2246822519u
#define STORE_P3 3266489917u

static inline uint32_t store_rotl(uint32_t value, int bits) {
	return (value << bits) | (value >> (32 - bits));
}

static inline uint32_t store_round(uint32_t lane, uint32_t word) {
	return store_rotl(lane + word * STORE_P2, 13) * STORE_P1;
}

static inline uint32_t store_word(const unsigned char *at) {
	return (uint32_t)at[0] | ((uint32_t)at[1] << 8) | ((uint32_t)at[2] << 16) | ((uint32_t)at[3] << 24);
}

static uint32_t store_fold(const uint32_t *lanes, uint32_t length) {
	uint32_t value = store_rotl(lanes[0], 1) + store_rotl(lanes[1], 7) + store_rotl(lanes[2], 12) + store_rotl(lanes[3], 18);
	value ^= length;
	value ^= value >> 15;
	value *= STORE_P2;
	value ^= value >> 13;
	value *= STORE_P3;
	value ^= value >> 16;
	return value;
}

HL_PRIM void HL_NAME(__store_checksum)(vbyte *input, int offset, int length, vbyte *output) {
	if (offset < 0 || length < 0 || (input == NULL && length != 0) || output == NULL) hl_error("Invalid checksum buffer");
	const unsigned char *at = (const unsigned char *)input + offset;
	uint32_t lanes[8];
	for (int lane = 0; lane < 8; lane++) lanes[lane] = (uint32_t)(lane + 1) * STORE_P1;
	int index = 0;
	for (; index + 32 <= length; index += 32)
		for (int lane = 0; lane < 8; lane++) lanes[lane] = store_round(lanes[lane], store_word(at + index + lane * 4));
	int lane = 0;
	for (; index + 4 <= length; index += 4, lane++) lanes[lane] = store_round(lanes[lane], store_word(at + index));
	if (index < length) {
		uint32_t word = 0;
		for (int shift = 0; index < length; index++, shift += 8) word |= (uint32_t)at[index] << shift;
		lanes[lane] = store_round(lanes[lane], word);
	}
	uint32_t first = store_fold(lanes, (uint32_t)length), second = store_fold(lanes + 4, (uint32_t)length);
	for (int byte = 0; byte < 4; byte++) {
		output[byte] = (vbyte)(first >> (byte * 8));
		output[4 + byte] = (vbyte)(second >> (byte * 8));
	}
}
DEFINE_PRIM(_VOID,__store_checksum,_BYTES _I32 _I32 _BYTES);
