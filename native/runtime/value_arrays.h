/* The inline value arrays' natives that the generic array natives call (value_arrays.c): a dynamic array view keeps the
   representation it backs when an operation changes its structure. */
#ifndef REALTIME_VALUE_ARRAYS_H
#define REALTIME_VALUE_ARRAYS_H
#include "runtime.h"
HL_PRIM bool HL_NAME(__value_array_is)(varray *array);
HL_PRIM void HL_NAME(__value_array_remove_at)(varray *array, int index);
HL_PRIM bool HL_NAME(__value_array_compatible)(varray *left, varray *right);
HL_PRIM varray *HL_NAME(__value_array_copy)(varray *array);
HL_PRIM varray *HL_NAME(__value_array_concat)(varray *left, varray *right);
HL_PRIM varray *HL_NAME(__value_array_slice)(varray *array, int start, int end);
HL_PRIM varray *HL_NAME(__value_array_splice)(varray *array, int position, int length);
HL_PRIM void HL_NAME(__value_array_reverse)(varray *array);
HL_PRIM void HL_NAME(__value_array_resize)(varray *array, int length);
HL_PRIM vdynamic *HL_NAME(__value_array_dynamic_read)(varray *array, int index);
HL_PRIM bool HL_NAME(__value_array_dynamic_accepts)(varray *array, vdynamic *value);
HL_PRIM void HL_NAME(__value_array_dynamic_write)(varray *array, int index, vdynamic *value);
HL_PRIM void HL_NAME(__value_array_dynamic_store)(varray *array, int index, vdynamic *value);
HL_PRIM void HL_NAME(__value_array_dynamic_append)(varray *array, vdynamic *value);
HL_PRIM void HL_NAME(__value_array_dynamic_insert)(varray *array, int position, vdynamic *value);
HL_PRIM int HL_NAME(__value_array_insert_empty)(varray *array, int position);
#endif
