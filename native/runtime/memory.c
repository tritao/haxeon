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
 * The memory of a std.memory.Arena, outside the collector's heap: chunks of 64 KiB or more are pages of the system's, smaller ones are
 * malloc'd. The arena makes all the Bytes it will ever read them through when it is made (`__arena_header`), empty and owned by this
 * object, and growing points one at a new chunk (`__arena_fill`): an allocation from an arena takes nothing from the collector.
 *
 * Every view of an arena reads through one of those Bytes, which keeps this object alive, so the collector finalizes it, giving back
 * what `dispose` did not, only once neither the arena nor a view of it is left. A chunk given back sooner (`__arena_release`)
 * leaves its Bytes empty: a view that outlived it is out of bounds rather than over memory that is gone.
 */
#define ARENA_PAGES 65536
/* Each chunk is at least twice the last and all of them less than 2 GiB, but for one that takes what is left (Arena.addChunk). */
#define ARENA_CHUNKS 32
typedef struct {
	void *data;
	size_t size;
} hx_arena_chunk;

typedef struct {
	void (*finalize)(void *);
	hx_arena_chunk chunks[ARENA_CHUNKS];
} hx_arena;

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

static void hx_arena_free( hx_arena_chunk *chunk ) {
	if( chunk->data == NULL ) return;
	if( chunk->size < ARENA_PAGES )
		free(chunk->data);
	else
#ifdef HL_WIN
		VirtualFree(chunk->data,0,MEM_RELEASE);
#else
		munmap(chunk->data,chunk->size);
#endif
	chunk->data = NULL;
	ARENA_ADD(-(int64)chunk->size);
}

static void hx_arena_finalize( void *value ) {
	hx_arena *arena = (hx_arena *)value;
	for( int index = 0; index < ARENA_CHUNKS; index++ ) hx_arena_free(&arena->chunks[index]);
}

/* The chunk `bytes` reads, or the first free one when it reads none; NULL when it is no Bytes of an arena's, or none is free. */
static hx_arena_chunk *hx_arena_chunk_of( hx_bytes *bytes ) {
	hx_arena *arena = bytes == NULL ? NULL : (hx_arena *)bytes->owner;
	if( arena == NULL || arena->finalize != hx_arena_finalize ) return NULL;
	for( int index = 0; index < ARENA_CHUNKS; index++ )
		if( arena->chunks[index].data == (void *)bytes->data ) return &arena->chunks[index];
	return NULL;
}

/* An empty Bytes for a chunk of the arena `first` belongs to, or of a new arena when it is null. */
HL_PRIM hx_bytes *HL_NAME(__arena_header)( hx_bytes *first ) {
	hx_arena *arena = first == NULL ? NULL : (hx_arena *)first->owner;
	if( arena == NULL ) {
		arena = (hx_arena *)hl_gc_alloc_finalizer(sizeof(hx_arena));
		memset(arena,0,sizeof(hx_arena));
		arena->finalize = hx_arena_finalize;
	}
	hx_bytes *bytes = hx_bytes_wrap(NULL,0);
	hl_gc_store_ref(&bytes->owner,arena,&hlt_abstract);
	return bytes;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__arena_header,_ABSTRACT(hx_bytes));

/* Points the empty `bytes` of an arena at a new chunk of `length` zero bytes; false when the system has none to give. */
HL_PRIM bool HL_NAME(__arena_fill)( hx_bytes *bytes, int length ) {
	hx_arena_chunk *chunk = length <= 0 || bytes->data != NULL ? NULL : hx_arena_chunk_of(bytes);
	if( chunk == NULL ) return false;
	if( ARENA_ADD(0) + length > ARENA_LIMIT() ) {
		hl_gc_major();
		int64 left = (ARENA_ADD(0) + length) * 2;
		ARENA_SET_LIMIT(left > ARENA_LEAST_LIMIT ? left : ARENA_LEAST_LIMIT);
	}
	void *data;
	if( length < ARENA_PAGES )
		data = calloc(1,(size_t)length);
	else {
#ifdef HL_WIN
		data = VirtualAlloc(NULL,(SIZE_T)length,MEM_RESERVE | MEM_COMMIT,PAGE_READWRITE);
#else
		data = mmap(NULL,(size_t)length,PROT_READ | PROT_WRITE,MAP_PRIVATE | MAP_ANONYMOUS,-1,0);
		if( data == MAP_FAILED ) data = NULL;
#endif
	}
	if( data == NULL ) return false;
	chunk->data = data;
	chunk->size = (size_t)length;
	ARENA_ADD(length);
	bytes->data = (vbyte *)data;
	bytes->length = length;
	return true;
}
DEFINE_PRIM(_BOOL,__arena_fill,_ABSTRACT(hx_bytes) _I32);

/*
 * Gives back the pages under a large chunk that stays the arena's: its bytes read zero again, or on Windows and macOS what they held.
 * A small one keeps its memory.
 */
HL_PRIM void HL_NAME(__arena_discard)( hx_bytes *bytes ) {
	hx_arena_chunk *chunk = bytes->length < ARENA_PAGES ? NULL : hx_arena_chunk_of(bytes);
	if( chunk == NULL ) return;
#if defined(HL_WIN)
	/* The pages stay committed, so a view of an ended scope still reads them; unlocking takes them out of the working set now. */
	VirtualAlloc(chunk->data,chunk->size,MEM_RESET,PAGE_READWRITE);
	VirtualUnlock(chunk->data,chunk->size);
#elif defined(__APPLE__)
	/* There MADV_DONTNEED only moves pages down the queue; MADV_FREE lets the system take them. */
	madvise(chunk->data,chunk->size,MADV_FREE);
#else
	madvise(chunk->data,chunk->size,MADV_DONTNEED);
#endif
}
DEFINE_PRIM(_VOID,__arena_discard,_ABSTRACT(hx_bytes));

/* Gives a chunk back to the system, now. Its Bytes, empty from then on, can be filled again. */
HL_PRIM void HL_NAME(__arena_release)( hx_bytes *bytes ) {
	hx_arena_chunk *chunk = bytes->data == NULL ? NULL : hx_arena_chunk_of(bytes);
	if( chunk == NULL ) return;
	bytes->length = 0;
	bytes->data = NULL;
	hx_arena_free(chunk);
}
DEFINE_PRIM(_VOID,__arena_release,_ABSTRACT(hx_bytes));

/* The bytes of every arena's chunks now. */
HL_PRIM double HL_NAME(__arena_mapped_bytes)( void ) {
	return (double)ARENA_ADD(0);
}
DEFINE_PRIM(_F64,__arena_mapped_bytes,_NO_ARG);
