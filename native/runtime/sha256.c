#include "runtime.h"

#include "../shared/sha256.h"

#if (defined(__x86_64__) || defined(_M_X64)) && (defined(__GNUC__) || defined(__clang__))
#include <cpuid.h>
#include <immintrin.h>

static int hx_sha256_has_shani(void) {
	static int cached = -1;
	int v = __atomic_load_n(&cached, __ATOMIC_RELAXED);
	if (v < 0) {
		unsigned int eax = 0, ebx = 0, ecx = 0, edx = 0;
		int has_ssse3_sse41 = 0;
		int has_sha = 0;
		if (__get_cpuid(1, &eax, &ebx, &ecx, &edx))
			has_ssse3_sse41 = ((ecx & bit_SSSE3) != 0 && (ecx & bit_SSE4_1) != 0);
		if (has_ssse3_sse41 && __get_cpuid_count(7, 0, &eax, &ebx, &ecx, &edx))
			has_sha = (ebx & bit_SHA) != 0;
		v = has_sha ? 1 : 0;
		__atomic_store_n(&cached, v, __ATOMIC_RELAXED);
	}
	return v;
}

__attribute__((target("sha,sse4.1,ssse3")))
static void hx_sha256_blocks_shani(uint32_t state[8], const unsigned char *data, size_t nblocks) {
	const __m128i shuf_mask = _mm_set_epi64x(0x0c0d0e0f08090a0bULL, 0x0405060700010203ULL);
	__m128i state0 = _mm_set_epi32((int)state[0], (int)state[1], (int)state[4], (int)state[5]);
	__m128i state1 = _mm_set_epi32((int)state[2], (int)state[3], (int)state[6], (int)state[7]);

	while (nblocks > 0) {
		__m128i abef_save = state0;
		__m128i cdgh_save = state1;
		__m128i msg0, msg1, msg2, msg3, msg, tmp;

		/* Rounds 0-3 */
		msg0 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(data + 0)), shuf_mask);
		msg = _mm_add_epi32(msg0, _mm_set_epi32((int)0xe9b5dba5u, (int)0xb5c0fbcfu, (int)0x71374491u, (int)0x428a2f98u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);

		/* Rounds 4-7 */
		msg1 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(data + 16)), shuf_mask);
		msg = _mm_add_epi32(msg1, _mm_set_epi32((int)0xab1c5ed5u, (int)0x923f82a4u, (int)0x59f111f1u, (int)0x3956c25bu));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg0 = _mm_sha256msg1_epu32(msg0, msg1);

		/* Rounds 8-11 */
		msg2 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(data + 32)), shuf_mask);
		msg = _mm_add_epi32(msg2, _mm_set_epi32((int)0x550c7dc3u, (int)0x243185beu, (int)0x12835b01u, (int)0xd807aa98u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg1 = _mm_sha256msg1_epu32(msg1, msg2);

		/* Rounds 12-15 */
		msg3 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(data + 48)), shuf_mask);
		msg = _mm_add_epi32(msg3, _mm_set_epi32((int)0xc19bf174u, (int)0x9bdc06a7u, (int)0x80deb1feu, (int)0x72be5d74u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg3, msg2, 4);
		msg0 = _mm_add_epi32(msg0, tmp);
		msg0 = _mm_sha256msg2_epu32(msg0, msg3);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg2 = _mm_sha256msg1_epu32(msg2, msg3);

		/* Rounds 16-19 */
		msg = _mm_add_epi32(msg0, _mm_set_epi32((int)0x240ca1ccu, (int)0x0fc19dc6u, (int)0xefbe4786u, (int)0xe49b69c1u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg0, msg3, 4);
		msg1 = _mm_add_epi32(msg1, tmp);
		msg1 = _mm_sha256msg2_epu32(msg1, msg0);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg3 = _mm_sha256msg1_epu32(msg3, msg0);

		/* Rounds 20-23 */
		msg = _mm_add_epi32(msg1, _mm_set_epi32((int)0x76f988dau, (int)0x5cb0a9dcu, (int)0x4a7484aau, (int)0x2de92c6fu));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg1, msg0, 4);
		msg2 = _mm_add_epi32(msg2, tmp);
		msg2 = _mm_sha256msg2_epu32(msg2, msg1);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg0 = _mm_sha256msg1_epu32(msg0, msg1);

		/* Rounds 24-27 */
		msg = _mm_add_epi32(msg2, _mm_set_epi32((int)0xbf597fc7u, (int)0xb00327c8u, (int)0xa831c66du, (int)0x983e5152u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg2, msg1, 4);
		msg3 = _mm_add_epi32(msg3, tmp);
		msg3 = _mm_sha256msg2_epu32(msg3, msg2);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg1 = _mm_sha256msg1_epu32(msg1, msg2);

		/* Rounds 28-31 */
		msg = _mm_add_epi32(msg3, _mm_set_epi32((int)0x14292967u, (int)0x06ca6351u, (int)0xd5a79147u, (int)0xc6e00bf3u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg3, msg2, 4);
		msg0 = _mm_add_epi32(msg0, tmp);
		msg0 = _mm_sha256msg2_epu32(msg0, msg3);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg2 = _mm_sha256msg1_epu32(msg2, msg3);

		/* Rounds 32-35 */
		msg = _mm_add_epi32(msg0, _mm_set_epi32((int)0x53380d13u, (int)0x4d2c6dfcu, (int)0x2e1b2138u, (int)0x27b70a85u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg0, msg3, 4);
		msg1 = _mm_add_epi32(msg1, tmp);
		msg1 = _mm_sha256msg2_epu32(msg1, msg0);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg3 = _mm_sha256msg1_epu32(msg3, msg0);

		/* Rounds 36-39 */
		msg = _mm_add_epi32(msg1, _mm_set_epi32((int)0x92722c85u, (int)0x81c2c92eu, (int)0x766a0abbu, (int)0x650a7354u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg1, msg0, 4);
		msg2 = _mm_add_epi32(msg2, tmp);
		msg2 = _mm_sha256msg2_epu32(msg2, msg1);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg0 = _mm_sha256msg1_epu32(msg0, msg1);

		/* Rounds 40-43 */
		msg = _mm_add_epi32(msg2, _mm_set_epi32((int)0xc76c51a3u, (int)0xc24b8b70u, (int)0xa81a664bu, (int)0xa2bfe8a1u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg2, msg1, 4);
		msg3 = _mm_add_epi32(msg3, tmp);
		msg3 = _mm_sha256msg2_epu32(msg3, msg2);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg1 = _mm_sha256msg1_epu32(msg1, msg2);

		/* Rounds 44-47 */
		msg = _mm_add_epi32(msg3, _mm_set_epi32((int)0x106aa070u, (int)0xf40e3585u, (int)0xd6990624u, (int)0xd192e819u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg3, msg2, 4);
		msg0 = _mm_add_epi32(msg0, tmp);
		msg0 = _mm_sha256msg2_epu32(msg0, msg3);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg2 = _mm_sha256msg1_epu32(msg2, msg3);

		/* Rounds 48-51 */
		msg = _mm_add_epi32(msg0, _mm_set_epi32((int)0x34b0bcb5u, (int)0x2748774cu, (int)0x1e376c08u, (int)0x19a4c116u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg0, msg3, 4);
		msg1 = _mm_add_epi32(msg1, tmp);
		msg1 = _mm_sha256msg2_epu32(msg1, msg0);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);
		msg3 = _mm_sha256msg1_epu32(msg3, msg0);

		/* Rounds 52-55 */
		msg = _mm_add_epi32(msg1, _mm_set_epi32((int)0x682e6ff3u, (int)0x5b9cca4fu, (int)0x4ed8aa4au, (int)0x391c0cb3u));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg1, msg0, 4);
		msg2 = _mm_add_epi32(msg2, tmp);
		msg2 = _mm_sha256msg2_epu32(msg2, msg1);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);

		/* Rounds 56-59 */
		msg = _mm_add_epi32(msg2, _mm_set_epi32((int)0x8cc70208u, (int)0x84c87814u, (int)0x78a5636fu, (int)0x748f82eeu));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		tmp = _mm_alignr_epi8(msg2, msg1, 4);
		msg3 = _mm_add_epi32(msg3, tmp);
		msg3 = _mm_sha256msg2_epu32(msg3, msg2);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);

		/* Rounds 60-63 */
		msg = _mm_add_epi32(msg3, _mm_set_epi32((int)0xc67178f2u, (int)0xbef9a3f7u, (int)0xa4506cebu, (int)0x90befffau));
		state1 = _mm_sha256rnds2_epu32(state1, state0, msg);
		msg = _mm_shuffle_epi32(msg, 0x0E);
		state0 = _mm_sha256rnds2_epu32(state0, state1, msg);

		state0 = _mm_add_epi32(state0, abef_save);
		state1 = _mm_add_epi32(state1, cdgh_save);
		data += 64;
		nblocks--;
	}

	_mm_storeu_si128((__m128i *)&state[0], _mm_shuffle_epi32(_mm_unpackhi_epi64(state1, state0), 0x1B));
	_mm_storeu_si128((__m128i *)&state[4], _mm_shuffle_epi32(_mm_unpacklo_epi64(state1, state0), 0x1B));
}

static HX_NOINLINE void hx_sha256_digest_fast(const unsigned char *input, size_t length, unsigned char output[32]) {
	if (!hx_sha256_has_shani()) {
		uint32_t scratch[104];
		hx_sha256_digest(input, length, output, scratch);
		return;
	}
	uint32_t state[8] = {
		0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
		0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u
	};
	size_t full_blocks = length >> 6;
	if (full_blocks > 0)
		hx_sha256_blocks_shani(state, input, full_blocks);
	size_t offset = full_blocks << 6;
	size_t remainder = length - offset;
	unsigned char tail[128];
	memset(tail, 0, sizeof(tail));
	if (remainder > 0)
		memcpy(tail, input + offset, remainder);
	tail[remainder] = 0x80;
	size_t padded = remainder < 56 ? 64 : 128;
	uint64_t bits = (uint64_t)length * 8;
	for (unsigned i = 0; i < 8; ++i)
		tail[padded - 1 - i] = (unsigned char)(bits >> (i * 8));
	hx_sha256_blocks_shani(state, tail, padded >> 6);
	for (unsigned i = 0; i < 8; ++i) {
		output[i * 4 + 0] = (unsigned char)(state[i] >> 24);
		output[i * 4 + 1] = (unsigned char)(state[i] >> 16);
		output[i * 4 + 2] = (unsigned char)(state[i] >> 8);
		output[i * 4 + 3] = (unsigned char)(state[i]);
	}
}
#else
static HX_NOINLINE void hx_sha256_digest_fast(const unsigned char *input, size_t length, unsigned char output[32]) {
	uint32_t scratch[104];
	hx_sha256_digest(input, length, output, scratch);
}
#endif

/* hx_sha256_digest_fast is not inlined: its scratch space must not be in the frame that allocates the digest (runtime.h). */
HL_PRIM hx_bytes *HL_NAME(__sha256)(hx_bytes *input) {
	if (input == NULL) hl_error("SHA-256 input cannot be null");
	hx_bytes *output = hx_bytes_make_uninitialized(32);
	hx_sha256_digest_fast(input->data, (size_t)input->length, output->data);
	return output;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__sha256,_ABSTRACT(hx_bytes));

/* Standard Haxe's HashLink Bytes ABI is used by the separately compiled build tools. */
HL_PRIM void HL_NAME(__sha256_raw)(vbyte *input, int length, vbyte *output) {
	if (length < 0 || (input == NULL && length != 0) || output == NULL) hl_error("Invalid SHA-256 buffer");
	hx_sha256_digest_fast(input, (size_t)length, output);
}
DEFINE_PRIM(_VOID,__sha256_raw,_BYTES _I32 _BYTES);
