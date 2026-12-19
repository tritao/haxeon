#include "runtime.h"

#include "../shared/blake3.h"

HL_PRIM hx_bytes *HL_NAME(__blake3)(hx_bytes *input) {
	if (input == NULL) hl_error("BLAKE3 input cannot be null");
	hx_bytes *output = hx_bytes_make(32);
	hx_blake3_state state;
	hx_blake3_digest(input->data, (size_t)input->length, output->data, &state);
	return output;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes), __blake3, _ABSTRACT(hx_bytes));

HL_PRIM void HL_NAME(__blake3_init)(hx_bytes *state) {
	if (state == NULL || state->length < 2048) hl_error("Invalid BLAKE3 state buffer");
	hx_blake3_init((hx_blake3_state *)state->data);
}
DEFINE_PRIM(_VOID, __blake3_init, _ABSTRACT(hx_bytes));

HL_PRIM void HL_NAME(__blake3_update)(hx_bytes *state, hx_bytes *input, int offset, int length) {
	if (state == NULL || state->length < 2048) hl_error("Invalid BLAKE3 state buffer");
	if (input == NULL) hl_error("BLAKE3 input cannot be null");
	hx_bytes_bounds(input, offset, length);
	hx_blake3_update((hx_blake3_state *)state->data, input->data + offset, (size_t)length);
}
DEFINE_PRIM(_VOID, __blake3_update, _ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _I32 _I32);

HL_PRIM hx_bytes *HL_NAME(__blake3_finalize)(hx_bytes *state) {
	if (state == NULL || state->length < 2048) hl_error("Invalid BLAKE3 state buffer");
	hx_bytes *output = hx_bytes_make(32);
	hx_blake3_finalize((const hx_blake3_state *)state->data, output->data);
	return output;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes), __blake3_finalize, _ABSTRACT(hx_bytes));
