/* What the array natives (arrays.c) offer the iterators, reflection and maps. */
#ifndef REALTIME_ARRAYS_H
#define REALTIME_ARRAYS_H
#include "runtime.h"

/* The element at `index` of an array of any element type, boxed. */
REALTIME_INTERNAL vdynamic *realtime_any_read( varray *array, int index );

/* `dynamicValues` as an array of `valueType` elements. */
REALTIME_INTERNAL varray *realtime_typed_values( varray *dynamicValues, hl_type *valueType );
#endif
