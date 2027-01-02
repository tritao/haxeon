#define HL_GC_WRITE_FAMILY "runtime/value_arrays"
#include "runtime.h"
#include "value_arrays.h"

/* Inline struct arrays keep a scalar lane separate from the references traced by the collector. */
#include <limits.h>
#include <stddef.h>

/* HARRAY has the same runtime type identity as an ordinary HashLink array, but this distinct type word lets dynamic
 * array operations recognize the extended header without reading past an ordinary varray. */
static vdynamic *hx_value_array_access(varray *array, int index);
static hl_array_access hx_value_array_accessors = { hx_value_array_access };
static hl_type hx_value_array_type = { .kind = HARRAY, .array_access = &hx_value_array_accessors };
/* A pre-existing Array<Dynamic> header cannot grow; its data field roots this same lane descriptor instead. */
static hl_type hx_value_array_forward_type = { .kind = HARRAY, .array_access = &hx_value_array_accessors };

typedef struct {
	varray array;
	vbyte *references;     /* Exact GC allocation base, or null when there are no reference fields. */
	vbyte *pending_scalar; /* Keep new lanes rooted until a growth operation commits. */
	vbyte *pending_references;
	/* Shared, type-specific accessors are used only when an element escapes through Dynamic. */
	vclosure *dynamic_read;
	vclosure *dynamic_write;
	vclosure *dynamic_accepts;
	varray *forward_header;
	int scalar_stride_bits;
	int reference_stride;
	int word_bits;
	bool has_validity;
	/* Presence bits of the elements of an array with validity: a lane of its own, so that a bit is at a fixed place
	 * whatever the capacity (VALUE_ARRAY_ACCESS.md); null until the first growth, and for arrays without validity. */
	vbyte *validity;
	vbyte *pending_validity;
	/* For arrays with validity: every element below `present` was written, so compiled code proves an index in range and its
	 * element written with one comparison. It is the size whenever no element is unwritten (`written`, the number of bits set),
	 * else a lower bound of the first unwritten one; the bits stay the truth (hx_value_array_set_valid). */
	int present;
	int written;
	/* A Bytes views the scalar lane (__value_array_bytes): growth leaves it to the collector rather than freeing it. */
	bool scalar_lent;
} hx_value_array;

/* HlLower inlines the reads and scalar writes of elements (VALUE_ARRAY_ACCESS.md): it resolves a header to its value
 * array once, by comparing the header's type with these two (a forwarding header's data is the value array), then reads
 * the size, the scalar lane and the stride at these offsets. */
_Static_assert(sizeof(void*) != 8 || offsetof(hx_value_array, scalar_stride_bits) == 88,
	"HlLower reads the scalar stride at this offset");
_Static_assert(sizeof(void*) != 8 || (offsetof(varray, size) == 16 && offsetof(varray, data) == 24),
	"HlLower reads an array's size and data at these offsets");
_Static_assert(sizeof(void*) != 8 || offsetof(hx_value_array, validity) == 104,
	"HlLower reads the validity lane at this offset");
_Static_assert(sizeof(void*) != 8 || offsetof(hx_value_array, present) == 120,
	"HlLower reads the length of the written prefix at this offset");
_Static_assert(sizeof(void*) != 8 || (offsetof(hx_value_array, references) == 32 && offsetof(hx_value_array, reference_stride) == 92),
	"HlLower reads the reference lane and its stride at these offsets");

HL_PRIM hl_type *HL_NAME(__value_array_header_type)() {
	return &hx_value_array_type;
}
DEFINE_PRIM(_TYPE,__value_array_header_type,_NO_ARG);

HL_PRIM hl_type *HL_NAME(__value_array_forward_type)() {
	return &hx_value_array_forward_type;
}
DEFINE_PRIM(_TYPE,__value_array_forward_type,_NO_ARG);

static hx_value_array *hx_value_array_require(varray *array) {
	if( array != NULL && array->t == &hx_value_array_forward_type )
		return (hx_value_array*)array->data;
	if( array == NULL || array->t != &hx_value_array_type )
		hl_error("Expected an inline value array");
	return (hx_value_array*)array;
}

static void hx_value_array_sync(hx_value_array *array) {
	if( array->forward_header != NULL ) {
		array->forward_header->size = array->array.size;
		array->forward_header->capacity = array->array.capacity;
	}
}

static uint64_t hx_value_array_payload_words(hx_value_array *array, int capacity) {
	uint64_t bits = (uint64_t)(unsigned int)capacity * (unsigned int)array->scalar_stride_bits;
	return (bits + (unsigned int)array->word_bits - 1) / (unsigned int)array->word_bits;
}

static int hx_value_array_scalar_bytes(hx_value_array *array, int capacity) {
	uint64_t words = hx_value_array_payload_words(array, capacity);
	uint64_t bytes = words * ((unsigned int)array->word_bits / 8);
	if( bytes > INT_MAX - HL_WSIZE ) hl_error_kind(HL_ERROR_INVALID_LENGTH, "Value array scalar lane is too large");
	return (int)bytes;
}

static int hx_value_array_reference_bytes(hx_value_array *array, int capacity) {
	uint64_t slots = (uint64_t)(unsigned int)capacity * (unsigned int)array->reference_stride;
	if( slots > (INT_MAX - HL_WSIZE) / sizeof(void*) ) hl_error_kind(HL_ERROR_INVALID_LENGTH, "Value array reference lane is too large");
	return (int)(slots * sizeof(void*));
}

static vbyte *hx_value_array_alloc_lane(hx_value_array *array, int bytes, bool references) {
	vbyte *lane = (vbyte*)hl_gc_alloc_gen_owner(&hlt_array_storage, HL_WSIZE + bytes,
		(references ? MEM_KIND_DYNAMIC : MEM_KIND_NOPTR) | MEM_ZERO, array->array.at->gc_owner);
	*(hl_type**)lane = &hlt_array_storage;
	return lane;
}

/* One bit per element, after the lane's type word. */
static int hx_value_array_validity_bytes(int capacity) {
	return (int)(((uint64_t)(unsigned int)capacity + 7) / 8);
}

static bool hx_value_array_valid_at(hx_value_array *array, int index) {
	if( !array->has_validity ) return true;
	vbyte *bits = array->validity + HL_WSIZE;
	return (bits[index >> 3] & (1u << (index & 7))) != 0;
}

static void hx_value_array_set_valid(hx_value_array *array, int index, bool value) {
	if( !array->has_validity ) return;
	vbyte *bits = array->validity + HL_WSIZE;
	unsigned int mask = 1u << (index & 7);
	bool was = (bits[index >> 3] & mask) != 0;
	if( value ) {
		if( !was ) {
			bits[index >> 3] |= mask;
			array->written++;
		}
		if( array->written == array->array.size ) array->present = array->array.size;
		else if( index == array->present ) array->present++;
	} else {
		if( was ) {
			bits[index >> 3] &= ~mask;
			array->written--;
		}
		if( index < array->present ) array->present = index;
	}
}

static void hx_value_array_check_index(hx_value_array *array, int index) {
	if( index < 0 || index >= array->array.size ) hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "Array index out of bounds");
}

static void hx_value_array_check_read(hx_value_array *array, int index) {
	hx_value_array_check_index(array, index);
	if( !hx_value_array_valid_at(array, index) ) hl_error_kind(HL_ERROR_NULL_ACCESS, "Null access");
}

/* A growth allocates both lanes before changing the live header. Pending slots root the new blocks, and the trap
 * clears them if an allocation throws, so the old array and its aliases retain their prior contents. */
static int32_t hx_lane_storage_length(varray *value);
static int32_t hx_lane_storage_capacity(varray *value);
static bool hx_lane_storage_has_validity(varray *value);
static void hx_lane_storage_publish_length(varray *value, int32_t length);
static void hx_lane_storage_replace_capacity(varray *value, int32_t capacity, bool references);
static varray *hx_lane_storage_new_like(varray *value, int32_t length);
static bool hx_lane_storage_compatible(varray *left, varray *right);
static void hx_lane_storage_fail(int32_t error);
static void hx_lane_storage_clear_scalars(varray *value, int32_t first, int32_t count);
static void hx_lane_storage_clear_references(varray *value, int32_t first, int32_t count);
static void hx_lane_storage_copy_scalars(varray *target, int32_t target_index, varray *source, int32_t source_index, int32_t count);
static void hx_lane_storage_copy_references(varray *target, int32_t target_index, varray *source, int32_t source_index, int32_t count);
static void hx_lane_storage_swap_scalars(varray *value, int32_t left, int32_t right);
static void hx_lane_storage_swap_references(varray *value, int32_t left, int32_t right);
static bool hx_lane_storage_read_validity(varray *value, int32_t index);
static void hx_lane_storage_write_validity(varray *value, int32_t index, bool valid);
#include "value_lane_policy.h"

/* Allocate/copy/publish the physical lanes as one exception-safe storage transaction. */
static void hx_lane_storage_replace_capacity(varray *value, int32_t next, bool references_required) {
	hx_value_array *array = hx_value_array_require(value);
	if( next == array->array.capacity ) return; /* Native reference lanes are allocated eagerly. */
	int scalar_bytes = hx_value_array_scalar_bytes(array, next);
	int reference_bytes = hx_value_array_reference_bytes(array, next);
	int size = array->array.size;
	vbyte *old_scalar = array->array.data, *old_references = array->references, *old_validity = array->validity;
	hl_trap_ctx trap;
	hx_stack_zero(&trap, sizeof(trap)); // setjmp writes only part of it, and the lanes are allocated under it
	vdynamic *error = NULL;
	hl_trap(trap, error, failed);
	vbyte *scalar = hx_value_array_alloc_lane(array, scalar_bytes, false);
	hl_gc_store_ref(&array->pending_scalar, scalar, &hlt_bytes);
	vbyte *references = NULL;
	if( reference_bytes != 0 ) {
		references = hx_value_array_alloc_lane(array, reference_bytes, true);
		hl_gc_store_ref(&array->pending_references, references, &hlt_bytes);
	}
	vbyte *validity = NULL;
	if( array->has_validity ) {
		validity = hx_value_array_alloc_lane(array, hx_value_array_validity_bytes(next), false);
		hl_gc_store_ref(&array->pending_validity, validity, &hlt_bytes);
	}
	if( size != 0 ) {
		size_t payload = (size_t)size * (array->scalar_stride_bits / 8);
		if( payload != 0 ) memcpy(scalar + HL_WSIZE, old_scalar + HL_WSIZE, payload);
		if( array->has_validity )
			memcpy(validity + HL_WSIZE, old_validity + HL_WSIZE, ((size_t)size + 7) / 8);
		if( array->reference_stride != 0 )
			hl_gc_copy_values(references + HL_WSIZE, old_references + HL_WSIZE,
				(size_t)size * array->reference_stride * sizeof(void*), &hlt_dyn);
	}
	hl_gc_store_ref(&array->array.data, scalar, &hlt_bytes);
	hl_gc_store_ref(&array->references, references, &hlt_bytes);
	hl_gc_store_ref(&array->validity, validity, &hlt_bytes);
	array->array.capacity = next;
	hx_value_array_sync(array);
	hl_gc_store_ref(&array->pending_scalar, NULL, &hlt_bytes);
	hl_gc_store_ref(&array->pending_references, NULL, &hlt_bytes);
	hl_gc_store_ref(&array->pending_validity, NULL, &hlt_bytes);
	hl_endtrap(trap);
	/* Nothing but the header referred to the old lanes, as in hl_array_reserve: return them now, so an array that grows does not
	 * leave its earlier lanes for the next collection. A Bytes may still view the scalar lane, which it then keeps alive. */
	if( old_scalar != NULL && !array->scalar_lent ) hl_gc_free_block(old_scalar);
	array->scalar_lent = false;
	if( old_references != NULL ) hl_gc_free_block(old_references);
	if( old_validity != NULL ) hl_gc_free_block(old_validity);
	return;
failed:
	hl_endtrap(trap);
	hl_gc_store_ref(&array->pending_scalar, NULL, &hlt_bytes);
	hl_gc_store_ref(&array->pending_references, NULL, &hlt_bytes);
	hl_gc_store_ref(&array->pending_validity, NULL, &hlt_bytes);
	hl_rethrow(error);
}

HL_PRIM varray *HL_NAME(__value_array_alloc)(int length, hl_type *element, int scalar_stride_bits, int reference_stride,
	int word_bits, bool has_validity) {
	if( length < 0 || element == NULL || (element->kind != HSTRUCT && element->kind != HENUM
		&& element->kind != HI32 && element->kind != HI64 && element->kind != HF32 && element->kind != HF64
		&& element->kind != HBOOL) || scalar_stride_bits < 0 || (scalar_stride_bits & 7)
		|| reference_stride < 0 || (word_bits != 32 && word_bits != 64) )
		hl_error("Invalid inline value array layout");
	hx_value_array *array = (hx_value_array*)hl_gc_alloc_gen_owner(&hx_value_array_type,
		sizeof(hx_value_array), MEM_KIND_DYNAMIC | MEM_ZERO, element->gc_owner);
	array->array.t = &hx_value_array_type;
	array->array.at = element;
	array->scalar_stride_bits = scalar_stride_bits;
	array->reference_stride = reference_stride;
	array->word_bits = word_bits;
	array->has_validity = has_validity;
	/* Empty arrays keep no backing lanes until their first write. Non-empty allocations
	 * reserve with size zero so new slots and the validity bitmap start clear. */
	hx_lane_reserve(&array->array, length);
	array->array.size = length;
	return &array->array;
}
DEFINE_PRIM(_ARR,__value_array_alloc,_I32 _TYPE _I32 _I32 _I32 _BOOL);

HL_PRIM bool HL_NAME(__value_array_is)(varray *array) {
	return array != NULL && (array->t == &hx_value_array_type || array->t == &hx_value_array_forward_type);
}
DEFINE_PRIM(_BOOL,__value_array_is,_ARR);

/* A capacity hint never publishes an element. Both forms of inline array use the lane policy. */
HL_PRIM void HL_NAME(__array_reserve)(varray *array, int requested) {
	if( array == NULL || requested <= array->capacity ) return;
	if( HL_NAME(__value_array_is)(array) ) {
		hx_lane_reserve(array, requested);
		return;
	}
	/* hl_array_reserve may round up by half. Keep its backing byte count in signed range. */
	int stride = hl_type_size(array->at);
	if( stride > 0 && (int64)requested + requested / 2 <= (INT_MAX - HL_WSIZE) / stride )
		hl_array_reserve(array, requested);
}
DEFINE_PRIM(_VOID,__array_reserve,_ARR _I32);

HL_PRIM bool HL_NAME(__value_array_compatible)(varray *left, varray *right) {
	if( !HL_NAME(__value_array_is)(left) || !HL_NAME(__value_array_is)(right) ) return false;
	hx_value_array *a = hx_value_array_require(left), *b = hx_value_array_require(right);
	return hl_same_type(a->array.at, b->array.at) && a->scalar_stride_bits == b->scalar_stride_bits
		&& a->reference_stride == b->reference_stride && a->word_bits == b->word_bits && a->has_validity == b->has_validity;
}

HL_PRIM void HL_NAME(__value_array_set_bridge)(varray *value, vclosure *read, vclosure *write, vclosure *accepts) {
	hx_value_array *array = hx_value_array_require(value);
	if( read == NULL || write == NULL || accepts == NULL ) hl_error("Invalid inline value array bridge");
	hl_gc_store_ref(&array->dynamic_read, read, &hlt_dyn);
	hl_gc_store_ref(&array->dynamic_write, write, &hlt_dyn);
	hl_gc_store_ref(&array->dynamic_accepts, accepts, &hlt_dyn);
}
DEFINE_PRIM(_VOID,__value_array_set_bridge,_ARR _FUN(_DYN,_ARR _I32) _FUN(_VOID,_ARR _I32 _DYN _BOOL) _FUN(_BOOL,_DYN));

static vdynamic *hx_value_array_access(varray *array, int index) {
	return HL_NAME(__value_array_dynamic_read)(array, index);
}

HL_PRIM vdynamic *HL_NAME(__value_array_dynamic_read)(varray *value, int index) {
	hx_value_array *array = hx_value_array_require(value);
	hx_value_array_check_index(array, index);
	if( !hx_value_array_valid_at(array, index) ) return NULL;
	if( array->dynamic_read == NULL ) hl_error("Missing inline value array read bridge");
	return hl_call2(vdynamic*, array->dynamic_read, varray*, value, int, index);
}

HL_PRIM bool HL_NAME(__value_array_dynamic_accepts)(varray *value, vdynamic *input) {
	hx_value_array *array = hx_value_array_require(value);
	if( array->dynamic_accepts == NULL ) hl_error("Missing inline value array type bridge");
	return hl_call1(bool, array->dynamic_accepts, vdynamic*, input);
}

HL_PRIM void HL_NAME(__value_array_dynamic_write)(varray *value, int index, vdynamic *input) {
	hx_value_array *array = hx_value_array_require(value);
	if( array->dynamic_write == NULL ) hl_error("Missing inline value array write bridge");
	hl_call4(void, array->dynamic_write, varray*, value, int, index, vdynamic*, input, bool, false);
}

static vdynamic *hx_value_array_escape_element(varray *source, vdynamic **values, int index, hl_type *element) {
	if( hl_is_dynamic(source->at) || values[index] == NULL ) return values[index];
	/* A native Array<S> contains raw HSTRUCT pointers, which have no Dynamic header of their own. */
	vdynamic *boxed = hl_alloc_dynamic(element);
	hl_gc_store_ref(&boxed->v.ptr, values[index], element);
	return boxed;
}

/* Retype an escaped dynamic array without changing its identity or any aliases. Build and populate the new lanes
 * first, so a rejected value or an exception leaves the original header and backing values untouched. */
HL_PRIM varray *HL_NAME(__value_array_retype)(varray *value, hl_type *element, int scalar_stride_bits, int reference_stride,
	int word_bits, bool has_validity, vclosure *read, vclosure *write, vclosure *accepts) {
	if( value == NULL ) return NULL;
	if( HL_NAME(__value_array_is)(value) ) {
		hx_value_array *existing = hx_value_array_require(value);
		if( !hl_same_type(existing->array.at, element) || existing->scalar_stride_bits != scalar_stride_bits
			|| existing->reference_stride != reference_stride || existing->word_bits != word_bits
			|| existing->has_validity != has_validity ) hl_error_kind(HL_ERROR_INVALID_CAST, "Array element type mismatch");
		return value;
	}
	bool native_retype = element != NULL && (element->kind == HSTRUCT || element->kind == HENUM)
		&& hl_same_type(value->at, element);
	if( element == NULL || read == NULL || write == NULL || accepts == NULL
		|| (value->at->kind != HDYN && !native_retype) )
		hl_error_kind(HL_ERROR_INVALID_CAST, "Array element type mismatch");
	int length = value->size;
	vdynamic **values = hl_aptr(value, vdynamic*);
	for( int i = 0; i < length; i++ ) {
		vdynamic *item = hx_value_array_escape_element(value, values, i, element);
		if( !(has_validity && item == NULL) && !hl_call1(bool, accepts, vdynamic*, item) )
			hl_error_kind(HL_ERROR_INVALID_CAST, "Array element type mismatch");
	}
	varray *candidate = HL_NAME(__value_array_alloc)(length, element, scalar_stride_bits, reference_stride, word_bits, has_validity);
	HL_NAME(__value_array_set_bridge)(candidate, read, write, accepts);
	for( int i = 0; i < length; i++ ) {
		vdynamic *item = hx_value_array_escape_element(value, values, i, element);
		if( !(has_validity && item == NULL) )
			HL_NAME(__value_array_dynamic_write)(candidate, i, item);
	}
	hx_value_array *array = hx_value_array_require(candidate);
	hl_gc_store_ref(&array->forward_header, value, &hlt_dyn);
	hl_gc_store_ref(&value->data, candidate, &hlt_bytes);
	value->at = element;
	value->capacity = candidate->capacity;
	value->t = &hx_value_array_forward_type;
	return value;
}
DEFINE_PRIM(_ARR,__value_array_retype,_ARR _TYPE _I32 _I32 _I32 _BOOL _FUN(_DYN,_ARR _I32) _FUN(_VOID,_ARR _I32 _DYN _BOOL) _FUN(_BOOL,_DYN));

HL_PRIM int HL_NAME(__value_array_prepare_write)(varray *value, int index, bool inserting, bool references) {
	return hx_lane_prepare_write(value, index, inserting, references);
}
DEFINE_PRIM(_I32,__value_array_prepare_write,_ARR _I32 _BOOL _BOOL);

HL_PRIM void HL_NAME(__value_array_validate)(varray *value, int index) {
	hx_value_array_check_read(hx_value_array_require(value), index);
}
DEFINE_PRIM(_VOID,__value_array_validate,_ARR _I32);

/* A write's check: the index is inside the array, whether or not its element was written yet. */
HL_PRIM void HL_NAME(__value_array_check_index)(varray *value, int index) {
	hx_value_array_check_index(hx_value_array_require(value), index);
}
DEFINE_PRIM(_VOID,__value_array_check_index,_ARR _I32);

HL_PRIM bool HL_NAME(__value_array_is_initialized)(varray *value, int index) {
	hx_value_array *array = hx_value_array_require(value);
	hx_value_array_check_index(array, index);
	return hx_value_array_valid_at(array, index);
}
DEFINE_PRIM(_BOOL,__value_array_is_initialized,_ARR _I32);

HL_PRIM void HL_NAME(__value_array_mark)(varray *value, int index) {
	hx_value_array *array = hx_value_array_require(value);
	hx_value_array_check_index(array, index);
	hx_value_array_set_valid(array, index, true);
}
DEFINE_PRIM(_VOID,__value_array_mark,_ARR _I32);

/* Clearing a nullable element must release its references as well as its presence and payload bits. */
HL_PRIM void HL_NAME(__value_array_clear)(varray *value, int index) {
	hx_lane_clear_element(value, index);
}
DEFINE_PRIM(_VOID,__value_array_clear,_ARR _I32);

static vbyte *hx_value_array_scalar_slot(hx_value_array *array, int index, int offset, int width, bool reading) {
	if( reading ) hx_value_array_check_read(array, index); else hx_value_array_check_index(array, index);
	if( offset < 0 || (offset & 7) || (width != 8 && width != 16 && width != 32 && width != 64)
		|| offset > array->scalar_stride_bits || width > array->scalar_stride_bits - offset )
		hl_error("Invalid inline value scalar slot");
	return array->array.data + HL_WSIZE + (size_t)index * (array->scalar_stride_bits / 8) + offset / 8;
}

HL_PRIM void HL_NAME(__value_array_clear_scalar)(varray *value, int index, int offset, int width) {
	memset(hx_value_array_scalar_slot(hx_value_array_require(value), index, offset, width, false), 0, width / 8);
}
DEFINE_PRIM(_VOID,__value_array_clear_scalar,_ARR _I32 _I32 _I32);

HL_PRIM int HL_NAME(__value_array_read_i32)(varray *value, int index, int offset, int width, bool sign) {
	hx_value_array *array = hx_value_array_require(value);
	if( width > 32 ) hl_error("Invalid inline value Int slot");
	vbyte *slot = hx_value_array_scalar_slot(array, index, offset, width, true);
	uint32_t bits = 0;
	memcpy(&bits, slot, width / 8);
	if( sign && width < 32 && (bits & ((uint32_t)1 << (width - 1))) ) bits |= UINT32_MAX << width;
	int result;
	memcpy(&result, &bits, sizeof(result));
	return result;
}
DEFINE_PRIM(_I32,__value_array_read_i32,_ARR _I32 _I32 _I32 _BOOL);

HL_PRIM int64_t HL_NAME(__value_array_read_i64)(varray *value, int index, int offset, int width, bool sign) {
	hx_value_array *array = hx_value_array_require(value);
	vbyte *slot = hx_value_array_scalar_slot(array, index, offset, width, true);
	uint64_t bits = 0;
	memcpy(&bits, slot, width / 8);
	if( sign && width < 64 && (bits & ((uint64_t)1 << (width - 1))) ) bits |= UINT64_MAX << width;
	int64_t result;
	memcpy(&result, &bits, sizeof(result));
	return result;
}
DEFINE_PRIM(_I64,__value_array_read_i64,_ARR _I32 _I32 _I32 _BOOL);

HL_PRIM void HL_NAME(__value_array_write_i32)(varray *value, int index, int offset, int width, int input) {
	hx_value_array *array = hx_value_array_require(value);
	if( width > 32 ) hl_error("Invalid inline value Int slot");
	vbyte *slot = hx_value_array_scalar_slot(array, index, offset, width, false);
	memcpy(slot, &input, width / 8);
}
DEFINE_PRIM(_VOID,__value_array_write_i32,_ARR _I32 _I32 _I32 _I32);

HL_PRIM void HL_NAME(__value_array_write_i64)(varray *value, int index, int offset, int width, int64_t input) {
	hx_value_array *array = hx_value_array_require(value);
	vbyte *slot = hx_value_array_scalar_slot(array, index, offset, width, false);
	memcpy(slot, &input, width / 8);
}
DEFINE_PRIM(_VOID,__value_array_write_i64,_ARR _I32 _I32 _I32 _I64);

HL_PRIM bool HL_NAME(__value_array_read_bool)(varray *value, int index, int offset) {
	return *hx_value_array_scalar_slot(hx_value_array_require(value), index, offset, 8, true) != 0;
}
DEFINE_PRIM(_BOOL,__value_array_read_bool,_ARR _I32 _I32);

HL_PRIM void HL_NAME(__value_array_write_bool)(varray *value, int index, int offset, bool input) {
	*hx_value_array_scalar_slot(hx_value_array_require(value), index, offset, 8, false) = input ? 1 : 0;
}
DEFINE_PRIM(_VOID,__value_array_write_bool,_ARR _I32 _I32 _BOOL);

HL_PRIM vbyte *HL_NAME(__value_array_read_ptr)(varray *value, int index, int offset, int width) {
	if( width != 32 && width != 64 ) hl_error("Invalid inline value pointer slot");
	if( width > (int)(sizeof(uintptr_t) * 8) ) hl_error("Inline value pointer exceeds host width");
	uintptr_t bits = 0;
	memcpy(&bits, hx_value_array_scalar_slot(hx_value_array_require(value), index, offset, width, true), width / 8);
	return (vbyte*)bits;
}
DEFINE_PRIM(_BYTES,__value_array_read_ptr,_ARR _I32 _I32 _I32);

HL_PRIM void HL_NAME(__value_array_write_ptr)(varray *value, int index, int offset, int width, vbyte *input) {
	if( width != 32 && width != 64 ) hl_error("Invalid inline value pointer slot");
	if( width > (int)(sizeof(uintptr_t) * 8) ) hl_error("Inline value pointer exceeds host width");
	uintptr_t bits = (uintptr_t)input;
	if( width == 32 && (uint64_t)bits > UINT32_MAX ) hl_error("Inline value pointer does not fit the target width");
	memcpy(hx_value_array_scalar_slot(hx_value_array_require(value), index, offset, width, false), &bits, width / 8);
}
DEFINE_PRIM(_VOID,__value_array_write_ptr,_ARR _I32 _I32 _I32 _BYTES);

HL_PRIM hl_type *HL_NAME(__value_array_read_type)(varray *value, int index, int offset, int width) {
	return (hl_type*)HL_NAME(__value_array_read_ptr)(value, index, offset, width);
}
DEFINE_PRIM(_TYPE,__value_array_read_type,_ARR _I32 _I32 _I32);

HL_PRIM void HL_NAME(__value_array_write_type)(varray *value, int index, int offset, int width, hl_type *input) {
	HL_NAME(__value_array_write_ptr)(value, index, offset, width, (vbyte*)input);
}
DEFINE_PRIM(_VOID,__value_array_write_type,_ARR _I32 _I32 _I32 _TYPE);

HL_PRIM float HL_NAME(__value_array_read_f32)(varray *value, int index, int offset) {
	float result;
	memcpy(&result, hx_value_array_scalar_slot(hx_value_array_require(value), index, offset, 32, true), sizeof(result));
	return result;
}
DEFINE_PRIM(_F32,__value_array_read_f32,_ARR _I32 _I32);

HL_PRIM double HL_NAME(__value_array_read_f64)(varray *value, int index, int offset) {
	double result;
	memcpy(&result, hx_value_array_scalar_slot(hx_value_array_require(value), index, offset, 64, true), sizeof(result));
	return result;
}
DEFINE_PRIM(_F64,__value_array_read_f64,_ARR _I32 _I32);

HL_PRIM void HL_NAME(__value_array_write_f32)(varray *value, int index, int offset, float input) {
	memcpy(hx_value_array_scalar_slot(hx_value_array_require(value), index, offset, 32, false), &input, sizeof(input));
}
DEFINE_PRIM(_VOID,__value_array_write_f32,_ARR _I32 _I32 _F32);

HL_PRIM void HL_NAME(__value_array_write_f64)(varray *value, int index, int offset, double input) {
	memcpy(hx_value_array_scalar_slot(hx_value_array_require(value), index, offset, 64, false), &input, sizeof(input));
}
DEFINE_PRIM(_VOID,__value_array_write_f64,_ARR _I32 _I32 _F64);

HL_PRIM vdynamic *HL_NAME(__value_array_read_ref)(varray *value, int index, int field) {
	hx_value_array *array = hx_value_array_require(value);
	hx_value_array_check_read(array, index);
	if( field < 0 || field >= array->reference_stride ) hl_error("Invalid inline value reference slot");
	return ((vdynamic**)(array->references + HL_WSIZE))[(size_t)index * array->reference_stride + field];
}
DEFINE_PRIM(_ABSTRACT(value_lane_reference),__value_array_read_ref,_ARR _I32 _I32);

HL_PRIM void HL_NAME(__value_array_write_ref)(varray *value, int index, int field, vdynamic *input) {
	hx_value_array *array = hx_value_array_require(value);
	hx_value_array_check_index(array, index);
	if( field < 0 || field >= array->reference_stride ) hl_error("Invalid inline value reference slot");
	vdynamic **slot = ((vdynamic**)(array->references + HL_WSIZE)) + (size_t)index * array->reference_stride + field;
	hl_gc_store_ref(slot, input, &hlt_dyn);
}
DEFINE_PRIM(_VOID,__value_array_write_ref,_ARR _I32 _I32 _ABSTRACT(value_lane_reference));

HL_PRIM void HL_NAME(__value_array_clear_ref)(varray *value, int index, int field) {
	HL_NAME(__value_array_write_ref)(value, index, field, NULL);
}
DEFINE_PRIM(_VOID,__value_array_clear_ref,_ARR _I32 _I32);

HL_PRIM void HL_NAME(__value_array_resize)(varray *value, int length) {
	hx_lane_resize(value, length);
}
DEFINE_PRIM(_VOID,__value_array_resize,_ARR _I32);

/* Remove an element in place without allocating the array that splice returns. */
HL_PRIM void HL_NAME(__value_array_remove_at)(varray *value, int index) {
	hx_lane_remove_at(value, index);
}
DEFINE_PRIM(_VOID,__value_array_remove_at,_ARR _I32);

static hx_value_array *hx_value_array_new_like(hx_value_array *array, int length) {
	hx_value_array *result = (hx_value_array*)HL_NAME(__value_array_alloc)(length, array->array.at, array->scalar_stride_bits,
		array->reference_stride, array->word_bits, array->has_validity);
	hl_gc_store_ref(&result->dynamic_read, array->dynamic_read, &hlt_dyn);
	hl_gc_store_ref(&result->dynamic_write, array->dynamic_write, &hlt_dyn);
	hl_gc_store_ref(&result->dynamic_accepts, array->dynamic_accepts, &hlt_dyn);
	return result;
}

/* Conversion may throw or run a collection; do not expose a partially written destination element. */
HL_PRIM void HL_NAME(__value_array_dynamic_store)(varray *value, int index, vdynamic *input) {
	hx_value_array_require(value);
	if( index < 0 || index >= value->size ) hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "Array index out of bounds");
	HL_NAME(__value_array_dynamic_write)(value, index, input);
}

/* `push` through a Dynamic view: the bridge inserts the element at the end, the only way a value array lengthens. */
HL_PRIM void HL_NAME(__value_array_dynamic_append)(varray *value, vdynamic *input) {
	hx_value_array *array = hx_value_array_require(value);
	if( value->size == INT_MAX ) hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "Array index out of bounds");
	if( array->dynamic_write == NULL ) hl_error("Missing inline value array write bridge");
	hl_call4(void, array->dynamic_write, varray*, value, int, value->size, vdynamic*, input, bool, true);
}

/* The scalar lane of an array of structs without references, as a Bytes that shares it: `stride` is the struct's C size, which
 * is what lies between two elements. The Bytes keeps the lane alive, and a compaction moves its data with the lane, as any
 * view's. Growing the array moves its elements to another lane; the Bytes then still has this one. */
HL_PRIM hx_bytes *HL_NAME(__value_array_bytes)(varray *value, int stride) {
	if( value == NULL ) hl_null_access();
	if( !HL_NAME(__value_array_is)(value) ) hl_error("Only an array of structs has bytes to view");
	hx_value_array *array = hx_value_array_require(value);
	if( array->reference_stride != 0 || !array->has_validity || array->scalar_stride_bits != (int64)stride * 8 )
		hl_error("Only an array of structs without references has bytes to view");
	int size = array->array.size;
	for( int i = array->present; i < size; i++ ) hx_value_array_check_read(array, i);
	hx_bytes *bytes = hx_bytes_wrap(NULL, 0);
	if( size == 0 || stride == 0 ) return bytes;
	/* The lane is read after the allocation, which may have moved it. */
	hl_gc_store_ref(&bytes->owner, array->array.data, &hlt_bytes);
	hl_gc_store_ref(&bytes->data, array->array.data + HL_WSIZE, &hlt_bytes);
	bytes->length = size * stride;
	array->scalar_lent = true;
	return bytes;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__value_array_bytes,_ARR _I32);

HL_PRIM varray *HL_NAME(__value_array_copy)(varray *value) {
	return hx_lane_copy(value);
}
DEFINE_PRIM(_ARR,__value_array_copy,_ARR);

HL_PRIM varray *HL_NAME(__value_array_slice)(varray *value, int start, int end) {
	return hx_lane_slice(value, start, end);
}
DEFINE_PRIM(_ARR,__value_array_slice,_ARR _I32 _I32);

HL_PRIM varray *HL_NAME(__value_array_concat)(varray *left, varray *right) {
	return hx_lane_concat(left, right);
}
DEFINE_PRIM(_ARR,__value_array_concat,_ARR _ARR);

/** Insert an unwritten slot after evaluating the value to be inserted. */
HL_PRIM int HL_NAME(__value_array_insert_empty)(varray *value, int position) {
	return hx_lane_insert(value, position);
}
DEFINE_PRIM(_I32,__value_array_insert_empty,_ARR _I32);

/* Convert before moving the original elements, so an exception leaves every existing alias unchanged. */
HL_PRIM void HL_NAME(__value_array_dynamic_insert)(varray *value, int position, vdynamic *input) {
	hx_value_array *array = hx_value_array_require(value);
	if( array->dynamic_write == NULL ) hl_error("Missing inline value array write bridge");
	hl_call4(void, array->dynamic_write, varray*, value, int, position, vdynamic*, input, bool, true);
}

HL_PRIM varray *HL_NAME(__value_array_splice)(varray *value, int position, int length) {
	return hx_lane_splice(value, position, length);
}
DEFINE_PRIM(_ARR,__value_array_splice,_ARR _I32 _I32);

HL_PRIM void HL_NAME(__value_array_reverse)(varray *value) {
	hx_lane_reverse(value);
}
DEFINE_PRIM(_VOID,__value_array_reverse,_ARR);

/* Physical storage primitives. All structural policy is in the shared generated functions above. */
static int32_t hx_lane_storage_length(varray *value) { return hx_value_array_require(value)->array.size; }
static int32_t hx_lane_storage_capacity(varray *value) { return hx_value_array_require(value)->array.capacity; }
static bool hx_lane_storage_has_validity(varray *value) { return hx_value_array_require(value)->has_validity; }
static void hx_lane_storage_publish_length(varray *value, int32_t length) {
	hx_value_array *array = hx_value_array_require(value);
	array->array.size = length;
	/* Shortened, its last elements were cleared first; an array whose elements are all written stays so. */
	if( array->has_validity && array->written == length ) array->present = length;
	hx_value_array_sync(array);
}
static varray *hx_lane_storage_new_like(varray *value, int32_t length) {
	return &hx_value_array_new_like(hx_value_array_require(value), length)->array;
}
static bool hx_lane_storage_compatible(varray *left, varray *right) {
	return HL_NAME(__value_array_compatible)(left, right);
}
static void hx_lane_storage_fail(int32_t error) {
	switch( error ) {
	case 0: hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "Array index out of bounds"); break;
	case 1: hl_error_kind(HL_ERROR_INVALID_LENGTH, "Array.resize length must be non-negative"); break;
	case 2: hl_error_kind(HL_ERROR_INVALID_LENGTH, "Value array is too large"); break;
	case 3: hl_error("Incompatible inline value arrays"); break;
	default: hl_error("Invalid lane runtime failure");
	}
}
static void hx_lane_storage_clear_scalars(varray *value, int32_t first, int32_t count) {
	hx_value_array *array = hx_value_array_require(value);
	size_t stride = array->scalar_stride_bits / 8;
	if( count != 0 && stride != 0 ) memset(array->array.data + HL_WSIZE + (size_t)first * stride, 0, (size_t)count * stride);
}
static void hx_lane_storage_clear_references(varray *value, int32_t first, int32_t count) {
	hx_value_array *array = hx_value_array_require(value);
	if( count != 0 && array->reference_stride != 0 )
		hl_gc_clear_values(array->references + HL_WSIZE + (size_t)first * array->reference_stride * sizeof(void*),
			(size_t)count * array->reference_stride * sizeof(void*), &hlt_dyn);
}
static void hx_lane_storage_copy_scalars(varray *target, int32_t target_index, varray *source, int32_t source_index, int32_t count) {
	hx_value_array *a = hx_value_array_require(target), *b = hx_value_array_require(source);
	size_t stride = b->scalar_stride_bits / 8;
	if( count != 0 && stride != 0 )
		memmove(a->array.data + HL_WSIZE + (size_t)target_index * stride,
			b->array.data + HL_WSIZE + (size_t)source_index * stride, (size_t)count * stride);
}
static void hx_lane_storage_copy_references(varray *target, int32_t target_index, varray *source, int32_t source_index, int32_t count) {
	hx_value_array *a = hx_value_array_require(target), *b = hx_value_array_require(source);
	if( count != 0 && b->reference_stride != 0 )
		hl_gc_move_values(a->references + HL_WSIZE + (size_t)target_index * b->reference_stride * sizeof(void*),
			b->references + HL_WSIZE + (size_t)source_index * b->reference_stride * sizeof(void*),
			(size_t)count * b->reference_stride * sizeof(void*), &hlt_dyn);
}
static void hx_lane_storage_swap_scalars(varray *value, int32_t left, int32_t right) {
	hx_value_array *array = hx_value_array_require(value);
	size_t stride = array->scalar_stride_bits / 8;
	vbyte *a = array->array.data + HL_WSIZE + (size_t)left * stride;
	vbyte *b = array->array.data + HL_WSIZE + (size_t)right * stride;
	for( size_t i = 0; i < stride; i++ ) { vbyte byte = a[i]; a[i] = b[i]; b[i] = byte; }
}
static void hx_lane_storage_swap_references(varray *value, int32_t left, int32_t right) {
	hx_value_array *array = hx_value_array_require(value);
	if( array->reference_stride != 0 )
		hl_gc_swap_values(array->references + HL_WSIZE + (size_t)left * array->reference_stride * sizeof(void*),
			array->references + HL_WSIZE + (size_t)right * array->reference_stride * sizeof(void*),
			(size_t)array->reference_stride * sizeof(void*), &hlt_dyn);
}
static bool hx_lane_storage_read_validity(varray *value, int32_t index) {
	return hx_value_array_valid_at(hx_value_array_require(value), index);
}
static void hx_lane_storage_write_validity(varray *value, int32_t index, bool valid) {
	hx_value_array_set_valid(hx_value_array_require(value), index, valid);
}
