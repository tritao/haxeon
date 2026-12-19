#include "runtime.h"

/* Lock-free atomic integer and boolean cells for std.thread.AtomicInt and std.thread.AtomicBool.
   Each cell is a plain GC-allocated noptr block so the collector reclaims it automatically without a finalizer. */

#if defined(_MSC_VER) && !defined(__clang__)
typedef struct {
	volatile LONG value;
} hx_atomic_int;

typedef struct {
	volatile LONG value;
} hx_atomic_bool;
#else
typedef struct {
	_Atomic int value;
} hx_atomic_int;

typedef struct {
	_Atomic int value;
} hx_atomic_bool;
#endif

HL_PRIM hx_atomic_int *HL_NAME(__atomic_int_create)( int initial ) {
	hx_atomic_int *cell = (hx_atomic_int *)hl_gc_alloc_noptr(sizeof(hx_atomic_int));
#if defined(_MSC_VER) && !defined(__clang__)
	cell->value = (LONG)initial;
#else
	atomic_init(&cell->value, initial);
#endif
	return cell;
}
DEFINE_PRIM(_ABSTRACT(hx_atomic_int), __atomic_int_create, _I32);

HL_PRIM int HL_NAME(__atomic_int_load)( hx_atomic_int *cell ) {
	if( cell == NULL ) hl_error("Null atomic int");
#if defined(_MSC_VER) && !defined(__clang__)
	return (int)InterlockedCompareExchange(&cell->value, 0, 0);
#else
	return atomic_load_explicit(&cell->value, memory_order_seq_cst);
#endif
}
DEFINE_PRIM(_I32, __atomic_int_load, _ABSTRACT(hx_atomic_int));

HL_PRIM void HL_NAME(__atomic_int_store)( hx_atomic_int *cell, int value ) {
	if( cell == NULL ) hl_error("Null atomic int");
#if defined(_MSC_VER) && !defined(__clang__)
	InterlockedExchange(&cell->value, (LONG)value);
#else
	atomic_store_explicit(&cell->value, value, memory_order_seq_cst);
#endif
}
DEFINE_PRIM(_VOID, __atomic_int_store, _ABSTRACT(hx_atomic_int) _I32);

HL_PRIM int HL_NAME(__atomic_int_exchange)( hx_atomic_int *cell, int value ) {
	if( cell == NULL ) hl_error("Null atomic int");
#if defined(_MSC_VER) && !defined(__clang__)
	return (int)InterlockedExchange(&cell->value, (LONG)value);
#else
	return atomic_exchange_explicit(&cell->value, value, memory_order_seq_cst);
#endif
}
DEFINE_PRIM(_I32, __atomic_int_exchange, _ABSTRACT(hx_atomic_int) _I32);

HL_PRIM int HL_NAME(__atomic_int_fetch_add)( hx_atomic_int *cell, int delta ) {
	if( cell == NULL ) hl_error("Null atomic int");
#if defined(_MSC_VER) && !defined(__clang__)
	return (int)InterlockedExchangeAdd(&cell->value, (LONG)delta);
#else
	return atomic_fetch_add_explicit(&cell->value, delta, memory_order_seq_cst);
#endif
}
DEFINE_PRIM(_I32, __atomic_int_fetch_add, _ABSTRACT(hx_atomic_int) _I32);

HL_PRIM bool HL_NAME(__atomic_int_compare_exchange)( hx_atomic_int *cell, int expected, int desired ) {
	if( cell == NULL ) hl_error("Null atomic int");
#if defined(_MSC_VER) && !defined(__clang__)
	return InterlockedCompareExchange(&cell->value, (LONG)desired, (LONG)expected) == (LONG)expected;
#else
	int current = expected;
	return atomic_compare_exchange_strong_explicit(&cell->value, &current, desired, memory_order_seq_cst, memory_order_seq_cst);
#endif
}
DEFINE_PRIM(_BOOL, __atomic_int_compare_exchange, _ABSTRACT(hx_atomic_int) _I32 _I32);

HL_PRIM hx_atomic_bool *HL_NAME(__atomic_bool_create)( bool initial ) {
	hx_atomic_bool *cell = (hx_atomic_bool *)hl_gc_alloc_noptr(sizeof(hx_atomic_bool));
	int normalized = initial ? 1 : 0;
#if defined(_MSC_VER) && !defined(__clang__)
	cell->value = (LONG)normalized;
#else
	atomic_init(&cell->value, normalized);
#endif
	return cell;
}
DEFINE_PRIM(_ABSTRACT(hx_atomic_bool), __atomic_bool_create, _BOOL);

HL_PRIM bool HL_NAME(__atomic_bool_load)( hx_atomic_bool *cell ) {
	if( cell == NULL ) hl_error("Null atomic bool");
#if defined(_MSC_VER) && !defined(__clang__)
	return InterlockedCompareExchange(&cell->value, 0, 0) != 0;
#else
	return atomic_load_explicit(&cell->value, memory_order_seq_cst) != 0;
#endif
}
DEFINE_PRIM(_BOOL, __atomic_bool_load, _ABSTRACT(hx_atomic_bool));

HL_PRIM void HL_NAME(__atomic_bool_store)( hx_atomic_bool *cell, bool value ) {
	if( cell == NULL ) hl_error("Null atomic bool");
	int normalized = value ? 1 : 0;
#if defined(_MSC_VER) && !defined(__clang__)
	InterlockedExchange(&cell->value, (LONG)normalized);
#else
	atomic_store_explicit(&cell->value, normalized, memory_order_seq_cst);
#endif
}
DEFINE_PRIM(_VOID, __atomic_bool_store, _ABSTRACT(hx_atomic_bool) _BOOL);

HL_PRIM bool HL_NAME(__atomic_bool_exchange)( hx_atomic_bool *cell, bool value ) {
	if( cell == NULL ) hl_error("Null atomic bool");
	int normalized = value ? 1 : 0;
#if defined(_MSC_VER) && !defined(__clang__)
	return InterlockedExchange(&cell->value, (LONG)normalized) != 0;
#else
	return atomic_exchange_explicit(&cell->value, normalized, memory_order_seq_cst) != 0;
#endif
}
DEFINE_PRIM(_BOOL, __atomic_bool_exchange, _ABSTRACT(hx_atomic_bool) _BOOL);

HL_PRIM bool HL_NAME(__atomic_bool_compare_exchange)( hx_atomic_bool *cell, bool expected, bool desired ) {
	if( cell == NULL ) hl_error("Null atomic bool");
	int expected_val = expected ? 1 : 0;
	int desired_val = desired ? 1 : 0;
#if defined(_MSC_VER) && !defined(__clang__)
	return InterlockedCompareExchange(&cell->value, (LONG)desired_val, (LONG)expected_val) == (LONG)expected_val;
#else
	return atomic_compare_exchange_strong_explicit(&cell->value, &expected_val, desired_val, memory_order_seq_cst, memory_order_seq_cst);
#endif
}
DEFINE_PRIM(_BOOL, __atomic_bool_compare_exchange, _ABSTRACT(hx_atomic_bool) _BOOL _BOOL);
