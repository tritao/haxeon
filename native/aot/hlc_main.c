/* The start of a program Haxeon compiled to C (docs/design/AOT_BACKEND.md). The generated image.c holds the module image,
 * the slot table, the call trampolines and the layouts the C code assumes. The runtime builds its types, globals, natives and
 * constants from the image with the fork's own module initialization, given the C functions as the module's code
 * (`hl_module_init_aot`: nothing is compiled), so the C code shares every layout decision with the JIT. */
#include <hl.h>
#include <hlmodule.h>
#include <hlc_prelude.h>

HL_API vbyte *hl_sys_exe_path( void );

extern const unsigned long long hlc_image[]; // the image's bytes as little-endian words
extern const int hlc_image_size;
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
/* The generated code names types, globals and natives by stable names, not table positions, so an added type recompiles only
 * the files that use it; image.c lists each named one with its position, and the pointers are set here before anything runs. */
extern const int hlc_type_ref_count;
extern hl_type **const hlc_type_refs[];
extern const int hlc_type_ref_indices[];
extern const int hlc_global_ref_count;
extern void **const hlc_global_refs[];
extern const int hlc_global_ref_indices[];
extern const int hlc_native_ref_count;
extern void **const hlc_native_refs[];
extern const int hlc_native_ref_indices[];
extern const hlc_signature hlc_signatures[];
extern const int hlc_signature_count;
extern const char hlc_build_id[]; // build_id.c: the digest of the program's other C sources

HL_API void hx_set_program_build_id( const char *id );

void hlc_stack_init( hl_module *m, void **functions, int count );
void hlc_expand_exception_stack( void );

static hl_type *hlc_types;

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
 * and a slot another type took is found again by the search. */
#define HLC_SIGNATURE_CACHE 256
typedef struct {
	hl_type *type;
	const hlc_signature *signature;
} hlc_signature_slot;
HL_THREAD_STATIC_VAR hlc_signature_slot hlc_signature_cache[HLC_SIGNATURE_CACHE];

static const hlc_signature *hlc_signature_of( hl_type *t ) {
	uintptr_t bits = (uintptr_t)t;
	hlc_signature_slot *slot = hlc_signature_cache + (((bits >> 4) ^ (bits >> 12)) & (HLC_SIGNATURE_CACHE - 1));
	if( slot->type != t ) {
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
/* Registers each of them: cmake/aot generates it. A call and not a constructor, so no linker can drop a library's table. */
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
		hl_runtime_obj *rt = hl_get_obj_rt(hlc_types + type);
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

// The program, run by the SDK's entry points (haxeon_app.c), as an app's development build runs its module. Its arguments are
// the runtime's characters: UTF-16 on Windows, where the entry points are wide (-municode).
#ifdef HL_WIN
int haxeon_app_run( int argc, wchar_t *argv[] ) {
#else
int haxeon_app_run( int argc, char *argv[] ) {
#endif
	vdynamic *ret;
	bool isExc = false;
	char *error = NULL;
#ifdef HLC_STATIC_LIBRARIES
	hlc_register_static_libraries();
#endif
	hl_global_init();
	hl_setup.sys_args = (pchar**)(argv + 1);
	hl_setup.sys_nargs = argc - 1;
	hl_sys_init();
	hl_register_thread(&ret);
	// The program is the executable itself, which programPath() names, as it names the module the JIT runs. A copy outside
	// the collector's memory, as the JIT's file path is.
	pchar *program = (pchar*)hl_sys_exe_path();
	if( program != NULL ) {
#ifdef HL_WIN
		hl_setup.file_path = _wcsdup(program);
#else
		hl_setup.file_path = strdup(program);
#endif
	}
	hx_set_program_build_id(hlc_build_id);
	hl_code *code = hl_code_read_image((const unsigned char*)hlc_image, hlc_image_size, &error);
	if( code == NULL ) {
		fprintf(stderr, "hlc: invalid module image: %s\n", error ? error : "?");
		return 70;
	}
	hl_setup.static_call = hlc_static_call;
	hl_setup.get_wrapper = hlc_get_wrapper;
	hl_module *m = hl_module_alloc(code);
	if( m == NULL || !hl_module_init_aot(m, hlc_functions, hlc_native_registrations) ) {
		fprintf(stderr, "hlc: module initialization failed\n");
		return 70;
	}
	hl_code_free_function_data(code);
	hlc_types = code->types;
	for(int i=0;i<hlc_type_ref_count;i++)
		*hlc_type_refs[i] = hlc_types + hlc_type_ref_indices[i];
	for(int i=0;i<hlc_global_ref_count;i++)
		*hlc_global_refs[i] = m->globals_data + m->globals_indexes[hlc_global_ref_indices[i]];
	hlc_link_static_libraries(m);
	for(int i=0;i<hlc_native_ref_count;i++)
		*hlc_native_refs[i] = m->functions_ptrs[hlc_native_ref_indices[i]];
	if( hlc_layouts_checked() ) hlc_check_layouts(m);
	hlc_stack_init(m, hlc_functions, hlc_slot_count);
	// The collector describes its allocation fast path for each type the code allocates inline; an empty descriptor allocates
	// through hl_alloc_obj.
	for(int i=0;i<hlc_alloc_count;i++)
		if( !hl_jit_alloc_supported() || !hl_jit_alloc_prepare(hlc_types + hlc_alloc_types[i], hlc_alloc_refs[i])
			|| !hl_inline_alloc_layout(hlc_alloc_refs[i]) )
			memset(hlc_alloc_refs[i], 0, sizeof(hl_jit_alloc_data));
	vclosure cl = { 0 };
	cl.t = code->functions[m->functions_indexes[hlc_entry]].type;
	cl.fun = hlc_functions[hlc_entry];
	ret = hl_dyn_call_safe(&cl, NULL, 0, &isExc);
	fflush(stdout);
	if( isExc ) {
		hlc_expand_exception_stack();
		hl_print_uncaught_exception(ret);
		return 1;
	}
	return 0;
}
