#include "runtime.h"

#include "../shared/deflate.h"

HL_PRIM hx_bytes *HL_NAME(__deflate_compress)(hx_bytes *input) {
	if (input == NULL) hl_error("Deflate input cannot be null");
	size_t in_len = (size_t)input->length;
	size_t out_cap = hx_deflate_max_compressed_size(in_len);
	uint8_t *tmp = (uint8_t *)malloc(out_cap);
	if (tmp == NULL) hl_error("Deflate allocation failed");
	// on the heap: on the stack its unwritten parts would be scanned while the result is allocated (runtime.h)
	uint8_t *scratch = (uint8_t *)malloc(HX_DEFLATE_SCRATCH_SIZE);
	if (scratch == NULL) {
		free(tmp);
		hl_error("Deflate allocation failed");
	}
	int32_t written = hx_deflate_compress(
		input->data, in_len, tmp, out_cap,
		scratch, HX_DEFLATE_SCRATCH_SIZE);
	free(scratch);
	if (written < 0) {
		free(tmp);
		hl_error("Deflate compression failed");
	}
	hx_bytes *output = hx_bytes_make((int)written);
	if (written > 0) {
		memcpy(output->data, tmp, (size_t)written);
	}
	free(tmp);
	return output;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes), __deflate_compress, _ABSTRACT(hx_bytes));

HL_PRIM hx_bytes *HL_NAME(__deflate_decompress)(hx_bytes *input, int max_output_bytes) {
	if (input == NULL) hl_error("Deflate input cannot be null");
	if (max_output_bytes < 0) return NULL;
	size_t max_cap = (size_t)max_output_bytes;
	size_t cap = (size_t)input->length * 4u;
	if (cap < 256u) cap = 256u;
	if (cap > max_cap) cap = max_cap;

	uint8_t dummy = 0u;

	for (;;) {
		uint8_t *buf = cap > 0u ? (uint8_t *)malloc(cap) : NULL;
		if (cap > 0u && buf == NULL) return NULL;
		uint8_t *scratch = (uint8_t *)malloc(HX_DEFLATE_SCRATCH_SIZE);
		if (scratch == NULL) {
			free(buf);
			return NULL;
		}
		uint8_t *out_ptr = cap > 0u ? buf : &dummy;
		int32_t decoded = hx_deflate_decompress(
			input->data, (size_t)input->length, out_ptr, cap,
			scratch, HX_DEFLATE_SCRATCH_SIZE);
		free(scratch);
		if (decoded >= 0) {
			hx_bytes *output = hx_bytes_make((int)decoded);
			if (decoded > 0) {
				memcpy(output->data, out_ptr, (size_t)decoded);
			}
			free(buf);
			return output;
		}
		free(buf);
		if (decoded == -2) {
			if (cap >= max_cap) return NULL;
			if (cap == 0u) {
				cap = max_cap < 256u ? max_cap : 256u;
			} else if (cap > max_cap / 2u) {
				cap = max_cap;
			} else {
				cap *= 2u;
			}
			continue;
		}
		return NULL;
	}
}
DEFINE_PRIM(_ABSTRACT(hx_bytes), __deflate_decompress, _ABSTRACT(hx_bytes) _I32);

HL_PRIM int HL_NAME(__crc32)(hx_bytes *input) {
	if (input == NULL) hl_error("CRC32 input cannot be null");
	return (int)hx_crc32(input->data, (size_t)input->length);
}
DEFINE_PRIM(_I32, __crc32, _ABSTRACT(hx_bytes));

HL_PRIM int HL_NAME(__adler32)(hx_bytes *input) {
	if (input == NULL) hl_error("Adler32 input cannot be null");
	return (int)hx_adler32(input->data, (size_t)input->length);
}
DEFINE_PRIM(_I32, __adler32, _ABSTRACT(hx_bytes));
