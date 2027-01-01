/* Test-only natives of tests/runtime/ArrayMain.hx, ArrayBoundsMain.hx and CollectionMain.hx, built as
 * runtime_array_interop.hdll. They cover a native that returns an Array<Int> (_ARR) and natives that work on the fields of a
 * compiled program's object: its layout through hl_get_obj_rt, a collector reference stored with hl_gc_store_ref and a thrown
 * bounds error. */
#define HL_NAME(n) runtime_array_interop_##n
#include <hl.h>

HL_GC_BARRIER_STORES

/* The object is CollectionMain's IntArray: `storage` (bytes) then `length` (Int). */
static vbyte **array_int_storage(vobj *object) {
	hl_runtime_obj *runtime = hl_get_obj_rt(object->t);
	return (vbyte **)((char *)object + runtime->fields_indexes[0]);
}

static int *array_int_length_field(vobj *object) {
	hl_runtime_obj *runtime = hl_get_obj_rt(object->t);
	return (int *)((char *)object + runtime->fields_indexes[1]);
}

HL_PRIM varray *HL_NAME(array_int_alloc)( int length ) {
	return hl_alloc_array(&hlt_i32, length);
}
DEFINE_PRIM(_ARR,array_int_alloc,_I32);

HL_PRIM void HL_NAME(array_int_init)( vobj *object ) {
	hl_gc_store_ref(array_int_storage(object),hl_alloc_bytes(0),&hlt_bytes);
	*array_int_length_field(object) = 0;
}
DEFINE_PRIM(_VOID,array_int_init,_OBJ(_BYTES _I32));

HL_PRIM void HL_NAME(array_int_push)( vobj *object, int value ) {
	int length = *array_int_length_field(object);
	vbyte *old_storage = *array_int_storage(object);
	vbyte *new_storage = hl_alloc_bytes((length + 1) * (int)sizeof(int));
	if (length > 0)
		hl_gc_copy_values(new_storage, old_storage, length * sizeof(int),&hlt_i32);
	((int *)new_storage)[length] = value;
	hl_gc_store_ref(array_int_storage(object),new_storage,&hlt_bytes);
	*array_int_length_field(object) = length + 1;
}
DEFINE_PRIM(_VOID,array_int_push,_OBJ(_BYTES _I32) _I32);

HL_PRIM int HL_NAME(array_int_get)( vobj *object, int index ) {
	int length = *array_int_length_field(object);
	if (index < 0 || index >= length)
		hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "IntArray index out of bounds");
	return ((int *)*array_int_storage(object))[index];
}
DEFINE_PRIM(_I32,array_int_get,_OBJ(_BYTES _I32) _I32);

HL_PRIM int HL_NAME(array_int_length)( vobj *object ) {
	return *array_int_length_field(object);
}
DEFINE_PRIM(_I32,array_int_length,_OBJ(_BYTES _I32));
