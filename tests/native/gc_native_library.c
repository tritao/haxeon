/* A native library for the rule on libraries whose stores may skip the write barrier (tests/integration/test-gc-young.sh):
 * built as gc_library_marked.hdll, which declares with HL_GC_BARRIER_STORES that its stores go through the barrier, and as
 * gc_library_plain.hdll, which does not. It stores no collector pointer either way. */
#define HL_NAME(n) gc_library_##n
#include <hl.h>

#ifdef GC_LIBRARY_MARKED
HL_GC_BARRIER_STORES
#endif

HL_PRIM int HL_NAME(next)(int value) { return value + 1; }
DEFINE_PRIM(_I32,next,_I32);
