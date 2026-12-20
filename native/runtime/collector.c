#include "runtime.h"

/* The collector as std.memory.Collector reads it: counts and bytes as 64-bit integers, times and budgets in seconds, and
   no limit as infinity. HashLink's own natives, which hl.Gc binds, keep its doubles, microseconds and -1. */

extern double hl_gc_allocated_since_collection( void );
extern double hl_gc_get_min_trigger( void );
extern void hl_gc_set_min_trigger( double bytes );
extern double hl_gc_get_heap_target( void );
extern void hl_gc_set_heap_target( double bytes );
extern double hl_gc_mark_micros( void );
extern double hl_gc_last_pause_micros( void );
extern double hl_gc_max_pause_micros( void );
extern void hl_gc_profile_stats( unsigned long long *allocated, unsigned long long *allocations, unsigned long long *heap,
	unsigned long long *collections, unsigned long long *mark_micros );

typedef enum { ALLOCATED_BYTES, ALLOCATIONS, HEAP_BYTES, COLLECTIONS } collector_count;

static int64 count( collector_count which ) {
	unsigned long long values[5];
	hl_gc_profile_stats(&values[ALLOCATED_BYTES], &values[ALLOCATIONS], &values[HEAP_BYTES], &values[COLLECTIONS],
		&values[4]);
	return (int64)values[which];
}

static double micros_to_seconds( double micros ) {
	return micros / 1e6;
}

/* runtime.IdentityHash: an object's identity hash, which the collector keeps across a block move. Keys are block starts,
   so the fast path skips the page lookup while blocks cannot move. A value that is no object (bytes, a type, an abstract,
   a reference) reaches here in a box of its own, a new one each time it is passed as Dynamic: it hashes as the pointer it
   holds, which its identity is, as the VM's object map keys it (hl_hofilter). */
HL_PRIM int HL_NAME(__identity_hash)( vdynamic *value ) {
	if( value )
		switch( value->t->kind ) {
		case HBYTES:
		case HTYPE:
		case HABSTRACT:
		case HREF:
			return (int)hl_gc_obj_hash(value->v.ptr);
		default:
			break;
		}
	return (int)hl_gc_obj_hash(value);
}
DEFINE_PRIM(_I32,__identity_hash,_DYN);

/* Collecting is the runtime's on every target, so a Wasm build defines the same natives (WasmLinearRuntime). */
HL_PRIM void HL_NAME(__collector_collect)( void ) {
	hl_gc_collect();
}
DEFINE_PRIM(_VOID,__collector_collect,_NO_ARG);

#if defined(_MSC_VER)
#	define DEAD_STACK_NOINLINE __declspec(noinline)
#else
#	define DEAD_STACK_NOINLINE __attribute__((noinline))
#endif

/* How much of the stack below its caller hx_clear_dead_stack clears: the frames a program enters after a phase of its
   work returns lie near where the phase was called from, well within this. */
#define DEAD_STACK_BYTES (64 << 10)

/* Zeroes the stack below the caller's frame. Calls that returned left values there, and a frame entered later keeps them in
   any slot it has not written yet, where the collector's conservative stack scan finds them: it keeps what they point to,
   and brings back what an earlier collection found dead, as long as its memory was not reused. Volatile stores, which no
   compiler drops as dead, as it may a memset of a buffer nothing reads. */
HX_INTERNAL DEAD_STACK_NOINLINE void hx_clear_dead_stack( void ) {
	void *volatile words[DEAD_STACK_BYTES / sizeof(void*)];
	for( size_t i = 0; i < sizeof(words) / sizeof(words[0]); i++ )
		words[i] = NULL;
}

/* An explicit full collection is where a program asks for only what is alive: the stack its caller has left is cleared first. */
HL_PRIM void HL_NAME(__collector_collect_fully)( void ) {
	hx_clear_dead_stack();
	hl_gc_major();
}
DEFINE_PRIM(_VOID,__collector_collect_fully,_NO_ARG);

HL_PRIM void HL_NAME(__collector_trim)( void ) {
	hl_gc_trim();
}
DEFINE_PRIM(_VOID,__collector_trim,_NO_ARG);

HL_PRIM bool HL_NAME(__collector_compact_freeing)( int64 copy_limit, int64 least_freed, double least_fraction ) {
	hx_clear_dead_stack();
	return hl_gc_compact((double)copy_limit, (double)least_freed, least_fraction);
}
DEFINE_PRIM(_BOOL,__collector_compact_freeing,_I64 _I64 _F64);

HL_PRIM bool HL_NAME(__collector_compact)( int64 copy_limit ) {
	hx_clear_dead_stack();
	return hl_gc_compact((double)copy_limit, 0, 0);
}
DEFINE_PRIM(_BOOL,__collector_compact,_I64);

HL_PRIM int64 HL_NAME(__collector_allocated_bytes)( void ) {
	return count(ALLOCATED_BYTES);
}
DEFINE_PRIM(_I64,__collector_allocated_bytes,_NO_ARG);

HL_PRIM int64 HL_NAME(__collector_allocations)( void ) {
	return count(ALLOCATIONS);
}
DEFINE_PRIM(_I64,__collector_allocations,_NO_ARG);

HL_PRIM int64 HL_NAME(__collector_heap_bytes)( void ) {
	return count(HEAP_BYTES);
}
DEFINE_PRIM(_I64,__collector_heap_bytes,_NO_ARG);

HL_PRIM int64 HL_NAME(__collector_collections)( void ) {
	return count(COLLECTIONS);
}
DEFINE_PRIM(_I64,__collector_collections,_NO_ARG);

HL_PRIM int64 HL_NAME(__collector_allocated_bytes_since_collection)( void ) {
	return (int64)hl_gc_allocated_since_collection();
}
DEFINE_PRIM(_I64,__collector_allocated_bytes_since_collection,_NO_ARG);

HL_PRIM int64 HL_NAME(__collector_trigger_bytes)( void ) {
	return (int64)hl_gc_trigger_bytes();
}
DEFINE_PRIM(_I64,__collector_trigger_bytes,_NO_ARG);

HL_PRIM int64 HL_NAME(__collector_minimum_trigger_bytes)( void ) {
	return (int64)hl_gc_get_min_trigger();
}
DEFINE_PRIM(_I64,__collector_minimum_trigger_bytes,_NO_ARG);

HL_PRIM void HL_NAME(__collector_set_minimum_trigger_bytes)( int64 bytes ) {
	hl_gc_set_min_trigger((double)bytes);
}
DEFINE_PRIM(_VOID,__collector_set_minimum_trigger_bytes,_I64);

HL_PRIM int64 HL_NAME(__collector_heap_target_bytes)( void ) {
	return (int64)hl_gc_get_heap_target();
}
DEFINE_PRIM(_I64,__collector_heap_target_bytes,_NO_ARG);

HL_PRIM void HL_NAME(__collector_set_heap_target_bytes)( int64 bytes ) {
	hl_gc_set_heap_target((double)bytes);
}
DEFINE_PRIM(_VOID,__collector_set_heap_target_bytes,_I64);

HL_PRIM double HL_NAME(__collector_marking_seconds)( void ) {
	return micros_to_seconds(hl_gc_mark_micros());
}
DEFINE_PRIM(_F64,__collector_marking_seconds,_NO_ARG);

HL_PRIM double HL_NAME(__collector_last_pause_seconds)( void ) {
	return micros_to_seconds(hl_gc_last_pause_micros());
}
DEFINE_PRIM(_F64,__collector_last_pause_seconds,_NO_ARG);

HL_PRIM double HL_NAME(__collector_longest_pause_seconds)( void ) {
	return micros_to_seconds(hl_gc_max_pause_micros());
}
DEFINE_PRIM(_F64,__collector_longest_pause_seconds,_NO_ARG);

