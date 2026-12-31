#include "runtime.h"

#if defined(_WIN32)
#define BLAKE3_API
#define BLAKE3_PRIVATE
#else
#define BLAKE3_API __attribute__((visibility("hidden")))
#define BLAKE3_PRIVATE __attribute__((visibility("hidden")))
#endif
#include "blake3.h"

/* `std.crypto.Blake3.Hasher` allocates a 2048-byte `Bytes` buffer for `blake3_hasher` and implements
 * `clone()` with a raw byte `blit`. `blake3_hasher` contains only flat integer/byte arrays (no pointers),
 * so raw byte copies are sound as long as it fits inside `STATE_SIZE`. */
#define HX_BLAKE3_STATE_SIZE 2048

_Static_assert(sizeof(blake3_hasher) <= HX_BLAKE3_STATE_SIZE,
	"blake3_hasher must fit in 2048 bytes (std.crypto.Blake3.STATE_SIZE)");

static inline bool hx_blake3_is_aligned(const void *ptr) {
	return (((uintptr_t)ptr) & (_Alignof(blake3_hasher) - 1u)) == 0u;
}

/* A blake3_hasher on the stack is mostly unwritten: these keep it out of the frames that allocate the digest (runtime.h). */
static HX_NOINLINE void hx_blake3_digest(const uint8_t *input, size_t length, uint8_t out[BLAKE3_OUT_LEN]) {
	blake3_hasher state;
	blake3_hasher_init(&state);
	if (length > 0)
		blake3_hasher_update(&state, input, length);
	blake3_hasher_finalize(&state, out, BLAKE3_OUT_LEN);
}

static HX_NOINLINE void hx_blake3_state_digest(const vbyte *state, uint8_t out[BLAKE3_OUT_LEN]) {
	if (hx_blake3_is_aligned(state)) {
		blake3_hasher_finalize((const blake3_hasher *)state, out, BLAKE3_OUT_LEN);
	} else {
		blake3_hasher aligned;
		memcpy(&aligned, state, sizeof(blake3_hasher));
		blake3_hasher_finalize(&aligned, out, BLAKE3_OUT_LEN);
	}
}

static hx_bytes *hx_blake3_bytes(const uint8_t digest[BLAKE3_OUT_LEN]) {
	hx_bytes *output = hx_bytes_make(BLAKE3_OUT_LEN);
	memcpy(output->data, digest, BLAKE3_OUT_LEN);
	return output;
}

HL_PRIM hx_bytes *HL_NAME(__blake3)(hx_bytes *input) {
	if (input == NULL) hl_error("BLAKE3 input cannot be null");
	uint8_t digest[BLAKE3_OUT_LEN];
	hx_blake3_digest(input->data, (size_t)input->length, digest);
	return hx_blake3_bytes(digest);
}
DEFINE_PRIM(_ABSTRACT(hx_bytes), __blake3, _ABSTRACT(hx_bytes));

HL_PRIM void HL_NAME(__blake3_init)(hx_bytes *state) {
	if (state == NULL || state->length < HX_BLAKE3_STATE_SIZE)
		hl_error("Invalid BLAKE3 state buffer");
	if (hx_blake3_is_aligned(state->data)) {
		blake3_hasher_init((blake3_hasher *)state->data);
	} else {
		blake3_hasher aligned;
		blake3_hasher_init(&aligned);
		memcpy(state->data, &aligned, sizeof(blake3_hasher));
	}
}
DEFINE_PRIM(_VOID, __blake3_init, _ABSTRACT(hx_bytes));

HL_PRIM void HL_NAME(__blake3_update)(hx_bytes *state, hx_bytes *input, int offset, int length) {
	if (state == NULL || state->length < HX_BLAKE3_STATE_SIZE)
		hl_error("Invalid BLAKE3 state buffer");
	if (input == NULL) hl_error("BLAKE3 input cannot be null");
	hx_bytes_bounds(input, offset, length);
	if (length == 0) return;
	const uint8_t *src = input->data + offset;
	if (hx_blake3_is_aligned(state->data)) {
		blake3_hasher_update((blake3_hasher *)state->data, src, (size_t)length);
	} else {
		blake3_hasher aligned;
		memcpy(&aligned, state->data, sizeof(blake3_hasher));
		blake3_hasher_update(&aligned, src, (size_t)length);
		memcpy(state->data, &aligned, sizeof(blake3_hasher));
	}
}
DEFINE_PRIM(_VOID, __blake3_update, _ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _I32 _I32);

HL_PRIM hx_bytes *HL_NAME(__blake3_finalize)(hx_bytes *state) {
	if (state == NULL || state->length < HX_BLAKE3_STATE_SIZE)
		hl_error("Invalid BLAKE3 state buffer");
	uint8_t digest[BLAKE3_OUT_LEN];
	hx_blake3_state_digest(state->data, digest);
	return hx_blake3_bytes(digest);
}
DEFINE_PRIM(_ABSTRACT(hx_bytes), __blake3_finalize, _ABSTRACT(hx_bytes));
