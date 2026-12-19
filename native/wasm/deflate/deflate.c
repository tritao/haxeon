#ifdef HAXEON_WASM_RUNTIME_NEUTRAL
__attribute__((import_module("haxeon_guest"), import_name("fuel_charge"))) extern void guest_fuel_charge(void);
#define HAXEON_FUEL_BACKEDGE() guest_fuel_charge()
#else
#define HAXEON_FUEL_BACKEDGE() ((void)0)
#endif

#include "../../shared/deflate.h"

__attribute__((export_name("haxeon_deflate_compress")))
int32_t haxeon_deflate_compress(const uint8_t *in_ptr, uint32_t in_len,
		uint8_t *out_ptr, uint32_t out_cap, uint8_t *scratch_ptr, uint32_t scratch_len) {
	return hx_deflate_compress(in_ptr, (size_t)in_len, out_ptr, (size_t)out_cap, scratch_ptr, (size_t)scratch_len);
}

__attribute__((export_name("haxeon_deflate_decompress")))
int32_t haxeon_deflate_decompress(const uint8_t *in_ptr, uint32_t in_len,
		uint8_t *out_ptr, uint32_t out_cap, uint8_t *scratch_ptr, uint32_t scratch_len) {
	return hx_deflate_decompress(in_ptr, (size_t)in_len, out_ptr, (size_t)out_cap, scratch_ptr, (size_t)scratch_len);
}

__attribute__((export_name("haxeon_crc32")))
int32_t haxeon_crc32(const uint8_t *in_ptr, uint32_t in_len) {
	return (int32_t)hx_crc32(in_ptr, (size_t)in_len);
}

__attribute__((export_name("haxeon_adler32")))
int32_t haxeon_adler32(const uint8_t *in_ptr, uint32_t in_len) {
	return (int32_t)hx_adler32(in_ptr, (size_t)in_len);
}
