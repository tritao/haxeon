/* Shared BLAKE3-256 kernel (official specification). No globals, static lookup tables, allocation,
 * libc calls, or implicit Wasm stack. Constants are immediates so Wasm linking needs no data section. */
#ifndef HX_SHARED_BLAKE3_H
#define HX_SHARED_BLAKE3_H

#include <stddef.h>
#include <stdint.h>

#ifndef HAXEON_FUEL_BACKEDGE
#define HAXEON_FUEL_BACKEDGE() ((void)0)
#endif

#define HX_BLAKE3_IV0 0x6A09E667u
#define HX_BLAKE3_IV1 0xBB67AE85u
#define HX_BLAKE3_IV2 0x3C6EF372u
#define HX_BLAKE3_IV3 0xA54FF53Au
#define HX_BLAKE3_IV4 0x510E527Fu
#define HX_BLAKE3_IV5 0x9B05688Cu
#define HX_BLAKE3_IV6 0x1F83D9ABu
#define HX_BLAKE3_IV7 0x5BE0CD19u

#define HX_BLAKE3_CHUNK_START 1u
#define HX_BLAKE3_CHUNK_END   2u
#define HX_BLAKE3_PARENT      4u
#define HX_BLAKE3_ROOT        8u

#define HX_BLAKE3_BLOCK_LEN 64u
#define HX_BLAKE3_CHUNK_LEN 1024u

typedef struct {
	uint32_t key[8];
	uint32_t cv[8];
	uint64_t chunk_counter;
	uint8_t buf[64];
	uint8_t buf_len;
	uint8_t blocks_compressed;
	uint8_t flags;
	uint8_t cv_stack_len;
	uint8_t cv_stack[54 * 32];
} hx_blake3_state;

_Static_assert(sizeof(hx_blake3_state) <= 2048, "hx_blake3_state must fit in 2048 bytes");

static inline uint32_t hx_blake3_rotr32(uint32_t value, unsigned count) {
	return (value >> count) | (value << (32u - count));
}

static inline uint32_t hx_blake3_load32(const uint8_t *src) {
	return (uint32_t)src[0]
		| ((uint32_t)src[1] << 8)
		| ((uint32_t)src[2] << 16)
		| ((uint32_t)src[3] << 24);
}

static inline void hx_blake3_store32(uint8_t *dst, uint32_t value) {
	dst[0] = (uint8_t)(value);
	dst[1] = (uint8_t)(value >> 8);
	dst[2] = (uint8_t)(value >> 16);
	dst[3] = (uint8_t)(value >> 24);
}

static inline uint32_t hx_blake3_load32_padded(const uint8_t *src, uint32_t len, uint32_t offset) {
	uint32_t b0 = (offset + 0u < len) ? (uint32_t)src[offset + 0u] : 0u;
	uint32_t b1 = (offset + 1u < len) ? (uint32_t)src[offset + 1u] : 0u;
	uint32_t b2 = (offset + 2u < len) ? (uint32_t)src[offset + 2u] : 0u;
	uint32_t b3 = (offset + 3u < len) ? (uint32_t)src[offset + 3u] : 0u;
	return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

static void hx_blake3_compress(
	const uint32_t cv[8],
	uint32_t m0, uint32_t m1, uint32_t m2, uint32_t m3,
	uint32_t m4, uint32_t m5, uint32_t m6, uint32_t m7,
	uint32_t m8, uint32_t m9, uint32_t m10, uint32_t m11,
	uint32_t m12, uint32_t m13, uint32_t m14, uint32_t m15,
	uint64_t counter, uint32_t block_len, uint32_t flags,
	uint32_t *out_words, uint8_t *out_bytes
) {
	uint32_t s0 = cv[0], s1 = cv[1], s2 = cv[2], s3 = cv[3];
	uint32_t s4 = cv[4], s5 = cv[5], s6 = cv[6], s7 = cv[7];
	uint32_t s8 = HX_BLAKE3_IV0, s9 = HX_BLAKE3_IV1;
	uint32_t s10 = HX_BLAKE3_IV2, s11 = HX_BLAKE3_IV3;
	uint32_t s12 = (uint32_t)counter;
	uint32_t s13 = (uint32_t)(counter >> 32);
	uint32_t s14 = block_len;
	uint32_t s15 = flags;

#define BLAKE3_G(a, b, c, d, mx, my) do { \
	(a) = (a) + (b) + (mx); \
	(d) = hx_blake3_rotr32((d) ^ (a), 16u); \
	(c) = (c) + (d); \
	(b) = hx_blake3_rotr32((b) ^ (c), 12u); \
	(a) = (a) + (b) + (my); \
	(d) = hx_blake3_rotr32((d) ^ (a), 8u); \
	(c) = (c) + (d); \
	(b) = hx_blake3_rotr32((b) ^ (c), 7u); \
} while (0)

#define BLAKE3_ROUND(w0, w1, w2, w3, w4, w5, w6, w7, w8, w9, w10, w11, w12, w13, w14, w15) do { \
	BLAKE3_G(s0, s4, s8,  s12, w0,  w1); \
	BLAKE3_G(s1, s5, s9,  s13, w2,  w3); \
	BLAKE3_G(s2, s6, s10, s14, w4,  w5); \
	BLAKE3_G(s3, s7, s11, s15, w6,  w7); \
	BLAKE3_G(s0, s5, s10, s15, w8,  w9); \
	BLAKE3_G(s1, s6, s11, s12, w10, w11); \
	BLAKE3_G(s2, s7, s8,  s13, w12, w13); \
	BLAKE3_G(s3, s4, s9,  s14, w14, w15); \
} while (0)

	/* Permutation: [2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8] */
	/* Round 0 */
	BLAKE3_ROUND(m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15);
	/* Round 1 */
	BLAKE3_ROUND(m2, m6, m3, m10, m7, m0, m4, m13, m1, m11, m12, m5, m9, m14, m15, m8);
	/* Round 2 */
	BLAKE3_ROUND(m3, m4, m10, m12, m13, m2, m7, m14, m6, m5, m9, m0, m11, m15, m8, m1);
	/* Round 3 */
	BLAKE3_ROUND(m10, m7, m12, m9, m14, m3, m13, m15, m4, m0, m11, m2, m5, m8, m1, m6);
	/* Round 4 */
	BLAKE3_ROUND(m12, m13, m9, m11, m15, m10, m14, m8, m7, m2, m5, m3, m0, m1, m6, m4);
	/* Round 5 */
	BLAKE3_ROUND(m9, m14, m11, m5, m8, m12, m15, m1, m13, m3, m0, m10, m2, m6, m4, m7);
	/* Round 6 */
	BLAKE3_ROUND(m11, m15, m5, m0, m1, m9, m8, m6, m14, m10, m2, m12, m3, m4, m7, m13);

#undef BLAKE3_ROUND
#undef BLAKE3_G

	if (out_words != NULL) {
		out_words[0] = s0 ^ s8;
		out_words[1] = s1 ^ s9;
		out_words[2] = s2 ^ s10;
		out_words[3] = s3 ^ s11;
		out_words[4] = s4 ^ s12;
		out_words[5] = s5 ^ s13;
		out_words[6] = s6 ^ s14;
		out_words[7] = s7 ^ s15;
	}
	if (out_bytes != NULL) {
		hx_blake3_store32(out_bytes + 0, s0 ^ s8);
		hx_blake3_store32(out_bytes + 4, s1 ^ s9);
		hx_blake3_store32(out_bytes + 8, s2 ^ s10);
		hx_blake3_store32(out_bytes + 12, s3 ^ s11);
		hx_blake3_store32(out_bytes + 16, s4 ^ s12);
		hx_blake3_store32(out_bytes + 20, s5 ^ s13);
		hx_blake3_store32(out_bytes + 24, s6 ^ s14);
		hx_blake3_store32(out_bytes + 28, s7 ^ s15);
	}
}

static inline void hx_blake3_compress_block(
	const uint32_t cv[8], const uint8_t block[64], uint64_t counter,
	uint32_t block_len, uint32_t flags, uint32_t out_words[8]
) {
	hx_blake3_compress(
		cv,
		hx_blake3_load32(block + 0), hx_blake3_load32(block + 4),
		hx_blake3_load32(block + 8), hx_blake3_load32(block + 12),
		hx_blake3_load32(block + 16), hx_blake3_load32(block + 20),
		hx_blake3_load32(block + 24), hx_blake3_load32(block + 28),
		hx_blake3_load32(block + 32), hx_blake3_load32(block + 36),
		hx_blake3_load32(block + 40), hx_blake3_load32(block + 44),
		hx_blake3_load32(block + 48), hx_blake3_load32(block + 52),
		hx_blake3_load32(block + 56), hx_blake3_load32(block + 60),
		counter, block_len, flags,
		out_words, NULL
	);
}

static void hx_blake3_init(hx_blake3_state *state) {
	state->key[0] = HX_BLAKE3_IV0;
	state->key[1] = HX_BLAKE3_IV1;
	state->key[2] = HX_BLAKE3_IV2;
	state->key[3] = HX_BLAKE3_IV3;
	state->key[4] = HX_BLAKE3_IV4;
	state->key[5] = HX_BLAKE3_IV5;
	state->key[6] = HX_BLAKE3_IV6;
	state->key[7] = HX_BLAKE3_IV7;
	state->cv[0] = HX_BLAKE3_IV0;
	state->cv[1] = HX_BLAKE3_IV1;
	state->cv[2] = HX_BLAKE3_IV2;
	state->cv[3] = HX_BLAKE3_IV3;
	state->cv[4] = HX_BLAKE3_IV4;
	state->cv[5] = HX_BLAKE3_IV5;
	state->cv[6] = HX_BLAKE3_IV6;
	state->cv[7] = HX_BLAKE3_IV7;
	state->chunk_counter = 0u;
	state->buf_len = 0u;
	state->blocks_compressed = 0u;
	state->flags = 0u;
	state->cv_stack_len = 0u;
}

static void hx_blake3_update(hx_blake3_state *state, const uint8_t *input, size_t length) {
	while (length > 0u) {
		size_t chunk_len = (size_t)state->blocks_compressed * HX_BLAKE3_BLOCK_LEN + (size_t)state->buf_len;
		if (chunk_len == HX_BLAKE3_CHUNK_LEN) {
			uint32_t block_flags = (uint32_t)state->flags | HX_BLAKE3_CHUNK_END;
			hx_blake3_compress_block(
				state->cv, state->buf, state->chunk_counter,
				HX_BLAKE3_BLOCK_LEN, block_flags, state->cv
			);
			uint64_t total_chunks = state->chunk_counter + 1u;
			while ((total_chunks & 1u) == 0u) {
				state->cv_stack_len--;
				const uint8_t *left = state->cv_stack + (size_t)state->cv_stack_len * 32u;
				hx_blake3_compress(
					state->key,
					hx_blake3_load32(left + 0), hx_blake3_load32(left + 4),
					hx_blake3_load32(left + 8), hx_blake3_load32(left + 12),
					hx_blake3_load32(left + 16), hx_blake3_load32(left + 20),
					hx_blake3_load32(left + 24), hx_blake3_load32(left + 28),
					state->cv[0], state->cv[1], state->cv[2], state->cv[3],
					state->cv[4], state->cv[5], state->cv[6], state->cv[7],
					0u, HX_BLAKE3_BLOCK_LEN, (uint32_t)state->flags | HX_BLAKE3_PARENT,
					state->cv, NULL
				);
				total_chunks >>= 1;
				HAXEON_FUEL_BACKEDGE();
			}
			uint8_t *dst = state->cv_stack + (size_t)state->cv_stack_len * 32u;
			hx_blake3_store32(dst + 0, state->cv[0]);
			hx_blake3_store32(dst + 4, state->cv[1]);
			hx_blake3_store32(dst + 8, state->cv[2]);
			hx_blake3_store32(dst + 12, state->cv[3]);
			hx_blake3_store32(dst + 16, state->cv[4]);
			hx_blake3_store32(dst + 20, state->cv[5]);
			hx_blake3_store32(dst + 24, state->cv[6]);
			hx_blake3_store32(dst + 28, state->cv[7]);
			state->cv_stack_len++;

			state->cv[0] = state->key[0];
			state->cv[1] = state->key[1];
			state->cv[2] = state->key[2];
			state->cv[3] = state->key[3];
			state->cv[4] = state->key[4];
			state->cv[5] = state->key[5];
			state->cv[6] = state->key[6];
			state->cv[7] = state->key[7];
			state->chunk_counter += 1u;
			state->buf_len = 0u;
			state->blocks_compressed = 0u;
			chunk_len = 0u;
			HAXEON_FUEL_BACKEDGE();
		}

		size_t want = HX_BLAKE3_CHUNK_LEN - chunk_len;
		size_t take = length < want ? length : want;
		while (take > 0u) {
			if (state->buf_len == HX_BLAKE3_BLOCK_LEN) {
				uint32_t block_flags = (uint32_t)state->flags
					| (state->blocks_compressed == 0u ? HX_BLAKE3_CHUNK_START : 0u);
				hx_blake3_compress_block(
					state->cv, state->buf, state->chunk_counter,
					HX_BLAKE3_BLOCK_LEN, block_flags, state->cv
				);
				state->blocks_compressed++;
				state->buf_len = 0u;
				HAXEON_FUEL_BACKEDGE();
			}
			if (state->buf_len == 0u && take > HX_BLAKE3_BLOCK_LEN) {
				uint32_t block_flags = (uint32_t)state->flags
					| (state->blocks_compressed == 0u ? HX_BLAKE3_CHUNK_START : 0u);
				hx_blake3_compress_block(
					state->cv, input, state->chunk_counter,
					HX_BLAKE3_BLOCK_LEN, block_flags, state->cv
				);
				state->blocks_compressed++;
				input += HX_BLAKE3_BLOCK_LEN;
				length -= HX_BLAKE3_BLOCK_LEN;
				take -= HX_BLAKE3_BLOCK_LEN;
				HAXEON_FUEL_BACKEDGE();
			} else {
				size_t copy = HX_BLAKE3_BLOCK_LEN - (size_t)state->buf_len;
				if (copy > take) copy = take;
				for (size_t i = 0u; i < copy; ++i) {
					state->buf[(size_t)state->buf_len + i] = input[i];
				}
				state->buf_len = (uint8_t)(state->buf_len + (uint8_t)copy);
				input += copy;
				length -= copy;
				take -= copy;
				HAXEON_FUEL_BACKEDGE();
			}
		}
	}
}

static void hx_blake3_finalize(const hx_blake3_state *state, uint8_t output[32]) {
	uint32_t buf_len = (uint32_t)state->buf_len;
	uint32_t chunk_flags = (uint32_t)state->flags
		| (state->blocks_compressed == 0u ? HX_BLAKE3_CHUNK_START : 0u)
		| HX_BLAKE3_CHUNK_END
		| (state->cv_stack_len == 0u ? HX_BLAKE3_ROOT : 0u);

	hx_blake3_compress(
		state->cv,
		hx_blake3_load32_padded(state->buf, buf_len, 0u),
		hx_blake3_load32_padded(state->buf, buf_len, 4u),
		hx_blake3_load32_padded(state->buf, buf_len, 8u),
		hx_blake3_load32_padded(state->buf, buf_len, 12u),
		hx_blake3_load32_padded(state->buf, buf_len, 16u),
		hx_blake3_load32_padded(state->buf, buf_len, 20u),
		hx_blake3_load32_padded(state->buf, buf_len, 24u),
		hx_blake3_load32_padded(state->buf, buf_len, 28u),
		hx_blake3_load32_padded(state->buf, buf_len, 32u),
		hx_blake3_load32_padded(state->buf, buf_len, 36u),
		hx_blake3_load32_padded(state->buf, buf_len, 40u),
		hx_blake3_load32_padded(state->buf, buf_len, 44u),
		hx_blake3_load32_padded(state->buf, buf_len, 48u),
		hx_blake3_load32_padded(state->buf, buf_len, 52u),
		hx_blake3_load32_padded(state->buf, buf_len, 56u),
		hx_blake3_load32_padded(state->buf, buf_len, 60u),
		state->chunk_counter, buf_len, chunk_flags,
		NULL, output
	);

	uint32_t stack_len = (uint32_t)state->cv_stack_len;
	while (stack_len > 0u) {
		stack_len--;
		const uint8_t *left = state->cv_stack + (size_t)stack_len * 32u;
		uint32_t parent_flags = (uint32_t)state->flags | HX_BLAKE3_PARENT
			| (stack_len == 0u ? HX_BLAKE3_ROOT : 0u);
		hx_blake3_compress(
			state->key,
			hx_blake3_load32(left + 0), hx_blake3_load32(left + 4),
			hx_blake3_load32(left + 8), hx_blake3_load32(left + 12),
			hx_blake3_load32(left + 16), hx_blake3_load32(left + 20),
			hx_blake3_load32(left + 24), hx_blake3_load32(left + 28),
			hx_blake3_load32(output + 0), hx_blake3_load32(output + 4),
			hx_blake3_load32(output + 8), hx_blake3_load32(output + 12),
			hx_blake3_load32(output + 16), hx_blake3_load32(output + 20),
			hx_blake3_load32(output + 24), hx_blake3_load32(output + 28),
			0u, HX_BLAKE3_BLOCK_LEN, parent_flags,
			NULL, output
		);
		HAXEON_FUEL_BACKEDGE();
	}
}

static void hx_blake3_digest(const uint8_t *input, size_t length, uint8_t output[32], hx_blake3_state *state) {
	hx_blake3_init(state);
	hx_blake3_update(state, input, length);
	hx_blake3_finalize(state, output);
}

#endif
