/* The start of a program Haxeon compiled to C (docs/design/AOT_BACKEND.md). The generated image.c holds the module's
 * `hl_code` as tables of numbers (types, globals, natives, functions and constant objects), the call trampolines and the
 * layouts the C code assumes. They are turned into the runtime's structs here, and the fork's own module initialization
 * reads those, given the C functions as the module's code (`hl_module_init_aot`: nothing is decoded or compiled), so the C
 * code shares every layout decision with the JIT. The tables hold no pointers, which in a position-independent executable
 * would each be a relocation at every start. */
#include <hl.h>
#include <hlmodule.h>
#include <hlc_prelude.h>

extern hl_code hlc_code;
/* The structs of `hlc_code`, zero until the start fills them from the tables `hlc_data_*`. A row's numbers are in the order
 * `CStaticCode.hx` writes them; a type, a name or a run of another table is its position. */
extern hl_type hlc_type_table[];
extern hl_type *hlc_type_lists[];
extern int hlc_type_ints[];
extern int hlc_enum_offsets[];
extern hl_type_fun hlc_type_funs[];
extern hl_obj_field hlc_type_fields[];
extern hl_obj_proto hlc_type_protos[];
extern hl_type_obj hlc_type_objects[];
extern hl_type_virtual hlc_type_virtuals[];
extern hl_enum_construct hlc_type_constructs[];
extern hl_type_enum hlc_type_enums[];
extern hl_type_enum_tag hlc_type_tags[];
extern hl_native hlc_native_table[];
extern const int hlc_type_list_count, hlc_data_type_lists[];
#define HLC_DATA(name) extern const int hlc_data_##name##_count, hlc_data_##name[]
HLC_DATA(types);
HLC_DATA(funs);
HLC_DATA(fields);
HLC_DATA(protos);
HLC_DATA(objects);
HLC_DATA(virtuals);
HLC_DATA(constructs);
HLC_DATA(enums);
HLC_DATA(tags);
HLC_DATA(natives);
/* A slot and a type per function, and a type per global. */
extern const int hlc_function_indices[];
extern const int hlc_global_type_indices[];
/* The member names by their first UTF-16 unit in `hlc_names`, with the hash `image.c` gave each in the data. */
extern const unsigned long long hlc_names[];
extern const unsigned long long hlc_chars[];
extern const int hlc_member_count;
extern const int hlc_member_names[];
extern const int hlc_member_hashes[];
/* The lifetime groups of types (docs/adr/0037). */
extern const int hlc_lifetime_count;
extern const char *const hlc_lifetime_names[];
extern const int hlc_lifetime_sizes[];
extern const int hlc_lifetime_types[];
extern void *hlc_functions[];
extern const hl_native_registration hlc_native_registrations[]; // by position in the native table; NULL for a loaded library's
extern const int hlc_slot_count;
extern const int hlc_entry;
extern const int hlc_global_count;
extern const int hlc_global_offsets[];
extern const int hlc_object_layouts[];
extern const int hlc_alloc_count;
extern const int hlc_alloc_types[];
extern hl_jit_alloc_data *const hlc_alloc_refs[];
/* The pointers only the linker or the runtime knows, set by code in image.c before anything reads them: the functions by
 * slot, the trampolines, and what the files name by stable names, so an added type recompiles only the files that use it. */
void hlc_fill_functions( void );
void hlc_fill_signatures( void );
void hlc_fill_types( void );
void hlc_fill_globals( unsigned char *data, const int *at );
/* Fills the constant objects and stores each in its global. */
void hlc_fill_constants( unsigned char *data, const int *at );
void hlc_fill_natives( void **functions );
extern hlc_signature hlc_signatures[];
extern const int hlc_signature_count;
extern const char hlc_build_id[]; // build_id.c: the digest of the program's other C sources

HL_API void hx_set_program_build_id( const char *id );

void hlc_stack_init( hl_module *m, void **functions, int count );
void hlc_expand_exception_stack( void );

static void hlc_fail( const char *message, int a, int b, int c ) {
	fprintf(stderr, "hlc: %s (%d, %d, %d)\n", message, a, b, c);
	exit(70);
}

/* The C calling shape of a value of type `t`, as the generator spells it (`CModule.shapeCode`). */
static char hlc_shape( hl_type *t ) {
	switch( t->kind ) {
	case HVOID: return 'v';
	case HBOOL: return 'b';
	case HUI8: return 'c';
	case HUI16: return 's';
	case HI32: case HENUMTAG: return 'i';
	case HI64: case HGUID: return 'l';
	case HF32: return 'f';
	case HF64: return 'd';
	default: return 'p';
	}
}

/* The trampolines of a function type's calling shape. */
static const hlc_signature *hlc_find_signature( hl_type *t ) {
	char key[256];
	int nargs = t->fun->nargs;
	if( nargs > 254 ) hl_error("Too many arguments for a call");
	key[0] = hlc_shape(t->fun->ret);
	for(int i=0;i<nargs;i++) key[i + 1] = hlc_shape(t->fun->args[i]);
	key[nargs + 1] = 0;
	int low = 0, high = hlc_signature_count - 1;
	while( low <= high ) {
		int middle = (low + high) >> 1, order = strcmp(hlc_signatures[middle].key, key);
		if( order == 0 ) return hlc_signatures + middle;
		if( order < 0 ) low = middle + 1; else high = middle - 1;
	}
	hl_fatal1("hlc: no call trampoline for the function shape %s", key);
	return NULL;
}

/* The trampolines found last for each function type, by type: every dynamic call and closure wrapper asks for them, and the
 * search builds the shape and compares strings. Per thread, so it needs no lock; a type is never freed while the program runs,
 * and a slot another type took is found again by the search. `hlc_fill_signatures` runs lazily on the first miss so programs
 * that make no dynamic calls or closure wrappers skip filling the signature table at startup. */
#define HLC_SIGNATURE_CACHE 256
typedef struct {
	hl_type *type;
	const hlc_signature *signature;
} hlc_signature_slot;
HL_THREAD_STATIC_VAR hlc_signature_slot hlc_signature_cache[HLC_SIGNATURE_CACHE];
static int hlc_signatures_ready = 0;

static void hlc_ensure_signatures( void ) {
#if defined(__GNUC__)
	if( __atomic_load_n(&hlc_signatures_ready, __ATOMIC_ACQUIRE) ) return;
#else
	if( hlc_signatures_ready ) return;
#endif
	hl_global_lock(true);
	if( !hlc_signatures_ready ) {
		hlc_fill_signatures();
#if defined(__GNUC__)
		__atomic_store_n(&hlc_signatures_ready, 1, __ATOMIC_RELEASE);
#else
		hlc_signatures_ready = 1;
#endif
	}
	hl_global_lock(false);
}

static const hlc_signature *hlc_signature_of( hl_type *t ) {
	uintptr_t bits = (uintptr_t)t;
	hlc_signature_slot *slot = hlc_signature_cache + (((bits >> 4) ^ (bits >> 12)) & (HLC_SIGNATURE_CACHE - 1));
	if( slot->type != t ) {
		hlc_ensure_signatures();
		slot->signature = hlc_find_signature(t);
		slot->type = t;
	}
	return slot->signature;
}

/* How the runtime calls a compiled function with arguments in memory (`hl_dyn_call`), as the JIT's `callback_c2hl`. */
static void *hlc_static_call( void *f, hl_type *t, void **args, vdynamic *out ) {
	return hlc_signature_of(t)->call(f, args, out);
}

/* The function a closure wrapped to type `t` calls (`hl_make_fun_wrapper`), as the JIT's `call_jit_hl2c`. */
static void *hlc_get_wrapper( hl_type *t ) {
	return hlc_signature_of(t)->wrap;
}

// The native libraries linked into the executable (native/runtime/static_library.h).
typedef struct haxeon_native_static_library haxeon_native_static_library;
extern haxeon_native_static_library *haxeon_native_static_named( const char *name );
extern void *haxeon_native_static_symbol_named( const haxeon_native_static_library *library, const char *name );

#ifdef HLC_STATIC_LIBRARIES
/* Registers each of them: `haxeon build` generates it. A call and not a constructor, so no linker can drop a library's table. */
void hlc_register_static_libraries( void );
#endif

static void hlc_unlinked_function() {
	hl_error("A native library linked into this program does not have the function it called");
}

/*
 * Points the C functions the program calls directly at the libraries linked into it. The VM's loader looked for each of those
 * libraries as a file and left its functions to fail when called.
 */
static void hlc_link_static_libraries( hl_module *m ) {
	const char *current = NULL;
	haxeon_native_static_library *library = NULL;
	for(int i=0;i<m->code->nnatives;i++) {
		hl_native *n = m->code->natives + i;
		if( *n->lib != HL_PLAIN_C_LIBRARY ) continue;
		if( current == NULL || strcmp(current,n->lib) != 0 ) {
			current = n->lib;
			library = haxeon_native_static_named(current + 1);
		}
		if( library == NULL ) continue;
		void *f = haxeon_native_static_symbol_named(library,n->name);
		m->functions_ptrs[n->findex] = f != NULL ? f : (void*)hlc_unlinked_function;
	}
}

/* The struct offsets and global offsets the generated code was compiled with must be the runtime's. */
static void hlc_check_layouts( hl_module *m ) {
	for(int g=0;g<hlc_global_count;g++)
		if( m->globals_indexes[g] != hlc_global_offsets[g] )
			hlc_fail("global offset differs from the runtime's", g, hlc_global_offsets[g], m->globals_indexes[g]);
	const int *p = hlc_object_layouts;
	while( *p >= 0 ) {
		int type = *p++, count = *p++;
		hl_runtime_obj *rt = hl_get_obj_rt(hlc_code.types + type);
		for(int i=0;i<count;i++) {
			int field = *p++, offset = *p++;
			if( rt->fields_indexes[field] != offset )
				hlc_fail("field offset differs from the runtime's", type, field, offset);
		}
	}
}

/* `HAXEON_AOT_CHECK_LAYOUTS=1`, or a build with HLC_CHECK_LAYOUTS, checks the layouts the C code was compiled with: the
 * check describes every object type, which would otherwise wait for its first use. */
static bool hlc_layouts_checked( void ) {
#ifdef HLC_CHECK_LAYOUTS
	return true;
#else
	const char *value = getenv("HAXEON_AOT_CHECK_LAYOUTS");
	return value != NULL && strcmp(value,"1") == 0;
#endif
}

/* Makes the runtime know the member names, which field reflection and error messages ask for by hash. */
static void hlc_register_names( void ) {
	if( hlc_member_count <= 0 ) return;
	const uchar *names = (const uchar*)hlc_names;
	// The runtime takes each hash as given, which for names that collide is the one the second was moved to.
	int conflict = hl_hash_register_lasting(names, hlc_member_names, hlc_member_hashes, hlc_member_count);
	if( conflict >= 0 )
		hlc_fail("member name hash is another name's", conflict, hlc_member_hashes[conflict], 0);
	// The layout check also looks each name up as the runtime would hash it.
	if( hlc_layouts_checked() )
		for(int i=0;i<hlc_member_count;i++) {
			int hash = hl_hash_gen(names + hlc_member_names[i], true);
			if( hash != hlc_member_hashes[i] )
				hlc_fail("member name hash differs from the runtime's", i, hlc_member_hashes[i], hash);
		}
}

/* A run of another table, which starts at `start`, or NULL for an empty one. */
static hl_obj_field *hlc_fields_at( int start, int count ) {
	return count ? hlc_type_fields + start : NULL;
}

static hl_type **hlc_types_at( int start, int count ) {
	return count ? hlc_type_lists + start : NULL;
}

/* A module's global by its index plus one, which the runtime's initialization turns into the global's address. */
static void **hlc_global_value( int global ) {
	return global ? (void**)(int_val)global : NULL;
}

/* The types and natives of `hlc_code`, as `hl_code_read` would have allocated them. */
static void hlc_fill_code( void ) {
	const uchar *names = (const uchar*)hlc_names;
	const int *p;
	int i, offsets = 0;
	for(i=0;i<hlc_type_list_count;i++)
		hlc_type_lists[i] = hlc_type_table + hlc_data_type_lists[i];
	for(i=0,p=hlc_data_funs;i<hlc_data_funs_count;i++,p+=3) {
		hl_type_fun *f = hlc_type_funs + i;
		f->args = hlc_types_at(p[0],p[1]);
		f->nargs = p[1];
		f->ret = hlc_type_table + p[2];
	}
	for(i=0,p=hlc_data_fields;i<hlc_data_fields_count;i++,p+=3) {
		hl_obj_field *f = hlc_type_fields + i;
		f->name = names + p[0];
		f->t = hlc_type_table + p[1];
		f->hashed_name = p[2];
	}
	for(i=0,p=hlc_data_protos;i<hlc_data_protos_count;i++,p+=4) {
		hl_obj_proto *f = hlc_type_protos + i;
		f->name = names + p[0];
		f->findex = p[1];
		f->pindex = p[2];
		f->hashed_name = p[3];
	}
	for(i=0,p=hlc_data_objects;i<hlc_data_objects_count;i++,p+=11) {
		hl_type_obj *o = hlc_type_objects + i;
		o->nfields = p[0];
		o->nproto = p[1];
		o->nbindings = p[2];
		o->name = names + p[3];
		o->super = p[4] < 0 ? NULL : hlc_type_table + p[4];
		o->fields = hlc_fields_at(p[5],p[0]);
		o->proto = p[1] ? hlc_type_protos + p[6] : NULL;
		o->bindings = p[2] ? hlc_type_ints + p[7] : NULL;
		o->global_value = hlc_global_value(p[8]);
		o->nimplements = p[9];
		o->implements = hlc_types_at(p[10],p[9]);
	}
	for(i=0,p=hlc_data_virtuals;i<hlc_data_virtuals_count;i++,p+=3) {
		hl_type_virtual *v = hlc_type_virtuals + i;
		v->fields = hlc_fields_at(p[0],p[1]);
		v->nfields = p[1];
		v->nominal_identity = names + p[2];
	}
	for(i=0,p=hlc_data_constructs;i<hlc_data_constructs_count;i++,p+=3) {
		hl_enum_construct *c = hlc_type_constructs + i;
		c->name = names + p[0];
		c->nparams = p[1];
		c->params = hlc_types_at(p[2],p[1]);
		c->offsets = hlc_enum_offsets + offsets;
		offsets += p[1];
	}
	for(i=0,p=hlc_data_enums;i<hlc_data_enums_count;i++,p+=4) {
		hl_type_enum *e = hlc_type_enums + i;
		e->name = names + p[0];
		e->nconstructs = p[1];
		e->constructs = hlc_type_constructs + p[2];
		e->global_value = hlc_global_value(p[3]);
	}
	for(i=0,p=hlc_data_tags;i<hlc_data_tags_count;i++,p+=3) {
		hl_type_enum_tag *e = hlc_type_tags + i;
		e->boxed_type = hlc_type_table + p[0];
		e->ncases = p[1];
		e->cache_globals = p[1] ? hlc_type_ints + p[2] : NULL;
	}
	for(i=0,p=hlc_data_types;i<hlc_data_types_count;i++,p+=3) {
		hl_type *t = hlc_type_table + i;
		int value = p[2];
		t->kind = (hl_type_kind)p[0];
		t->class_id = p[1];
		switch( t->kind ) {
		case HFUN: case HMETHOD: t->fun = hlc_type_funs + value; break;
		case HOBJ: case HSTRUCT: t->obj = hlc_type_objects + value; break;
		case HVIRTUAL: t->virt = hlc_type_virtuals + value; break;
		case HENUM: t->tenum = hlc_type_enums + value; break;
		case HENUMTAG: t->tenumtag = hlc_type_tags + value; break;
		case HABSTRACT: t->abs_name = names + value; break;
		case HREF: case HNULL: case HPACKED: t->tparam = hlc_type_table + value; break;
		default: if( value ) t->value_kind = value; break;
		}
	}
	for(i=0,p=hlc_data_natives;i<hlc_data_natives_count;i++,p+=4) {
		hl_native *n = hlc_native_table + i;
		n->lib = (const char*)hlc_chars + p[0];
		n->name = (const char*)hlc_chars + p[1];
		n->t = hlc_type_table + p[2];
		n->findex = p[3];
	}
}

static void hlc_fill_tables( void ) {
	for(int i=0;i<hlc_code.nfunctions;i++) {
		hl_function *f = hlc_code.functions + i;
		f->findex = hlc_function_indices[i * 2];
		f->type = hlc_type_table + hlc_function_indices[i * 2 + 1];
	}
	for(int i=0;i<hlc_code.nglobals;i++)
		hlc_code.globals[i] = hlc_type_table + hlc_global_type_indices[i];
}

/* The owner of each type of a lifetime group, which only the runtime can name. */
static void hlc_assign_lifetimes( void ) {
	if( hlc_lifetime_count == 0 ) return;
	void **owners = (void**)calloc(hlc_code.ntypes + 1,sizeof(void*));
	if( owners == NULL ) hlc_fail("out of memory for lifetime groups", hlc_lifetime_count, 0, 0);
	const int *type = hlc_lifetime_types;
	for(int g=0;g<hlc_lifetime_count;g++) {
		void *owner = hl_gc_lifetime(hlc_lifetime_names[g]);
		for(int i=0;i<hlc_lifetime_sizes[g];i++)
			owners[*type++] = owner;
	}
	hlc_code.type_lifetimes = owners;
}

static void hlc_null_function( void ) {
	hl_error_kind(HL_ERROR_NULL_ACCESS, "Null function ptr");
}

/*
 * `hl_module_init_aot` registers the module in HashLink's dynamic module registry (`hl_module_add`), which allocates its mutex
 * on the GC heap and forces first-page GC heap initialization even for programs that never allocate a managed object. When a
 * closed-world AOT program has no dynamically loaded `.hdll` libraries and neither memory dumps, profiling, nor layout checks
 * are requested, initialize the module directly and set `hl_string_type` without touching the GC heap.
 */
static bool hlc_needs_full_module_init( hl_code *code ) {
	if( hlc_layouts_checked() || hl_setup.profile_event != NULL || getenv("HL_DUMP_MEMORY") != NULL )
		return true;
	for(int i=0;i<code->nnatives;i++)
		if( hlc_native_registrations[i] == NULL && *code->natives[i].lib != HL_PLAIN_C_LIBRARY )
			return true;
	return false;
}

static bool hlc_module_init_fast( hl_module *m ) {
	hl_code *code = m->code;
	int i;
	hl_gc_young_compiled_code();
	void **lifetimes = code->type_lifetimes;
	if( lifetimes )
		for(i=0;i<code->ntypes;i++) code->types[i].gc_owner = lifetimes[i];
	for(i=0;i<code->nnatives;i++) {
		hl_native *n = code->natives + i;
		if( hlc_native_registrations[i] != NULL ) {
			const char *sign = NULL;
			m->functions_ptrs[n->findex] = hlc_native_registrations[i](&sign);
		}
		m->functions_indexes[n->findex] = i + code->nfunctions;
		m->ctx.functions_types[n->findex] = n->t;
	}
	for(i=0;i<code->nfunctions;i++) {
		hl_function *f = code->functions + i;
		if( hlc_functions[f->findex] == NULL ) return false;
		m->functions_ptrs[f->findex] = hlc_functions[f->findex];
		m->functions_indexes[f->findex] = i;
		m->ctx.functions_types[f->findex] = f->type;
	}
	for(i=0;i<code->ntypes;i++) {
		hl_type *t = code->types + i;
		switch( t->kind ) {
		case HOBJ:
		case HSTRUCT:
			t->obj->m = &m->ctx;
			t->obj->global_value = ((int)(int_val)t->obj->global_value)
				? (void**)(int_val)(m->globals_data + m->globals_indexes[(int)(int_val)t->obj->global_value - 1])
				: NULL;
			for(int j=0;j<t->obj->nproto;j++) {
				hl_obj_proto *p = t->obj->proto + j;
				hl_function *f = code->functions + m->functions_indexes[p->findex];
				f->obj = t->obj;
				f->field.name = p->name;
			}
			for(int j=0;j<t->obj->nbindings;j++) {
				int fid = t->obj->bindings[j<<1];
				int mid = t->obj->bindings[(j<<1)|1];
				hl_obj_field *of = hl_obj_field_fetch(t, fid);
				if( of->t->kind == HFUN || of->t->kind == HDYN ) {
					hl_function *f = code->functions + m->functions_indexes[mid];
					f->obj = t->obj;
					f->field.name = of->name;
				}
			}
			if( hl_string_type == NULL && hl_is_string_type(t) )
				hl_string_type = t;
			break;
		case HENUMTAG: {
			hl_type_enum_tag *et = t->tenumtag;
			if( et->boxed_type->kind != HENUM || et->boxed_type->tenum->nconstructs != et->ncases )
				hl_fatal("Invalid scalar enum descriptor");
			et->cache_slots = hl_malloc(&code->alloc, sizeof(void**) * et->ncases);
			for(int k=0;k<et->ncases;k++) {
				int g = et->cache_globals[k];
				if( et->boxed_type->tenum->constructs[k].nparams != 0 || g < 0 || g >= code->nglobals
					|| !hl_same_type(code->globals[g], et->boxed_type) )
					hl_fatal("Invalid scalar enum case global");
				et->cache_slots[k] = (void**)(m->globals_data + m->globals_indexes[g]);
			}
			break;
		}
		case HENUM:
			hl_init_enum(t, &m->ctx);
			t->tenum->global_value = ((int)(int_val)t->tenum->global_value)
				? (void**)(int_val)(m->globals_data + m->globals_indexes[(int)(int_val)t->tenum->global_value - 1])
				: NULL;
			break;
		case HVIRTUAL:
			hl_init_virtual(t, &m->ctx);
			break;
		default:
			break;
		}
	}
	static hl_type_obj obj_entry = {0};
	hl_function *fent = code->functions + m->functions_indexes[code->entrypoint];
	obj_entry.name = USTR("");
	fent->obj = &obj_entry;
	fent->field.name = USTR("init");
	int nroots = 0;
	for(i=0;i<code->nglobals;i++) {
		hl_type *t = code->globals[i];
		void **global = (void**)(m->globals_data + m->globals_indexes[i]);
		if( !hl_is_ptr(t) || *global != NULL ) continue;
		if( t->kind == HFUN ) *global = hlc_null_function;
		nroots++;
	}
	if( nroots > 0 ) {
		void ***roots = (void***)malloc(sizeof(void**) * (size_t)nroots);
		if( roots == NULL ) hl_fatal("Out of memory");
		int r = 0;
		for(i=0;i<code->nglobals;i++) {
			hl_type *t = code->globals[i];
			void **global = (void**)(m->globals_data + m->globals_indexes[i]);
			if( !hl_is_ptr(t) || *global != NULL ) continue;
			roots[r++] = global;
		}
		hl_add_roots_owner(roots, nroots, m);
		free(roots);
	}
	m->debug = false;
	m->patchable = false;
	return true;
}

// The program, run by the SDK's entry points (haxeon_app.c), as an app's development build runs its module. Its arguments are
// the runtime's characters: UTF-16 on Windows, where the entry points are wide (-municode).
#ifdef HL_WIN
int haxeon_app_run( int argc, wchar_t *argv[] ) {
#else
int haxeon_app_run( int argc, char *argv[] ) {
#endif
	vdynamic *ret;
	bool isExc = false;
#ifdef HLC_STATIC_LIBRARIES
	hlc_register_static_libraries();
#endif
	hl_global_init();
	hl_setup.sys_args = (pchar**)(argv + 1);
	hl_setup.sys_nargs = argc - 1;
#ifdef HL_WIN
	hl_sys_init();
#endif
	hl_register_thread(&ret);
	// `hl_setup.file_path` stays NULL in AOT builds; `hx___sys_program_path` (native/runtime/files.c) resolves `hl_sys_exe_path()`
	// lazily on demand so startup skips `readlink` / `GetModuleFileNameW` and string duplication when `programPath()` is unused.
	hx_set_program_build_id(hlc_build_id);
	hl_code *code = &hlc_code;
	hlc_fill_code();
	hlc_fill_tables();
	hlc_fill_functions();
	hlc_fill_types();
	hlc_register_names();
	hlc_assign_lifetimes();
	hl_setup.static_call = hlc_static_call;
	hl_setup.get_wrapper = hlc_get_wrapper;
	hl_module *m = hl_module_alloc(code);
	// The constants are in their globals before initialization, which then leaves them alone and roots the others.
	if( m != NULL ) hlc_fill_constants(m->globals_data, m->globals_indexes);
	bool initialized = m != NULL && (hlc_needs_full_module_init(code)
		? hl_module_init_aot(m, hlc_functions, hlc_native_registrations) != 0
		: hlc_module_init_fast(m));
	if( !initialized ) {
		fprintf(stderr, "hlc: module initialization failed\n");
		return 70;
	}
	hlc_fill_globals(m->globals_data, m->globals_indexes);
	hlc_link_static_libraries(m);
	hlc_fill_natives(m->functions_ptrs);
	if( hlc_layouts_checked() ) hlc_check_layouts(m);
	hlc_stack_init(m, hlc_functions, hlc_slot_count);
	// The collector describes its allocation fast path for each type the code allocates inline; an empty descriptor allocates
	// through hl_alloc_obj.
	for(int i=0;i<hlc_alloc_count;i++)
		if( !hl_c_alloc_supported() || !hl_c_alloc_prepare(code->types + hlc_alloc_types[i], hlc_alloc_refs[i])
			|| !hl_inline_alloc_layout(hlc_alloc_refs[i]) )
			memset(hlc_alloc_refs[i], 0, sizeof(hl_jit_alloc_data));
#if defined(HL_WIN_DESKTOP) || defined(HL_XBS)
	vclosure cl = { 0 };
	cl.t = code->functions[m->functions_indexes[hlc_entry]].type;
	cl.fun = hlc_functions[hlc_entry];
	ret = hl_dyn_call_safe(&cl, NULL, 0, &isExc);
#else
	hl_trap_ctx trap;
	ret = NULL;
	hl_trap(trap, ret, on_exception);
	((void (*)(void))hlc_functions[hlc_entry])();
	hl_endtrap(trap);
	goto after_entry;
on_exception:
	hl_endtrap(trap);
	isExc = true;
after_entry:;
#endif
	fflush(stdout);
	if( isExc ) {
		hlc_expand_exception_stack();
		hl_print_uncaught_exception(ret);
		return 1;
	}
	return 0;
}
