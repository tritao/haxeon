/* Separate HDLL: the marker must work without LIBHL_EXPORTS. */
#define HL_NAME(n) test_##n
#include <hl.h>

// it stores no collector pointer into a collector block, so none can miss the write barrier
HL_GC_BARRIER_STORES

HL_PRIM void HL_NAME(flagged_throw)(void) { hl_error("flagged"); }
HL_PRIM void HL_NAME(unflagged_throw)(void) { hl_error("unflagged"); }
HL_PRIM double HL_NAME(ordinary_call)(double value) { return value + 0.5; }
DEFINE_PRIM_NORETURN(_VOID,flagged_throw,_NO_ARG);
DEFINE_PRIM(_VOID,unflagged_throw,_NO_ARG);
DEFINE_PRIM(_F64,ordinary_call,_F64);

// Argument shuffling on a terminating edge must preserve both register banks.
static bool received_rotation;
HL_PRIM void HL_NAME(flagged_rotate)(int x, int y, int z, double a, double b) {
	received_rotation = x == 2 && y == 3 && z == 1 && a == 0.75 && b == 0.25;
	hl_error("rotated");
}
HL_PRIM bool HL_NAME(rotation_ok)(void) { return received_rotation; }
DEFINE_PRIM_NORETURN(_VOID,flagged_rotate,_I32 _I32 _I32 _F64 _F64);
DEFINE_PRIM(_BOOL,rotation_ok,_NO_ARG);
