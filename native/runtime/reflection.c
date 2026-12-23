#include "runtime.h"
#include "arrays.h"

extern vdynamic *hl_obj_get_field(vdynamic *object, int field);
extern bool hl_obj_has_field(vdynamic *object, int field);
extern bool hl_obj_delete_field(vdynamic *object, int field);
extern varray *hl_obj_fields(vdynamic *object);

extern vdynamic *hl_obj_copy(vdynamic *object);

static const uchar observable_state_name[] = {'$', 'h', 'a', 'x', 'e', 'o', 'n', 'O', 'b', 's', 'e', 'r', 'v', 'a', 'b', 'l', 'e', 'S', 't', 'a', 't', 'e', 0};

/* Copies the fields of a struct of `type` from `from` to `to`, new storage of that type; a packed field is a struct in place. */
static void reflect_copy_fields(hl_type *type, char *to, char *from) {
	hl_runtime_obj *layout = hl_get_obj_rt(type);
	int first = layout->nfields - type->obj->nfields;
	for (int index = 0; index < type->obj->nfields; index++) {
		hl_type *field = type->obj->fields[index].t;
		int offset = layout->fields_indexes[first + index];
		if (field->kind == HPACKED) reflect_copy_fields(field->tparam, to + offset, from + offset);
		else hl_gc_copy_values(to + offset, from + offset, hl_type_size(field), field);
	}
}

HL_PRIM vdynamic *HL_NAME(__reflect_copy)(vdynamic *object) {
	if (!object) return NULL;
	if (object->t->kind == HSTRUCT) {
		/* A struct has no header, so its Dynamic is a box that points to it: the copy is a struct of its own in a box of its own. */
		vdynamic *storage = hl_alloc_obj(object->t);
		reflect_copy_fields(object->t, (char *)storage, (char *)object->v.ptr);
		vdynamic *box = hl_alloc_dynamic(object->t);
		hl_gc_store_ref(&box->v.ptr, storage, object->t);
		return box;
	}
	if (object->t->kind != HOBJ) return hl_obj_copy(object);

	vdynamic *copy = (vdynamic *)hl_alloc_obj(object->t);
	for (hl_type *type = object->t; type; type = type->obj->super) {
		for (int index = 0; index < type->obj->nfields; index++) {
			hl_obj_field *field = &type->obj->fields[index];
			// Unnamed fields hold no value of the object's: interface caches, and the slots a live build reserves for
			// fields a patch adds, which are named once a patch gives them a field.
			if (field->hashed_name == 0 || field->hashed_name == hl_hash((vbyte *)observable_state_name)) continue;
			int name = field->hashed_name;
			hl_type *value_type = field->t;
			switch (value_type->kind) {
			case HUI8:
			case HUI16:
			case HENUMTAG:
			case HI32:
			case HBOOL:
				hl_dyn_seti(copy, name, value_type, hl_dyn_geti(object, name, value_type));
				break;
			case HI64:
				hl_dyn_seti64(copy, name, hl_dyn_geti64(object, name));
				break;
			case HF32:
				hl_dyn_setf(copy, name, hl_dyn_getf(object, name));
				break;
			case HF64:
				hl_dyn_setd(copy, name, hl_dyn_getd(object, name));
				break;
			default:
				hl_dyn_setp(copy, name, value_type, hl_dyn_getp(object, name, value_type));
				break;
			}
		}
	}
	return copy;
}
DEFINE_PRIM(_DYN,__reflect_copy,_DYN);

static hl_field_lookup *reflect_layout_field(vdynamic *object, int hfield);

/* The class instance `object` is, or NULL. */
static vdynamic *reflect_instance(vdynamic *object) {
	return object && object->t->kind == HOBJ ? object : NULL;
}

/* The hash of `$inline:<length>:<name>:<suffix>`, a slot's name as IrInlineValueLayout.slotName writes it. */
static int reflect_slot_hash(const uchar *name, int length, const char *suffix) {
	char digits[16];
	int count = snprintf(digits, sizeof(digits), "%d", length), suffix_length = (int)strlen(suffix);
	int total = 8 + count + 1 + length + 1 + suffix_length;
	uchar stack[128];
	uchar *text = total < 128 ? stack : (uchar *)malloc(sizeof(uchar) * (total + 1));
	int at = 0;
	for (const char *part = "$inline:"; *part; part++) text[at++] = (uchar)*part;
	for (int index = 0; index < count; index++) text[at++] = (uchar)digits[index];
	text[at++] = ':';
	for (int index = 0; index < length; index++) text[at++] = name[index];
	text[at++] = ':';
	for (int index = 0; index < suffix_length; index++) text[at++] = (uchar)suffix[index];
	text[at] = 0;
	int hash = hl_hash((vbyte *)text);
	if (text != stack) free(text);
	return hash;
}

/*
 * A nullable scalar field the compiler stores as a flag and a payload (ADR 0023), found by the field's name on the instance
 * `object` when it has no field of that name: the hashes of the flag and of the payload, and the payload's slot.
 */
static hl_field_lookup *reflect_split_field(vdynamic *object, const uchar *name, int length, int *present, int *payload) {
	if (!object) return NULL;
	*payload = reflect_slot_hash(name, length, "value");
	hl_field_lookup *slot = reflect_layout_field(object, *payload);
	if (!slot) return NULL;
	*present = reflect_slot_hash(name, length, "present");
	return reflect_layout_field(object, *present) ? slot : NULL;
}

/* Stores `value`, not null, into the field `field` of `object`, converted to the field's type. */
static void reflect_store(vdynamic *object, int field, vdynamic *value) {
	/* A sized integer's box stores the value it holds: a byte or a short as the Int it is, a UInt32 as the Int64 that
	   holds it, since its Int does not. */
	int64 sized;
	if (hl_is_flavored(value->t) && hl_integer_value(&value->v, value->t, &sized)) {
		if (value->t->kind == HI32)
			hl_dyn_seti64(object, field, sized);
		else
			hl_dyn_seti(object, field, &hlt_i32, (int)sized);
		return;
	}
	switch (value->t->kind) {
	case HUI8:
	case HUI16:
	case HENUMTAG:
	case HI32:
	case HBOOL: hl_dyn_seti(object, field, value->t, value->v.i); break;
	case HI64: hl_dyn_seti64(object, field, value->v.i64); break;
	case HF32: hl_dyn_setf(object, field, value->v.f); break;
	case HF64: hl_dyn_setd(object, field, value->v.d); break;
	case HBYTES:
	case HTYPE:
	case HREF:
	case HABSTRACT: hl_dyn_setp(object, field, value->t, value->v.ptr); break;
	case HSTRUCT: {
		/* A struct has no header, so its Dynamic is a box that points to it. A slot of the struct's own type takes the
		   struct, and any other field the box, whose type says what it holds. */
		hl_field_lookup *slot = reflect_layout_field(object, field);
		if (slot && slot->t->kind == HSTRUCT)
			hl_dyn_setp(object, field, value->t, value->v.ptr);
		else
			hl_dyn_setp(object, field, &hlt_dyn, value);
		break;
	}
	default: hl_dyn_setp(object, field, value->t, value); break;
	}
}

/* Resets the field `field` of `object`, whose slot is `slot`, to what a read of a deleted field gives: null, or zero for numbers. */
static void reflect_clear(vdynamic *object, int field, hl_field_lookup *slot) {
	switch (slot->t->kind) {
	case HUI8:
	case HUI16:
	case HENUMTAG:
	case HI32:
	case HBOOL: hl_dyn_seti(object, field, slot->t, 0); break;
	case HI64: hl_dyn_seti64(object, field, 0); break;
	case HF32: hl_dyn_setf(object, field, 0); break;
	case HF64: hl_dyn_setd(object, field, 0); break;
	default: hl_dyn_setp(object, field, slot->t, NULL); break;
	}
}

HL_PRIM vdynamic *HL_NAME(__reflect_field)(vdynamic *object, vstring *name) {
	if (!name) return NULL;
	const uchar *text = hx_string_ustr(name);
	int field = hl_hash((vbyte *)text);
	vdynamic *value = hl_obj_get_field(object, field);
	vdynamic *instance = reflect_instance(object);
	int present, payload;
	if (value || !instance || reflect_layout_field(instance, field)) return value;
	if (!reflect_split_field(instance, text, ustrlen(text), &present, &payload)) return NULL;
	return hl_dyn_geti(instance, present, &hlt_bool) ? hl_obj_get_field(instance, payload) : NULL;
}
DEFINE_PRIM(_DYN,__reflect_field,_DYN _STRING);

/* The method `name` of `object`, bound to it, or NULL: the slow path of an interface call whose receiver the dispatch entry does not
   know (IrInterfaceDispatch), an object of another module, which a reloaded program was handed. */
HL_PRIM vdynamic *HL_NAME(__interface_method)(vdynamic *object, vstring *name) {
	if (!object || !name) return NULL;
	return hl_obj_get_field(object, hl_hash((vbyte *)hx_string_ustr(name)));
}
DEFINE_PRIM(_DYN,__interface_method,_DYN _STRING);

HL_PRIM void HL_NAME(__reflect_set_field)(vdynamic *object, vstring *name,
		vdynamic *value) {
	// As HashLink's own field store (hl_obj_set_field): a null object is a null access.
	if (!object) hl_null_access();
	if (!name) hl_error("Null field name");
	const uchar *text = hx_string_ustr(name);
	int field = hl_hash((vbyte *)text);
	vdynamic *instance = reflect_instance(object);
	int present, payload;
	hl_field_lookup *slot;
	if (instance && !reflect_layout_field(instance, field)
		&& (slot = reflect_split_field(instance, text, ustrlen(text), &present, &payload)) != NULL) {
		hl_dyn_seti(instance, present, &hlt_bool, value != NULL);
		if (value) reflect_store(instance, payload, value);
		else reflect_clear(instance, payload, slot);
		return;
	}
	if (!value) {
		hl_dyn_setp(object, field, &hlt_dyn, NULL);
		return;
	}
	reflect_store(object, field, value);
}
DEFINE_PRIM(_VOID,__reflect_set_field,_DYN _STRING _DYN);

HL_PRIM bool HL_NAME(__reflect_has_field)(vdynamic *object, vstring *name) {
	if (!name) return false;
	const uchar *text = hx_string_ustr(name);
	if (hl_obj_has_field(object, hl_hash((vbyte *)text))) return true;
	int present, payload;
	return reflect_split_field(reflect_instance(object), text, ustrlen(text), &present, &payload) != NULL;
}
DEFINE_PRIM(_BOOL,__reflect_has_field,_DYN _STRING);

/* The data field `hfield` of a fixed-layout object (a class instance or a typed anonymous record), if any. */
static hl_field_lookup *reflect_layout_field(vdynamic *object, int hfield) {
	if (!object || (object->t->kind != HOBJ && object->t->kind != HSTRUCT)) return NULL;
	hl_runtime_obj *rt = hl_get_obj_rt(object->t);
	while (rt) {
		hl_field_lookup *found = hl_lookup_find(rt->lookup, rt->nlookup, hfield);
		if (found) return found->field_index >= 0 ? found : NULL; /* Negative indices are methods. */
		rt = rt->parent;
	}
	return NULL;
}

/*
 * Dynamic objects lose the field. A fixed-layout object cannot drop a slot, so
 * its field is reset to the value a read of a deleted field gives on HashLink
 * (null, or zero for plain numbers) and the call still reports success;
 * Reflect.hasField keeps reporting the slot.
 */
HL_PRIM bool HL_NAME(__reflect_delete_field)(vdynamic *object, vstring *name) {
	if (!name) return false;
	const uchar *text = hx_string_ustr(name);
	int field = hl_hash((vbyte *)text);
	if (hl_obj_delete_field(object, field)) return true;
	hl_field_lookup *slot = reflect_layout_field(object, field);
	if (slot) {
		reflect_clear(object, field, slot);
		return true;
	}
	vdynamic *instance = reflect_instance(object);
	int present, payload;
	slot = reflect_split_field(instance, text, ustrlen(text), &present, &payload);
	if (!slot) return false;
	hl_dyn_seti(instance, present, &hlt_bool, 0);
	reflect_clear(instance, payload, slot);
	return true;
}
DEFINE_PRIM(_BOOL,__reflect_delete_field,_DYN _STRING);

HL_PRIM int HL_NAME(__reflect_field_count)(vdynamic *object) {
	varray *fields = hl_obj_fields(object);
	return fields ? fields->size : 0;
}
DEFINE_PRIM(_I32,__reflect_field_count,_DYN);

HL_PRIM vstring *HL_NAME(__reflect_field_name)(vdynamic *object, int index) {
	varray *fields = hl_obj_fields(object);
	if (!fields || index < 0 || index >= fields->size) return NULL;
	uchar *name = hl_aptr(fields, uchar *)[index];
	if (name == NULL) return NULL;
	// A split nullable scalar field (ADR 0023) is listed once, by its own name: its payload slot names it, its flag is not listed.
	const uchar *prefix = USTR("$inline:");
	int at = 0;
	while (prefix[at] && name[at] == prefix[at]) at++;
	if (prefix[at]) return hx_string_of_ustr(name);
	int length = 0;
	while (name[at] >= '0' && name[at] <= '9') length = length * 10 + (name[at++] - '0');
	if (name[at] != ':' || ustrlen(name + at + 1) < length + 1 || name[at + 1 + length] != ':')
		return hx_string_of_ustr(name);
	const uchar *source = name + at + 1, *suffix = source + length + 1;
	int present, payload;
	vdynamic *instance = reflect_instance(object);
	if (!reflect_split_field(instance, source, length, &present, &payload)) return hx_string_of_ustr(name);
	if (ucmp(suffix, USTR("value")) == 0) return hx_string_of_ustr_units(source, length);
	return ucmp(suffix, USTR("present")) == 0 ? NULL : hx_string_of_ustr(name);
}
DEFINE_PRIM(_STRING,__reflect_field_name,_DYN _I32);

/* The qualified class name of an object (the declaring module for a main class), or NULL for a closure, a value or a record. */
HL_PRIM vstring *HL_NAME(__reflect_class_name)(vdynamic *object) {
	if (!object) return NULL;
	hl_type *type = object->t;
	if (type->kind != HOBJ || !type->obj || !type->obj->name) return NULL;
	return hx_string_of_ustr(type->obj->name);
}
DEFINE_PRIM(_STRING,__reflect_class_name,_DYN);

HL_PRIM vdynamic *HL_NAME(__reflect_dynamic_object)(void) {
	return (vdynamic *)hl_alloc_dynobj();
}
DEFINE_PRIM(_DYN,__reflect_dynamic_object,_NO_ARG);

HL_PRIM bool HL_NAME(__reflect_is_function)(vdynamic *value) {
	return value && (value->t->kind == HFUN || value->t->kind == HMETHOD);
}
DEFINE_PRIM(_BOOL,__reflect_is_function,_DYN);

HL_PRIM bool HL_NAME(__reflect_is_enum)(vdynamic *value) {
	return value && value->t->kind == HENUM;
}
DEFINE_PRIM(_BOOL,__reflect_is_enum,_DYN);

HL_PRIM bool HL_NAME(__reflect_is_object)(vdynamic *value) {
	if (!value || hx_is_string(value)) return false;
	switch (value->t->kind) {
	case HOBJ:
	case HARRAY:
	case HTYPE:
	case HDYNOBJ:
	case HENUM:
	case HSTRUCT:
		return true;
	default:
		return false;
	}
}
DEFINE_PRIM(_BOOL,__reflect_is_object,_DYN);

HL_PRIM vdynamic *HL_NAME(__reflect_array_get)(vdynamic *value, int index) {
	if (!value || value->t->kind != HARRAY) hl_error("Value is not an array");
	varray *array = (varray *)value;
	hl_array_check(array, index);
	return hx_any_read(array, index);
}
DEFINE_PRIM(_DYN,__reflect_array_get,_DYN _I32);

HL_PRIM int HL_NAME(__reflect_array_length)(vdynamic *value) {
	if (!value || value->t->kind != HARRAY) hl_error("Value is not an array");
	return ((varray *)value)->size;
}
DEFINE_PRIM(_I32,__reflect_array_length,_DYN);

HL_PRIM int HL_NAME(__json_value_kind)(vdynamic *value) {
	if (!value) return 0;
	if (hx_is_string(value)) return 1;
	switch (value->t->kind) {
	case HBYTES: return 1;
	case HBOOL: return 2;
	case HUI8:
	case HUI16:
	case HI32:
	case HI64: return 3;
	case HF32:
	case HF64: return 4;
	case HARRAY: return 5;
	case HFUN:
	case HMETHOD: return 6;
	default: return 7;
	}
}
DEFINE_PRIM(_I32,__json_value_kind,_DYN);
