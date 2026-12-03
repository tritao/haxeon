#include "runtime.h"
#include "arrays.h"

extern vdynamic *hl_obj_get_field(vdynamic *object, int field);
extern bool hl_obj_has_field(vdynamic *object, int field);
extern bool hl_obj_delete_field(vdynamic *object, int field);
extern varray *hl_obj_fields(vdynamic *object);

extern vdynamic *hl_obj_copy(vdynamic *object);

static const uchar observable_state_name[] = {'$', 'h', 'a', 'x', 'e', 'o', 'n', 'O', 'b', 's', 'e', 'r', 'v', 'a', 'b', 'l', 'e', 'S', 't', 'a', 't', 'e', 0};

HL_PRIM vdynamic *HL_NAME(__reflect_copy)(vdynamic *object) {
	if (!object) return NULL;
	if (object->t->kind == HVIRTUAL && ((vvirtual *)object)->value)
		return HL_NAME(__reflect_copy)(((vvirtual *)object)->value);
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

HL_PRIM vdynamic *HL_NAME(__reflect_field)(vdynamic *object, vstring *name) {
	return name ? hl_obj_get_field(object, hl_hash((vbyte *)realtime_string_ustr(name))) : NULL;
}
DEFINE_PRIM(_DYN,__reflect_field,_DYN _STRING);

HL_PRIM void HL_NAME(__reflect_set_field)(vdynamic *object, vstring *name,
		vdynamic *value) {
	// As HashLink's own field store (hl_obj_set_field): a null object is a null access.
	if (!object) hl_null_access();
	if (!name) hl_error("Null field name");
	int field = hl_hash((vbyte *)realtime_string_ustr(name));
	if (!value) {
		hl_dyn_setp(object, field, &hlt_dyn, NULL);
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
	default: hl_dyn_setp(object, field, value->t, value); break;
	}
}
DEFINE_PRIM(_VOID,__reflect_set_field,_DYN _STRING _DYN);

HL_PRIM bool HL_NAME(__reflect_has_field)(vdynamic *object, vstring *name) {
	return name && hl_obj_has_field(object, hl_hash((vbyte *)realtime_string_ustr(name)));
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
	int field = hl_hash((vbyte *)realtime_string_ustr(name));
	if (hl_obj_delete_field(object, field)) return true;
	hl_field_lookup *slot = reflect_layout_field(object, field);
	if (!slot) return false;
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
	return name == NULL ? NULL : realtime_string_of_ustr(name);
}
DEFINE_PRIM(_STRING,__reflect_field_name,_DYN _I32);

/* The qualified class name of an object (the declaring module for a main class), or NULL for a closure, a value or a record. */
HL_PRIM vstring *HL_NAME(__reflect_class_name)(vdynamic *object) {
	if (!object) return NULL;
	hl_type *type = object->t;
	if (type->kind == HVIRTUAL && ((vvirtual *)object)->value) type = ((vvirtual *)object)->value->t;
	if (type->kind != HOBJ || !type->obj || !type->obj->name) return NULL;
	return realtime_string_of_ustr(type->obj->name);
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
	if (!value || realtime_is_string(value)) return false;
	switch (value->t->kind) {
	case HOBJ:
	case HARRAY:
	case HTYPE:
	case HVIRTUAL:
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
	return realtime_any_read(array, index);
}
DEFINE_PRIM(_DYN,__reflect_array_get,_DYN _I32);

HL_PRIM int HL_NAME(__reflect_array_length)(vdynamic *value) {
	if (!value || value->t->kind != HARRAY) hl_error("Value is not an array");
	return ((varray *)value)->size;
}
DEFINE_PRIM(_I32,__reflect_array_length,_DYN);

HL_PRIM int HL_NAME(__json_value_kind)(vdynamic *value) {
	if (!value) return 0;
	if (realtime_is_string(value)) return 1;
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
