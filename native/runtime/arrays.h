/* What the array natives (arrays.c) offer the iterators, reflection and maps. */
#ifndef HX_ARRAYS_H
#define HX_ARRAYS_H
#include "runtime.h"

/* The element at `index` of an array of any element type, boxed. */
HX_INTERNAL vdynamic *hx_any_read( varray *array, int index );

/* Element `index` of a sized integer's array, extended as its type says, or false for any other array. */
HX_INTERNAL bool hx_sized_element( varray *array, int index, int64 *value );

/* `dynamicValues` as an array of `valueType` elements. */
HX_INTERNAL varray *hx_typed_values( varray *dynamicValues, hl_type *valueType );
#endif
