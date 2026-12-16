#define HL_GC_WRITE_FAMILY "runtime/arrays"
#include "runtime.h"
#include "value_arrays.h"
#include "arrays.h"

/* Whether an object of `object_type` implements the interface `interface_type`: the type or a base lists it (`hl_type_obj.implements`,
 * closed over interface bases by the compiler). A module-local type pointer is the fast path; a nominal contract identity survives
 * module reloads, so an object an earlier generation made still matches. HashLink's structural virtual-prefix cast would also accept
 * unrelated interfaces. */
static bool realtime_implements( hl_type *object_type, hl_type *interface_type ) {
	if( interface_type->kind != HVIRTUAL )
		return false;
	const uchar *identity = interface_type->virt->nominal_identity;
	for( hl_type *type = object_type; type != NULL && type->kind == HOBJ; type = type->obj->super ) {
		hl_type_obj *object = type->obj;
		for( int index = 0; index < object->nimplements; index++ ) {
			hl_type *implemented = object->implements[index];
			if( implemented == interface_type || (identity != NULL && implemented->kind == HVIRTUAL
				&& implemented->virt->nominal_identity != NULL && ucmp(implemented->virt->nominal_identity, identity) == 0) )
				return true;
		}
	}
	return false;
}

/* The bits and the signedness of an integer type, false for any other type: a byte or short kind is unsigned unless its
   flavor says signed, an i32 signed unless its flavor says unsigned. */
static bool realtime_integer_range( hl_type *type, int *bits, bool *is_signed ) {
	switch( type->kind ) {
	case HUI8: *bits = 8; *is_signed = type->value_kind == HL_VALUE_SIGNED; return true;
	case HUI16: *bits = 16; *is_signed = type->value_kind == HL_VALUE_SIGNED; return true;
	case HI32: *bits = 32; *is_signed = type->value_kind != HL_VALUE_UNSIGNED; return true;
	case HI64: *bits = 64; *is_signed = type->value_kind != HL_VALUE_UNSIGNED; return true;
	default: return false;
	}
}

/* Whether every value of the number type `from` is one of `to` (ADR 0024 decisions 2 and 5): an integer type holds
   each integer type whose range it covers, Float each integer an Int holds and Float32, and Float32 only itself. */
static bool realtime_number_widens( hl_type *from, hl_type *to ) {
	int from_bits, to_bits;
	bool from_signed, to_signed;
	bool from_integer = realtime_integer_range(from, &from_bits, &from_signed);
	if( realtime_integer_range(to, &to_bits, &to_signed) )
		return from_integer && (to_signed ? from_bits < to_bits || (from_signed && from_bits == to_bits)
			: !from_signed && from_bits <= to_bits);
	if( to->kind == HF64 )
		return from->kind == HF64 || from->kind == HF32 || (from_integer && realtime_number_widens(from, &hlt_i32));
	if( to->kind == HF32 )
		return from->kind == HF32;
	return false;
}

static bool realtime_is_number( hl_type *type ) {
	int bits;
	bool is_signed;
	return realtime_integer_range(type, &bits, &is_signed) || type->kind == HF32 || type->kind == HF64;
}

static bool realtime_is_of_type( vdynamic *value, hl_type *type ) {
	if( value == NULL || type == NULL ) return false;
	/* No value is a HashLink virtual (an interface or structure value is its object); an interface's type is one. */
	if( type->kind == HVIRTUAL )
		return value->t->kind == HOBJ && realtime_implements(value->t, type);
	/* A number box is each number type its own type widens to without loss: a boxed Int16 an Int16, an Int and a Float,
	   a UInt32 a UInt32 and an Int64, not an Int. */
	if( realtime_is_number(value->t) && realtime_is_number(type) )
		return realtime_number_widens(value->t, type);
	return hl_safe_cast(value->t, type);
}

HL_PRIM bool HL_NAME(__exception_matches)( vdynamic *value, hl_type *type ) {
	return realtime_is_of_type(value, type);
}
DEFINE_PRIM(_BOOL,__exception_matches,_DYN _TYPE);

/* A matching generated closure target proves that its receiver is the expected adapter environment. */
HL_PRIM vdynamic *HL_NAME(__closure_receiver_if_match)(vdynamic *value, vdynamic *probe) {
	if( value == NULL || probe == NULL || value->t->kind != HFUN || probe->t->kind != HFUN ) return NULL;
	vclosure *closure = (vclosure*)value, *expected = (vclosure*)probe;
	if( closure->hasValue != 1 || closure->fun != expected->fun ) return NULL;
	return (vdynamic*)closure->value;
}
DEFINE_PRIM(_DYN,__closure_receiver_if_match,_DYN _DYN);

HL_PRIM bool HL_NAME(__std_is_of_type)(vdynamic *value, hl_type *type) {
	return realtime_is_of_type(value, type);
}
DEFINE_PRIM(_BOOL,__std_is_of_type,_DYN _TYPE);

/* The class id of `value` when it is an object of a class, else -1: the key of the
   compiler's type tests through class ids, which take the test above for -1. A type's id is -1 unless the program numbered its
   class, and only an object's type is read: the runtime's static types are no class. */
HL_PRIM int HL_NAME(__object_class_id)( vdynamic *value ) {
	if( value == NULL ) return -1;
	return value->t->kind == HOBJ ? value->t->class_id : -1;
}
DEFINE_PRIM(_I32,__object_class_id,_DYN);

HL_PRIM bool HL_NAME(__closure_is_of_type)(vdynamic *value, hl_type *type) {
	if( value == NULL || type == NULL ) return false;
	if( (value->t->kind != HFUN && value->t->kind != HMETHOD) || type->kind != HFUN ) return false;
	return hl_same_type(value->t, type);
}
DEFINE_PRIM(_BOOL,__closure_is_of_type,_DYN _TYPE);

HL_PRIM bool HL_NAME(__std_is_exact_type)(vdynamic *value, hl_type *type) {
	if( value == NULL || type == NULL ) return false;
	if( value->t == type ) return true;
	/* A boxed scalar is exactly its own type, whichever type value of it names it: a flavored width is not its kind's
	   core type. */
	if( realtime_is_number(type) || type->kind == HBOOL )
		return hl_same_type(value->t, type);
	return false;
}
DEFINE_PRIM(_BOOL,__std_is_exact_type,_DYN _TYPE);

/* Match IrTypeIdentity.id(Obj(name)); arithmetic is deliberately modulo 2^32. */
HL_PRIM int HL_NAME(__dynamic_object_type_id)(vdynamic *value) {
	if( value == NULL || (value->t->kind != HOBJ && value->t->kind != HSTRUCT) ) return 0;
	uint32_t hash = 2166136261u;
	const uchar prefix[] = {'O', 'b', 'j', '(', 0};
	for( const uchar *p = prefix; *p; p++ ) hash = (hash ^ *p) * 16777619u;
	for( const uchar *p = value->t->obj->name; *p; p++ ) hash = (hash ^ *p) * 16777619u;
	hash = (hash ^ ')') * 16777619u;
	return (int32_t)hash;
}
DEFINE_PRIM(_I32,__dynamic_object_type_id,_DYN);

static vbyte **array_int_storage(vobj *object) {
	hl_runtime_obj *runtime = hl_get_obj_rt(object->t);
	return (vbyte **)((char *)object + runtime->fields_indexes[0]);
}

static int *array_int_length(vobj *object) {
	hl_runtime_obj *runtime = hl_get_obj_rt(object->t);
	return (int *)((char *)object + runtime->fields_indexes[1]);
}

HL_PRIM varray *HL_NAME(array_int_alloc)( int length ) {
	return hl_alloc_array(&hlt_i32, length);
}
DEFINE_PRIM(_ARR,array_int_alloc,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_i32)( int length ) {
	return hl_alloc_array(&hlt_i32, length);
}
DEFINE_PRIM(_ARR,__array_alloc_i32,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_i64)( int length ) {
	return hl_alloc_array(&hlt_i64, length);
}
DEFINE_PRIM(_ARR,__array_alloc_i64,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_f64)( int length ) {
	return hl_alloc_array(&hlt_f64, length);
}
DEFINE_PRIM(_ARR,__array_alloc_f64,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_f32)( int length ) {
	return hl_alloc_array(&hlt_f32, length);
}
DEFINE_PRIM(_ARR,__array_alloc_f32,_I32);

/* A sized integer's array keeps elements at its width (ADR 0024 decision 7), and a sized integer boxes with its width
   (decision 5): one runtime type per width serves both. HashLink has no signed 8- or 16-bit type and no unsigned 32- or
   64-bit one: those are of the kind of their width, flavored, so a box or an element read through Dynamic gives the
   value its bits hold. */
static hl_type realtime_i8_type = { .kind = HUI8, .value_kind = HL_VALUE_SIGNED };
static hl_type realtime_u8_type = { .kind = HUI8 };
static hl_type realtime_i16_type = { .kind = HUI16, .value_kind = HL_VALUE_SIGNED };
static hl_type realtime_u16_type = { .kind = HUI16 };
static hl_type realtime_u32_type = { .kind = HI32, .value_kind = HL_VALUE_UNSIGNED };
static hl_type realtime_u64_type = { .kind = HI64, .value_kind = HL_VALUE_UNSIGNED };

/* A sized integer, held in an Int, as a Dynamic: a box of its width's type. */
#define REALTIME_SIZED_BOX(kind, storage) \
	HL_PRIM vdynamic *HL_NAME(__box_sized_##kind)( int value ) { \
		storage bits = (storage)value; \
		return hl_make_dyn(&bits, &realtime_##kind##_type); \
	} \
	DEFINE_PRIM(_DYN,__box_sized_##kind,_I32);
REALTIME_SIZED_BOX(i8, unsigned char)
REALTIME_SIZED_BOX(u8, unsigned char)
REALTIME_SIZED_BOX(i16, unsigned short)
REALTIME_SIZED_BOX(u16, unsigned short)
REALTIME_SIZED_BOX(u32, int)

/* A UInt64, held in an Int64, as a Dynamic. */
HL_PRIM vdynamic *HL_NAME(__box_sized_u64)( int64 value ) {
	return hl_make_dyn(&value, &realtime_u64_type);
}
DEFINE_PRIM(_DYN,__box_sized_u64,_I64);

/* The element type a sized integer's array is checked against when a Dynamic value is cast to it: the type its arrays are
   allocated with, which no bytecode type names. */
#define REALTIME_ELEMENT_TYPE(kind) \
	HL_PRIM hl_type *HL_NAME(__array_element_type_##kind)() { return &realtime_##kind##_type; } \
	DEFINE_PRIM(_TYPE,__array_element_type_##kind,_NO_ARG);
REALTIME_ELEMENT_TYPE(i8)
REALTIME_ELEMENT_TYPE(u8)
REALTIME_ELEMENT_TYPE(i16)
REALTIME_ELEMENT_TYPE(u16)
REALTIME_ELEMENT_TYPE(u32)
REALTIME_ELEMENT_TYPE(u64)

/* HashLink's own formatting reads a sized integer's element through its array's header type, so text prints the value
   a Dynamic read gives, with its sign. */
static hl_array_access realtime_sized_array_accessors = { realtime_any_read };
static hl_type realtime_sized_array_type = { .kind = HARRAY, .array_access = &realtime_sized_array_accessors };

static bool realtime_is_sized_integer(hl_type *elementType) {
	return elementType == &realtime_i8_type || elementType == &realtime_u8_type || elementType == &realtime_i16_type
		|| elementType == &realtime_u16_type || elementType == &realtime_u32_type || elementType == &realtime_u64_type;
}

/* Element `index` of a sized integer's array, as the value its bits hold (a UInt64 its bits), or false for any other
   array. */
bool realtime_sized_element(varray *array, int index, int64 *value) {
	if (!realtime_is_sized_integer(array->at)) return false;
	return hl_integer_value(hl_aptr(array, vbyte) + (size_t)index * (size_t)hl_type_size(array->at), array->at, value);
}

/* Every array this runtime makes: a sized integer's array gets the header type that reads it. */
static varray *realtime_alloc_array(hl_type *elementType, int length) {
	varray *array = hl_alloc_array(elementType, length);
	if (realtime_is_sized_integer(elementType))
		array->t = &realtime_sized_array_type;
	return array;
}

HL_PRIM varray *HL_NAME(__array_alloc_i8)( int length ) {
	return realtime_alloc_array(&realtime_i8_type, length);
}
DEFINE_PRIM(_ARR,__array_alloc_i8,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_u8)( int length ) {
	return realtime_alloc_array(&realtime_u8_type, length);
}
DEFINE_PRIM(_ARR,__array_alloc_u8,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_i16)( int length ) {
	return realtime_alloc_array(&realtime_i16_type, length);
}
DEFINE_PRIM(_ARR,__array_alloc_i16,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_u16)( int length ) {
	return realtime_alloc_array(&realtime_u16_type, length);
}
DEFINE_PRIM(_ARR,__array_alloc_u16,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_u32)( int length ) {
	return realtime_alloc_array(&realtime_u32_type, length);
}
DEFINE_PRIM(_ARR,__array_alloc_u32,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_u64)( int length ) {
	return realtime_alloc_array(&realtime_u64_type, length);
}
DEFINE_PRIM(_ARR,__array_alloc_u64,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_bytes)( int length ) {
	return realtime_alloc_array(hl_string_type, length);
}
DEFINE_PRIM(_ARR,__array_alloc_bytes,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_bool)( int length ) {
	return realtime_alloc_array(&hlt_bool, length);
}
DEFINE_PRIM(_ARR,__array_alloc_bool,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_ref)( int length ) {
	return realtime_alloc_array(&hlt_dyn, length);
}
DEFINE_PRIM(_ARR,__array_alloc_ref,_I32);

HL_PRIM varray *HL_NAME(__array_alloc_typed_ref)( int length, hl_type *elementType ) {
	if (elementType == NULL || !hl_is_ptr(elementType))
		hl_error("Invalid reference array element type");
	return realtime_alloc_array(elementType, length);
}
DEFINE_PRIM(_ARR,__array_alloc_typed_ref,_I32 _TYPE);

/* Haxe spelling for array diagnostics; composite types keep HashLink's description. */
static const uchar *realtime_array_type_name(hl_type *type) {
	switch (type->kind) {
	case HI32: return type == &realtime_u32_type ? USTR("UInt32") : USTR("Int");
	case HI64: return type == &realtime_u64_type ? USTR("UInt64") : USTR("Int64");
	case HF64: return USTR("Float");
	case HF32: return USTR("Float32");
	case HUI8: return type == &realtime_i8_type ? USTR("Int8") : USTR("UInt8");
	case HUI16: return type == &realtime_i16_type ? USTR("Int16") : USTR("UInt16");
	case HBOOL: return USTR("Bool");
	case HBYTES: return USTR("hl.Bytes");
	case HDYN: return USTR("Dynamic");
	default: return hl_is_string_type(type) ? USTR("String") : hl_type_str(type);
	}
}

static HL_NO_RETURN( void realtime_array_retype_mismatch(varray *array, hl_type *elementType, int index, vdynamic *value) );
static void realtime_array_retype_mismatch(varray *array, hl_type *elementType, int index, vdynamic *value) {
	hl_error_kind(HL_ERROR_INVALID_CAST, "Array element type mismatch: %s -> %s (element %d is %s)", realtime_array_type_name(array->at),
		realtime_array_type_name(elementType), index, value == NULL ? USTR("null") : realtime_array_type_name(value->t));
}

/* Storage whose elements are arrays records their element type (ADR 0034): an element type of kind HARRAY with a
   `tparam` is "array of tparam", one descriptor per element type, made by `__array_type_of`. One without (the module's
   own array type) or with a Dynamic `tparam` holds arrays of any storage. Such a descriptor is only ever an element
   type (`varray.at`), never an array's own type, whose union slot holds `array_access` instead. */
static hl_type *realtime_nested_element(hl_type *elementType) {
	return elementType->kind == HARRAY && elementType->tparam != NULL && elementType->tparam->kind != HDYN
		? elementType->tparam : NULL;
}

static bool realtime_array_same_storage(hl_type *left, hl_type *right);
static bool realtime_array_accepts(hl_type *elementType, vdynamic *value);

/* Whether `array` has storage of `elementType` or can take it: open storage whose every element is accepted. */
static bool realtime_array_adoptable(varray *array, hl_type *elementType) {
	if (realtime_array_same_storage(array->at, elementType)) return true;
	if (array->at->kind != HDYN) return false;
	vdynamic **values = hl_aptr(array, vdynamic *);
	for (int i = 0; i < array->size; i++)
		if (!realtime_array_accepts(elementType, values[i])) return false;
	return true;
}

/* True when a dynamic value converts to the element type without changing its meaning. */
static bool realtime_array_accepts(hl_type *elementType, vdynamic *value) {
	switch (elementType->kind) {
	case HUI8: case HUI16: case HI32: case HI64: case HF32: case HF64: case HBOOL:
		if (value == NULL) return false;
		switch (value->t->kind) {
		case HUI8: case HUI16: case HI32: case HI64:
			return elementType->kind != HBOOL;
		case HF32: case HF64:
			/* Int storage never truncates a Float. */
			return elementType->kind == HF32 || elementType->kind == HF64;
		case HBOOL:
			return elementType->kind == HBOOL;
		default:
			return false;
		}
	case HBYTES:
		return value == NULL || value->t->kind == HBYTES;
	case HOBJ:
		if (hl_is_string_type(elementType))
			return value == NULL || realtime_is_string(value);
		return value == NULL || hl_safe_cast(value->t, elementType);
	case HARRAY: {
		if (value == NULL) return true;
		if (value->t->kind != HARRAY) return false;
		hl_type *nested = realtime_nested_element(elementType);
		return nested == NULL || realtime_array_adoptable((varray *)value, nested);
	}
	case HENUM: case HFUN:
		return value == NULL || hl_safe_cast(value->t, elementType);
	default:
		/* Virtuals and nullable boxes convert through HashLink's own cast. */
		return true;
	}
}

/* Arrays created for dynamic values (Array<Dynamic>, erased generic code, JSON) take their
   element type when first viewed through a concrete Array<T>, as HashLink's ArrayDyn does.
   Aliases stay valid: until then only Array<Dynamic> views exist, and those read through the
   current element type. Every element is converted into new storage before the array changes,
   so a rejected element leaves the array untouched. */
static void realtime_array_adopt(varray *array, hl_type *elementType);

/* Gives each array element of storage whose elements are arrays the element type `nested`; all were accepted already. */
static void realtime_array_adopt_elements(varray *array, hl_type *nested) {
	varray **values = hl_aptr(array, varray *);
	for (int i = 0; i < array->size; i++)
		if (values[i] != NULL)
			realtime_array_adopt(values[i], nested);
}

static void realtime_array_retype(varray *array, hl_type *elementType) {
	vdynamic **values = hl_aptr(array, vdynamic *);
	for (int i = 0; i < array->size; i++)
		if (!realtime_array_accepts(elementType, values[i]))
			realtime_array_retype_mismatch(array, elementType, i, values[i]);
	hl_type *nested = realtime_nested_element(elementType);
	varray *storage = realtime_alloc_array(elementType, array->capacity > 0 ? array->capacity : 1);
	int stride = hl_type_size(elementType);
	for (int i = 0; i < array->size; i++) {
		vdynamic *value = values[i];
		void *slot = hl_aptr(storage, vbyte) + (size_t)i * stride;
		if (hl_is_ptr(elementType) && !hl_is_dynamic(elementType))
			hl_gc_store_ref(slot,value == NULL ? NULL : hl_dyn_castp(&value, &hlt_dyn, elementType),elementType);
		else
			hl_write_dyn(slot, elementType, value, false);
	}
	hl_gc_store_ref(&array->data,storage->data,&hlt_bytes);
	array->capacity = storage->capacity;
	array->at = elementType;
	if (realtime_is_sized_integer(elementType))
		array->t = &realtime_sized_array_type;
	if (nested != NULL)
		realtime_array_adopt_elements(array, nested);
}

/* `array`, accepted for `elementType` (`realtime_array_adoptable`), takes it if its storage is open. */
static void realtime_array_adopt(varray *array, hl_type *elementType) {
	if (!realtime_array_same_storage(array->at, elementType) && elementType->kind != HDYN)
		realtime_array_retype(array, elementType);
}

/* String has one fixed runtime layout, but independently loaded modules have distinct
   descriptors. Native String producers use the host descriptor (hl_string_type).
   Keep nominal identity for every other object type; a subtype is not equal storage. */
static bool realtime_array_same_storage(hl_type *left, hl_type *right) {
	if (left == right) return true;
	if (left->kind == HARRAY && right->kind == HARRAY) {
		hl_type *leftNested = realtime_nested_element(left), *rightNested = realtime_nested_element(right);
		if (leftNested == NULL || rightNested == NULL) return leftNested == rightNested;
		return realtime_array_same_storage(leftNested, rightNested);
	}
	return hl_same_type(left, right) || (hl_is_string_type(left) && hl_is_string_type(right));
}

typedef struct realtime_nested_type { hl_type *element; hl_type *array; struct realtime_nested_type *next; } realtime_nested_type;
static realtime_nested_type *realtime_nested_types = NULL;
static atomic_flag realtime_nested_types_lock = ATOMIC_FLAG_INIT;

/* The element type of storage that holds arrays of `element` (ADR 0034): one per element type for the process. */
HL_PRIM hl_type *HL_NAME(__array_type_of)( hl_type *element ) {
	if (element == NULL)
		hl_error("Invalid array element type");
	while (atomic_flag_test_and_set_explicit(&realtime_nested_types_lock, memory_order_acquire)) {}
	realtime_nested_type *entry = realtime_nested_types;
	while (entry != NULL && entry->element != element && !realtime_array_same_storage(entry->element, element))
		entry = entry->next;
	if (entry == NULL) {
		entry = (realtime_nested_type *)malloc(sizeof(realtime_nested_type));
		hl_type *type = (hl_type *)calloc(1, sizeof(hl_type));
		if (entry == NULL || type == NULL)
			hl_fatal("Out of memory for array types");
		type->kind = HARRAY;
		type->tparam = element;
		entry->element = element;
		entry->array = type;
		entry->next = realtime_nested_types;
		realtime_nested_types = entry;
	}
	atomic_flag_clear_explicit(&realtime_nested_types_lock, memory_order_release);
	return entry->array;
}
DEFINE_PRIM(_TYPE,__array_type_of,_TYPE);

/* SemanticSignature.isAnonymousName identifies closed record storage (ADR 0040). A structure
 * view reads fields by name and writes through the original array's element checks. */
static bool realtime_array_record_storage(hl_type *type) {
	if (type->kind != HOBJ || type->obj == NULL || type->obj->name == NULL) return false;
	const uchar *name = type->obj->name;
	for (const uchar *p = USTR("$anon:"); *p; ++p)
		if (*name++ != *p) return false;
	return true;
}

/* Array<Dynamic> views are unchecked. A dynamic target here is an open structure view. */
HL_PRIM varray *HL_NAME(__array_check_cast)( varray *array, hl_type *elementType ) {
	if (elementType == NULL)
		hl_error("Invalid array element type");
	if (array == NULL || realtime_array_same_storage(array->at, elementType))
		return array;
	if (elementType->kind == HDYN && realtime_array_record_storage(array->at))
		return array;
	if (array->at->kind == HDYN) {
		realtime_array_retype(array, elementType);
		return array;
	}
	hl_error_kind(HL_ERROR_INVALID_CAST, "Array element type mismatch: %s -> %s", realtime_array_type_name(array->at), realtime_array_type_name(elementType));
	return array;
}
DEFINE_PRIM(_ARR,__array_check_cast,_ARR _TYPE);

static varray *realtime_array_copy(varray *array) {
	varray *copy = realtime_alloc_array(array->at, array->size);
	if (array->size > 0)
		hl_gc_copy_values(hl_aptr(copy, vbyte), hl_aptr(array, vbyte), (size_t)array->size * hl_type_size(array->at),array->at);
	return copy;
}

/* The result takes the left array's element type; the right one must match it, strings by shape. */
static varray *realtime_array_concat(varray *left, varray *right) {
	if (!realtime_array_same_storage(left->at, right->at))
		hl_error_kind(HL_ERROR_INVALID_CAST, "Array.concat element type mismatch");
	varray *result = realtime_alloc_array(left->at, left->size + right->size);
	int stride = hl_type_size(left->at);
	if (left->size > 0)
		hl_gc_copy_values(hl_aptr(result, vbyte), hl_aptr(left, vbyte), (size_t)left->size * stride,left->at);
	if (right->size > 0)
		hl_gc_copy_values(hl_aptr(result, vbyte) + left->size * stride, hl_aptr(right, vbyte), (size_t)right->size * stride,left->at);
	return result;
}

static int realtime_array_index(varray *array, int index) {
	if (index < 0) return 0;
	if (index > array->size) return array->size;
	return index;
}

static void realtime_array_slice_bounds(varray *array, int *start, int *end) {
	int normalizedStart = *start < 0 ? array->size + *start : *start;
	int normalizedEnd = *end < 0 ? array->size + *end : *end;
	*start = realtime_array_index(array, normalizedStart);
	*end = realtime_array_index(array, normalizedEnd);
	if (*end < *start) *end = *start;
}

static varray *realtime_array_slice(varray *array, int start, int end) {
	realtime_array_slice_bounds(array, &start, &end);
	varray *result = realtime_alloc_array(array->at, end - start);
	int stride = hl_type_size(array->at);
	if (end > start)
		hl_gc_copy_values(hl_aptr(result, vbyte), hl_aptr(array, vbyte) + start * stride, (size_t)(end - start) * stride,array->at);
	return result;
}

static varray *realtime_array_splice(varray *array, int position, int length) {
	if (length < 0 || position > array->size)
		return realtime_alloc_array(array->at, 0);
	if (position < 0) {
		position += array->size;
		if (position < 0) position = 0;
	}
	if (length > array->size - position)
		length = array->size - position;
	if (length < 0) length = 0;
	varray *removed = realtime_alloc_array(array->at, length);
	int stride = hl_type_size(array->at);
	vbyte *values = hl_aptr(array, vbyte);
	if (length > 0) {
		hl_gc_copy_values(hl_aptr(removed, vbyte), values + position * stride, (size_t)length * stride,array->at);
		hl_gc_move_values(values + position * stride, values + (position + length) * stride,
			(size_t)(array->size - position - length) * stride,array->at);
		array->size -= length;
		hl_gc_clear_values(values + array->size * stride, (size_t)length * stride,array->at);
	}
	return removed;
}

static bool realtime_string_equal(vstring *left, vstring *right) {
	if (left == NULL || right == NULL) return left == right;
	int units = realtime_string_units(left);
	return units == realtime_string_units(right)
		&& (units == 0 || memcmp(realtime_string_data(left), realtime_string_data(right), units * sizeof(realtime_unit)) == 0);
}

varray *realtime_typed_values(varray *dynamicValues, hl_type *valueType) {
	varray *result = realtime_alloc_array(valueType, dynamicValues->size);
	vdynamic **source = hl_aptr(dynamicValues, vdynamic *);
	int stride = hl_type_size(valueType);
	for (int i = 0; i < dynamicValues->size; i++) {
		void *slot = hl_aptr(result, vbyte) + i * stride;
		hl_write_dyn(slot, valueType, source[i], false);
	}
	return result;
}

#define DEFINE_ARRAY_COPY(SUFFIX) \
HL_PRIM varray *HL_NAME(__array_copy_##SUFFIX)( varray *array ) { return realtime_array_copy(array); } \
HL_PRIM varray *HL_NAME(__array_concat_##SUFFIX)( varray *left, varray *right ) { return realtime_array_concat(left, right); } \
HL_PRIM varray *HL_NAME(__array_slice_##SUFFIX)( varray *array, int start, int end ) { return realtime_array_slice(array, start, end); } \
HL_PRIM varray *HL_NAME(__array_splice_##SUFFIX)( varray *array, int position, int length ) { return realtime_array_splice(array, position, length); }

DEFINE_ARRAY_COPY(i32)
DEFINE_ARRAY_COPY(i64)
DEFINE_ARRAY_COPY(f64)
DEFINE_ARRAY_COPY(f32)
DEFINE_ARRAY_COPY(i8)
DEFINE_ARRAY_COPY(u8)
DEFINE_ARRAY_COPY(i16)
DEFINE_ARRAY_COPY(u16)
DEFINE_ARRAY_COPY(u32)
DEFINE_ARRAY_COPY(u64)
DEFINE_ARRAY_COPY(bytes)
DEFINE_ARRAY_COPY(bool)
DEFINE_ARRAY_COPY(ref)

#undef DEFINE_ARRAY_COPY

#define DEFINE_SIZED_INDEX_OF(SUFFIX, VALUE_TYPE, STORAGE_TYPE, EQUALS) \
HL_PRIM int HL_NAME(__array_index_of_##SUFFIX)( varray *array, VALUE_TYPE value ) { \
	STORAGE_TYPE *values = hl_aptr(array, STORAGE_TYPE); \
	for (int i = 0; i < array->size; i++) if (EQUALS) return i; \
	return -1; \
}

DEFINE_SIZED_INDEX_OF(i32, int, int, values[i] == value)
DEFINE_SIZED_INDEX_OF(i64, int64_t, int64_t, values[i] == value)
DEFINE_SIZED_INDEX_OF(f64, double, double, values[i] == value)
DEFINE_SIZED_INDEX_OF(f32, float, float, values[i] == value)
DEFINE_SIZED_INDEX_OF(bool, bool, bool, values[i] == value)
DEFINE_SIZED_INDEX_OF(bytes, vstring *, vstring *, realtime_string_equal(values[i], value))
DEFINE_SIZED_INDEX_OF(ref, void *, void *, values[i] == value)
DEFINE_SIZED_INDEX_OF(i8, int, int8_t, values[i] == value)
DEFINE_SIZED_INDEX_OF(u8, int, uint8_t, values[i] == value)
DEFINE_SIZED_INDEX_OF(i16, int, int16_t, values[i] == value)
DEFINE_SIZED_INDEX_OF(u16, int, uint16_t, values[i] == value)
DEFINE_SIZED_INDEX_OF(u32, int, int, values[i] == value)
DEFINE_SIZED_INDEX_OF(u64, int64_t, int64_t, values[i] == value)

#undef DEFINE_SIZED_INDEX_OF

#define DEFINE_SIZED_REMOVE(SUFFIX, VALUE_TYPE, STORAGE_TYPE, EQUALS) \
HL_PRIM bool HL_NAME(__array_remove_##SUFFIX)( varray *array, VALUE_TYPE value ) { \
	STORAGE_TYPE *values = hl_aptr(array, STORAGE_TYPE); \
	for (int index = 0; index < array->size; index++) { \
		if (!(EQUALS)) continue; \
		int stride = hl_type_size(array->at); \
		if (index + 1 < array->size) \
			hl_gc_move_values(hl_aptr(array, vbyte) + index * stride, hl_aptr(array, vbyte) + (index + 1) * stride, \
				(size_t)(array->size - index - 1) * stride,array->at); \
		array->size--; \
		hl_gc_clear_values(hl_aptr(array, vbyte) + array->size * stride, (size_t)stride,array->at); \
		return true; \
	} \
	return false; \
}

DEFINE_SIZED_REMOVE(i32, int, int, values[index] == value)
DEFINE_SIZED_REMOVE(i64, int64_t, int64_t, values[index] == value)
DEFINE_SIZED_REMOVE(f64, double, double, values[index] == value)
DEFINE_SIZED_REMOVE(f32, float, float, values[index] == value)
DEFINE_SIZED_REMOVE(bool, bool, bool, values[index] == value)
DEFINE_SIZED_REMOVE(bytes, vstring *, vstring *, realtime_string_equal(values[index], value))
DEFINE_SIZED_REMOVE(ref, vdynamic *, vdynamic *, values[index] == value)
DEFINE_SIZED_REMOVE(i8, int, int8_t, values[index] == value)
DEFINE_SIZED_REMOVE(u8, int, uint8_t, values[index] == value)
DEFINE_SIZED_REMOVE(i16, int, int16_t, values[index] == value)
DEFINE_SIZED_REMOVE(u16, int, uint16_t, values[index] == value)
DEFINE_SIZED_REMOVE(u32, int, int, values[index] == value)
DEFINE_SIZED_REMOVE(u64, int64_t, int64_t, values[index] == value)

#undef DEFINE_SIZED_REMOVE

static void realtime_array_reverse(varray *array) {
	int stride = hl_type_size(array->at);
	vbyte *values = hl_aptr(array, vbyte);
	for (int left = 0, right = array->size - 1; left < right; left++, right--)
		hl_gc_swap_values(values + left * stride, values + right * stride, stride, array->at);
}

#define DEFINE_ARRAY_REVERSE(SUFFIX) \
HL_PRIM void HL_NAME(__array_reverse_##SUFFIX)( varray *array ) { realtime_array_reverse(array); }

DEFINE_ARRAY_REVERSE(i32)
DEFINE_ARRAY_REVERSE(i64)
DEFINE_ARRAY_REVERSE(f64)
DEFINE_ARRAY_REVERSE(f32)
DEFINE_ARRAY_REVERSE(i8)
DEFINE_ARRAY_REVERSE(u8)
DEFINE_ARRAY_REVERSE(i16)
DEFINE_ARRAY_REVERSE(u16)
DEFINE_ARRAY_REVERSE(u32)
DEFINE_ARRAY_REVERSE(u64)
DEFINE_ARRAY_REVERSE(bytes)
DEFINE_ARRAY_REVERSE(bool)
DEFINE_ARRAY_REVERSE(ref)

#undef DEFINE_ARRAY_REVERSE

#define DEFINE_SIZED_MUTATION(SUFFIX, VALUE_TYPE, STORAGE_TYPE, RESULT) \
HL_PRIM int HL_NAME(__array_push_##SUFFIX)( varray *array, VALUE_TYPE value ) { \
	if (array->size >= array->capacity) \
		hl_array_reserve(array, array->size + 1); \
	array->size++; \
	STORAGE_TYPE stored = (STORAGE_TYPE)value; \
	hl_gc_copy_values(hl_aptr(array, vbyte) + (array->size - 1) * sizeof(STORAGE_TYPE), &stored, sizeof(stored), array->at); \
	return array->size; \
} \
HL_PRIM int HL_NAME(__array_unshift_##SUFFIX)( varray *array, VALUE_TYPE value ) { \
	if (array->size >= array->capacity) \
		hl_array_reserve(array, array->size + 1); \
	int stride = hl_type_size(array->at); \
	hl_gc_move_values(hl_aptr(array, vbyte) + stride, hl_aptr(array, vbyte), (size_t)array->size * stride,array->at); \
	array->size++; \
	STORAGE_TYPE stored = (STORAGE_TYPE)value; \
	hl_gc_copy_values(hl_aptr(array, vbyte), &stored, sizeof(stored), array->at); \
	return array->size; \
} \
HL_PRIM void HL_NAME(__array_insert_##SUFFIX)( varray *array, int position, VALUE_TYPE value ) { \
	if (position < 0) position += array->size; \
	if (position < 0) position = 0; \
	if (position > array->size) position = array->size; \
	if (array->size >= array->capacity) \
		hl_array_reserve(array, array->size + 1); \
	int stride = hl_type_size(array->at); \
	vbyte *values = hl_aptr(array, vbyte); \
	hl_gc_move_values(values + (position + 1) * stride, values + position * stride, (size_t)(array->size - position) * stride,array->at); \
	array->size++; \
	STORAGE_TYPE stored = (STORAGE_TYPE)value; \
	hl_gc_copy_values(values + position * sizeof(STORAGE_TYPE), &stored, sizeof(stored), array->at); \
} \
HL_PRIM VALUE_TYPE HL_NAME(__array_pop_##SUFFIX)( varray *array ) { \
	if (array->size <= 0) \
		hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "Array.pop on an empty array"); \
	VALUE_TYPE value = (VALUE_TYPE)((STORAGE_TYPE *)hl_aptr(array, vbyte))[array->size - 1]; \
	array->size--; \
	hl_gc_clear_values(hl_aptr(array, vbyte) + array->size * hl_type_size(array->at), hl_type_size(array->at),array->at); \
	return RESULT(array, value); \
} \
HL_PRIM VALUE_TYPE HL_NAME(__array_shift_##SUFFIX)( varray *array ) { \
	if (array->size <= 0) \
		hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "Array.shift on an empty array"); \
	VALUE_TYPE value = (VALUE_TYPE)((STORAGE_TYPE *)hl_aptr(array, vbyte))[0]; \
	int stride = hl_type_size(array->at); \
	array->size--; \
	hl_gc_move_values(hl_aptr(array, vbyte), hl_aptr(array, vbyte) + stride, (size_t)array->size * stride,array->at); \
	hl_gc_clear_values(hl_aptr(array, vbyte) + array->size * stride, stride,array->at); \
	return RESULT(array, value); \
} \
HL_PRIM void HL_NAME(__array_resize_##SUFFIX)( varray *array, int length ) { \
	if (length < 0) \
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "Array.resize length must be non-negative"); \
	int old_length = array->size; \
	if (length > array->capacity) \
		hl_array_reserve(array, length); \
	int stride = hl_type_size(array->at); \
	if (length != old_length) \
		hl_gc_clear_values(hl_aptr(array, vbyte) + (length < old_length ? length : old_length) * stride, \
			(size_t)(length > old_length ? length - old_length : old_length - length) * stride,array->at); \
	array->size = length; \
}

#define REALTIME_ARRAY_VALUE(array, value) (value)
/* Reference storage holds abstracts (maps, byte buffers) unboxed; the Dynamic result boxes them by
   the element type, as reads through Array<Dynamic> do. Objects are returned unchanged. */
#define REALTIME_ARRAY_DYNAMIC(array, value) ((value) == NULL ? NULL : hl_make_dyn(&(value), (array)->at))

DEFINE_SIZED_MUTATION(i32, int, int, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(i64, int64_t, int64_t, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(f64, double, double, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(f32, float, float, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(i8, int, int8_t, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(u8, int, uint8_t, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(i16, int, int16_t, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(u16, int, uint16_t, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(u32, int, int, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(u64, int64_t, int64_t, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(bytes, vstring *, vstring *, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(bool, bool, bool, REALTIME_ARRAY_VALUE)
DEFINE_SIZED_MUTATION(ref, vdynamic *, vdynamic *, REALTIME_ARRAY_DYNAMIC)

#undef DEFINE_SIZED_MUTATION
#undef REALTIME_ARRAY_VALUE
#undef REALTIME_ARRAY_DYNAMIC

/* Array<Dynamic>, including arrays seen through an erased type parameter, may alias storage
   of any element type. These operations read and write through the array's own element type:
   values are boxed on read and checked or unboxed on write. */
HL_PRIM void HL_NAME(__array_insert_any)( varray *array, int position, vdynamic *value );

static void *realtime_any_slot(varray *array, int index) {
	return hl_aptr(array, vbyte) + (size_t)index * (size_t)hl_type_size(array->at);
}

vdynamic *realtime_any_read(varray *array, int index) {
	if (HL_NAME(__value_array_is)(array)) return HL_NAME(__value_array_dynamic_read)(array, index);
	if (array->at->kind == HSTRUCT) {
		void *source = *(void**)realtime_any_slot(array, index);
		if (source == NULL) return NULL;
		hl_runtime_obj *layout = hl_get_obj_rt(array->at);
		vdynamic *boxed = hl_alloc_dynamic(array->at);
		void *copy = hl_gc_alloc_gen_owner(array->at, layout->size,
			(layout->hasPtr ? MEM_KIND_RAW : MEM_KIND_NOPTR) | MEM_ZERO, array->at->gc_owner);
		hl_gc_store_ref(&boxed->v.ptr, copy, array->at);
		hl_gc_copy_packed(copy, source, layout->size, array->at);
		return boxed;
	}
	/* A sized number boxes with its width's type, as compiled code boxes one. */
	return hl_make_dyn(realtime_any_slot(array, index), array->at);
}

/* Converts a value to the array's element representation before any structural change,
   so a rejected value leaves the array untouched. */
typedef union { int64 bits; double number; void *pointer; } realtime_any_element;

static realtime_any_element realtime_any_encode(varray *array, vdynamic *value) {
	realtime_any_element element;
	element.bits = 0;
	hl_type *type = array->at;
	hl_type *nested = realtime_nested_element(type);
	if (type->kind == HDYN)
		element.pointer = value;
	else if (nested != NULL) {
		/* Storage of arrays of `nested` holds only such arrays: one still open takes the type, another is rejected. */
		if (!realtime_array_accepts(type, value))
			hl_error("Array element type mismatch: %s -> %s", value->t->kind == HARRAY ? realtime_array_type_name(((varray *)value)->at)
				: realtime_array_type_name(value->t), realtime_array_type_name(nested));
		if (value != NULL)
			realtime_array_adopt((varray *)value, nested);
		element.pointer = value;
	} else if (hl_is_ptr(type) && !hl_is_dynamic(type))
		/* Strings and other headerless pointers are boxed as vdynamic; store the unboxed pointer. */
		element.pointer = hl_dyn_castp(&value, &hlt_dyn, type);
	else
		hl_write_dyn(&element, type, value, false);
	return element;
}

static void realtime_any_store(varray *array, int index, realtime_any_element element) {
	hl_gc_copy_values(realtime_any_slot(array, index), &element, hl_type_size(array->at),array->at);
}

static void realtime_any_reserve(varray *array, int size) {
	if (size > array->capacity)
		hl_array_reserve(array, size);
}

HL_PRIM vdynamic *HL_NAME(__array_get_any)( varray *array, int index ) {
	hl_array_check(array, index);
	return realtime_any_read(array, index);
}
DEFINE_PRIM(_DYN,__array_get_any,_ARR _I32);

HL_PRIM void HL_NAME(__array_set_any)( varray *array, int index, vdynamic *value ) {
	/* A write stays inside the array, as a read does (ADR 0031): `push` is what lengthens it. */
	hl_array_check(array, index);
	if (HL_NAME(__value_array_is)(array)) {
		if (!HL_NAME(__value_array_dynamic_accepts)(array, value)) hl_error_kind(HL_ERROR_INVALID_CAST, "Array element type mismatch");
		HL_NAME(__value_array_dynamic_store)(array, index, value);
		return;
	}
	realtime_any_element element = realtime_any_encode(array, value);
	realtime_any_store(array, index, element);
}
DEFINE_PRIM(_VOID,__array_set_any,_ARR _I32 _DYN);

HL_PRIM int HL_NAME(__array_push_any)( varray *array, vdynamic *value ) {
	if (HL_NAME(__value_array_is)(array)) {
		if (!HL_NAME(__value_array_dynamic_accepts)(array, value)) hl_error_kind(HL_ERROR_INVALID_CAST, "Array element type mismatch");
		HL_NAME(__value_array_dynamic_append)(array, value);
		return array->size;
	}
	realtime_any_element element = realtime_any_encode(array, value);
	realtime_any_reserve(array, array->size + 1);
	array->size++;
	realtime_any_store(array, array->size - 1, element);
	return array->size;
}
DEFINE_PRIM(_I32,__array_push_any,_ARR _DYN);

HL_PRIM int HL_NAME(__array_unshift_any)( varray *array, vdynamic *value ) {
	HL_NAME(__array_insert_any)(array, 0, value);
	return array->size;
}
DEFINE_PRIM(_I32,__array_unshift_any,_ARR _DYN);

HL_PRIM void HL_NAME(__array_insert_any)( varray *array, int position, vdynamic *value ) {
	if (HL_NAME(__value_array_is)(array)) {
		if (!HL_NAME(__value_array_dynamic_accepts)(array, value)) hl_error_kind(HL_ERROR_INVALID_CAST, "Array element type mismatch");
		HL_NAME(__value_array_dynamic_insert)(array, position, value);
		return;
	}
	realtime_any_element element = realtime_any_encode(array, value);
	if (position < 0) position += array->size;
	if (position < 0) position = 0;
	if (position > array->size) position = array->size;
	realtime_any_reserve(array, array->size + 1);
	int stride = hl_type_size(array->at);
	vbyte *values = hl_aptr(array, vbyte);
	hl_gc_move_values(values + (position + 1) * stride, values + position * stride, (size_t)(array->size - position) * stride,array->at);
	array->size++;
	realtime_any_store(array, position, element);
}
DEFINE_PRIM(_VOID,__array_insert_any,_ARR _I32 _DYN);

HL_PRIM vdynamic *HL_NAME(__array_pop_any)( varray *array ) {
	if (array->size <= 0)
		hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "Array.pop on an empty array");
	vdynamic *value = realtime_any_read(array, array->size - 1);
	if (HL_NAME(__value_array_is)(array)) {
		HL_NAME(__value_array_resize)(array, array->size - 1);
		return value;
	}
	array->size--;
	hl_gc_clear_values(realtime_any_slot(array, array->size), hl_type_size(array->at),array->at);
	return value;
}
DEFINE_PRIM(_DYN,__array_pop_any,_ARR);

HL_PRIM vdynamic *HL_NAME(__array_shift_any)( varray *array ) {
	if (array->size <= 0)
		hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "Array.shift on an empty array");
	vdynamic *value = realtime_any_read(array, 0);
	if (HL_NAME(__value_array_is)(array)) {
		HL_NAME(__value_array_splice)(array, 0, 1);
		return value;
	}
	int stride = hl_type_size(array->at);
	array->size--;
	hl_gc_move_values(hl_aptr(array, vbyte), hl_aptr(array, vbyte) + stride, (size_t)array->size * stride,array->at);
	hl_gc_clear_values(hl_aptr(array, vbyte) + array->size * stride, stride,array->at);
	return value;
}
DEFINE_PRIM(_DYN,__array_shift_any,_ARR);

/* Remove a known index without boxing or losing uninitialized value-array slots. */
HL_PRIM void HL_NAME(__array_remove_at_any)(varray *array, int index) {
	if (index < 0 || index >= array->size) hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "Array index out of bounds");
	if (HL_NAME(__value_array_is)(array)) {
		HL_NAME(__value_array_remove_at)(array, index);
		return;
	}
	int stride = hl_type_size(array->at);
	vbyte *values = hl_aptr(array, vbyte);
	hl_gc_move_values(values + index * stride, values + (index + 1) * stride, (size_t)(array->size - index - 1) * stride, array->at);
	array->size--;
	hl_gc_clear_values(values + array->size * stride, stride, array->at);
}
DEFINE_PRIM(_VOID,__array_remove_at_any,_ARR _I32);

/* Mixed storage concatenates into dynamic storage; equal storage keeps its element type. */
HL_PRIM varray *HL_NAME(__array_concat_any)( varray *left, varray *right ) {
	bool left_value = HL_NAME(__value_array_is)(left), right_value = HL_NAME(__value_array_is)(right);
	if (left_value && right_value && HL_NAME(__value_array_compatible)(left, right))
		return HL_NAME(__value_array_concat)(left, right);
	if (!left_value && !right_value && realtime_array_same_storage(left->at, right->at))
		return realtime_array_concat(left, right);
	varray *result = realtime_alloc_array(&hlt_dyn, left->size + right->size);
	vdynamic **values = hl_aptr(result, vdynamic *);
	for (int i = 0; i < left->size; i++) hl_gc_store_ref(&values[i],realtime_any_read(left, i),&hlt_dyn);
	for (int i = 0; i < right->size; i++) hl_gc_store_ref(&values[left->size + i],realtime_any_read(right, i),&hlt_dyn);
	return result;
}
DEFINE_PRIM(_ARR,__array_concat_any,_ARR _ARR);

HL_PRIM varray *HL_NAME(__array_copy_any)( varray *array ) {
	return HL_NAME(__value_array_is)(array) ? HL_NAME(__value_array_copy)(array) : realtime_array_copy(array);
}
DEFINE_PRIM(_ARR,__array_copy_any,_ARR);
HL_PRIM varray *HL_NAME(__array_slice_any)( varray *array, int start, int end ) {
	return HL_NAME(__value_array_is)(array) ? HL_NAME(__value_array_slice)(array, start, end) : realtime_array_slice(array, start, end);
}
DEFINE_PRIM(_ARR,__array_slice_any,_ARR _I32 _I32);
HL_PRIM varray *HL_NAME(__array_splice_any)( varray *array, int position, int length ) {
	return HL_NAME(__value_array_is)(array) ? HL_NAME(__value_array_splice)(array, position, length) : realtime_array_splice(array, position, length);
}
DEFINE_PRIM(_ARR,__array_splice_any,_ARR _I32 _I32);
HL_PRIM void HL_NAME(__array_reverse_any)( varray *array ) {
	if (HL_NAME(__value_array_is)(array)) HL_NAME(__value_array_reverse)(array); else realtime_array_reverse(array);
}
DEFINE_PRIM(_VOID,__array_reverse_any,_ARR);

HL_PRIM void HL_NAME(__array_resize_any)( varray *array, int length ) {
	if (HL_NAME(__value_array_is)(array)) {
		HL_NAME(__value_array_resize)(array, length);
		return;
	}
	if (length < 0)
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "Array.resize length must be non-negative");
	int old_length = array->size;
	realtime_any_reserve(array, length);
	int stride = hl_type_size(array->at);
	if (length != old_length)
		hl_gc_clear_values(hl_aptr(array, vbyte) + (length < old_length ? length : old_length) * stride,
			(size_t)(length > old_length ? length - old_length : old_length - length) * stride,array->at);
	array->size = length;
}
DEFINE_PRIM(_VOID,__array_resize_any,_ARR _I32);

HL_PRIM vstring *HL_NAME(__array_join_bytes)( varray *array, vstring *separator ) {
	vstring **values = hl_aptr(array,vstring*);
	int separators = array->size > 0 ? array->size - 1 : 0;
	int separator_units = realtime_text_units(separator);
	int64_t units64 = (int64_t)separator_units * (int64_t)separators;
	int64_t length64 = (int64_t)realtime_text_length(separator) * (int64_t)separators;
	for( int i = 0; i < array->size; i++ ) {
		units64 += realtime_text_units(values[i]);
		length64 += realtime_text_length(values[i]);
	}
	if( units64 >= 0x7FFFFFFF || length64 >= 0x7FFFFFFF )
		hl_error_kind(HL_ERROR_INVALID_LENGTH, "String is too large");
	realtime_unit *output;
	vstring *result = realtime_string_alloc((int)units64,(int)length64,&output);
	int offset = 0;
	for( int i = 0; i < array->size; i++ ) {
		if( i > 0 && separator_units > 0 ) {
			memcpy(output + offset, realtime_text_data(separator), separator_units * sizeof(realtime_unit));
			offset += separator_units;
		}
		int value_units = realtime_text_units(values[i]);
		if( value_units > 0 ) {
			memcpy(output + offset, realtime_text_data(values[i]), value_units * sizeof(realtime_unit));
			offset += value_units;
		}
	}
	return result;
}
DEFINE_PRIM(_STRING,__array_join_bytes,_ARR _STRING);

HL_PRIM void HL_NAME(array_int_init)( vobj *object ) {
	hl_gc_store_ref(array_int_storage(object),hl_alloc_bytes(0),&hlt_bytes);
	*array_int_length(object) = 0;
}
DEFINE_PRIM(_VOID,array_int_init,_OBJ(_BYTES _I32));

HL_PRIM void HL_NAME(array_int_push)( vobj *object, int value ) {
	int length = *array_int_length(object);
	vbyte *old_storage = *array_int_storage(object);
	vbyte *new_storage = hl_alloc_bytes((length + 1) * (int)sizeof(int));
	if (length > 0)
		hl_gc_copy_values(new_storage, old_storage, length * sizeof(int),&hlt_i32);
	((int *)new_storage)[length] = value;
	hl_gc_store_ref(array_int_storage(object),new_storage,&hlt_bytes);
	*array_int_length(object) = length + 1;
}
DEFINE_PRIM(_VOID,array_int_push,_OBJ(_BYTES _I32) _I32);

HL_PRIM int HL_NAME(array_int_get)( vobj *object, int index ) {
	int length = *array_int_length(object);
	if (index < 0 || index >= length)
		hl_error_kind(HL_ERROR_INDEX_OUT_OF_BOUNDS, "IntArray index out of bounds");
	return ((int *)*array_int_storage(object))[index];
}
DEFINE_PRIM(_I32,array_int_get,_OBJ(_BYTES _I32) _I32);

HL_PRIM int HL_NAME(array_int_length)( vobj *object ) {
	return *array_int_length(object);
}
DEFINE_PRIM(_I32,array_int_length,_OBJ(_BYTES _I32));

DEFINE_PRIM(_ARR,__array_copy_i32,_ARR);
DEFINE_PRIM(_ARR,__array_copy_i64,_ARR);
DEFINE_PRIM(_ARR,__array_copy_f64,_ARR);
DEFINE_PRIM(_ARR,__array_copy_f32,_ARR);
DEFINE_PRIM(_ARR,__array_copy_bytes,_ARR);
DEFINE_PRIM(_ARR,__array_copy_bool,_ARR);
DEFINE_PRIM(_ARR,__array_copy_ref,_ARR);
DEFINE_PRIM(_ARR,__array_concat_i32,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_concat_i64,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_concat_f64,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_concat_f32,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_concat_bytes,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_concat_bool,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_concat_ref,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_slice_i32,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_slice_i64,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_slice_f64,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_slice_f32,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_slice_bytes,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_slice_bool,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_slice_ref,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_i32,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_i64,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_f64,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_f32,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_bytes,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_bool,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_ref,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_index_of_i32,_ARR _I32);
DEFINE_PRIM(_I32,__array_index_of_i64,_ARR _I64);
DEFINE_PRIM(_I32,__array_index_of_f64,_ARR _F64);
DEFINE_PRIM(_I32,__array_index_of_f32,_ARR _F32);
DEFINE_PRIM(_I32,__array_index_of_bytes,_ARR _STRING);
DEFINE_PRIM(_I32,__array_index_of_bool,_ARR _BOOL);
DEFINE_PRIM(_I32,__array_index_of_ref,_ARR _DYN);
DEFINE_PRIM(_BOOL,__array_remove_i32,_ARR _I32);
DEFINE_PRIM(_BOOL,__array_remove_i64,_ARR _I64);
DEFINE_PRIM(_BOOL,__array_remove_f64,_ARR _F64);
DEFINE_PRIM(_BOOL,__array_remove_f32,_ARR _F32);
DEFINE_PRIM(_BOOL,__array_remove_bytes,_ARR _STRING);
DEFINE_PRIM(_BOOL,__array_remove_bool,_ARR _BOOL);
DEFINE_PRIM(_BOOL,__array_remove_ref,_ARR _DYN);
DEFINE_PRIM(_VOID,__array_reverse_i32,_ARR);
DEFINE_PRIM(_VOID,__array_reverse_i64,_ARR);
DEFINE_PRIM(_VOID,__array_reverse_f64,_ARR);
DEFINE_PRIM(_VOID,__array_reverse_f32,_ARR);
DEFINE_PRIM(_VOID,__array_reverse_bytes,_ARR);
DEFINE_PRIM(_VOID,__array_reverse_bool,_ARR);
DEFINE_PRIM(_VOID,__array_reverse_ref,_ARR);
DEFINE_PRIM(_I32,__array_push_i32,_ARR _I32);
DEFINE_PRIM(_I32,__array_unshift_i32,_ARR _I32);
DEFINE_PRIM(_VOID,__array_insert_i32,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_pop_i32,_ARR);
DEFINE_PRIM(_I32,__array_shift_i32,_ARR);
DEFINE_PRIM(_I32,__array_push_i64,_ARR _I64);
DEFINE_PRIM(_I32,__array_unshift_i64,_ARR _I64);
DEFINE_PRIM(_VOID,__array_insert_i64,_ARR _I32 _I64);
DEFINE_PRIM(_I64,__array_pop_i64,_ARR);
DEFINE_PRIM(_I64,__array_shift_i64,_ARR);
DEFINE_PRIM(_I32,__array_push_f64,_ARR _F64);
DEFINE_PRIM(_I32,__array_push_f32,_ARR _F32);
DEFINE_PRIM(_I32,__array_unshift_f64,_ARR _F64);
DEFINE_PRIM(_I32,__array_unshift_f32,_ARR _F32);
DEFINE_PRIM(_VOID,__array_insert_f64,_ARR _I32 _F64);
DEFINE_PRIM(_VOID,__array_insert_f32,_ARR _I32 _F32);
DEFINE_PRIM(_F64,__array_pop_f64,_ARR);
DEFINE_PRIM(_F32,__array_pop_f32,_ARR);
DEFINE_PRIM(_F64,__array_shift_f64,_ARR);
DEFINE_PRIM(_F32,__array_shift_f32,_ARR);
DEFINE_PRIM(_I32,__array_push_bytes,_ARR _STRING);
DEFINE_PRIM(_I32,__array_unshift_bytes,_ARR _STRING);
DEFINE_PRIM(_VOID,__array_insert_bytes,_ARR _I32 _STRING);
DEFINE_PRIM(_STRING,__array_pop_bytes,_ARR);
DEFINE_PRIM(_STRING,__array_shift_bytes,_ARR);
DEFINE_PRIM(_I32,__array_push_bool,_ARR _BOOL);
DEFINE_PRIM(_I32,__array_unshift_bool,_ARR _BOOL);
DEFINE_PRIM(_VOID,__array_insert_bool,_ARR _I32 _BOOL);
DEFINE_PRIM(_BOOL,__array_pop_bool,_ARR);
DEFINE_PRIM(_BOOL,__array_shift_bool,_ARR);
DEFINE_PRIM(_I32,__array_push_ref,_ARR _DYN);
DEFINE_PRIM(_I32,__array_unshift_ref,_ARR _DYN);
DEFINE_PRIM(_VOID,__array_insert_ref,_ARR _I32 _DYN);
DEFINE_PRIM(_DYN,__array_pop_ref,_ARR);
DEFINE_PRIM(_DYN,__array_shift_ref,_ARR);
DEFINE_PRIM(_VOID,__array_resize_i32,_ARR _I32);
DEFINE_PRIM(_VOID,__array_resize_i64,_ARR _I32);
DEFINE_PRIM(_VOID,__array_resize_f64,_ARR _I32);
DEFINE_PRIM(_VOID,__array_resize_f32,_ARR _I32);
DEFINE_PRIM(_VOID,__array_resize_bytes,_ARR _I32);
DEFINE_PRIM(_VOID,__array_resize_bool,_ARR _I32);
DEFINE_PRIM(_VOID,__array_resize_ref,_ARR _I32);

DEFINE_PRIM(_ARR,__array_copy_i8,_ARR);
DEFINE_PRIM(_ARR,__array_concat_i8,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_slice_i8,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_i8,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_index_of_i8,_ARR _I32);
DEFINE_PRIM(_BOOL,__array_remove_i8,_ARR _I32);
DEFINE_PRIM(_VOID,__array_reverse_i8,_ARR);
DEFINE_PRIM(_I32,__array_push_i8,_ARR _I32);
DEFINE_PRIM(_I32,__array_unshift_i8,_ARR _I32);
DEFINE_PRIM(_VOID,__array_insert_i8,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_pop_i8,_ARR);
DEFINE_PRIM(_I32,__array_shift_i8,_ARR);
DEFINE_PRIM(_VOID,__array_resize_i8,_ARR _I32);
DEFINE_PRIM(_ARR,__array_copy_u8,_ARR);
DEFINE_PRIM(_ARR,__array_concat_u8,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_slice_u8,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_u8,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_index_of_u8,_ARR _I32);
DEFINE_PRIM(_BOOL,__array_remove_u8,_ARR _I32);
DEFINE_PRIM(_VOID,__array_reverse_u8,_ARR);
DEFINE_PRIM(_I32,__array_push_u8,_ARR _I32);
DEFINE_PRIM(_I32,__array_unshift_u8,_ARR _I32);
DEFINE_PRIM(_VOID,__array_insert_u8,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_pop_u8,_ARR);
DEFINE_PRIM(_I32,__array_shift_u8,_ARR);
DEFINE_PRIM(_VOID,__array_resize_u8,_ARR _I32);
DEFINE_PRIM(_ARR,__array_copy_i16,_ARR);
DEFINE_PRIM(_ARR,__array_concat_i16,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_slice_i16,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_i16,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_index_of_i16,_ARR _I32);
DEFINE_PRIM(_BOOL,__array_remove_i16,_ARR _I32);
DEFINE_PRIM(_VOID,__array_reverse_i16,_ARR);
DEFINE_PRIM(_I32,__array_push_i16,_ARR _I32);
DEFINE_PRIM(_I32,__array_unshift_i16,_ARR _I32);
DEFINE_PRIM(_VOID,__array_insert_i16,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_pop_i16,_ARR);
DEFINE_PRIM(_I32,__array_shift_i16,_ARR);
DEFINE_PRIM(_VOID,__array_resize_i16,_ARR _I32);
DEFINE_PRIM(_ARR,__array_copy_u16,_ARR);
DEFINE_PRIM(_ARR,__array_concat_u16,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_slice_u16,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_u16,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_index_of_u16,_ARR _I32);
DEFINE_PRIM(_BOOL,__array_remove_u16,_ARR _I32);
DEFINE_PRIM(_VOID,__array_reverse_u16,_ARR);
DEFINE_PRIM(_I32,__array_push_u16,_ARR _I32);
DEFINE_PRIM(_I32,__array_unshift_u16,_ARR _I32);
DEFINE_PRIM(_VOID,__array_insert_u16,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_pop_u16,_ARR);
DEFINE_PRIM(_I32,__array_shift_u16,_ARR);
DEFINE_PRIM(_VOID,__array_resize_u16,_ARR _I32);
DEFINE_PRIM(_ARR,__array_copy_u32,_ARR);
DEFINE_PRIM(_ARR,__array_concat_u32,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_slice_u32,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_u32,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_index_of_u32,_ARR _I32);
DEFINE_PRIM(_BOOL,__array_remove_u32,_ARR _I32);
DEFINE_PRIM(_VOID,__array_reverse_u32,_ARR);
DEFINE_PRIM(_I32,__array_push_u32,_ARR _I32);
DEFINE_PRIM(_I32,__array_unshift_u32,_ARR _I32);
DEFINE_PRIM(_VOID,__array_insert_u32,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_pop_u32,_ARR);
DEFINE_PRIM(_I32,__array_shift_u32,_ARR);
DEFINE_PRIM(_VOID,__array_resize_u32,_ARR _I32);
DEFINE_PRIM(_ARR,__array_copy_u64,_ARR);
DEFINE_PRIM(_ARR,__array_concat_u64,_ARR _ARR);
DEFINE_PRIM(_ARR,__array_slice_u64,_ARR _I32 _I32);
DEFINE_PRIM(_ARR,__array_splice_u64,_ARR _I32 _I32);
DEFINE_PRIM(_I32,__array_index_of_u64,_ARR _I64);
DEFINE_PRIM(_BOOL,__array_remove_u64,_ARR _I64);
DEFINE_PRIM(_VOID,__array_reverse_u64,_ARR);
DEFINE_PRIM(_I32,__array_push_u64,_ARR _I64);
DEFINE_PRIM(_I32,__array_unshift_u64,_ARR _I64);
DEFINE_PRIM(_VOID,__array_insert_u64,_ARR _I32 _I64);
DEFINE_PRIM(_I64,__array_pop_u64,_ARR);
DEFINE_PRIM(_I64,__array_shift_u64,_ARR);
DEFINE_PRIM(_VOID,__array_resize_u64,_ARR _I32);
