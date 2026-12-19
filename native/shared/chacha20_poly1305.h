/* Shared RFC 8439 ChaCha20-Poly1305 AEAD kernel.
 * Freestanding: no globals, no static lookup tables, no allocation, no libc calls, and no implicit Wasm shadow stack. */
#ifndef HX_SHARED_CHACHA20_POLY1305_H
#define HX_SHARED_CHACHA20_POLY1305_H

#include <stddef.h>
#include <stdint.h>

#ifndef HAXEON_FUEL_BACKEDGE
#define HAXEON_FUEL_BACKEDGE() ((void)0)
#endif

static inline uint32_t hx_chacha20_rotl32(uint32_t value, unsigned count) {
	return (value << count) | (value >> (32u - count));
}

static inline uint32_t hx_chacha20_load32(const uint8_t *src) {
	return (uint32_t)src[0]
		| ((uint32_t)src[1] << 8)
		| ((uint32_t)src[2] << 16)
		| ((uint32_t)src[3] << 24);
}

static inline uint32_t hx_chacha20_load32_padded(const uint8_t *src, size_t len, size_t offset) {
	uint32_t b0 = (offset + 0u < len) ? (uint32_t)src[offset + 0u] : 0u;
	uint32_t b1 = (offset + 1u < len) ? (uint32_t)src[offset + 1u] : 0u;
	uint32_t b2 = (offset + 2u < len) ? (uint32_t)src[offset + 2u] : 0u;
	uint32_t b3 = (offset + 3u < len) ? (uint32_t)src[offset + 3u] : 0u;
	return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

static inline void hx_chacha20_store32(uint8_t *dst, uint32_t value) {
	dst[0] = (uint8_t)(value);
	dst[1] = (uint8_t)(value >> 8);
	dst[2] = (uint8_t)(value >> 16);
	dst[3] = (uint8_t)(value >> 24);
}

static inline void hx_chacha20_xor_word(uint8_t *dst, const uint8_t *src, size_t len, size_t offset, uint32_t keystream) {
	if (offset + 4u <= len) {
		uint32_t plain = hx_chacha20_load32(src + offset);
		hx_chacha20_store32(dst + offset, plain ^ keystream);
		return;
	}
	if (offset + 0u < len) dst[offset + 0u] = (uint8_t)(src[offset + 0u] ^ (uint8_t)(keystream));
	if (offset + 1u < len) dst[offset + 1u] = (uint8_t)(src[offset + 1u] ^ (uint8_t)(keystream >> 8));
	if (offset + 2u < len) dst[offset + 2u] = (uint8_t)(src[offset + 2u] ^ (uint8_t)(keystream >> 16));
	if (offset + 3u < len) dst[offset + 3u] = (uint8_t)(src[offset + 3u] ^ (uint8_t)(keystream >> 24));
}

#define HX_CHACHA20_QR(a, b, c, d) do { \
	(a) += (b); (d) ^= (a); (d) = hx_chacha20_rotl32((d), 16u); \
	(c) += (d); (b) ^= (c); (b) = hx_chacha20_rotl32((b), 12u); \
	(a) += (b); (d) ^= (a); (d) = hx_chacha20_rotl32((d), 8u); \
	(c) += (d); (b) ^= (c); (b) = hx_chacha20_rotl32((b), 7u); \
} while (0)

static void hx_chacha20_xor(
	const uint8_t key[32],
	const uint8_t nonce[12],
	uint32_t counter,
	const uint8_t *input,
	size_t length,
	uint8_t *output
) {
	const uint32_t s0 = 0x61707865u;
	const uint32_t s1 = 0x3320646eu;
	const uint32_t s2 = 0x79622d32u;
	const uint32_t s3 = 0x6b206574u;
	const uint32_t s4 = hx_chacha20_load32(key + 0u);
	const uint32_t s5 = hx_chacha20_load32(key + 4u);
	const uint32_t s6 = hx_chacha20_load32(key + 8u);
	const uint32_t s7 = hx_chacha20_load32(key + 12u);
	const uint32_t s8 = hx_chacha20_load32(key + 16u);
	const uint32_t s9 = hx_chacha20_load32(key + 20u);
	const uint32_t s10 = hx_chacha20_load32(key + 24u);
	const uint32_t s11 = hx_chacha20_load32(key + 28u);
	const uint32_t s13 = hx_chacha20_load32(nonce + 0u);
	const uint32_t s14 = hx_chacha20_load32(nonce + 4u);
	const uint32_t s15 = hx_chacha20_load32(nonce + 8u);

	size_t offset = 0u;
	while (offset < length) {
		uint32_t s12 = counter;
		uint32_t x0 = s0, x1 = s1, x2 = s2, x3 = s3;
		uint32_t x4 = s4, x5 = s5, x6 = s6, x7 = s7;
		uint32_t x8 = s8, x9 = s9, x10 = s10, x11 = s11;
		uint32_t x12 = s12, x13 = s13, x14 = s14, x15 = s15;

		for (unsigned round = 0u; round < 10u; ++round) {
			HX_CHACHA20_QR(x0, x4, x8, x12);
			HX_CHACHA20_QR(x1, x5, x9, x13);
			HX_CHACHA20_QR(x2, x6, x10, x14);
			HX_CHACHA20_QR(x3, x7, x11, x15);
			HX_CHACHA20_QR(x0, x5, x10, x15);
			HX_CHACHA20_QR(x1, x6, x11, x12);
			HX_CHACHA20_QR(x2, x7, x8, x13);
			HX_CHACHA20_QR(x3, x4, x9, x14);
			HAXEON_FUEL_BACKEDGE();
		}

		x0 += s0; x1 += s1; x2 += s2; x3 += s3;
		x4 += s4; x5 += s5; x6 += s6; x7 += s7;
		x8 += s8; x9 += s9; x10 += s10; x11 += s11;
		x12 += s12; x13 += s13; x14 += s14; x15 += s15;

		size_t block_len = length - offset;
		if (block_len > 64u) block_len = 64u;
		const uint8_t *in_block = input + offset;
		uint8_t *out_block = output + offset;

		if (block_len == 64u) {
			hx_chacha20_store32(out_block + 0u, hx_chacha20_load32(in_block + 0u) ^ x0);
			hx_chacha20_store32(out_block + 4u, hx_chacha20_load32(in_block + 4u) ^ x1);
			hx_chacha20_store32(out_block + 8u, hx_chacha20_load32(in_block + 8u) ^ x2);
			hx_chacha20_store32(out_block + 12u, hx_chacha20_load32(in_block + 12u) ^ x3);
			hx_chacha20_store32(out_block + 16u, hx_chacha20_load32(in_block + 16u) ^ x4);
			hx_chacha20_store32(out_block + 20u, hx_chacha20_load32(in_block + 20u) ^ x5);
			hx_chacha20_store32(out_block + 24u, hx_chacha20_load32(in_block + 24u) ^ x6);
			hx_chacha20_store32(out_block + 28u, hx_chacha20_load32(in_block + 28u) ^ x7);
			hx_chacha20_store32(out_block + 32u, hx_chacha20_load32(in_block + 32u) ^ x8);
			hx_chacha20_store32(out_block + 36u, hx_chacha20_load32(in_block + 36u) ^ x9);
			hx_chacha20_store32(out_block + 40u, hx_chacha20_load32(in_block + 40u) ^ x10);
			hx_chacha20_store32(out_block + 44u, hx_chacha20_load32(in_block + 44u) ^ x11);
			hx_chacha20_store32(out_block + 48u, hx_chacha20_load32(in_block + 48u) ^ x12);
			hx_chacha20_store32(out_block + 52u, hx_chacha20_load32(in_block + 52u) ^ x13);
			hx_chacha20_store32(out_block + 56u, hx_chacha20_load32(in_block + 56u) ^ x14);
			hx_chacha20_store32(out_block + 60u, hx_chacha20_load32(in_block + 60u) ^ x15);
		} else {
			hx_chacha20_xor_word(out_block, in_block, block_len, 0u, x0);
			hx_chacha20_xor_word(out_block, in_block, block_len, 4u, x1);
			hx_chacha20_xor_word(out_block, in_block, block_len, 8u, x2);
			hx_chacha20_xor_word(out_block, in_block, block_len, 12u, x3);
			hx_chacha20_xor_word(out_block, in_block, block_len, 16u, x4);
			hx_chacha20_xor_word(out_block, in_block, block_len, 20u, x5);
			hx_chacha20_xor_word(out_block, in_block, block_len, 24u, x6);
			hx_chacha20_xor_word(out_block, in_block, block_len, 28u, x7);
			hx_chacha20_xor_word(out_block, in_block, block_len, 32u, x8);
			hx_chacha20_xor_word(out_block, in_block, block_len, 36u, x9);
			hx_chacha20_xor_word(out_block, in_block, block_len, 40u, x10);
			hx_chacha20_xor_word(out_block, in_block, block_len, 44u, x11);
			hx_chacha20_xor_word(out_block, in_block, block_len, 48u, x12);
			hx_chacha20_xor_word(out_block, in_block, block_len, 52u, x13);
			hx_chacha20_xor_word(out_block, in_block, block_len, 56u, x14);
			hx_chacha20_xor_word(out_block, in_block, block_len, 60u, x15);
		}

		offset += block_len;
		counter += 1u;
		HAXEON_FUEL_BACKEDGE();
	}
}

#define HX_POLY1305_BLOCK(m0, m1, m2, m3) do { \
	h0 += (m0) & 0x03ffffffu; \
	h1 += (((m0) >> 26) | ((m1) << 6)) & 0x03ffffffu; \
	h2 += (((m1) >> 20) | ((m2) << 12)) & 0x03ffffffu; \
	h3 += (((m2) >> 14) | ((m3) << 18)) & 0x03ffffffu; \
	h4 += ((m3) >> 8) | (1u << 24); \
	uint64_t d0 = (uint64_t)h0 * r0 + (uint64_t)h1 * s4 + (uint64_t)h2 * s3 + (uint64_t)h3 * s2 + (uint64_t)h4 * s1; \
	uint64_t d1 = (uint64_t)h0 * r1 + (uint64_t)h1 * r0 + (uint64_t)h2 * s4 + (uint64_t)h3 * s3 + (uint64_t)h4 * s2; \
	uint64_t d2 = (uint64_t)h0 * r2 + (uint64_t)h1 * r1 + (uint64_t)h2 * r0 + (uint64_t)h3 * s4 + (uint64_t)h4 * s3; \
	uint64_t d3 = (uint64_t)h0 * r3 + (uint64_t)h1 * r2 + (uint64_t)h2 * r1 + (uint64_t)h3 * r0 + (uint64_t)h4 * s4; \
	uint64_t d4 = (uint64_t)h0 * r4 + (uint64_t)h1 * r3 + (uint64_t)h2 * r2 + (uint64_t)h3 * r1 + (uint64_t)h4 * r0; \
	uint32_t carry; \
	carry = (uint32_t)(d0 >> 26); h0 = (uint32_t)d0 & 0x03ffffffu; \
	d1 += carry; carry = (uint32_t)(d1 >> 26); h1 = (uint32_t)d1 & 0x03ffffffu; \
	d2 += carry; carry = (uint32_t)(d2 >> 26); h2 = (uint32_t)d2 & 0x03ffffffu; \
	d3 += carry; carry = (uint32_t)(d3 >> 26); h3 = (uint32_t)d3 & 0x03ffffffu; \
	d4 += carry; carry = (uint32_t)(d4 >> 26); h4 = (uint32_t)d4 & 0x03ffffffu; \
	h0 += carry * 5u; carry = h0 >> 26; h0 &= 0x03ffffffu; \
	h1 += carry; \
} while (0)

static uint32_t hx_chacha20_poly1305_mac(
	const uint8_t key[32],
	const uint8_t nonce[12],
	const uint8_t *aad,
	size_t aad_len,
	const uint8_t *ciphertext,
	size_t ct_len,
	uint8_t *out_tag,
	const uint8_t *verify_tag
) {
	/* RFC 8439 Section 2.6: Poly1305 one-time key from ChaCha20 block counter = 0. */
	const uint32_t k0 = 0x61707865u;
	const uint32_t k1 = 0x3320646eu;
	const uint32_t k2 = 0x79622d32u;
	const uint32_t k3 = 0x6b206574u;
	const uint32_t k4 = hx_chacha20_load32(key + 0u);
	const uint32_t k5 = hx_chacha20_load32(key + 4u);
	const uint32_t k6 = hx_chacha20_load32(key + 8u);
	const uint32_t k7 = hx_chacha20_load32(key + 12u);
	const uint32_t k8 = hx_chacha20_load32(key + 16u);
	const uint32_t k9 = hx_chacha20_load32(key + 20u);
	const uint32_t k10 = hx_chacha20_load32(key + 24u);
	const uint32_t k11 = hx_chacha20_load32(key + 28u);
	const uint32_t k12 = 0u;
	const uint32_t k13 = hx_chacha20_load32(nonce + 0u);
	const uint32_t k14 = hx_chacha20_load32(nonce + 4u);
	const uint32_t k15 = hx_chacha20_load32(nonce + 8u);

	uint32_t x0 = k0, x1 = k1, x2 = k2, x3 = k3;
	uint32_t x4 = k4, x5 = k5, x6 = k6, x7 = k7;
	uint32_t x8 = k8, x9 = k9, x10 = k10, x11 = k11;
	uint32_t x12 = k12, x13 = k13, x14 = k14, x15 = k15;

	for (unsigned round = 0u; round < 10u; ++round) {
		HX_CHACHA20_QR(x0, x4, x8, x12);
		HX_CHACHA20_QR(x1, x5, x9, x13);
		HX_CHACHA20_QR(x2, x6, x10, x14);
		HX_CHACHA20_QR(x3, x7, x11, x15);
		HX_CHACHA20_QR(x0, x5, x10, x15);
		HX_CHACHA20_QR(x1, x6, x11, x12);
		HX_CHACHA20_QR(x2, x7, x8, x13);
		HX_CHACHA20_QR(x3, x4, x9, x14);
		HAXEON_FUEL_BACKEDGE();
	}

	uint32_t t0 = (x0 + k0) & 0x0fffffffu;
	uint32_t t1 = (x1 + k1) & 0x0ffffffcu;
	uint32_t t2 = (x2 + k2) & 0x0ffffffcu;
	uint32_t t3 = (x3 + k3) & 0x0ffffffcu;
	uint32_t pad0 = x4 + k4;
	uint32_t pad1 = x5 + k5;
	uint32_t pad2 = x6 + k6;
	uint32_t pad3 = x7 + k7;

	uint32_t r0 = t0 & 0x03ffffffu;
	uint32_t r1 = ((t0 >> 26) | (t1 << 6)) & 0x03ffffffu;
	uint32_t r2 = ((t1 >> 20) | (t2 << 12)) & 0x03ffffffu;
	uint32_t r3 = ((t2 >> 14) | (t3 << 18)) & 0x03ffffffu;
	uint32_t r4 = t3 >> 8;

	uint32_t s1 = r1 * 5u;
	uint32_t s2 = r2 * 5u;
	uint32_t s3 = r3 * 5u;
	uint32_t s4 = r4 * 5u;

	uint32_t h0 = 0u, h1 = 0u, h2 = 0u, h3 = 0u, h4 = 0u;

	/* Feed AAD + pad16(AAD). */
	size_t offset = 0u;
	while (aad_len - offset >= 16u) {
		uint32_t m0 = hx_chacha20_load32(aad + offset + 0u);
		uint32_t m1 = hx_chacha20_load32(aad + offset + 4u);
		uint32_t m2 = hx_chacha20_load32(aad + offset + 8u);
		uint32_t m3 = hx_chacha20_load32(aad + offset + 12u);
		HX_POLY1305_BLOCK(m0, m1, m2, m3);
		offset += 16u;
		HAXEON_FUEL_BACKEDGE();
	}
	if (offset < aad_len) {
		size_t rem = aad_len - offset;
		const uint8_t *tail = aad + offset;
		uint32_t m0 = hx_chacha20_load32_padded(tail, rem, 0u);
		uint32_t m1 = hx_chacha20_load32_padded(tail, rem, 4u);
		uint32_t m2 = hx_chacha20_load32_padded(tail, rem, 8u);
		uint32_t m3 = hx_chacha20_load32_padded(tail, rem, 12u);
		HX_POLY1305_BLOCK(m0, m1, m2, m3);
	}

	/* Feed ciphertext + pad16(ciphertext). */
	offset = 0u;
	while (ct_len - offset >= 16u) {
		uint32_t m0 = hx_chacha20_load32(ciphertext + offset + 0u);
		uint32_t m1 = hx_chacha20_load32(ciphertext + offset + 4u);
		uint32_t m2 = hx_chacha20_load32(ciphertext + offset + 8u);
		uint32_t m3 = hx_chacha20_load32(ciphertext + offset + 12u);
		HX_POLY1305_BLOCK(m0, m1, m2, m3);
		offset += 16u;
		HAXEON_FUEL_BACKEDGE();
	}
	if (offset < ct_len) {
		size_t rem = ct_len - offset;
		const uint8_t *tail = ciphertext + offset;
		uint32_t m0 = hx_chacha20_load32_padded(tail, rem, 0u);
		uint32_t m1 = hx_chacha20_load32_padded(tail, rem, 4u);
		uint32_t m2 = hx_chacha20_load32_padded(tail, rem, 8u);
		uint32_t m3 = hx_chacha20_load32_padded(tail, rem, 12u);
		HX_POLY1305_BLOCK(m0, m1, m2, m3);
	}

	/* Feed 64-bit little-endian aad_len and ct_len. */
	uint64_t aad_len64 = (uint64_t)aad_len;
	uint64_t ct_len64 = (uint64_t)ct_len;
	HX_POLY1305_BLOCK(
		(uint32_t)aad_len64,
		(uint32_t)(aad_len64 >> 32),
		(uint32_t)ct_len64,
		(uint32_t)(ct_len64 >> 32)
	);

	/* Full carry chain and final reduction mod (2^130 - 5). */
	uint32_t c;
	c = h1 >> 26; h1 &= 0x03ffffffu;
	h2 += c; c = h2 >> 26; h2 &= 0x03ffffffu;
	h3 += c; c = h3 >> 26; h3 &= 0x03ffffffu;
	h4 += c; c = h4 >> 26; h4 &= 0x03ffffffu;
	h0 += c * 5u; c = h0 >> 26; h0 &= 0x03ffffffu;
	h1 += c;

	uint32_t g0 = h0 + 5u; c = g0 >> 26; g0 &= 0x03ffffffu;
	uint32_t g1 = h1 + c;  c = g1 >> 26; g1 &= 0x03ffffffu;
	uint32_t g2 = h2 + c;  c = g2 >> 26; g2 &= 0x03ffffffu;
	uint32_t g3 = h3 + c;  c = g3 >> 26; g3 &= 0x03ffffffu;
	uint32_t g4 = h4 + c - (1u << 26);

	uint32_t mask = (g4 >> 31) - 1u;
	g0 &= mask; g1 &= mask; g2 &= mask; g3 &= mask; g4 &= mask;
	mask = ~mask;
	h0 = (h0 & mask) | g0;
	h1 = (h1 & mask) | g1;
	h2 = (h2 & mask) | g2;
	h3 = (h3 & mask) | g3;
	h4 = (h4 & mask) | g4;

	uint32_t w0 = (h0      ) | (h1 << 26);
	uint32_t w1 = (h1 >>  6) | (h2 << 20);
	uint32_t w2 = (h2 >> 12) | (h3 << 14);
	uint32_t w3 = (h3 >> 18) | (h4 <<  8);

	uint64_t f;
	f = (uint64_t)w0 + pad0;             w0 = (uint32_t)f;
	f = (uint64_t)w1 + pad1 + (f >> 32); w1 = (uint32_t)f;
	f = (uint64_t)w2 + pad2 + (f >> 32); w2 = (uint32_t)f;
	f = (uint64_t)w3 + pad3 + (f >> 32); w3 = (uint32_t)f;

	if (out_tag != NULL) {
		hx_chacha20_store32(out_tag + 0u, w0);
		hx_chacha20_store32(out_tag + 4u, w1);
		hx_chacha20_store32(out_tag + 8u, w2);
		hx_chacha20_store32(out_tag + 12u, w3);
	}
	if (verify_tag != NULL) {
		uint32_t e0 = hx_chacha20_load32(verify_tag + 0u);
		uint32_t e1 = hx_chacha20_load32(verify_tag + 4u);
		uint32_t e2 = hx_chacha20_load32(verify_tag + 8u);
		uint32_t e3 = hx_chacha20_load32(verify_tag + 12u);
		return (w0 ^ e0) | (w1 ^ e1) | (w2 ^ e2) | (w3 ^ e3);
	}
	return 0u;
}

#undef HX_POLY1305_BLOCK
#undef HX_CHACHA20_QR

static void hx_chacha20_poly1305_seal(
	const uint8_t key[32],
	const uint8_t nonce[12],
	const uint8_t *aad,
	size_t aad_len,
	const uint8_t *plaintext,
	size_t pt_len,
	uint8_t *out_ct_and_tag
) {
	if (pt_len > 0u) {
		hx_chacha20_xor(key, nonce, 1u, plaintext, pt_len, out_ct_and_tag);
	}
	hx_chacha20_poly1305_mac(key, nonce, aad, aad_len, pt_len > 0u ? out_ct_and_tag : NULL, pt_len, out_ct_and_tag + pt_len, NULL);
}

static int hx_chacha20_poly1305_open(
	const uint8_t key[32],
	const uint8_t nonce[12],
	const uint8_t *aad,
	size_t aad_len,
	const uint8_t *ct_and_tag,
	size_t ct_and_tag_len,
	uint8_t *out_pt
) {
	if (ct_and_tag_len < 16u) {
		return 0;
	}
	size_t pt_len = ct_and_tag_len - 16u;
	uint32_t diff = hx_chacha20_poly1305_mac(key, nonce, aad, aad_len, ct_and_tag, pt_len, NULL, ct_and_tag + pt_len);
	if (diff != 0u) {
		volatile uint8_t *dst = (volatile uint8_t *)out_pt;
		for (size_t i = 0u; i < pt_len; ++i) {
			dst[i] = 0u;
			HAXEON_FUEL_BACKEDGE();
		}
		return 0;
	}
	if (pt_len > 0u) {
		hx_chacha20_xor(key, nonce, 1u, ct_and_tag, pt_len, out_pt);
	}
	return 1;
}

#endif
