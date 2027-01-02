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

/*
 * A stack trace gives each call its own Haxe line and the frames the C compiler inlined at it, so identical calls of different
 * lines must stay apart: merged, as an optimizer does most often with throws, one call has the place of only one of them, or of
 * none. gcc is told with -fno-crossjumping (HaxeonApp.cmake); clang has no such flag, but does not merge the calls of a function
 * declared `nomerge`, nor those in a statement marked with it, as a call through a pointer is.
 */
#if defined(__clang__) && defined(__has_attribute)
#if __has_attribute(nomerge)
#define HLC_NOMERGE __attribute__((nomerge))
#endif
#endif
#ifndef HLC_NOMERGE
#define HLC_NOMERGE
#define HLC_NOMERGE_BEGIN
#define HLC_NOMERGE_END
#else
#define HLC_NOMERGE_BEGIN _Pragma("clang attribute push(__attribute__((nomerge)), apply_to = function)")
#define HLC_NOMERGE_END _Pragma("clang attribute pop")
#endif

/*
 * A C line of a Haxe line that was reached through different IR-inlined calls: all of the code of a macro's arguments has the
 * column of the macro's name, and the generated C puts as many spaces before it as the chain's number, so a program counter's
 * column says which chain its code is of (`compiler.backend.c.CInlineSites`).
 */
#define HLC_AT(...) __VA_ARGS__

/* The VM's functions, hl_throw and the failed checks among them. */
HLC_NOMERGE_BEGIN
/*
 * The inline allocator is inlined into its callers: each call of it then has a constant size and initialized prefix, and the
 * compiler clears the block with a few stores. Neither compiler does that reliably unasked. Kept apart by `nomerge`, the
 * calls of its slow paths make it too big for clang, and gcc keeps one out-of-line copy per type, which each allocation then
 * pays a call for (about 15% of an allocation-heavy program, and its frame holds more stale pointers for the collector).
 */
#if defined(__GNUC__)
#include <hl.h>
static inline __attribute__((always_inline)) void *hl_inline_alloc_prefix( const hl_jit_alloc_data *d, hl_type *t,
	size_t block, size_t initialized );
static inline __attribute__((always_inline)) void *hl_inline_alloc_obj( const hl_jit_alloc_data *d, hl_type *t, size_t block );
static inline __attribute__((always_inline)) void *hl_inline_alloc_prefix_t( hl_thread_info *thread,
	const hl_jit_alloc_data *d, hl_type *t, size_t block, size_t initialized );
static inline __attribute__((always_inline)) void *hl_inline_alloc_obj_t( hl_thread_info *thread,
	const hl_jit_alloc_data *d, hl_type *t, size_t block );
#endif
#include <gc_inline.h>
#include <float_to_int.h>
#include <hx_bytes_header.h>
void hl_jit_null_field_access( int fhash );
HLC_NOMERGE_END

#ifndef HLC_LIKELY
#if defined(__GNUC__)
#define HLC_LIKELY(x) __builtin_expect(!!(x), 1)
#define HLC_UNLIKELY(x) __builtin_expect(!!(x), 0)
#else
#define HLC_LIKELY(x) (x)
#define HLC_UNLIKELY(x) (x)
#endif
#endif

/* Direct inline helpers for runtime-layout leaf intrinsics (`CFunctionLower`). */
static inline vbyte *hlc_bytes_held( void *value, int end ) {
	hx_bytes_header *b = (hx_bytes_header *)value;
	return HLC_LIKELY(b && end <= b->length) ? b->data : NULL;
}

static inline int hlc_string_utf8_length( void *value ) {
	vstring *s = (vstring *)value;
	return s ? s->length : 0;
}

static inline int hlc_string_byte_at( void *value, int index ) {
	vstring *s = (vstring *)value;
	return HLC_LIKELY(s && (unsigned)index < (unsigned)s->length) ? (int)((const vbyte *)s->bytes)[index] : 0;
}

static inline vbyte *hlc_string_bytes( void *value ) {
	vstring *s = (vstring *)value;
	return s ? (vbyte *)s->bytes : NULL;
}

static inline bool hlc_string_starts_with( void *value, void *prefix ) {
	vstring *sv = (vstring *)value, *sp = (vstring *)prefix;
	int vl = sv ? sv->length : 0, pl = sp ? sp->length : 0;
	const vbyte *vb = sv ? (const vbyte *)sv->bytes : NULL, *pb = sp ? (const vbyte *)sp->bytes : NULL;
	return pl <= vl && (pl == 0 || (vb[0] == pb[0] && (pl == 1 || memcmp(vb + 1, pb + 1, (size_t)(pl - 1)) == 0)));
}

static inline bool hlc_string_ends_with( void *value, void *suffix ) {
	vstring *sv = (vstring *)value, *ss = (vstring *)suffix;
	int vl = sv ? sv->length : 0, sl = ss ? ss->length : 0;
	const vbyte *vb = sv ? (const vbyte *)sv->bytes : NULL, *sb = ss ? (const vbyte *)ss->bytes : NULL;
	return sl <= vl && (sl == 0 || (vb[vl - 1] == sb[sl - 1] && (sl == 1 || memcmp(vb + (vl - sl), sb, (size_t)(sl - 1)) == 0)));
}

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
 * requests as __declspec. Plain `cl /O2` (unlike clang-cl, which defines __clang__) collapses nested S_INLINESITE line
 * records inside loops to the caller's line in the PDB and has no -fno-crossjumping / nomerge flag; keeping HLC_FUNCTION
 * noinline under plain `cl` preserves exact frames while Haxe's own IR inliner (restored via hlc_inline_table) and the
 * `static inline` runtime helpers still inline.
 */
#if defined(HLC_EXACT_FRAMES) && defined(__GNUC__)
#define HLC_NOINLINE __attribute__((noinline))
#elif (defined(HLC_EXACT_FRAMES) || !defined(__clang__)) && defined(_MSC_VER)
#define HLC_NOINLINE __declspec(noinline)
#else
#define HLC_NOINLINE
#endif
#if defined(__ELF__) && defined(__GNUC__)
#define HLC_FUNCTION __attribute__((section("hlc_text"))) HLC_NOINLINE HLC_NOMERGE
#elif defined(__APPLE__) && defined(__GNUC__)
#define HLC_FUNCTION __attribute__((section("__TEXT,__hlc_text,regular,pure_instructions"))) HLC_NOINLINE HLC_NOMERGE
#elif defined(_WIN32) && defined(__GNUC__)
#define HLC_FUNCTION __attribute__((section(".text$hlc.2"))) HLC_NOINLINE HLC_NOMERGE
#elif defined(_WIN32) && defined(_MSC_VER)
#define HLC_FUNCTION __declspec(code_seg(".text$hlc.2")) HLC_NOINLINE HLC_NOMERGE
#else
#define HLC_FUNCTION HLC_NOINLINE HLC_NOMERGE
#endif

/* A trampoline pair of one C calling shape (`hlc_signatures` in image.c, which `hlc_main.c` searches by key). */
typedef struct { const char *key; void *(*call)( void *f, void **a, vdynamic *out ); void *wrap; } hlc_signature;
static inline double hlc_f64( unsigned int high, unsigned int low ) {
	unsigned long long bits = ((unsigned long long)high << 32) | low; double value;
	memcpy(&value,&bits,sizeof(value)); return value;
}

#ifdef HLC_INLINE_ALLOCATION
/* Both the TLAB and the slow allocator return word-aligned blocks (GC_ALIGN in allocator.c). Preserve that
 * fact across their join so hl_gc_store_ref can omit its unaligned path for fields of a fresh object. */
#if defined(__GNUC__)
#define HLC_ALIGNED_OBJECT(p) __builtin_assume_aligned((p),HL_WSIZE)
#else
#define HLC_ALIGNED_OBJECT(p) (p)
#endif
#define hlc_new_sized(d,t,block) HLC_ALIGNED_OBJECT(hl_inline_alloc_obj(d,t,block))
#define hlc_new_sized_t(th,d,t,block) HLC_ALIGNED_OBJECT(hl_inline_alloc_obj_t(th,d,t,block))
// Verify the scalar prefix has no internal padding on the target ABI.
#define hlc_new_prefix(d,t,T,last,bytes) HLC_ALIGNED_OBJECT(hl_inline_alloc_prefix(d,t,sizeof(T), \
	offsetof(T,last) + sizeof(((T*)0)->last) == HL_WSIZE + (bytes) ? (bytes) : 0))
// As above, with the thread info the function fetched once.
#define hlc_new_prefix_t(th,d,t,T,last,bytes) HLC_ALIGNED_OBJECT(hl_inline_alloc_prefix_t(th,d,t,sizeof(T), \
	offsetof(T,last) + sizeof(((T*)0)->last) == HL_WSIZE + (bytes) ? (bytes) : 0))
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
