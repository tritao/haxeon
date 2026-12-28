#define HL_GC_WRITE_FAMILY "runtime/memory"
#include "runtime.h"
#ifdef HL_WIN
#include <windows.h>
#else
#include <sys/mman.h>
#endif

HL_PRIM vbyte *HL_NAME(native_alloc)( int size ) {
	if( size <= 0 ) hl_error("Native memory allocation size must be positive");
	void *memory = malloc((size_t)size);
	if( memory == NULL ) hl_error("Native memory allocation failed");
	return (vbyte *)memory;
}
DEFINE_PRIM(_BYTES,native_alloc,_I32);

HL_PRIM void HL_NAME(native_free)( vbyte *pointer ) {
	free(pointer);
}
DEFINE_PRIM(_VOID,native_free,_BYTES);

/*
 * The large chunks of a std.memory.Arena: pages of the system's outside the collector's heap, as Bytes over a finalized object
 * (`owner`, as a mapped file's: store.c) that gives them back once neither the arena nor a view of the chunk is left. The arena gives
 * them back sooner: what they hold (`__arena_discard`), or the pages themselves (`__arena_release`).
 */
typedef struct {
	void (*finalize)(void *);
	void *data;
	size_t size;
} hx_arena_pages;

/*
 * The bytes of every chunk not given back. The collector does not count them, so an arena dropped without `dispose` would keep them
 * until something else brought a collection: a chunk that takes them past `arena_limit` brings one, and the limit then is twice what
 * is left, at least ARENA_LEAST_LIMIT. Arenas that are disposed of never reach it, and one that grows brings few.
 */
#define ARENA_LEAST_LIMIT ((int64)256 << 20)
static volatile int64 arena_bytes = 0;
static volatile int64 arena_limit = ARENA_LEAST_LIMIT;

#ifdef HL_WIN
#define ARENA_ADD(value) InterlockedAdd64((volatile LONG64 *)&arena_bytes, (LONG64)(value))
#define ARENA_LIMIT() InterlockedAdd64((volatile LONG64 *)&arena_limit, 0)
#define ARENA_SET_LIMIT(value) InterlockedExchange64((volatile LONG64 *)&arena_limit, (LONG64)(value))
#else
#define ARENA_ADD(value) __atomic_add_fetch(&arena_bytes, (int64)(value), __ATOMIC_RELAXED)
#define ARENA_LIMIT() __atomic_load_n(&arena_limit, __ATOMIC_RELAXED)
#define ARENA_SET_LIMIT(value) __atomic_store_n(&arena_limit, (int64)(value), __ATOMIC_RELAXED)
#endif

static void hx_arena_unmap( void *value ) {
	hx_arena_pages *pages = (hx_arena_pages *)value;
	if( pages->data == NULL ) return;
#ifdef HL_WIN
	VirtualFree(pages->data,0,MEM_RELEASE);
#else
	munmap(pages->data,pages->size);
#endif
	pages->data = NULL;
	ARENA_ADD(-(int64)pages->size);
}

static hx_arena_pages *hx_arena_pages_of( hx_bytes *bytes ) {
	if( bytes == NULL || bytes->owner == NULL ) return NULL;
	hx_arena_pages *pages = (hx_arena_pages *)bytes->owner;
	return pages->finalize == hx_arena_unmap && pages->data != NULL ? pages : NULL;
}

/* A chunk of `length` zero bytes in pages of its own, or of the collector's when the system has none to give. */
HL_PRIM hx_bytes *HL_NAME(__arena_chunk)( int length ) {
	if( length <= 0 ) return hx_bytes_make(length);
	if( ARENA_ADD(0) + length > ARENA_LIMIT() ) {
		hl_gc_major();
		int64 left = (ARENA_ADD(0) + length) * 2;
		ARENA_SET_LIMIT(left > ARENA_LEAST_LIMIT ? left : ARENA_LEAST_LIMIT);
	}
	/* The owner first, holding nothing: were the pages first, an allocation that throws would leave them mapped. */
	hx_arena_pages *pages = (hx_arena_pages *)hl_gc_alloc_finalizer(sizeof(hx_arena_pages));
	pages->finalize = hx_arena_unmap;
	pages->data = NULL;
	pages->size = (size_t)length;
	hx_bytes *bytes = hx_bytes_wrap(NULL,0);
#ifdef HL_WIN
	void *data = VirtualAlloc(NULL,(SIZE_T)length,MEM_RESERVE | MEM_COMMIT,PAGE_READWRITE);
#else
	void *data = mmap(NULL,(size_t)length,PROT_READ | PROT_WRITE,MAP_PRIVATE | MAP_ANONYMOUS,-1,0);
	if( data == MAP_FAILED ) data = NULL;
#endif
	if( data == NULL ) return hx_bytes_make(length);
	pages->data = data;
	ARENA_ADD(length);
	bytes->data = (vbyte *)data;
	bytes->length = length;
	hl_gc_store_ref(&bytes->owner,pages,&hlt_abstract);
	return bytes;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__arena_chunk,_I32);

/* Gives back the memory under a chunk that stays the arena's: its bytes read zero again, or on Windows and macOS what they held. */
HL_PRIM void HL_NAME(__arena_discard)( hx_bytes *bytes ) {
	hx_arena_pages *pages = hx_arena_pages_of(bytes);
	if( pages == NULL ) return;
#if defined(HL_WIN)
	/* The pages stay committed, so a view of an ended scope still reads them; unlocking takes them out of the working set now. */
	VirtualAlloc(pages->data,pages->size,MEM_RESET,PAGE_READWRITE);
	VirtualUnlock(pages->data,pages->size);
#elif defined(__APPLE__)
	/* There MADV_DONTNEED only moves pages down the queue; MADV_FREE lets the system take them. */
	madvise(pages->data,pages->size,MADV_FREE);
#else
	madvise(pages->data,pages->size,MADV_DONTNEED);
#endif
}
DEFINE_PRIM(_VOID,__arena_discard,_ABSTRACT(hx_bytes));

/*
 * Gives a chunk's pages back to the system. The Bytes is empty first, so a view that outlived the arena is out of bounds rather than
 * over memory that is gone: a view reads through the chunk's Bytes, and the arena hands out nothing else over its memory.
 */
HL_PRIM void HL_NAME(__arena_release)( hx_bytes *bytes ) {
	hx_arena_pages *pages = hx_arena_pages_of(bytes);
	if( pages == NULL ) return;
	bytes->length = 0;
	bytes->data = NULL;
	hl_gc_store_ref(&bytes->owner,NULL,&hlt_abstract);
	hx_arena_unmap(pages);
}
DEFINE_PRIM(_VOID,__arena_release,_ABSTRACT(hx_bytes));

/* The bytes of every arena chunk in pages of its own now. */
HL_PRIM double HL_NAME(__arena_mapped_bytes)( void ) {
	return (double)ARENA_ADD(0);
}
DEFINE_PRIM(_F64,__arena_mapped_bytes,_NO_ARG);
