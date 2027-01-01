/* A program shaped like generated C, built for macOS by ../test-macho-stack.sh: functions in the generated code's section, some
 * of which the C compiler inlines into each other. Never run. */
#define HX __attribute__((section("__TEXT,__hlc_text,regular,pure_instructions")))
#define HX_INLINE static inline __attribute__((always_inline)) HX

volatile int sink;

__attribute__((noinline)) HX void hx_throw( int v ) {
#line 5 "Main.hx"
	sink = v;
}

HX_INLINE void hx_check( int v ) {
#line 10 "Main.hx"
	hx_throw(v);
#line 11 "Main.hx"
	sink = v + 1;
}

HX_INLINE void hx_twice( int v ) {
#line 20 "Main.hx"
	hx_check(v);
#line 21 "Main.hx"
	hx_check(v * 3);
}

__attribute__((noinline)) HX void hx_step( int v ) {
#line 30 "Main.hx"
	hx_twice(v + 1);
#line 31 "Main.hx"
	hx_throw(v);
#line 32 "Main.hx"
	sink = 2;
}

int main( void ) {
#line 40 "Main.hx"
	hx_step(sink);
#line 41 "Main.hx"
	hx_twice(sink);
	return 0;
}
