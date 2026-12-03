#include "runtime.h"

/* The collector as std.memory.Collector reads it: counts and bytes as 64-bit integers, times and budgets in seconds, and
   no limit as infinity. HashLink's own natives, which hl.Gc binds, keep its doubles, microseconds and -1. */

extern double hl_gc_allocated_since_collection( void );
extern double hl_gc_get_min_trigger( void );
extern void hl_gc_set_min_trigger( double bytes );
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

/* A budget in seconds, as HashLink's natives take it: microseconds, and -1 for no limit. */
static double budget_micros( double seconds ) {
	return isinf(seconds) && seconds > 0 ? -1.0 : seconds * 1e6;
}

/* Collecting is the runtime's on every target, so a Wasm build defines the same natives (WasmLinearRuntime). */
HL_PRIM void HL_NAME(__collector_collect)( void ) {
	hl_gc_collect();
}
DEFINE_PRIM(_VOID,__collector_collect,_NO_ARG);

HL_PRIM void HL_NAME(__collector_collect_fully)( void ) {
	hl_gc_major();
}
DEFINE_PRIM(_VOID,__collector_collect_fully,_NO_ARG);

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

HL_PRIM bool HL_NAME(__collector_collect_incrementally)( double budget_seconds ) {
	if( !(budget_seconds > 0) || budget_seconds > 0.1 )
		hl_error("Collector.collectIncrementally: the budget must be more than 0 and at most 0.1 seconds");
	return hl_gc_step(budget_micros(budget_seconds));
}
DEFINE_PRIM(_BOOL,__collector_collect_incrementally,_F64);

HL_PRIM void HL_NAME(__collector_begin_frame)( double budget_seconds ) {
	if( !hl_gc_frame_begin(budget_micros(budget_seconds)) )
		hl_error("Collector.beginFrame: the budget must be infinite, or at least 0 and at most 0.1 seconds");
}
DEFINE_PRIM(_VOID,__collector_begin_frame,_F64);

HL_PRIM double HL_NAME(__collector_frame_seconds_left)( void ) {
	double micros = hl_gc_frame_remaining();
	return micros < 0 ? INFINITY : micros_to_seconds(micros);
}
DEFINE_PRIM(_F64,__collector_frame_seconds_left,_NO_ARG);
