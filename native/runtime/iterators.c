#define HL_GC_WRITE_FAMILY "runtime/iterators"
#include "runtime.h"
#include "value_arrays.h"
#include "arrays.h"

typedef struct hx_iterator {
	varray *values;
	int position;
} hx_iterator;

extern vdynamic *hl_make_dyn(void *data, hl_type *type);

// MEM_KIND_RAW blocks are scanned by the collector, so the iterator keeps its array alive without a GC root or
// a finalizer. Rooting every iterator serialized on the collector's global lock and made iterating cost far more
// than the loop it drives.
HL_PRIM hx_iterator *HL_NAME(__iterator_new)(vdynamic *value) {
	if (value == NULL || value->t->kind != HARRAY)
		hl_error("Iterator source must be an Array");
	hx_iterator *iterator = (hx_iterator *)hl_gc_alloc_raw(sizeof(hx_iterator));
	hl_gc_store_ref(&iterator->values,value,&hlt_array);
	iterator->position = 0;
	return iterator;
}
DEFINE_PRIM(_ABSTRACT(hx_iterator),__iterator_new,_DYN);

HL_PRIM bool HL_NAME(__iterator_has_next)(hx_iterator *iterator) {
	return iterator != NULL && iterator->values != NULL && iterator->position < iterator->values->size;
}
DEFINE_PRIM(_BOOL,__iterator_has_next,_ABSTRACT(hx_iterator));

HL_PRIM hx_iterator *HL_NAME(__value_iterator_new)(varray *array) {
	if (!HL_NAME(__value_array_is)(array)) hl_error("Expected an inline value array");
	return HL_NAME(__iterator_new)((vdynamic *)array);
}
DEFINE_PRIM(_ABSTRACT(hx_iterator),__value_iterator_new,_ARR);

HL_PRIM varray *HL_NAME(__value_iterator_array)(hx_iterator *iterator) {
	if (iterator == NULL || iterator->values == NULL) hl_error("Invalid iterator");
	return iterator->values;
}
DEFINE_PRIM(_ARR,__value_iterator_array,_ABSTRACT(hx_iterator));

HL_PRIM int HL_NAME(__value_iterator_advance)(hx_iterator *iterator) {
	if (!HL_NAME(__iterator_has_next)(iterator)) hl_error("Iterator has no next value");
	return iterator->position++;
}
DEFINE_PRIM(_I32,__value_iterator_advance,_ABSTRACT(hx_iterator));

HL_PRIM vdynamic *HL_NAME(__iterator_next)(hx_iterator *iterator) {
	if (!HL_NAME(__iterator_has_next)(iterator))
		hl_error("Iterator has no next value");
	return hx_any_read(iterator->values, iterator->position++);
}
DEFINE_PRIM(_DYN,__iterator_next,_ABSTRACT(hx_iterator));

// Typed variants for the Float and Int element reads the compiler selects: reading the element in place avoids
// boxing it into a Dynamic and casting it back on every step. Arrays of another scalar width are converted with
// HashLink's own cast, which also needs no allocation.
HL_PRIM double HL_NAME(__iterator_next_f64)(hx_iterator *iterator) {
	if (!HL_NAME(__iterator_has_next)(iterator))
		hl_error("Iterator has no next value");
	if (HL_NAME(__value_array_is)(iterator->values)) {
		vdynamic *value = hx_any_read(iterator->values, iterator->position++);
		return hl_dyn_castd(&value, &hlt_dyn);
	}
	hl_type *type = iterator->values->at;
	if (type->kind == HF64)
		return hl_aptr(iterator->values, double)[iterator->position++];
	void *source = hl_aptr(iterator->values, vbyte) + (size_t)iterator->position++ * (size_t)hl_type_size(type);
	return hl_dyn_castd(source, type);
}
DEFINE_PRIM(_F64,__iterator_next_f64,_ABSTRACT(hx_iterator));

HL_PRIM int HL_NAME(__iterator_next_i32)(hx_iterator *iterator) {
	if (!HL_NAME(__iterator_has_next)(iterator))
		hl_error("Iterator has no next value");
	if (HL_NAME(__value_array_is)(iterator->values)) {
		vdynamic *value = hx_any_read(iterator->values, iterator->position++);
		return hl_dyn_casti(&value, &hlt_dyn, &hlt_i32);
	}
	hl_type *type = iterator->values->at;
	if (type->kind == HI32)
		return hl_aptr(iterator->values, int)[iterator->position++];
	int64 sized;
	if (hx_sized_element(iterator->values, iterator->position, &sized)) {
		iterator->position++;
		return (int)sized;
	}
	void *source = hl_aptr(iterator->values, vbyte) + (size_t)iterator->position++ * (size_t)hl_type_size(type);
	return hl_dyn_casti(source, type, &hlt_i32);
}
DEFINE_PRIM(_I32,__iterator_next_i32,_ABSTRACT(hx_iterator));
