#include "runtime.h"

#include <limits.h>
#include "../shared/chacha20_poly1305.h"

HL_PRIM hx_bytes *HL_NAME(__chacha20_poly1305_seal)(
	hx_bytes *key,
	hx_bytes *nonce,
	hx_bytes *plaintext,
	hx_bytes *aad
) {
	if (key == NULL || nonce == NULL || plaintext == NULL)
		return NULL;
	if (key->length != 32 || nonce->length != 12)
		return NULL;
	if (plaintext->length < 0 || plaintext->length > INT_MAX - 16)
		return NULL;
	const uint8_t *aad_data = aad != NULL ? aad->data : NULL;
	size_t aad_len = aad != NULL && aad->length > 0 ? (size_t)aad->length : 0u;
	hx_bytes *output = hx_bytes_make_uninitialized(plaintext->length + 16);
	hx_chacha20_poly1305_seal(
		key->data,
		nonce->data,
		aad_data,
		aad_len,
		plaintext->data,
		(size_t)plaintext->length,
		output->data
	);
	return output;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes), __chacha20_poly1305_seal,
	_ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes));

HL_PRIM hx_bytes *HL_NAME(__chacha20_poly1305_open)(
	hx_bytes *key,
	hx_bytes *nonce,
	hx_bytes *ciphertext,
	hx_bytes *aad
) {
	if (key == NULL || nonce == NULL || ciphertext == NULL)
		return NULL;
	if (key->length != 32 || nonce->length != 12 || ciphertext->length < 16)
		return NULL;
	const uint8_t *aad_data = aad != NULL ? aad->data : NULL;
	size_t aad_len = aad != NULL && aad->length > 0 ? (size_t)aad->length : 0u;
	int pt_len = ciphertext->length - 16;
	hx_bytes *output = hx_bytes_make_uninitialized(pt_len);
	int ok = hx_chacha20_poly1305_open(
		key->data,
		nonce->data,
		aad_data,
		aad_len,
		ciphertext->data,
		(size_t)ciphertext->length,
		output->data
	);
	if (!ok)
		return NULL;
	return output;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes), __chacha20_poly1305_open,
	_ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes));
