/* Shared freestanding RFC 1951 DEFLATE, CRC32 (IEEE 802.3), and Adler32 (RFC 1950) kernel.
 * Zero globals, zero static lookup tables, zero libc/malloc calls, zero shadow stack in Wasm.
 * All working state lives in caller-provided scratch memory. */
#ifndef HX_SHARED_DEFLATE_H
#define HX_SHARED_DEFLATE_H

#include <stddef.h>
#include <stdint.h>

#ifndef HAXEON_FUEL_BACKEDGE
#define HAXEON_FUEL_BACKEDGE() ((void)0)
#endif

#if defined(__GNUC__) || defined(__clang__)
#define HX_DEFLATE_INLINE static inline __attribute__((always_inline))
#else
#define HX_DEFLATE_INLINE static inline
#endif

#define HX_DEFLATE_SCRATCH_SIZE 16384u
#define HX_DEFLATE_MAX_DIST 32768u
#define HX_DEFLATE_MIN_MATCH 3u
#define HX_DEFLATE_MAX_MATCH 258u

/* Worst-case raw DEFLATE output size (RFC 1951 stored blocks, or 2-byte empty fixed block). */
static inline size_t hx_deflate_max_compressed_size(size_t in_len) {
	if (in_len == 0u) return 2u;
	size_t blocks = (in_len + 65534u) / 65535u;
	return in_len + blocks * 5u;
}

/* IEEE 802.3 CRC32 (polynomial 0xEDB88320, reflected). No lookup table. */
static inline uint32_t hx_crc32(const uint8_t *data, size_t len) {
	uint32_t crc = 0xFFFFFFFFu;
	size_t i = 0u;
	while (i < len) {
		HAXEON_FUEL_BACKEDGE();
		size_t chunk = len - i;
		if (chunk > 64u) chunk = 64u;
		for (size_t j = 0u; j < chunk; j++) {
			crc ^= (uint32_t)data[i + j];
			for (uint32_t b = 0u; b < 8u; b++) {
				crc = (crc >> 1) ^ (0xEDB88320u & (0u - (crc & 1u)));
			}
		}
		i += chunk;
	}
	return ~crc;
}

/* RFC 1950 Adler32 checksum (mod 65521). */
static inline uint32_t hx_adler32(const uint8_t *data, size_t len) {
	uint32_t s1 = 1u;
	uint32_t s2 = 0u;
	size_t i = 0u;
	while (i < len) {
		HAXEON_FUEL_BACKEDGE();
		size_t chunk = len - i;
		if (chunk > 5552u) chunk = 5552u;
		for (size_t j = 0u; j < chunk; j++) {
			s1 += (uint32_t)data[i + j];
			s2 += s1;
		}
		s1 %= 65521u;
		s2 %= 65521u;
		i += chunk;
	}
	return (s2 << 16) | s1;
}

/* --- Bit writer (compressor) --- */

typedef struct {
	uint8_t *out;
	size_t limit;
	size_t pos;
	uint32_t bitbuf;
	uint32_t bitcnt;
} hx_deflate_bw;

HX_DEFLATE_INLINE int hx_deflate_bw_put(hx_deflate_bw *bw, uint32_t bits, uint32_t nbits) {
	bw->bitbuf |= bits << bw->bitcnt;
	bw->bitcnt += nbits;
	while (bw->bitcnt >= 8u) {
		if (bw->pos >= bw->limit) return 0;
		bw->out[bw->pos++] = (uint8_t)(bw->bitbuf & 0xFFu);
		bw->bitbuf >>= 8;
		bw->bitcnt -= 8u;
	}
	return 1;
}

HX_DEFLATE_INLINE int hx_deflate_bw_flush(hx_deflate_bw *bw) {
	if (bw->bitcnt > 0u) {
		if (bw->pos >= bw->limit) return 0;
		bw->out[bw->pos++] = (uint8_t)(bw->bitbuf & 0xFFu);
		bw->bitbuf = 0u;
		bw->bitcnt = 0u;
	}
	return 1;
}

HX_DEFLATE_INLINE uint32_t hx_deflate_bitrev(uint32_t v, uint32_t nbits) {
	uint32_t r = 0u;
	for (uint32_t i = 0u; i < nbits; i++) {
		r = (r << 1) | (v & 1u);
		v >>= 1;
	}
	return r;
}

HX_DEFLATE_INLINE int hx_deflate_emit_fixed_litlen(hx_deflate_bw *bw, uint32_t sym) {
	if (sym <= 143u) {
		return hx_deflate_bw_put(bw, hx_deflate_bitrev(0x30u + sym, 8u), 8u);
	}
	if (sym <= 255u) {
		return hx_deflate_bw_put(bw, hx_deflate_bitrev(0x190u + (sym - 144u), 9u), 9u);
	}
	if (sym <= 279u) {
		return hx_deflate_bw_put(bw, hx_deflate_bitrev(sym - 256u, 7u), 7u);
	}
	return hx_deflate_bw_put(bw, hx_deflate_bitrev(0xC0u + (sym - 280u), 8u), 8u);
}

HX_DEFLATE_INLINE int hx_deflate_emit_fixed_match(hx_deflate_bw *bw, uint32_t length, uint32_t dist) {
	if (length == 258u) {
		if (!hx_deflate_emit_fixed_litlen(bw, 285u)) return 0;
	} else if (length <= 10u) {
		if (!hx_deflate_emit_fixed_litlen(bw, 257u + (length - 3u))) return 0;
	} else {
		uint32_t v = length - 3u;
		uint32_t extra = 1u;
		while ((v >> (extra + 2u)) > 1u) extra++;
		uint32_t base_slot = v >> extra;
		uint32_t sym = 257u + ((extra + 1u) << 2) + (base_slot - 4u);
		uint32_t extra_val = v & ((1u << extra) - 1u);
		if (!hx_deflate_emit_fixed_litlen(bw, sym)) return 0;
		if (!hx_deflate_bw_put(bw, extra_val, extra)) return 0;
	}

	if (dist <= 4u) {
		return hx_deflate_bw_put(bw, hx_deflate_bitrev(dist - 1u, 5u), 5u);
	}
	uint32_t dv = dist - 1u;
	uint32_t dextra = 1u;
	while ((dv >> (dextra + 1u)) > 1u) dextra++;
	uint32_t dslot = dv >> dextra;
	uint32_t dcode = ((dextra + 1u) << 1) + (dslot - 2u);
	uint32_t dextra_val = dv & ((1u << dextra) - 1u);
	if (!hx_deflate_bw_put(bw, hx_deflate_bitrev(dcode, 5u), 5u)) return 0;
	return hx_deflate_bw_put(bw, dextra_val, dextra);
}

static inline uint32_t hx_deflate_hash3(const uint8_t *p, uint32_t hash_bits) {
	uint32_t v = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16);
	return (v * 2654435761u) >> (32u - hash_bits);
}

static int32_t hx_deflate_emit_stored(const uint8_t *in, size_t in_len, uint8_t *out, size_t out_cap) {
	size_t needed = hx_deflate_max_compressed_size(in_len);
	if (needed > out_cap) return -1;
	size_t in_pos = 0u;
	size_t out_pos = 0u;
	while (in_pos < in_len) {
		HAXEON_FUEL_BACKEDGE();
		size_t chunk = in_len - in_pos;
		if (chunk > 65535u) chunk = 65535u;
		uint8_t bfinal = (in_pos + chunk == in_len) ? 1u : 0u;
		uint16_t len16 = (uint16_t)chunk;
		uint16_t nlen16 = (uint16_t)(~len16);
		out[out_pos++] = bfinal; /* BTYPE=00 */
		out[out_pos++] = (uint8_t)(len16 & 0xFFu);
		out[out_pos++] = (uint8_t)((len16 >> 8) & 0xFFu);
		out[out_pos++] = (uint8_t)(nlen16 & 0xFFu);
		out[out_pos++] = (uint8_t)((nlen16 >> 8) & 0xFFu);
		for (size_t i = 0u; i < chunk; i++) {
			out[out_pos++] = in[in_pos + i];
		}
		in_pos += chunk;
	}
	return (int32_t)out_pos;
}

/* Raw RFC 1951 DEFLATE compressor.
 * Returns compressed byte count >= 0, or -1 if out_cap or scratch_len is insufficient. */
static int32_t hx_deflate_compress(
	const uint8_t *in, size_t in_len,
	uint8_t *out, size_t out_cap,
	uint8_t *scratch, size_t scratch_len
) {
	if (in_len == 0u) {
		if (out_cap < 2u) return -1;
		/* BFINAL=1, BTYPE=01 (fixed Huffman), EOB=256 (7 zero bits) -> 0x03, 0x00 */
		out[0] = 0x03u;
		out[1] = 0x00u;
		return 2;
	}
	if (scratch == NULL || scratch_len < 8196u) return -1;

	/* Align scratch to 4 bytes for uint32_t hash table. */
	uintptr_t addr = (uintptr_t)scratch;
	size_t align_pad = (4u - (size_t)(addr & 3u)) & 3u;
	uint32_t *htable = (uint32_t *)(scratch + align_pad);
	size_t avail = scratch_len - align_pad;
	uint32_t hash_bits = (avail >= 16384u) ? 12u : 11u;
	uint32_t hash_size = 1u << hash_bits;

	for (uint32_t i = 0u; i < hash_size; i++) {
		if ((i & 255u) == 0u) HAXEON_FUEL_BACKEDGE();
		htable[i] = 0u;
	}

	size_t stored_size = hx_deflate_max_compressed_size(in_len);
	size_t limit = out_cap < stored_size ? out_cap : stored_size;

	hx_deflate_bw bw;
	bw.out = out;
	bw.limit = limit;
	bw.pos = 0u;
	bw.bitbuf = 0u;
	bw.bitcnt = 0u;

	/* BFINAL=1, BTYPE=01 (fixed Huffman) */
	if (!hx_deflate_bw_put(&bw, 0x03u, 3u)) {
		return hx_deflate_emit_stored(in, in_len, out, out_cap);
	}

	size_t pos = 0u;
	while (pos < in_len) {
		HAXEON_FUEL_BACKEDGE();
		uint32_t best_len = 0u;
		uint32_t best_dist = 0u;

		if (pos + HX_DEFLATE_MIN_MATCH <= in_len) {
			uint32_t h = hx_deflate_hash3(in + pos, hash_bits);
			uint32_t prev = htable[h];
			htable[h] = (uint32_t)(pos + 1u);

			if (prev != 0u) {
				size_t cand = (size_t)(prev - 1u);
				if (pos > cand && (pos - cand) <= HX_DEFLATE_MAX_DIST) {
					size_t dist = pos - cand;
					size_t max_len = in_len - pos;
					if (max_len > HX_DEFLATE_MAX_MATCH) max_len = HX_DEFLATE_MAX_MATCH;
					size_t mlen = 0u;
					while (mlen < max_len && in[cand + mlen] == in[pos + mlen]) {
						mlen++;
					}
					if (mlen >= 4u || (mlen == 3u && dist <= 4096u)) {
						best_len = (uint32_t)mlen;
						best_dist = (uint32_t)dist;
					}
				}
			}
		}

		if (best_len >= HX_DEFLATE_MIN_MATCH) {
			if (!hx_deflate_emit_fixed_match(&bw, best_len, best_dist)) {
				return hx_deflate_emit_stored(in, in_len, out, out_cap);
			}
			/* Update hash table for a bounded number of skipped positions. */
			size_t update_end = pos + best_len;
			size_t limit_upd = pos + 16u;
			if (update_end > limit_upd) update_end = limit_upd;
			for (size_t u = pos + 1u; u < update_end && u + 3u <= in_len; u++) {
				htable[hx_deflate_hash3(in + u, hash_bits)] = (uint32_t)(u + 1u);
			}
			pos += best_len;
		} else {
			if (!hx_deflate_emit_fixed_litlen(&bw, (uint32_t)in[pos])) {
				return hx_deflate_emit_stored(in, in_len, out, out_cap);
			}
			pos++;
		}
	}

	/* End-of-block symbol 256 */
	if (!hx_deflate_emit_fixed_litlen(&bw, 256u) || !hx_deflate_bw_flush(&bw)) {
		return hx_deflate_emit_stored(in, in_len, out, out_cap);
	}

	if (bw.pos > stored_size && stored_size <= out_cap) {
		return hx_deflate_emit_stored(in, in_len, out, out_cap);
	}
	return (int32_t)bw.pos;
}

/* --- Decompressor (RFC 1951: stored, fixed Huffman, dynamic Huffman) --- */

typedef struct {
	const uint8_t *in;
	size_t in_len;
	size_t in_pos;
	uint32_t bitbuf;
	uint32_t bitcnt;
} hx_deflate_br;

/* All decoder tables and bitreader state live in caller-provided scratch (zero Wasm shadow stack). */
typedef struct {
	hx_deflate_br br;
	uint16_t lit_count[16];
	uint16_t lit_symbol[288];
	uint16_t dist_count[16];
	uint16_t dist_symbol[32];
	uint16_t cl_count[16];
	uint16_t cl_symbol[19];
	uint16_t offs[16];
	uint8_t lengths[320];
	uint8_t cl_lengths[19];
} hx_deflate_dec_scratch;

static inline int32_t hx_deflate_br_read(hx_deflate_br *br, uint32_t nbits) {
	if (nbits == 0u) return 0;
	while (br->bitcnt < nbits) {
		if (br->in_pos >= br->in_len) return -1;
		br->bitbuf |= (uint32_t)br->in[br->in_pos++] << br->bitcnt;
		br->bitcnt += 8u;
	}
	int32_t val = (int32_t)(br->bitbuf & ((1u << nbits) - 1u));
	br->bitbuf >>= nbits;
	br->bitcnt -= nbits;
	return val;
}

static inline void hx_deflate_br_align_byte(hx_deflate_br *br) {
	uint32_t drop = br->bitcnt & 7u;
	br->bitbuf >>= drop;
	br->bitcnt -= drop;
	/* Rewind any whole lookahead bytes back to in_pos. */
	br->in_pos -= (size_t)(br->bitcnt >> 3);
	br->bitbuf = 0u;
	br->bitcnt = 0u;
}

/* RFC 1951 code-length alphabet order: 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 */
static inline uint32_t hx_deflate_cl_order(uint32_t i) {
	if (i < 3u) return 16u + i;
	if (i == 3u) return 0u;
	if ((i & 1u) == 0u) return 8u + ((i - 4u) >> 1);
	return 7u - ((i - 5u) >> 1);
}

static int hx_deflate_huff_build(
	uint16_t *count, uint16_t *symbol, uint16_t *offs,
	const uint8_t *lengths, uint32_t nsym, int allow_empty
) {
	for (uint32_t i = 0u; i < 16u; i++) count[i] = 0u;
	for (uint32_t i = 0u; i < nsym; i++) {
		uint32_t len = lengths[i];
		if (len > 15u) return -1;
		count[len]++;
	}
	if ((uint32_t)count[0] == nsym) {
		return allow_empty ? 0 : -1;
	}

	int32_t left = 1;
	for (uint32_t len = 1u; len <= 15u; len++) {
		left <<= 1;
		left -= (int32_t)count[len];
		if (left < 0) return -1;
	}
	if (left > 0) {
		uint32_t nonzero = nsym - (uint32_t)count[0];
		if (!(nonzero == 1u && count[1] == 1u)) return -1;
	}

	offs[1] = 0u;
	for (uint32_t len = 1u; len < 15u; len++) {
		offs[len + 1u] = (uint16_t)(offs[len] + count[len]);
	}
	for (uint32_t sym = 0u; sym < nsym; sym++) {
		uint32_t len = lengths[sym];
		if (len != 0u) {
			symbol[offs[len]++] = (uint16_t)sym;
		}
	}
	return 0;
}

static inline int32_t hx_deflate_huff_decode(
	hx_deflate_br *br, const uint16_t *count, const uint16_t *symbol
) {
	int32_t code = 0;
	int32_t first = 0;
	int32_t index = 0;
	for (uint32_t len = 1u; len <= 15u; len++) {
		int32_t bit = hx_deflate_br_read(br, 1u);
		if (bit < 0) return -1;
		code |= bit;
		int32_t c = (int32_t)count[len];
		if (code - c < first) {
			return (int32_t)symbol[index + (code - first)];
		}
		index += c;
		first += c;
		first <<= 1;
		code <<= 1;
	}
	return -1;
}

/* Full RFC 1951 raw DEFLATE decompressor.
 * Returns >= 0 decompressed byte count, -2 if out_cap is too small, -1 on corrupt/truncated input. */
static int32_t hx_deflate_decompress(
	const uint8_t *in, size_t in_len,
	uint8_t *out, size_t out_cap,
	uint8_t *scratch, size_t scratch_len
) {
	if (scratch == NULL) return -1;
	uintptr_t addr = (uintptr_t)scratch;
	size_t align_pad = (sizeof(void *) - (size_t)(addr & (sizeof(void *) - 1u))) & (sizeof(void *) - 1u);
	if (scratch_len < align_pad + sizeof(hx_deflate_dec_scratch)) return -1;
	hx_deflate_dec_scratch *ds = (hx_deflate_dec_scratch *)(scratch + align_pad);

	hx_deflate_br *br = &ds->br;
	br->in = in;
	br->in_len = in_len;
	br->in_pos = 0u;
	br->bitbuf = 0u;
	br->bitcnt = 0u;

	size_t out_pos = 0u;
	int32_t bfinal = 0;

	do {
		HAXEON_FUEL_BACKEDGE();
		bfinal = hx_deflate_br_read(br, 1u);
		if (bfinal < 0) return -1;
		int32_t btype = hx_deflate_br_read(br, 2u);
		if (btype < 0) return -1;

		if (btype == 0) {
			/* Stored (uncompressed) block. */
			hx_deflate_br_align_byte(br);
			if (br->in_len - br->in_pos < 4u) return -1;
			uint32_t len = (uint32_t)br->in[br->in_pos] | ((uint32_t)br->in[br->in_pos + 1u] << 8);
			uint32_t nlen = (uint32_t)br->in[br->in_pos + 2u] | ((uint32_t)br->in[br->in_pos + 3u] << 8);
			br->in_pos += 4u;
			if (((len ^ nlen) & 0xFFFFu) != 0xFFFFu) return -1;
			if (br->in_len - br->in_pos < len) return -1;
			if (len > out_cap - out_pos) return -2;
			for (uint32_t i = 0u; i < len; i++) {
				if ((i & 255u) == 0u) HAXEON_FUEL_BACKEDGE();
				out[out_pos++] = br->in[br->in_pos++];
			}
		} else if (btype == 1 || btype == 2) {
			if (btype == 1) {
				/* Fixed Huffman trees. */
				for (uint32_t i = 0u; i < 144u; i++) ds->lengths[i] = 8u;
				for (uint32_t i = 144u; i < 256u; i++) ds->lengths[i] = 9u;
				for (uint32_t i = 256u; i < 280u; i++) ds->lengths[i] = 7u;
				for (uint32_t i = 280u; i < 288u; i++) ds->lengths[i] = 8u;
				if (hx_deflate_huff_build(ds->lit_count, ds->lit_symbol, ds->offs, ds->lengths, 288u, 0) < 0) {
					return -1;
				}
				for (uint32_t i = 0u; i < 32u; i++) ds->lengths[i] = 5u;
				if (hx_deflate_huff_build(ds->dist_count, ds->dist_symbol, ds->offs, ds->lengths, 32u, 0) < 0) {
					return -1;
				}
			} else {
				/* Dynamic Huffman trees. */
				int32_t hlit_r = hx_deflate_br_read(br, 5u);
				int32_t hdist_r = hx_deflate_br_read(br, 5u);
				int32_t hclen_r = hx_deflate_br_read(br, 4u);
				if (hlit_r < 0 || hdist_r < 0 || hclen_r < 0) return -1;
				uint32_t hlit = (uint32_t)hlit_r + 257u;
				uint32_t hdist = (uint32_t)hdist_r + 1u;
				uint32_t hclen = (uint32_t)hclen_r + 4u;
				if (hlit > 286u || hdist > 32u) return -1;

				for (uint32_t i = 0u; i < 19u; i++) ds->cl_lengths[i] = 0u;
				for (uint32_t i = 0u; i < hclen; i++) {
					int32_t v = hx_deflate_br_read(br, 3u);
					if (v < 0) return -1;
					ds->cl_lengths[hx_deflate_cl_order(i)] = (uint8_t)v;
				}
				if (hx_deflate_huff_build(ds->cl_count, ds->cl_symbol, ds->offs, ds->cl_lengths, 19u, 0) < 0) {
					return -1;
				}

				uint32_t total = hlit + hdist;
				uint32_t idx = 0u;
				while (idx < total) {
					HAXEON_FUEL_BACKEDGE();
					int32_t sym = hx_deflate_huff_decode(br, ds->cl_count, ds->cl_symbol);
					if (sym < 0) return -1;
					if (sym < 16) {
						ds->lengths[idx++] = (uint8_t)sym;
					} else {
						uint8_t repeat_val = 0u;
						uint32_t repeat_cnt = 0u;
						int32_t extra = 0;
						if (sym == 16) {
							if (idx == 0u) return -1;
							repeat_val = ds->lengths[idx - 1u];
							extra = hx_deflate_br_read(br, 2u);
							if (extra < 0) return -1;
							repeat_cnt = 3u + (uint32_t)extra;
						} else if (sym == 17) {
							extra = hx_deflate_br_read(br, 3u);
							if (extra < 0) return -1;
							repeat_cnt = 3u + (uint32_t)extra;
						} else if (sym == 18) {
							extra = hx_deflate_br_read(br, 7u);
							if (extra < 0) return -1;
							repeat_cnt = 11u + (uint32_t)extra;
						} else {
							return -1;
						}
						if (idx + repeat_cnt > total) return -1;
						for (uint32_t r = 0u; r < repeat_cnt; r++) {
							ds->lengths[idx++] = repeat_val;
						}
					}
				}

				/* End-of-block symbol 256 must have a non-zero code length. */
				if (ds->lengths[256] == 0u) return -1;
				if (hx_deflate_huff_build(ds->lit_count, ds->lit_symbol, ds->offs, ds->lengths, hlit, 0) < 0) {
					return -1;
				}
				if (hx_deflate_huff_build(ds->dist_count, ds->dist_symbol, ds->offs, ds->lengths + hlit, hdist, 1) < 0) {
					return -1;
				}
			}

			/* Decode compressed symbols until EOB (256). */
			for (;;) {
				HAXEON_FUEL_BACKEDGE();
				int32_t sym = hx_deflate_huff_decode(br, ds->lit_count, ds->lit_symbol);
				if (sym < 0) return -1;
				if (sym < 256) {
					if (out_pos >= out_cap) return -2;
					out[out_pos++] = (uint8_t)sym;
				} else if (sym == 256) {
					break;
				} else {
					if (sym > 285) return -1;
					uint32_t len_idx = (uint32_t)(sym - 257);
					uint32_t length = 0u;
					if (len_idx < 8u) {
						length = 3u + len_idx;
					} else if (len_idx == 28u) {
						length = 258u;
					} else {
						uint32_t lextra = (len_idx - 4u) >> 2;
						uint32_t lbase = 3u + ((4u + (len_idx & 3u)) << lextra);
						int32_t extra_val = hx_deflate_br_read(br, lextra);
						if (extra_val < 0) return -1;
						length = lbase + (uint32_t)extra_val;
					}

					int32_t dsym = hx_deflate_huff_decode(br, ds->dist_count, ds->dist_symbol);
					if (dsym < 0 || dsym > 29) return -1;
					uint32_t dist = 0u;
					if (dsym < 4) {
						dist = 1u + (uint32_t)dsym;
					} else {
						uint32_t dextra = ((uint32_t)dsym - 2u) >> 1;
						uint32_t dbase = 1u + ((2u + ((uint32_t)dsym & 1u)) << dextra);
						int32_t extra_val = hx_deflate_br_read(br, dextra);
						if (extra_val < 0) return -1;
						dist = dbase + (uint32_t)extra_val;
					}

					if (dist == 0u || (size_t)dist > out_pos) return -1;
					if ((size_t)length > out_cap - out_pos) return -2;
					size_t src_pos = out_pos - (size_t)dist;
					for (uint32_t i = 0u; i < length; i++) {
						out[out_pos++] = out[src_pos + i];
					}
				}
			}
		} else {
			/* BTYPE=11 is reserved / invalid. */
			return -1;
		}
	} while (bfinal == 0);

	return (int32_t)out_pos;
}

#endif
