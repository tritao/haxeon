/*
 * What the C a `--target=hlc` build generates takes from the SDK: the part of `hlc.h` that is the same for every program
 * (docs/design/AOT_BACKEND.md). The generated `hlc.h` defines the program's options before it includes this
 * (HLC_INLINE_ALLOCATION) and adds what depends on the program after.
 */
#ifndef HLC_PRELUDE_H
#define HLC_PRELUDE_H
#include <math.h>
#include <string.h>
#include <stddef.h>
#include <gc_inline.h>
#include <float_to_int.h>

#if defined(__GNUC__)
#pragma GCC diagnostic ignored "-Wunused-label"
#pragma GCC diagnostic ignored "-Wunused-variable"
#pragma GCC diagnostic ignored "-Wunused-but-set-variable"
#endif

/*
 * The program's functions are in a section of their own, which tells the stack capture its frames (`hlc_stack.c`). A
 * development build (HLC_EXACT_FRAMES, `HlcBuild`) does not let the C compiler inline them into each other, so a Haxe stack
 * trace has the JIT's frames exactly; a release build does, and the stack capture restores the inlined frames from the debug
 * information (DWARF, or the PDB with MSVC). MSVC's compilers (cl, clang-cl) do not define __GNUC__ and take the same
 * requests as __declspec.
 */
#if defined(HLC_EXACT_FRAMES) && defined(__GNUC__)
#define HLC_NOINLINE __attribute__((noinline))
#elif defined(HLC_EXACT_FRAMES) && defined(_MSC_VER)
#define HLC_NOINLINE __declspec(noinline)
#else
#define HLC_NOINLINE
#endif
#if defined(__ELF__) && defined(__GNUC__)
#define HLC_FUNCTION __attribute__((section("hlc_text"))) HLC_NOINLINE
#elif defined(_WIN32) && defined(__GNUC__)
#define HLC_FUNCTION __attribute__((section(".text$hlc.2"))) HLC_NOINLINE
#elif defined(_WIN32) && defined(_MSC_VER)
#define HLC_FUNCTION __declspec(code_seg(".text$hlc.2")) HLC_NOINLINE
#else
#define HLC_FUNCTION HLC_NOINLINE
#endif

void hl_jit_null_field_access( int fhash );
/* A trampoline pair of one C calling shape (`hlc_signatures` in image.c, which `hlc_main.c` searches by key). */
typedef struct { const char *key; void *(*call)( void *f, void **a, vdynamic *out ); void *wrap; } hlc_signature;
static inline double hlc_f64( unsigned int high, unsigned int low ) {
	unsigned long long bits = ((unsigned long long)high << 32) | low; double value;
	memcpy(&value,&bits,sizeof(value)); return value;
}

#ifdef HLC_INLINE_ALLOCATION
#define hlc_new_sized hl_inline_alloc_obj
// Verify the scalar prefix has no internal padding on the target ABI.
#define hlc_new_prefix(d,t,T,last,bytes) hl_inline_alloc_prefix(d,t,sizeof(T), \
	offsetof(T,last) + sizeof(((T*)0)->last) == HL_WSIZE + (bytes) ? (bytes) : 0)
// Older generated units do not supply a static size.
static inline void *hlc_new( hl_jit_alloc_data *d, hl_type *t ) {
	return hlc_new_sized(d,t,d->block);
}
#endif

#if defined(__GNUC__)
#define HLC_STRING2(x) #x
#define HLC_STRING(x) HLC_STRING2(x)
/* Weak where the linker allows it: a native the libraries lack is the loader's error at start-up, as for the JIT, not a link error. */
#if defined(__ELF__)
#define HLC_SYMBOL(name) __asm__(HLC_STRING(__USER_LABEL_PREFIX__) name) __attribute__((weak))
#else
#define HLC_SYMBOL(name) __asm__(HLC_STRING(__USER_LABEL_PREFIX__) name)
#endif
#endif

#if defined(__GNUC__)
#define hlc_atomic_load(p) __atomic_load_n((p), __ATOMIC_ACQUIRE)
#define hlc_atomic_store(p, v) __atomic_store_n((p), (v), __ATOMIC_RELEASE)
#else
#define hlc_atomic_load(p) (*(p))
#define hlc_atomic_store(p, v) (*(p) = (v))
#endif

#endif
