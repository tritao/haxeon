#include "../../native/runtime/runtime.h"

/* HX_UTF8_BEGIN leaves no byte of its buffer unwritten (runtime.h, the stack-scanning rule): the collector scans the
   frame it lies in, and a byte left as an earlier call wrote it may be part of a pointer to a released object. */

#define FILL 0xAA
#define LONGEST 4096

/* Leaves FILL in the stack the next call's frame takes. */
static HX_NOINLINE void dirty_stack( void ) {
	unsigned char words[4 * HX_UTF8_STACK_BYTES];
	memset(words,FILL,sizeof(words));
	hx_stack_keep(words);
}

/* Whether the copy holds `value`'s whole text, on the stack exactly when it fits there, and the buffer zeros in every byte
   the text does not take. */
static HX_NOINLINE int check( vstring *value, int length ) {
	HX_UTF8_BEGIN(text,value);
	int fits = length < HX_UTF8_STACK_BYTES;
	int ok = (text == text_stack_) == fits && text[length] == 0;
	for( int i = 0; i < length; i++ )
		ok &= text[i] == 'a';
	for( int i = 0; i < HX_UTF8_STACK_BYTES; i++ )
		ok &= text_stack_[i] == (fits && i < length ? 'a' : 0);
	HX_UTF8_END(text);
	return ok;
}

static int run( int length ) {
	static vbyte bytes[LONGEST + 1];
	vstring value;
	memset(&value,0,sizeof(value));
	memset(bytes,'a',(size_t)length);
	bytes[length] = 0;
	value.bytes = (void *)bytes;
	value.length = length;
	dirty_stack();
	if( check(&value,length) ) return 0;
	printf("FAIL: a text of %d bytes\n",length);
	return 1;
}

int main( void ) {
	int lengths[] = { 0, 1, 40, HX_UTF8_STACK_BYTES - 2, HX_UTF8_STACK_BYTES - 1, HX_UTF8_STACK_BYTES,
		HX_UTF8_STACK_BYTES + 1, 2 * HX_UTF8_STACK_BYTES, LONGEST };
	int failures = 0;
	for( int i = 0; i < (int)(sizeof(lengths) / sizeof(lengths[0])); i++ )
		failures += run(lengths[i]);
	dirty_stack();
	if( !check(NULL,0) ) { printf("FAIL: null\n"); failures++; }
	if( failures == 0 ) printf("PASS: stack buffers are written whole\n");
	return failures != 0;
}
