/* A package's natives that take HashLink values, as a .hdll. The one store of a collector pointer into a block that may be old
 * goes through the barrier, so the library declares it and young collections stay on; built with CELLS_UNDECLARED, it does not
 * say so and they stay off (tests/integration/test-gc-young-natives.sh). */
#define HL_NAME(n) cells_##n
#include <hl.h>

#ifndef CELLS_UNDECLARED
HL_GC_BARRIER_STORES
#endif

HL_PRIM void HL_NAME(put)( varray *cells, int index, vdynamic *value ) {
	if( index < 0 || index >= cells->size ) hl_error("Cell index out of bounds");
	hl_gc_store_ref(hl_aptr(cells,vdynamic *) + index,value,&hlt_dyn);
}
DEFINE_PRIM(_VOID,put,_ARR _I32 _DYN);
