/* The harness of test-hlc-inflate.py, which builds it with AddressSanitizer and UndefinedBehaviorSanitizer. It reads cases from
 * stdin until its end, each `u8 succeeds, u32 input size, u32 output size, input, [output where it succeeds]` (little endian),
 * and checks hlc_inflate_zlib against each. The input and the output are allocations of exactly their sizes, so a byte read or
 * written past either is reported. */
#include <stdio.h>
#include <stdlib.h>
#include "hlc_inflate.h"

static void read_exactly( void *to, size_t size ) {
	if( size && fread(to, 1, size, stdin) != size ) { fprintf(stderr, "truncated case file\n"); exit(2); }
}

static size_t read_size( void ) {
	unsigned char b[4];
	read_exactly(b, 4);
	return b[0] | (size_t)b[1] << 8 | (size_t)b[2] << 16 | (size_t)b[3] << 24;
}

int main( void ) {
	int cases = 0, failed = 0;
	for(;;) {
		int succeeds = getchar();
		if( succeeds == EOF ) break;
		size_t size = read_size(), out_size = read_size();
		unsigned char *data = (unsigned char*)malloc(size), *out = (unsigned char*)malloc(out_size);
		unsigned char *expected = (unsigned char*)malloc(out_size);
		if( (size && !data) || (out_size && (!out || !expected)) ) { fprintf(stderr, "out of memory\n"); return 2; }
		read_exactly(data, size);
		if( succeeds ) read_exactly(expected, out_size);
		bool done = hlc_inflate_zlib(data, size, out, out_size);
		if( done != (succeeds != 0) || (done && out_size && memcmp(out, expected, out_size) != 0) ) {
			fprintf(stderr, "case %d: %s (input %zu, output %zu)\n", cases,
				done == (succeeds != 0) ? "wrong bytes" : done ? "accepted" : "rejected", size, out_size);
			failed++;
		}
		free(data);
		free(out);
		free(expected);
		cases++;
	}
	printf("%d cases, %d failed\n", cases, failed);
	return failed != 0;
}
