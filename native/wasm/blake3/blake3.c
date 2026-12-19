#ifdef HAXEON_WASM_RUNTIME_NEUTRAL
__attribute__((import_module("haxeon_guest"), import_name("fuel_charge"))) extern void guest_fuel_charge(void);
#define HAXEON_FUEL_BACKEDGE() guest_fuel_charge()
#else
#define HAXEON_FUEL_BACKEDGE() ((void)0)
#endif

#include "../../shared/blake3.h"

__attribute__((export_name("haxeon_blake3_digest")))
void haxeon_blake3_digest(const uint8_t *input, uint32_t length, uint8_t *output,
    uint32_t output_length, uint8_t *scratch, uint32_t scratch_length) {
  if (output_length != 32u || scratch_length < 2048u) __builtin_trap();
  hx_blake3_digest(input, (size_t)length, output, (hx_blake3_state *)scratch);
}

__attribute__((export_name("haxeon_blake3_init")))
void haxeon_blake3_init(uint8_t *state, uint32_t state_length) {
  if (state_length < 2048u) __builtin_trap();
  hx_blake3_init((hx_blake3_state *)state);
}

__attribute__((export_name("haxeon_blake3_update")))
void haxeon_blake3_update(uint8_t *state, uint32_t state_length, const uint8_t *input, uint32_t length) {
  if (state_length < 2048u) __builtin_trap();
  hx_blake3_update((hx_blake3_state *)state, input, (size_t)length);
}

__attribute__((export_name("haxeon_blake3_finalize")))
void haxeon_blake3_finalize(const uint8_t *state, uint32_t state_length, uint8_t *output, uint32_t output_length) {
  if (state_length < 2048u || output_length != 32u) __builtin_trap();
  hx_blake3_finalize((const hx_blake3_state *)state, output);
}
