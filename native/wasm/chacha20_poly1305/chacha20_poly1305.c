#ifdef HAXEON_WASM_RUNTIME_NEUTRAL
__attribute__((import_module("haxeon_guest"), import_name("fuel_charge"))) extern void guest_fuel_charge(void);
#define HAXEON_FUEL_BACKEDGE() guest_fuel_charge()
#else
#define HAXEON_FUEL_BACKEDGE() ((void)0)
#endif

#include "../../shared/chacha20_poly1305.h"

__attribute__((export_name("haxeon_chacha20_poly1305_seal")))
int32_t haxeon_chacha20_poly1305_seal(
	const uint8_t *key, uint32_t key_len,
	const uint8_t *nonce, uint32_t nonce_len,
	const uint8_t *aad, uint32_t aad_len,
	const uint8_t *pt, uint32_t pt_len,
	uint8_t *out, uint32_t out_len
) {
	if (key_len != 32u || nonce_len != 12u)
		return 0;
	if (pt_len > 0xffffffffu - 16u || out_len < pt_len + 16u)
		return 0;
	hx_chacha20_poly1305_seal(key, nonce, aad, (size_t)aad_len, pt, (size_t)pt_len, out);
	return 1;
}

__attribute__((export_name("haxeon_chacha20_poly1305_open")))
int32_t haxeon_chacha20_poly1305_open(
	const uint8_t *key, uint32_t key_len,
	const uint8_t *nonce, uint32_t nonce_len,
	const uint8_t *aad, uint32_t aad_len,
	const uint8_t *ct, uint32_t ct_len,
	uint8_t *out, uint32_t out_len
) {
	if (key_len != 32u || nonce_len != 12u || ct_len < 16u)
		return 0;
	if (out_len < ct_len - 16u)
		return 0;
	return (int32_t)hx_chacha20_poly1305_open(key, nonce, aad, (size_t)aad_len, ct, (size_t)ct_len, out);
}
