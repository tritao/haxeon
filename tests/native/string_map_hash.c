#include <hl.h>
#include <stdio.h>

/* A UTF-8 String type, its byte length and hash unnamed (vstring), keeps the hash string maps compute for it: a key is
   hashed once, and a lookup with another String of the same text finds it and fills its own. The map keeps the String it
   was given as the key, and lists it as it is. */

extern void *hl_hsalloc( void );
extern void hl_hsset( void *map, vstring *key, vdynamic *value );
extern bool hl_hsexists( void *map, vstring *key );
extern vdynamic *hl_hsget( void *map, vstring *key );
extern bool hl_hsremove( void *map, vstring *key );
extern varray *hl_hskeys( void *map );

static hl_type hashed_type, stock_type;
static hl_obj_field hashed_fields[3], stock_fields[2], misnamed_fields[3];
static vbyte utf8_abc[] = "abc", utf8_abc_copy[] = "abc", utf8_abd[] = "abd";
static hl_type_obj hashed_object, stock_object, misnamed_object;
static hl_type misnamed_type;
static void *map;

static int check( bool condition, const char *what ) {
	if( !condition ) fprintf(stderr,"FAIL: %s\n",what);
	return condition;
}

static void string_type( hl_type *t, hl_type_obj *o, hl_obj_field *fields, int nfields, const uchar *third ) {
	fields[0].name = USTR("bytes");
	fields[0].t = &hlt_bytes;
	fields[1].name = nfields == 3 ? USTR("") : USTR("length");
	fields[1].t = &hlt_i32;
	if( nfields == 3 ) {
		fields[2].name = third;
		fields[2].t = &hlt_i32;
	}
	o->nfields = nfields;
	o->name = USTR("String");
	o->fields = fields;
	t->kind = HOBJ;
	t->obj = o;
}

static vstring string_of( hl_type *t, void *text ) {
	vstring s = { t, (uchar*)text, 3, 0 };
	return s;
}

int main( void ) {
	int marker = 0, ok = 1;
	hl_global_init();
	hl_register_thread(&marker);
	string_type(&hashed_type,&hashed_object,hashed_fields,3,USTR(""));
	string_type(&stock_type,&stock_object,stock_fields,2,NULL);
	string_type(&misnamed_type,&misnamed_object,misnamed_fields,3,USTR("hash"));
	ok &= check(hl_is_string_type(&stock_type),"a String of two fields is a String");
	ok &= check(hl_is_string_type(&hashed_type),"a String with unnamed length and hash is a String");
	ok &= check(!hl_is_string_type(&misnamed_type),"a named third field makes no String");
	hl_register_string_type(&hashed_type);
	ok &= check(hl_string_hashes(),"the registered String type keeps hashes");

	map = hl_hsalloc();
	hl_add_root(&map);
	vdynamic *one = hl_make_dyn(&(int){1},&hlt_i32);
	vstring key = string_of(&hashed_type,utf8_abc), same = string_of(&hashed_type,utf8_abc_copy),
		other = string_of(&hashed_type,utf8_abd);
	hl_hsset(map,&key,one);
	ok &= check(key.hash != 0,"setting a key keeps its hash");
	ok &= check(same.hash == 0 && hl_hsget(map,&same) == one,"another String of the same text finds the entry");
	ok &= check(same.hash == key.hash,"and keeps the same hash");
	ok &= check(!hl_hsexists(map,&other),"a String of other text finds nothing");
	hl_hsset(map,&same,one);
	varray *keys = hl_hskeys(map);
	ok &= check(keys->at == &hashed_type && keys->size == 1 && hl_aptr(keys,vstring*)[0] == &key,
		"the keys are the Strings first set, not copies");

	ok &= check(hl_hsremove(map,&same) && !hl_hsexists(map,&key),"removing by an equal String removes the key");
	if( ok ) printf("PASS: Strings keep their string-map hash\n");
	return ok ? 0 : 1;
}
