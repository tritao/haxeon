#ifndef HX_BYTES_HEADER_H
#define HX_BYTES_HEADER_H

#include <hl.h>

/*
 * The prefix of `hx_bytes` (`native/runtime/runtime.h`) that compiled code reads directly: the collector's header word, the
 * data pointer, and the byte length. Checked against `hx_bytes` by `_Static_assert` in `native/runtime/runtime.h`.
 */
typedef struct hx_bytes_header {
	void *header;
	vbyte *data;
	int length;
} hx_bytes_header;

#endif
