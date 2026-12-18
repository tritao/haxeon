#include <stdint.h>

#ifdef HAXEON_WASM_RUNTIME_NEUTRAL
__attribute__((import_module("haxeon_guest"), import_name("fuel_charge"))) extern void guest_fuel_charge(void);
#define HAXEON_FUEL_BACKEDGE() guest_fuel_charge()
#else
#define HAXEON_FUEL_BACKEDGE() ((void)0)
#endif

#define LZ4_HASH_LOG 12u
#define LZ4_HASH_SIZE (1u << LZ4_HASH_LOG)
#define LZ4_MIN_MATCH 4u
#define LZ4_LAST_LITERALS 5u
#define LZ4_MF_LIMIT 12u
#define LZ4_MAX_DISTANCE 65535u

static inline uint32_t lz4_read32(const uint8_t *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint32_t lz4_hash4(uint32_t value) {
  return (value * 2654435761u) >> (32u - LZ4_HASH_LOG);
}

__attribute__((export_name("haxeon_lz4_compress")))
int32_t haxeon_lz4_compress(const uint8_t *src, uint32_t src_len, uint8_t *dst, uint32_t dst_cap,
    uint32_t *hash_table, uint32_t hash_len) {
  if (hash_len < LZ4_HASH_SIZE * 4u || ((uintptr_t)hash_table & 3u) != 0u) __builtin_trap();
  if (src_len == 0u) return 0;

  for (uint32_t i = 0; i < LZ4_HASH_SIZE; i++) {
    hash_table[i] = 0u;
  }

  uint32_t ip = 0u;
  uint32_t anchor = 0u;
  uint32_t op = 0u;

  if (src_len >= LZ4_MF_LIMIT) {
    uint32_t mflimit = src_len - LZ4_MF_LIMIT;
    uint32_t matchlimit = src_len - LZ4_LAST_LITERALS;

    hash_table[lz4_hash4(lz4_read32(src))] = 1u;
    ip = 1u;

    for (;;) {
      HAXEON_FUEL_BACKEDGE();
      uint32_t forward_ip = ip;
      uint32_t step = 1u;
      uint32_t search_match_nb = 64u;
      uint32_t ref = 0u;
      int found = 0;

      while (forward_ip <= mflimit) {
        uint32_t cur = forward_ip;
        uint32_t h = lz4_hash4(lz4_read32(src + cur));
        uint32_t prev = hash_table[h];
        hash_table[h] = cur + 1u;
        if (prev != 0u) {
          uint32_t candidate = prev - 1u;
          if (cur > candidate && (cur - candidate) <= LZ4_MAX_DISTANCE
              && lz4_read32(src + candidate) == lz4_read32(src + cur)) {
            ip = cur;
            ref = candidate;
            found = 1;
            break;
          }
        }
        forward_ip += step;
        step = (++search_match_nb) >> 6;
      }

      if (!found) break;

      // Catch up backwards while bytes match.
      while (ip > anchor && ref > 0u && src[ip - 1u] == src[ref - 1u]) {
        ip--;
        ref--;
      }

      uint32_t lit_len = ip - anchor;
      uint32_t token_pos = op;
      if (op >= dst_cap) return -1;
      op++;

      uint32_t token = (lit_len >= 15u ? 15u : lit_len) << 4;
      if (lit_len >= 15u) {
        uint32_t rem = lit_len - 15u;
        while (rem >= 255u) {
          if (op >= dst_cap) return -1;
          dst[op++] = 255u;
          rem -= 255u;
        }
        if (op >= dst_cap) return -1;
        dst[op++] = (uint8_t)rem;
      }

      if (op + lit_len > dst_cap) return -1;
      for (uint32_t i = 0; i < lit_len; i++) {
        dst[op + i] = src[anchor + i];
      }
      op += lit_len;

      for (;;) {
        uint32_t offset = ip - ref;
        if (op + 2u > dst_cap) return -1;
        dst[op++] = (uint8_t)(offset & 0xFFu);
        dst[op++] = (uint8_t)((offset >> 8) & 0xFFu);

        ip += LZ4_MIN_MATCH;
        ref += LZ4_MIN_MATCH;
        uint32_t match_start = ip;
        while (ip < matchlimit && src[ip] == src[ref]) {
          ip++;
          ref++;
        }
        uint32_t match_len = ip - match_start;

        if (match_len >= 15u) {
          token |= 15u;
          uint32_t rem = match_len - 15u;
          while (rem >= 255u) {
            if (op >= dst_cap) return -1;
            dst[op++] = 255u;
            rem -= 255u;
          }
          if (op >= dst_cap) return -1;
          dst[op++] = (uint8_t)rem;
        } else {
          token |= match_len;
        }
        dst[token_pos] = (uint8_t)token;

        anchor = ip;
        if (ip > mflimit) goto emit_last_literals;

        hash_table[lz4_hash4(lz4_read32(src + ip - 2u))] = (ip - 2u) + 1u;

        // Test next position immediately.
        uint32_t h = lz4_hash4(lz4_read32(src + ip));
        uint32_t prev = hash_table[h];
        hash_table[h] = ip + 1u;
        if (prev != 0u) {
          uint32_t candidate = prev - 1u;
          if (ip > candidate && (ip - candidate) <= LZ4_MAX_DISTANCE
              && lz4_read32(src + candidate) == lz4_read32(src + ip)) {
            ref = candidate;
            token_pos = op;
            if (op >= dst_cap) return -1;
            op++;
            token = 0u;
            continue;
          }
        }
        ip++;
        break;
      }
    }
  }

emit_last_literals:;
  uint32_t last_lit = src_len - anchor;
  if (op >= dst_cap) return -1;
  uint32_t last_token = (last_lit >= 15u ? 15u : last_lit) << 4;
  dst[op++] = (uint8_t)last_token;
  if (last_lit >= 15u) {
    uint32_t rem = last_lit - 15u;
    while (rem >= 255u) {
      if (op >= dst_cap) return -1;
      dst[op++] = 255u;
      rem -= 255u;
    }
    if (op >= dst_cap) return -1;
    dst[op++] = (uint8_t)rem;
  }
  if (op + last_lit > dst_cap) return -1;
  for (uint32_t i = 0; i < last_lit; i++) {
    dst[op + i] = src[anchor + i];
  }
  op += last_lit;
  return (int32_t)op;
}

__attribute__((export_name("haxeon_lz4_decompress")))
int32_t haxeon_lz4_decompress(const uint8_t *src, uint32_t src_len, uint8_t *dst, uint32_t dst_cap) {
  uint32_t ip = 0u;
  uint32_t op = 0u;

  while (ip < src_len) {
    HAXEON_FUEL_BACKEDGE();
    uint32_t token = src[ip++];
    uint32_t lit_len = token >> 4;
    if (lit_len == 15u) {
      for (;;) {
        if (ip >= src_len) return -1;
        uint32_t extra = src[ip++];
        if (lit_len > 0x7FFFFFFFu - extra) return -1;
        lit_len += extra;
        if (extra != 255u) break;
      }
    }
    if (lit_len > src_len - ip || lit_len > dst_cap - op) return -1;
    for (uint32_t i = 0; i < lit_len; i++) {
      dst[op + i] = src[ip + i];
    }
    ip += lit_len;
    op += lit_len;
    if (ip == src_len) break;

    if (src_len - ip < 2u) return -1;
    uint32_t offset = (uint32_t)src[ip] | ((uint32_t)src[ip + 1u] << 8);
    ip += 2u;
    if (offset == 0u || offset > op) return -1;

    uint32_t match_len = (token & 15u) + LZ4_MIN_MATCH;
    if ((token & 15u) == 15u) {
      for (;;) {
        if (ip >= src_len) return -1;
        uint32_t extra = src[ip++];
        if (match_len > 0x7FFFFFFFu - extra) return -1;
        match_len += extra;
        if (extra != 255u) break;
      }
    }
    if (match_len > dst_cap - op) return -1;
    uint32_t match_pos = op - offset;
    for (uint32_t i = 0; i < match_len; i++) {
      dst[op + i] = dst[match_pos + i];
    }
    op += match_len;
  }
  return (int32_t)op;
}
