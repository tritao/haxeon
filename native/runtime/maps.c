#include "runtime.h"
#include "arrays.h"

/* HashLink's maps (std/maps.c in libhl), which the typed map natives here specialize. */
typedef struct hl_map_walk hl_map_walk;
extern hl_map_walk *hl_map_walk_alloc( void );
extern hl_map_walk *hl_map_walk_moved( hl_map_walk *walk, int ndrops );
extern void hl_map_walk_drop( hl_map_walk *walk, int index, int position );
extern hl_map_walk *hl_map_walk_cleared( hl_map_walk *walk );
extern int hl_map_walk_translate( hl_map_walk *walk, int position );
extern hl_map_walk *hl_map_walk_successor( hl_map_walk *walk );

typedef struct realtime_string_map realtime_string_map;
extern realtime_string_map *hl_hsalloc( void );
extern void hl_hsset( realtime_string_map *map, vstring *key, vdynamic *value );
extern bool hl_hsexists( realtime_string_map *map, vstring *key );
extern vdynamic *hl_hsget( realtime_string_map *map, vstring *key );
extern varray *hl_hskeys( realtime_string_map *map );
extern varray *hl_hsvalues( realtime_string_map *map );
extern int hl_hssize( realtime_string_map *map );
extern bool hl_hsremove( realtime_string_map *map, vstring *key );
extern void hl_hsclear( realtime_string_map *map );
extern realtime_string_map *hl_hscopy( realtime_string_map *map );
extern hl_map_walk *hl_hswalk( realtime_string_map *map );
extern int hl_hsend( realtime_string_map *map );
extern int hl_hsnext( realtime_string_map *map, hl_map_walk *walk, int from, int end );
extern vstring *hl_hskey( realtime_string_map *map, int index );
extern vdynamic *hl_hsvalue( realtime_string_map *map, int index );
extern realtime_string_map *hl_hss_alloc( void );
extern void hl_hss_set( realtime_string_map *map, vstring *key, int64 value );
extern bool hl_hss_exists( realtime_string_map *map, vstring *key );
extern int hl_hss_index( realtime_string_map *map, vstring *key );
extern int64 hl_hss_value( realtime_string_map *map, int index );
extern varray *hl_hss_keys( realtime_string_map *map );
extern varray *hl_hss_values( realtime_string_map *map, hl_type *type );
extern int hl_hss_size( realtime_string_map *map );
extern bool hl_hss_remove( realtime_string_map *map, vstring *key );
extern void hl_hss_clear( realtime_string_map *map );
extern realtime_string_map *hl_hss_copy( realtime_string_map *map );
extern hl_map_walk *hl_hss_walk( realtime_string_map *map );
extern int hl_hss_end( realtime_string_map *map );
extern int hl_hss_next( realtime_string_map *map, hl_map_walk *walk, int from, int end );
extern vstring *hl_hss_key( realtime_string_map *map, int index );

typedef struct realtime_int_map realtime_int_map;
extern realtime_int_map *hl_hialloc( void );
extern void hl_hiset( realtime_int_map *map, int key, vdynamic *value );
extern bool hl_hiexists( realtime_int_map *map, int key );
extern vdynamic *hl_higet( realtime_int_map *map, int key );
extern varray *hl_hikeys( realtime_int_map *map );
extern varray *hl_hivalues( realtime_int_map *map );
extern int hl_hisize( realtime_int_map *map );
extern bool hl_hiremove( realtime_int_map *map, int key );
extern void hl_hiclear( realtime_int_map *map );
extern realtime_int_map *hl_hicopy( realtime_int_map *map );
extern hl_map_walk *hl_hiwalk( realtime_int_map *map );
extern int hl_hiend( realtime_int_map *map );
extern int hl_hinext( realtime_int_map *map, hl_map_walk *walk, int from, int end );
extern int hl_hikey( realtime_int_map *map, int index );
extern vdynamic *hl_hivalue( realtime_int_map *map, int index );
extern realtime_int_map *hl_his_alloc( void );
extern void hl_his_set( realtime_int_map *map, int key, int64 value );
extern bool hl_his_exists( realtime_int_map *map, int key );
extern int hl_his_index( realtime_int_map *map, int key );
extern int64 hl_his_value( realtime_int_map *map, int index );
extern varray *hl_his_keys( realtime_int_map *map );
extern varray *hl_his_values( realtime_int_map *map, hl_type *type );
extern int hl_his_size( realtime_int_map *map );
extern bool hl_his_remove( realtime_int_map *map, int key );
extern void hl_his_clear( realtime_int_map *map );
extern realtime_int_map *hl_his_copy( realtime_int_map *map );
extern hl_map_walk *hl_his_walk( realtime_int_map *map );
extern int hl_his_end( realtime_int_map *map );
extern int hl_his_next( realtime_int_map *map, hl_map_walk *walk, int from, int end );
extern int hl_his_key( realtime_int_map *map, int index );

/* A native map boxed as Dynamic prints as a map does, `[key => value, ...]` (`ValueText.ofEntries`), not as the VM prints
   an abstract. Its abstract's name says how it keeps its keys and values; every value is a Dynamic or a scalar. */
typedef struct {
	const char *name;
	bool stringKeys;
	hl_type *scalarValues; /* NULL for a map of Dynamic values */
} realtime_map_kind;

static realtime_map_kind realtime_map_kinds[] = {
	{"map_string_i32", true, &hlt_i32}, {"map_string_i64", true, &hlt_i64}, {"map_string_bool", true, &hlt_bool},
	{"map_string_f64", true, &hlt_f64}, {"map_string_bytes", true, NULL}, {"map_string_ref", true, NULL},
	{"map_int_i32", false, &hlt_i32}, {"map_int_i64", false, &hlt_i64}, {"map_int_bool", false, &hlt_bool},
	{"map_int_f64", false, &hlt_f64}, {"map_int_bytes", false, NULL}, {"map_int_ref", false, NULL},
};

static bool realtime_name_is( const uchar *name, const char *expected ) {
	while( *expected && *name == (uchar)*expected ) { name++; expected++; }
	return *expected == 0 && *name == 0;
}

static bool realtime_map_text( hl_buffer *b, vdynamic *v ) {
	if( v->t->kind != HABSTRACT || v->v.ptr == NULL ) return false;
	realtime_map_kind *kind = NULL;
	for( int i = 0; i < (int)(sizeof(realtime_map_kinds) / sizeof(realtime_map_kinds[0])); i++ )
		if( realtime_name_is(v->t->abs_name, realtime_map_kinds[i].name) ) { kind = &realtime_map_kinds[i]; break; }
	if( kind == NULL ) return false;
	varray *keys, *values;
	if( kind->stringKeys ) {
		realtime_string_map *map = (realtime_string_map *)v->v.ptr;
		keys = kind->scalarValues ? hl_hss_keys(map) : hl_hskeys(map);
		values = kind->scalarValues ? hl_hss_values(map, kind->scalarValues) : hl_hsvalues(map);
	} else {
		realtime_int_map *map = (realtime_int_map *)v->v.ptr;
		keys = kind->scalarValues ? hl_his_keys(map) : hl_hikeys(map);
		values = kind->scalarValues ? hl_his_values(map, kind->scalarValues) : hl_hivalues(map);
	}
	hl_buffer_char(b, '[');
	for( int i = 0; i < keys->size; i++ ) {
		if( i > 0 ) hl_buffer_cstr(b, ", ");
		hl_buffer_val(b, realtime_any_read(keys, i));
		hl_buffer_cstr(b, " => ");
		hl_buffer_val(b, realtime_any_read(values, i));
	}
	hl_buffer_char(b, ']');
	return true;
}

/* Installs the map printer when the first map is made: no map can be printed before one exists. */
static void realtime_map_text_ready( void ) {
	if( hl_setup.value_text == NULL ) hl_setup.value_text = realtime_map_text;
}

/* Scalar values (Int, Int64, Bool, Float) are kept unboxed in the VM's scalar-valued maps (hl_hss_, hl_his_), 64 bits
   each: an Int or a Bool widened, a Float by its bits. Compiled code looks a key up with `index`, then reads the value of
   the entry found with `value`, so no lookup boxes. `get` boxes the value it finds, for bytecode built before `index`.
   String maps (hl_hs, hl_hss_) keep the key Strings themselves, so a key listing is an array of those Strings.
   A loop walks the entries in place: it takes the map's `walk` record and `end` once, then `next` gives each entry's
   position, read with `key` and `value`. When `next` says entries moved, the loop translates its position and end
   through the record with `__walk_translate` and moves on with `__walk_successor` (the VM's walk, in maps.c). */

static int64 realtime_map_f64_bits( double value ) {
	int64 bits;
	memcpy(&bits, &value, sizeof(bits));
	return bits;
}

static double realtime_map_f64_value( int64 bits ) {
	double value;
	memcpy(&value, &bits, sizeof(value));
	return value;
}

#define REALTIME_MAP_I32_STORE(value) ((int64)(value))
#define REALTIME_MAP_I32_LOAD(bits) ((int)(bits))
#define REALTIME_MAP_I64_STORE(value) ((int64)(value))
#define REALTIME_MAP_I64_LOAD(bits) ((int64)(bits))
#define REALTIME_MAP_BOOL_STORE(value) ((int64)((value) ? 1 : 0))
#define REALTIME_MAP_BOOL_LOAD(bits) ((bits) != 0)
#define REALTIME_MAP_F64_STORE(value) realtime_map_f64_bits(value)
#define REALTIME_MAP_F64_LOAD(bits) realtime_map_f64_value(bits)

#define DEFINE_STRING_SCALAR_MAP(SUFFIX, VALUE_TYPE, CODEC, VALUE_HLTYPE) \
HL_PRIM realtime_string_map *HL_NAME(__map_string_##SUFFIX##_alloc)( void ) { realtime_map_text_ready(); return hl_hss_alloc(); } \
HL_PRIM void HL_NAME(__map_string_##SUFFIX##_set)( realtime_string_map *map, vstring *key, VALUE_TYPE value ) { \
	hl_hss_set(map, key, REALTIME_MAP_##CODEC##_STORE(value)); \
} \
HL_PRIM bool HL_NAME(__map_string_##SUFFIX##_exists)( realtime_string_map *map, vstring *key ) { return hl_hss_exists(map, key); } \
HL_PRIM int HL_NAME(__map_string_##SUFFIX##_index)( realtime_string_map *map, vstring *key ) { return hl_hss_index(map, key); } \
HL_PRIM VALUE_TYPE HL_NAME(__map_string_##SUFFIX##_value)( realtime_string_map *map, int index ) { \
	return REALTIME_MAP_##CODEC##_LOAD(hl_hss_value(map, index)); \
} \
HL_PRIM vdynamic *HL_NAME(__map_string_##SUFFIX##_get)( realtime_string_map *map, vstring *key ) { \
	int index = hl_hss_index(map, key); \
	if( index < 0 ) return NULL; \
	VALUE_TYPE value = REALTIME_MAP_##CODEC##_LOAD(hl_hss_value(map, index)); \
	return hl_make_dyn(&value, &VALUE_HLTYPE); \
} \
HL_PRIM varray *HL_NAME(__map_string_##SUFFIX##_keys)( realtime_string_map *map ) { return hl_hss_keys(map); } \
HL_PRIM varray *HL_NAME(__map_string_##SUFFIX##_values)( realtime_string_map *map ) { return hl_hss_values(map, &VALUE_HLTYPE); } \
HL_PRIM bool HL_NAME(__map_string_##SUFFIX##_remove)( realtime_string_map *map, vstring *key ) { return hl_hss_remove(map, key); } \
HL_PRIM void HL_NAME(__map_string_##SUFFIX##_clear)( realtime_string_map *map ) { hl_hss_clear(map); } \
HL_PRIM realtime_string_map *HL_NAME(__map_string_##SUFFIX##_copy)( realtime_string_map *map ) { return hl_hss_copy(map); } \
HL_PRIM int HL_NAME(__map_string_##SUFFIX##_size)( realtime_string_map *map ) { return hl_hss_size(map); } \
HL_PRIM hl_map_walk *HL_NAME(__map_string_##SUFFIX##_walk)( realtime_string_map *map ) { return hl_hss_walk(map); } \
HL_PRIM int HL_NAME(__map_string_##SUFFIX##_end)( realtime_string_map *map ) { return hl_hss_end(map); } \
HL_PRIM int HL_NAME(__map_string_##SUFFIX##_next)( realtime_string_map *map, hl_map_walk *walk, int from, int end ) { return hl_hss_next(map, walk, from, end); } \
HL_PRIM vstring *HL_NAME(__map_string_##SUFFIX##_key)( realtime_string_map *map, int index ) { return hl_hss_key(map, index); }

DEFINE_STRING_SCALAR_MAP(i32, int, I32, hlt_i32)
DEFINE_STRING_SCALAR_MAP(i64, int64_t, I64, hlt_i64)
DEFINE_STRING_SCALAR_MAP(bool, bool, BOOL, hlt_bool)
DEFINE_STRING_SCALAR_MAP(f64, double, F64, hlt_f64)

#undef DEFINE_STRING_SCALAR_MAP

HL_PRIM realtime_string_map *HL_NAME(__map_string_bytes_alloc)( void ) { realtime_map_text_ready(); return hl_hsalloc(); }
DEFINE_PRIM(_ABSTRACT(map_string_bytes),__map_string_bytes_alloc,_NO_ARG);
HL_PRIM void HL_NAME(__map_string_bytes_set)( realtime_string_map *map, vstring *key, vstring *value ) {
	hl_hsset(map, key, (vdynamic *)value);
}
DEFINE_PRIM(_VOID,__map_string_bytes_set,_ABSTRACT(map_string_bytes) _STRING _STRING);
HL_PRIM bool HL_NAME(__map_string_bytes_exists)( realtime_string_map *map, vstring *key ) { return hl_hsexists(map, key); }
DEFINE_PRIM(_BOOL,__map_string_bytes_exists,_ABSTRACT(map_string_bytes) _STRING);
HL_PRIM vdynamic *HL_NAME(__map_string_bytes_get)( realtime_string_map *map, vstring *key ) { return hl_hsget(map, key); }
DEFINE_PRIM(_DYN,__map_string_bytes_get,_ABSTRACT(map_string_bytes) _STRING);
HL_PRIM varray *HL_NAME(__map_string_bytes_keys)( realtime_string_map *map ) { return hl_hskeys(map); }
DEFINE_PRIM(_ARR,__map_string_bytes_keys,_ABSTRACT(map_string_bytes));
HL_PRIM varray *HL_NAME(__map_string_bytes_values)( realtime_string_map *map ) { return realtime_typed_values(hl_hsvalues(map), hl_string_type); }
DEFINE_PRIM(_ARR,__map_string_bytes_values,_ABSTRACT(map_string_bytes));
HL_PRIM bool HL_NAME(__map_string_bytes_remove)( realtime_string_map *map, vstring *key ) { return hl_hsremove(map, key); }
DEFINE_PRIM(_BOOL,__map_string_bytes_remove,_ABSTRACT(map_string_bytes) _STRING);
HL_PRIM void HL_NAME(__map_string_bytes_clear)( realtime_string_map *map ) { hl_hsclear(map); }
DEFINE_PRIM(_VOID,__map_string_bytes_clear,_ABSTRACT(map_string_bytes));
HL_PRIM realtime_string_map *HL_NAME(__map_string_bytes_copy)( realtime_string_map *map ) { return hl_hscopy(map); }
DEFINE_PRIM(_ABSTRACT(map_string_bytes),__map_string_bytes_copy,_ABSTRACT(map_string_bytes));
HL_PRIM int HL_NAME(__map_string_bytes_size)( realtime_string_map *map ) { return hl_hssize(map); }
DEFINE_PRIM(_I32,__map_string_bytes_size,_ABSTRACT(map_string_bytes));
HL_PRIM hl_map_walk *HL_NAME(__map_string_bytes_walk)( realtime_string_map *map ) { return hl_hswalk(map); }
DEFINE_PRIM(_ABSTRACT(map_walk),__map_string_bytes_walk,_ABSTRACT(map_string_bytes));
HL_PRIM int HL_NAME(__map_string_bytes_end)( realtime_string_map *map ) { return hl_hsend(map); }
DEFINE_PRIM(_I32,__map_string_bytes_end,_ABSTRACT(map_string_bytes));
HL_PRIM int HL_NAME(__map_string_bytes_next)( realtime_string_map *map, hl_map_walk *walk, int from, int end ) { return hl_hsnext(map, walk, from, end); }
DEFINE_PRIM(_I32,__map_string_bytes_next,_ABSTRACT(map_string_bytes) _ABSTRACT(map_walk) _I32 _I32);
HL_PRIM vstring *HL_NAME(__map_string_bytes_key)( realtime_string_map *map, int index ) { return hl_hskey(map, index); }
DEFINE_PRIM(_STRING,__map_string_bytes_key,_ABSTRACT(map_string_bytes) _I32);
HL_PRIM vstring *HL_NAME(__map_string_bytes_value)( realtime_string_map *map, int index ) { return (vstring *)hl_hsvalue(map, index); }
DEFINE_PRIM(_STRING,__map_string_bytes_value,_ABSTRACT(map_string_bytes) _I32);

#define DEFINE_STRING_REF_MAP() \
HL_PRIM realtime_string_map *HL_NAME(__map_string_ref_alloc)( void ) { realtime_map_text_ready(); return hl_hsalloc(); } \
DEFINE_PRIM(_ABSTRACT(map_string_ref),__map_string_ref_alloc,_NO_ARG);
HL_PRIM void HL_NAME(__map_string_ref_set)( realtime_string_map *map, vstring *key, void *value ) { \
	hl_hsset(map, key, (vdynamic *)value); \
} \
DEFINE_PRIM(_VOID,__map_string_ref_set,_ABSTRACT(map_string_ref) _STRING _DYN);
HL_PRIM bool HL_NAME(__map_string_ref_exists)( realtime_string_map *map, vstring *key ) { return hl_hsexists(map, key); } \
DEFINE_PRIM(_BOOL,__map_string_ref_exists,_ABSTRACT(map_string_ref) _STRING);
HL_PRIM vdynamic *HL_NAME(__map_string_ref_get)( realtime_string_map *map, vstring *key ) { \
	vdynamic *dynamic = hl_hsget(map, key); \
	return dynamic; \
} \
DEFINE_PRIM(_DYN,__map_string_ref_get,_ABSTRACT(map_string_ref) _STRING);
HL_PRIM varray *HL_NAME(__map_string_ref_keys)( realtime_string_map *map ) { return hl_hskeys(map); } \
DEFINE_PRIM(_ARR,__map_string_ref_keys,_ABSTRACT(map_string_ref));
HL_PRIM varray *HL_NAME(__map_string_ref_values)( realtime_string_map *map ) { return hl_hsvalues(map); } \
DEFINE_PRIM(_ARR,__map_string_ref_values,_ABSTRACT(map_string_ref));
HL_PRIM bool HL_NAME(__map_string_ref_remove)( realtime_string_map *map, vstring *key ) { return hl_hsremove(map, key); } \
DEFINE_PRIM(_BOOL,__map_string_ref_remove,_ABSTRACT(map_string_ref) _STRING);
HL_PRIM void HL_NAME(__map_string_ref_clear)( realtime_string_map *map ) { hl_hsclear(map); } \
DEFINE_PRIM(_VOID,__map_string_ref_clear,_ABSTRACT(map_string_ref));
HL_PRIM realtime_string_map *HL_NAME(__map_string_ref_copy)( realtime_string_map *map ) { return hl_hscopy(map); } \
DEFINE_PRIM(_ABSTRACT(map_string_ref),__map_string_ref_copy,_ABSTRACT(map_string_ref));
HL_PRIM int HL_NAME(__map_string_ref_size)( realtime_string_map *map ) { return hl_hssize(map); }
DEFINE_PRIM(_I32,__map_string_ref_size,_ABSTRACT(map_string_ref));
HL_PRIM hl_map_walk *HL_NAME(__map_string_ref_walk)( realtime_string_map *map ) { return hl_hswalk(map); }
DEFINE_PRIM(_ABSTRACT(map_walk),__map_string_ref_walk,_ABSTRACT(map_string_ref));
HL_PRIM int HL_NAME(__map_string_ref_end)( realtime_string_map *map ) { return hl_hsend(map); }
DEFINE_PRIM(_I32,__map_string_ref_end,_ABSTRACT(map_string_ref));
HL_PRIM int HL_NAME(__map_string_ref_next)( realtime_string_map *map, hl_map_walk *walk, int from, int end ) { return hl_hsnext(map, walk, from, end); }
DEFINE_PRIM(_I32,__map_string_ref_next,_ABSTRACT(map_string_ref) _ABSTRACT(map_walk) _I32 _I32);
HL_PRIM vstring *HL_NAME(__map_string_ref_key)( realtime_string_map *map, int index ) { return hl_hskey(map, index); }
DEFINE_PRIM(_STRING,__map_string_ref_key,_ABSTRACT(map_string_ref) _I32);
HL_PRIM vdynamic *HL_NAME(__map_string_ref_value)( realtime_string_map *map, int index ) { return hl_hsvalue(map, index); }
DEFINE_PRIM(_DYN,__map_string_ref_value,_ABSTRACT(map_string_ref) _I32);

DEFINE_STRING_REF_MAP()

#undef DEFINE_STRING_REF_MAP

#define DEFINE_INT_SCALAR_MAP(SUFFIX, VALUE_TYPE, CODEC, VALUE_HLTYPE) \
HL_PRIM realtime_int_map *HL_NAME(__map_int_##SUFFIX##_alloc)( void ) { realtime_map_text_ready(); return hl_his_alloc(); } \
HL_PRIM void HL_NAME(__map_int_##SUFFIX##_set)( realtime_int_map *map, int key, VALUE_TYPE value ) { \
	hl_his_set(map, key, REALTIME_MAP_##CODEC##_STORE(value)); \
} \
HL_PRIM bool HL_NAME(__map_int_##SUFFIX##_exists)( realtime_int_map *map, int key ) { return hl_his_exists(map, key); } \
HL_PRIM int HL_NAME(__map_int_##SUFFIX##_index)( realtime_int_map *map, int key ) { return hl_his_index(map, key); } \
HL_PRIM VALUE_TYPE HL_NAME(__map_int_##SUFFIX##_value)( realtime_int_map *map, int index ) { \
	return REALTIME_MAP_##CODEC##_LOAD(hl_his_value(map, index)); \
} \
HL_PRIM vdynamic *HL_NAME(__map_int_##SUFFIX##_get)( realtime_int_map *map, int key ) { \
	int index = hl_his_index(map, key); \
	if( index < 0 ) return NULL; \
	VALUE_TYPE value = REALTIME_MAP_##CODEC##_LOAD(hl_his_value(map, index)); \
	return hl_make_dyn(&value, &VALUE_HLTYPE); \
} \
HL_PRIM varray *HL_NAME(__map_int_##SUFFIX##_keys)( realtime_int_map *map ) { return hl_his_keys(map); } \
HL_PRIM varray *HL_NAME(__map_int_##SUFFIX##_values)( realtime_int_map *map ) { return hl_his_values(map, &VALUE_HLTYPE); } \
HL_PRIM bool HL_NAME(__map_int_##SUFFIX##_remove)( realtime_int_map *map, int key ) { return hl_his_remove(map, key); } \
HL_PRIM void HL_NAME(__map_int_##SUFFIX##_clear)( realtime_int_map *map ) { hl_his_clear(map); } \
HL_PRIM realtime_int_map *HL_NAME(__map_int_##SUFFIX##_copy)( realtime_int_map *map ) { return hl_his_copy(map); } \
HL_PRIM int HL_NAME(__map_int_##SUFFIX##_size)( realtime_int_map *map ) { return hl_his_size(map); } \
HL_PRIM hl_map_walk *HL_NAME(__map_int_##SUFFIX##_walk)( realtime_int_map *map ) { return hl_his_walk(map); } \
HL_PRIM int HL_NAME(__map_int_##SUFFIX##_end)( realtime_int_map *map ) { return hl_his_end(map); } \
HL_PRIM int HL_NAME(__map_int_##SUFFIX##_next)( realtime_int_map *map, hl_map_walk *walk, int from, int end ) { return hl_his_next(map, walk, from, end); } \
HL_PRIM int HL_NAME(__map_int_##SUFFIX##_key)( realtime_int_map *map, int index ) { return hl_his_key(map, index); }

DEFINE_INT_SCALAR_MAP(i32, int, I32, hlt_i32)
DEFINE_INT_SCALAR_MAP(i64, int64_t, I64, hlt_i64)
DEFINE_INT_SCALAR_MAP(bool, bool, BOOL, hlt_bool)
DEFINE_INT_SCALAR_MAP(f64, double, F64, hlt_f64)

#undef DEFINE_INT_SCALAR_MAP

HL_PRIM realtime_int_map *HL_NAME(__map_int_bytes_alloc)( void ) { realtime_map_text_ready(); return hl_hialloc(); }
DEFINE_PRIM(_ABSTRACT(map_int_bytes),__map_int_bytes_alloc,_NO_ARG);
HL_PRIM void HL_NAME(__map_int_bytes_set)( realtime_int_map *map, int key, vstring *value ) { hl_hiset(map, key, (vdynamic *)value); }
DEFINE_PRIM(_VOID,__map_int_bytes_set,_ABSTRACT(map_int_bytes) _I32 _STRING);
HL_PRIM bool HL_NAME(__map_int_bytes_exists)( realtime_int_map *map, int key ) { return hl_hiexists(map, key); }
DEFINE_PRIM(_BOOL,__map_int_bytes_exists,_ABSTRACT(map_int_bytes) _I32);
HL_PRIM vdynamic *HL_NAME(__map_int_bytes_get)( realtime_int_map *map, int key ) { return hl_higet(map, key); }
DEFINE_PRIM(_DYN,__map_int_bytes_get,_ABSTRACT(map_int_bytes) _I32);
HL_PRIM varray *HL_NAME(__map_int_bytes_keys)( realtime_int_map *map ) { return hl_hikeys(map); }
DEFINE_PRIM(_ARR,__map_int_bytes_keys,_ABSTRACT(map_int_bytes));
HL_PRIM varray *HL_NAME(__map_int_bytes_values)( realtime_int_map *map ) { return realtime_typed_values(hl_hivalues(map), hl_string_type); }
DEFINE_PRIM(_ARR,__map_int_bytes_values,_ABSTRACT(map_int_bytes));
HL_PRIM bool HL_NAME(__map_int_bytes_remove)( realtime_int_map *map, int key ) { return hl_hiremove(map, key); }
DEFINE_PRIM(_BOOL,__map_int_bytes_remove,_ABSTRACT(map_int_bytes) _I32);
HL_PRIM void HL_NAME(__map_int_bytes_clear)( realtime_int_map *map ) { hl_hiclear(map); }
DEFINE_PRIM(_VOID,__map_int_bytes_clear,_ABSTRACT(map_int_bytes));
HL_PRIM realtime_int_map *HL_NAME(__map_int_bytes_copy)( realtime_int_map *map ) { return hl_hicopy(map); }
DEFINE_PRIM(_ABSTRACT(map_int_bytes),__map_int_bytes_copy,_ABSTRACT(map_int_bytes));
HL_PRIM int HL_NAME(__map_int_bytes_size)( realtime_int_map *map ) { return hl_hisize(map); }
DEFINE_PRIM(_I32,__map_int_bytes_size,_ABSTRACT(map_int_bytes));
HL_PRIM hl_map_walk *HL_NAME(__map_int_bytes_walk)( realtime_int_map *map ) { return hl_hiwalk(map); }
DEFINE_PRIM(_ABSTRACT(map_walk),__map_int_bytes_walk,_ABSTRACT(map_int_bytes));
HL_PRIM int HL_NAME(__map_int_bytes_end)( realtime_int_map *map ) { return hl_hiend(map); }
DEFINE_PRIM(_I32,__map_int_bytes_end,_ABSTRACT(map_int_bytes));
HL_PRIM int HL_NAME(__map_int_bytes_next)( realtime_int_map *map, hl_map_walk *walk, int from, int end ) { return hl_hinext(map, walk, from, end); }
DEFINE_PRIM(_I32,__map_int_bytes_next,_ABSTRACT(map_int_bytes) _ABSTRACT(map_walk) _I32 _I32);
HL_PRIM int HL_NAME(__map_int_bytes_key)( realtime_int_map *map, int index ) { return hl_hikey(map, index); }
DEFINE_PRIM(_I32,__map_int_bytes_key,_ABSTRACT(map_int_bytes) _I32);
HL_PRIM vstring *HL_NAME(__map_int_bytes_value)( realtime_int_map *map, int index ) { return (vstring *)hl_hivalue(map, index); }
DEFINE_PRIM(_STRING,__map_int_bytes_value,_ABSTRACT(map_int_bytes) _I32);

#define DEFINE_INT_REF_MAP() \
HL_PRIM realtime_int_map *HL_NAME(__map_int_ref_alloc)( void ) { realtime_map_text_ready(); return hl_hialloc(); } \
DEFINE_PRIM(_ABSTRACT(map_int_ref),__map_int_ref_alloc,_NO_ARG);
HL_PRIM void HL_NAME(__map_int_ref_set)( realtime_int_map *map, int key, void *value ) { \
	hl_hiset(map, key, (vdynamic *)value); \
} \
DEFINE_PRIM(_VOID,__map_int_ref_set,_ABSTRACT(map_int_ref) _I32 _DYN);
HL_PRIM bool HL_NAME(__map_int_ref_exists)( realtime_int_map *map, int key ) { return hl_hiexists(map, key); } \
DEFINE_PRIM(_BOOL,__map_int_ref_exists,_ABSTRACT(map_int_ref) _I32);
HL_PRIM vdynamic *HL_NAME(__map_int_ref_get)( realtime_int_map *map, int key ) { \
	vdynamic *dynamic = hl_higet(map, key); \
	return dynamic; \
} \
DEFINE_PRIM(_DYN,__map_int_ref_get,_ABSTRACT(map_int_ref) _I32);
HL_PRIM varray *HL_NAME(__map_int_ref_keys)( realtime_int_map *map ) { return hl_hikeys(map); } \
DEFINE_PRIM(_ARR,__map_int_ref_keys,_ABSTRACT(map_int_ref));
HL_PRIM varray *HL_NAME(__map_int_ref_values)( realtime_int_map *map ) { return hl_hivalues(map); } \
DEFINE_PRIM(_ARR,__map_int_ref_values,_ABSTRACT(map_int_ref));
HL_PRIM bool HL_NAME(__map_int_ref_remove)( realtime_int_map *map, int key ) { return hl_hiremove(map, key); } \
DEFINE_PRIM(_BOOL,__map_int_ref_remove,_ABSTRACT(map_int_ref) _I32);
HL_PRIM void HL_NAME(__map_int_ref_clear)( realtime_int_map *map ) { hl_hiclear(map); } \
DEFINE_PRIM(_VOID,__map_int_ref_clear,_ABSTRACT(map_int_ref));
HL_PRIM realtime_int_map *HL_NAME(__map_int_ref_copy)( realtime_int_map *map ) { return hl_hicopy(map); } \
DEFINE_PRIM(_ABSTRACT(map_int_ref),__map_int_ref_copy,_ABSTRACT(map_int_ref));
HL_PRIM int HL_NAME(__map_int_ref_size)( realtime_int_map *map ) { return hl_hisize(map); }
DEFINE_PRIM(_I32,__map_int_ref_size,_ABSTRACT(map_int_ref));
HL_PRIM hl_map_walk *HL_NAME(__map_int_ref_walk)( realtime_int_map *map ) { return hl_hiwalk(map); }
DEFINE_PRIM(_ABSTRACT(map_walk),__map_int_ref_walk,_ABSTRACT(map_int_ref));
HL_PRIM int HL_NAME(__map_int_ref_end)( realtime_int_map *map ) { return hl_hiend(map); }
DEFINE_PRIM(_I32,__map_int_ref_end,_ABSTRACT(map_int_ref));
HL_PRIM int HL_NAME(__map_int_ref_next)( realtime_int_map *map, hl_map_walk *walk, int from, int end ) { return hl_hinext(map, walk, from, end); }
DEFINE_PRIM(_I32,__map_int_ref_next,_ABSTRACT(map_int_ref) _ABSTRACT(map_walk) _I32 _I32);
HL_PRIM int HL_NAME(__map_int_ref_key)( realtime_int_map *map, int index ) { return hl_hikey(map, index); }
DEFINE_PRIM(_I32,__map_int_ref_key,_ABSTRACT(map_int_ref) _I32);
HL_PRIM vdynamic *HL_NAME(__map_int_ref_value)( realtime_int_map *map, int index ) { return hl_hivalue(map, index); }
DEFINE_PRIM(_DYN,__map_int_ref_value,_ABSTRACT(map_int_ref) _I32);

DEFINE_INT_REF_MAP()

#undef DEFINE_INT_REF_MAP

DEFINE_PRIM(_ABSTRACT(map_string_i32),__map_string_i32_alloc,_NO_ARG);
DEFINE_PRIM(_VOID,__map_string_i32_set,_ABSTRACT(map_string_i32) _STRING _I32);
DEFINE_PRIM(_BOOL,__map_string_i32_exists,_ABSTRACT(map_string_i32) _STRING);
DEFINE_PRIM(_DYN,__map_string_i32_get,_ABSTRACT(map_string_i32) _STRING);
DEFINE_PRIM(_I32,__map_string_i32_index,_ABSTRACT(map_string_i32) _STRING);
DEFINE_PRIM(_I32,__map_string_i32_value,_ABSTRACT(map_string_i32) _I32);
DEFINE_PRIM(_ABSTRACT(map_string_i64),__map_string_i64_alloc,_NO_ARG);
DEFINE_PRIM(_VOID,__map_string_i64_set,_ABSTRACT(map_string_i64) _STRING _I64);
DEFINE_PRIM(_BOOL,__map_string_i64_exists,_ABSTRACT(map_string_i64) _STRING);
DEFINE_PRIM(_DYN,__map_string_i64_get,_ABSTRACT(map_string_i64) _STRING);
DEFINE_PRIM(_I32,__map_string_i64_index,_ABSTRACT(map_string_i64) _STRING);
DEFINE_PRIM(_I64,__map_string_i64_value,_ABSTRACT(map_string_i64) _I32);
DEFINE_PRIM(_ABSTRACT(map_string_bool),__map_string_bool_alloc,_NO_ARG);
DEFINE_PRIM(_VOID,__map_string_bool_set,_ABSTRACT(map_string_bool) _STRING _BOOL);
DEFINE_PRIM(_BOOL,__map_string_bool_exists,_ABSTRACT(map_string_bool) _STRING);
DEFINE_PRIM(_DYN,__map_string_bool_get,_ABSTRACT(map_string_bool) _STRING);
DEFINE_PRIM(_I32,__map_string_bool_index,_ABSTRACT(map_string_bool) _STRING);
DEFINE_PRIM(_BOOL,__map_string_bool_value,_ABSTRACT(map_string_bool) _I32);
DEFINE_PRIM(_ABSTRACT(map_string_f64),__map_string_f64_alloc,_NO_ARG);
DEFINE_PRIM(_VOID,__map_string_f64_set,_ABSTRACT(map_string_f64) _STRING _F64);
DEFINE_PRIM(_BOOL,__map_string_f64_exists,_ABSTRACT(map_string_f64) _STRING);
DEFINE_PRIM(_DYN,__map_string_f64_get,_ABSTRACT(map_string_f64) _STRING);
DEFINE_PRIM(_I32,__map_string_f64_index,_ABSTRACT(map_string_f64) _STRING);
DEFINE_PRIM(_F64,__map_string_f64_value,_ABSTRACT(map_string_f64) _I32);
DEFINE_PRIM(_ARR,__map_string_i32_keys,_ABSTRACT(map_string_i32));
DEFINE_PRIM(_ARR,__map_string_i64_keys,_ABSTRACT(map_string_i64));
DEFINE_PRIM(_ARR,__map_string_bool_keys,_ABSTRACT(map_string_bool));
DEFINE_PRIM(_ARR,__map_string_f64_keys,_ABSTRACT(map_string_f64));
DEFINE_PRIM(_ARR,__map_string_i32_values,_ABSTRACT(map_string_i32));
DEFINE_PRIM(_ARR,__map_string_i64_values,_ABSTRACT(map_string_i64));
DEFINE_PRIM(_ARR,__map_string_bool_values,_ABSTRACT(map_string_bool));
DEFINE_PRIM(_ARR,__map_string_f64_values,_ABSTRACT(map_string_f64));
DEFINE_PRIM(_BOOL,__map_string_i32_remove,_ABSTRACT(map_string_i32) _STRING);
DEFINE_PRIM(_BOOL,__map_string_i64_remove,_ABSTRACT(map_string_i64) _STRING);
DEFINE_PRIM(_BOOL,__map_string_bool_remove,_ABSTRACT(map_string_bool) _STRING);
DEFINE_PRIM(_BOOL,__map_string_f64_remove,_ABSTRACT(map_string_f64) _STRING);
DEFINE_PRIM(_VOID,__map_string_i32_clear,_ABSTRACT(map_string_i32));
DEFINE_PRIM(_ABSTRACT(map_string_i32),__map_string_i32_copy,_ABSTRACT(map_string_i32));
DEFINE_PRIM(_VOID,__map_string_i64_clear,_ABSTRACT(map_string_i64));
DEFINE_PRIM(_ABSTRACT(map_string_i64),__map_string_i64_copy,_ABSTRACT(map_string_i64));
DEFINE_PRIM(_VOID,__map_string_bool_clear,_ABSTRACT(map_string_bool));
DEFINE_PRIM(_ABSTRACT(map_string_bool),__map_string_bool_copy,_ABSTRACT(map_string_bool));
DEFINE_PRIM(_VOID,__map_string_f64_clear,_ABSTRACT(map_string_f64));
DEFINE_PRIM(_ABSTRACT(map_string_f64),__map_string_f64_copy,_ABSTRACT(map_string_f64));
DEFINE_PRIM(_I32,__map_string_i32_size,_ABSTRACT(map_string_i32));
DEFINE_PRIM(_I32,__map_string_i64_size,_ABSTRACT(map_string_i64));
DEFINE_PRIM(_I32,__map_string_bool_size,_ABSTRACT(map_string_bool));
DEFINE_PRIM(_I32,__map_string_f64_size,_ABSTRACT(map_string_f64));
DEFINE_PRIM(_ABSTRACT(map_int_i32),__map_int_i32_alloc,_NO_ARG);
DEFINE_PRIM(_VOID,__map_int_i32_set,_ABSTRACT(map_int_i32) _I32 _I32);
DEFINE_PRIM(_BOOL,__map_int_i32_exists,_ABSTRACT(map_int_i32) _I32);
DEFINE_PRIM(_DYN,__map_int_i32_get,_ABSTRACT(map_int_i32) _I32);
DEFINE_PRIM(_I32,__map_int_i32_index,_ABSTRACT(map_int_i32) _I32);
DEFINE_PRIM(_I32,__map_int_i32_value,_ABSTRACT(map_int_i32) _I32);
DEFINE_PRIM(_ABSTRACT(map_int_i64),__map_int_i64_alloc,_NO_ARG);
DEFINE_PRIM(_VOID,__map_int_i64_set,_ABSTRACT(map_int_i64) _I32 _I64);
DEFINE_PRIM(_BOOL,__map_int_i64_exists,_ABSTRACT(map_int_i64) _I32);
DEFINE_PRIM(_DYN,__map_int_i64_get,_ABSTRACT(map_int_i64) _I32);
DEFINE_PRIM(_I32,__map_int_i64_index,_ABSTRACT(map_int_i64) _I32);
DEFINE_PRIM(_I64,__map_int_i64_value,_ABSTRACT(map_int_i64) _I32);
DEFINE_PRIM(_ABSTRACT(map_int_bool),__map_int_bool_alloc,_NO_ARG);
DEFINE_PRIM(_VOID,__map_int_bool_set,_ABSTRACT(map_int_bool) _I32 _BOOL);
DEFINE_PRIM(_BOOL,__map_int_bool_exists,_ABSTRACT(map_int_bool) _I32);
DEFINE_PRIM(_DYN,__map_int_bool_get,_ABSTRACT(map_int_bool) _I32);
DEFINE_PRIM(_I32,__map_int_bool_index,_ABSTRACT(map_int_bool) _I32);
DEFINE_PRIM(_BOOL,__map_int_bool_value,_ABSTRACT(map_int_bool) _I32);
DEFINE_PRIM(_ABSTRACT(map_int_f64),__map_int_f64_alloc,_NO_ARG);
DEFINE_PRIM(_VOID,__map_int_f64_set,_ABSTRACT(map_int_f64) _I32 _F64);
DEFINE_PRIM(_BOOL,__map_int_f64_exists,_ABSTRACT(map_int_f64) _I32);
DEFINE_PRIM(_DYN,__map_int_f64_get,_ABSTRACT(map_int_f64) _I32);
DEFINE_PRIM(_I32,__map_int_f64_index,_ABSTRACT(map_int_f64) _I32);
DEFINE_PRIM(_F64,__map_int_f64_value,_ABSTRACT(map_int_f64) _I32);
DEFINE_PRIM(_ARR,__map_int_i32_keys,_ABSTRACT(map_int_i32));
DEFINE_PRIM(_ARR,__map_int_i64_keys,_ABSTRACT(map_int_i64));
DEFINE_PRIM(_ARR,__map_int_bool_keys,_ABSTRACT(map_int_bool));
DEFINE_PRIM(_ARR,__map_int_f64_keys,_ABSTRACT(map_int_f64));
DEFINE_PRIM(_ARR,__map_int_i32_values,_ABSTRACT(map_int_i32));
DEFINE_PRIM(_ARR,__map_int_i64_values,_ABSTRACT(map_int_i64));
DEFINE_PRIM(_ARR,__map_int_bool_values,_ABSTRACT(map_int_bool));
DEFINE_PRIM(_ARR,__map_int_f64_values,_ABSTRACT(map_int_f64));
DEFINE_PRIM(_BOOL,__map_int_i32_remove,_ABSTRACT(map_int_i32) _I32);
DEFINE_PRIM(_BOOL,__map_int_i64_remove,_ABSTRACT(map_int_i64) _I32);
DEFINE_PRIM(_BOOL,__map_int_bool_remove,_ABSTRACT(map_int_bool) _I32);
DEFINE_PRIM(_BOOL,__map_int_f64_remove,_ABSTRACT(map_int_f64) _I32);
DEFINE_PRIM(_VOID,__map_int_i32_clear,_ABSTRACT(map_int_i32));
DEFINE_PRIM(_ABSTRACT(map_int_i32),__map_int_i32_copy,_ABSTRACT(map_int_i32));
DEFINE_PRIM(_VOID,__map_int_i64_clear,_ABSTRACT(map_int_i64));
DEFINE_PRIM(_ABSTRACT(map_int_i64),__map_int_i64_copy,_ABSTRACT(map_int_i64));
DEFINE_PRIM(_VOID,__map_int_bool_clear,_ABSTRACT(map_int_bool));
DEFINE_PRIM(_ABSTRACT(map_int_bool),__map_int_bool_copy,_ABSTRACT(map_int_bool));
DEFINE_PRIM(_VOID,__map_int_f64_clear,_ABSTRACT(map_int_f64));
DEFINE_PRIM(_ABSTRACT(map_int_f64),__map_int_f64_copy,_ABSTRACT(map_int_f64));
DEFINE_PRIM(_I32,__map_int_i32_size,_ABSTRACT(map_int_i32));
DEFINE_PRIM(_I32,__map_int_i64_size,_ABSTRACT(map_int_i64));
DEFINE_PRIM(_I32,__map_int_bool_size,_ABSTRACT(map_int_bool));
DEFINE_PRIM(_I32,__map_int_f64_size,_ABSTRACT(map_int_f64));
DEFINE_PRIM(_ABSTRACT(map_walk),__map_string_i32_walk,_ABSTRACT(map_string_i32));
DEFINE_PRIM(_I32,__map_string_i32_end,_ABSTRACT(map_string_i32));
DEFINE_PRIM(_I32,__map_string_i32_next,_ABSTRACT(map_string_i32) _ABSTRACT(map_walk) _I32 _I32);
DEFINE_PRIM(_STRING,__map_string_i32_key,_ABSTRACT(map_string_i32) _I32);
DEFINE_PRIM(_ABSTRACT(map_walk),__map_string_i64_walk,_ABSTRACT(map_string_i64));
DEFINE_PRIM(_I32,__map_string_i64_end,_ABSTRACT(map_string_i64));
DEFINE_PRIM(_I32,__map_string_i64_next,_ABSTRACT(map_string_i64) _ABSTRACT(map_walk) _I32 _I32);
DEFINE_PRIM(_STRING,__map_string_i64_key,_ABSTRACT(map_string_i64) _I32);
DEFINE_PRIM(_ABSTRACT(map_walk),__map_string_bool_walk,_ABSTRACT(map_string_bool));
DEFINE_PRIM(_I32,__map_string_bool_end,_ABSTRACT(map_string_bool));
DEFINE_PRIM(_I32,__map_string_bool_next,_ABSTRACT(map_string_bool) _ABSTRACT(map_walk) _I32 _I32);
DEFINE_PRIM(_STRING,__map_string_bool_key,_ABSTRACT(map_string_bool) _I32);
DEFINE_PRIM(_ABSTRACT(map_walk),__map_string_f64_walk,_ABSTRACT(map_string_f64));
DEFINE_PRIM(_I32,__map_string_f64_end,_ABSTRACT(map_string_f64));
DEFINE_PRIM(_I32,__map_string_f64_next,_ABSTRACT(map_string_f64) _ABSTRACT(map_walk) _I32 _I32);
DEFINE_PRIM(_STRING,__map_string_f64_key,_ABSTRACT(map_string_f64) _I32);
DEFINE_PRIM(_ABSTRACT(map_walk),__map_int_i32_walk,_ABSTRACT(map_int_i32));
DEFINE_PRIM(_I32,__map_int_i32_end,_ABSTRACT(map_int_i32));
DEFINE_PRIM(_I32,__map_int_i32_next,_ABSTRACT(map_int_i32) _ABSTRACT(map_walk) _I32 _I32);
DEFINE_PRIM(_I32,__map_int_i32_key,_ABSTRACT(map_int_i32) _I32);
DEFINE_PRIM(_ABSTRACT(map_walk),__map_int_i64_walk,_ABSTRACT(map_int_i64));
DEFINE_PRIM(_I32,__map_int_i64_end,_ABSTRACT(map_int_i64));
DEFINE_PRIM(_I32,__map_int_i64_next,_ABSTRACT(map_int_i64) _ABSTRACT(map_walk) _I32 _I32);
DEFINE_PRIM(_I32,__map_int_i64_key,_ABSTRACT(map_int_i64) _I32);
DEFINE_PRIM(_ABSTRACT(map_walk),__map_int_bool_walk,_ABSTRACT(map_int_bool));
DEFINE_PRIM(_I32,__map_int_bool_end,_ABSTRACT(map_int_bool));
DEFINE_PRIM(_I32,__map_int_bool_next,_ABSTRACT(map_int_bool) _ABSTRACT(map_walk) _I32 _I32);
DEFINE_PRIM(_I32,__map_int_bool_key,_ABSTRACT(map_int_bool) _I32);
DEFINE_PRIM(_ABSTRACT(map_walk),__map_int_f64_walk,_ABSTRACT(map_int_f64));
DEFINE_PRIM(_I32,__map_int_f64_end,_ABSTRACT(map_int_f64));
DEFINE_PRIM(_I32,__map_int_f64_next,_ABSTRACT(map_int_f64) _ABSTRACT(map_walk) _I32 _I32);
DEFINE_PRIM(_I32,__map_int_f64_key,_ABSTRACT(map_int_f64) _I32);

/* A walk record, for the standard library's own maps as for these: the VM's (maps.c), whose maps keep theirs. */
HL_PRIM hl_map_walk *HL_NAME(__walk_new)( void ) { return hl_map_walk_alloc(); }
DEFINE_PRIM(_ABSTRACT(map_walk),__walk_new,_NO_ARG);
HL_PRIM hl_map_walk *HL_NAME(__walk_moved)( hl_map_walk *walk, int dropped ) { return hl_map_walk_moved(walk, dropped); }
DEFINE_PRIM(_ABSTRACT(map_walk),__walk_moved,_ABSTRACT(map_walk) _I32);
HL_PRIM void HL_NAME(__walk_drop)( hl_map_walk *walk, int index, int position ) { hl_map_walk_drop(walk, index, position); }
DEFINE_PRIM(_VOID,__walk_drop,_ABSTRACT(map_walk) _I32 _I32);
HL_PRIM hl_map_walk *HL_NAME(__walk_cleared)( hl_map_walk *walk ) { return hl_map_walk_cleared(walk); }
DEFINE_PRIM(_ABSTRACT(map_walk),__walk_cleared,_ABSTRACT(map_walk));
HL_PRIM int HL_NAME(__walk_translate)( hl_map_walk *walk, int position ) { return hl_map_walk_translate(walk, position); }
DEFINE_PRIM(_I32,__walk_translate,_ABSTRACT(map_walk) _I32);
HL_PRIM hl_map_walk *HL_NAME(__walk_successor)( hl_map_walk *walk ) { return hl_map_walk_successor(walk); }
DEFINE_PRIM(_ABSTRACT(map_walk),__walk_successor,_ABSTRACT(map_walk));
