#define HL_GC_WRITE_FAMILY "runtime/native_call"
#include "native_call_internal.h"

#ifdef _WIN32
#define HAXEON_NATIVE_TLS __declspec(thread)
#else
#define HAXEON_NATIVE_TLS _Thread_local
#endif

static HAXEON_NATIVE_TLS char haxeon_native_error[512];

const char *haxeon_native_get_error( void ) {
	return haxeon_native_error;
}

void haxeon_native_set_error( const char *message ) {
	if( message == NULL ) message = "Unknown native loader error";
	snprintf(haxeon_native_error,sizeof(haxeon_native_error),"%s",message);
}

void haxeon_native_clear_error( void ) {
	haxeon_native_error[0] = 0;
}

#ifdef _WIN32
static void haxeon_native_set_windows_load_error( const char *path ) {
	DWORD code = GetLastError();
	char system_message[256];
	DWORD length = FormatMessageA(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,NULL,code,0,system_message,
		(DWORD)sizeof(system_message),NULL);
	if( length > 0 ) {
		while( length > 0 && (system_message[length - 1] == '\r' || system_message[length - 1] == '\n' || system_message[length - 1] == ' ') )
			system_message[--length] = 0;
		snprintf(haxeon_native_error,sizeof(haxeon_native_error),"LoadLibraryExW failed for %s (error %lu): %s",path,(unsigned long)code,system_message);
	} else
		snprintf(haxeon_native_error,sizeof(haxeon_native_error),"LoadLibraryExW failed for %s (error %lu)",path,(unsigned long)code);
}
#endif

#ifndef _WIN32
/* `name` in the library `handle` the loader opened, or null with the loader's message in `error`. */
static void *haxeon_native_dlsym( void *handle, const char *name, const char **error ) {
	dlerror();
	void *symbol = dlsym(handle,name);
	const char *loader_error = dlerror();
#ifdef __APPLE__
	/* The native-call metadata path may add Mach-O's object-file underscore
	   to an Itanium name that already begins with the ABI's _Z prefix. */
	if( symbol == NULL && name != NULL && name[0] == '_' && name[1] == '_' && name[2] == 'Z' ) {
		dlerror();
		symbol = dlsym(handle,name + 1);
		loader_error = dlerror();
	}
#endif
	if( error != NULL ) *error = loader_error;
	return symbol;
}
#endif

/* `name` in the library `handle`, opened or linked in, or null. */
void *haxeon_native_symbol( void *handle, const char *name ) {
	haxeon_native_static_library *linked = haxeon_native_static_handle(handle);
	if( linked != NULL ) return haxeon_native_static_symbol_named(linked,name);
#ifdef _WIN32
	return (void *)GetProcAddress((HMODULE)handle,name);
#else
	return haxeon_native_dlsym(handle,name,NULL);
#endif
}

static void haxeon_native_unload( void *handle ) {
	if( handle == NULL || haxeon_native_static_handle(handle) != NULL ) return;
#ifdef _WIN32
	FreeLibrary((HMODULE)handle);
#else
	dlclose(handle);
#endif
}

void haxeon_native_release_control( haxeon_native_control *control ) {
	if( control == NULL ) return;
	if( atomic_fetch_sub_explicit(&control->references, 1, memory_order_acq_rel) == 1 ) {
		haxeon_native_unload(control->handle);
		control->handle = NULL;
		free(control);
	}
}

static void haxeon_native_library_finalize( void *value ) {
	haxeon_native_library *library = (haxeon_native_library *)value;
	haxeon_native_release_control(library->control);
	library->control = NULL;
}

static void haxeon_native_function_finalize( void *value ) {
	haxeon_native_function *function = (haxeon_native_function *)value;
	haxeon_native_release_control(function->control);
	function->control = NULL;
	function->symbol = NULL;
}

static char *haxeon_native_library_path( const char *name ) {
	if( strchr(name,'/') != NULL || strchr(name,'\\') != NULL || strchr(name,'.') != NULL )
		return haxeon_native_string((const vbyte *)name,(int)strlen(name));
#ifdef _WIN32
	const char *prefix = "", *suffix = ".dll";
#elif defined(__APPLE__)
	const char *prefix = "lib", *suffix = ".dylib";
#else
	const char *prefix = "lib", *suffix = ".so";
#endif
	size_t prefix_length = strlen(prefix), name_length = strlen(name), suffix_length = strlen(suffix);
	char *path = (char *)malloc(prefix_length + name_length + suffix_length + 1);
	if( path == NULL ) return NULL;
	memcpy(path,prefix,prefix_length);
	memcpy(path + prefix_length,name,name_length);
	memcpy(path + prefix_length + name_length,suffix,suffix_length + 1);
	return path;
}

void *haxeon_native_loaded_symbol( const char *library_name, const char *symbol ) {
	haxeon_native_static_library *linked = haxeon_native_static_named(library_name);
	if( linked != NULL ) return haxeon_native_static_symbol_named(linked,symbol);
	char *path = haxeon_native_library_path(library_name);
	if( path == NULL ) return NULL;
	void *found = NULL;
#ifdef _WIN32
	int wide_length = MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,path,-1,NULL,0);
	wchar_t *wide = wide_length > 0 ? (wchar_t *)malloc((size_t)wide_length * sizeof(wchar_t)) : NULL;
	if( wide != NULL ) {
		MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,path,-1,wide,wide_length);
		for( int index = 0; wide[index] != 0; index++ )
			if( wide[index] == L'/' ) wide[index] = L'\\';
		/* No reference is taken: the loader that opened the library keeps it. */
		HMODULE module = GetModuleHandleW(wide);
		if( module != NULL ) found = (void *)GetProcAddress(module,symbol);
		free(wide);
	}
#else
	void *handle = dlopen(path,RTLD_NOW | RTLD_LOCAL | RTLD_NOLOAD);
	if( handle != NULL ) {
		found = haxeon_native_dlsym(handle,symbol,NULL);
		/* Drops only this lookup's reference: the loader that opened the library keeps it. */
		dlclose(handle);
	}
#endif
	free(path);
	return found;
}

haxeon_native_library *haxeon_native_open_internal( vbyte *path_bytes, int path_length ) {
	char *name = haxeon_native_string(path_bytes,path_length);
	if( name == NULL ) {
		haxeon_native_set_error("Invalid or out-of-memory library path");
		return NULL;
	}
	void *handle = haxeon_native_static_named(name);
	char *path = handle != NULL ? NULL : haxeon_native_library_path(name);
	free(name);
	if( handle == NULL && path == NULL ) {
		haxeon_native_set_error("Could not resolve native library name");
		return NULL;
	}
	if( handle == NULL ) {
#ifdef _WIN32
	int wide_length = MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,path,-1,NULL,0);
	if( wide_length > 0 ) {
		wchar_t *wide = (wchar_t *)malloc((size_t)wide_length * sizeof(wchar_t));
		if( wide != NULL ) {
			MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,path,-1,wide,wide_length);
			for( int index = 0; wide[index] != 0; index++ )
				if( wide[index] == L'/' ) wide[index] = L'\\';
			DWORD flags = 0;
			/* Native packages commonly place a thunk and its CMake-built
			   dependency side by side. For an absolute path, search the loaded
			   module's directory first so dependent HDLLs resolve beside it. */
			if ((path[0] != 0 && path[1] == ':') || (path[0] == '\\' && path[1] == '\\'))
				flags = LOAD_WITH_ALTERED_SEARCH_PATH;
			handle = (void *)LoadLibraryExW(wide,NULL,flags);
			free(wide);
		}
	}
	if( handle == NULL ) haxeon_native_set_windows_load_error(path);
#else
	dlerror();
	handle = dlopen(path,RTLD_NOW | RTLD_LOCAL);
	if( handle == NULL ) haxeon_native_set_error(dlerror());
#endif
	}
	free(path);
	if( handle == NULL ) return NULL;
	haxeon_native_control *control = (haxeon_native_control *)malloc(sizeof(haxeon_native_control));
	if( control == NULL ) {
		haxeon_native_unload(handle);
		haxeon_native_set_error("Could not allocate native library control");
		return NULL;
	}
	control->handle = handle;
	atomic_init(&control->references, 1);
	haxeon_native_library *library = (haxeon_native_library *)hl_gc_alloc_finalizer(sizeof(haxeon_native_library));
	library->finalize = haxeon_native_library_finalize;
	library->control = control;
	haxeon_native_clear_error();
	return library;
}

HL_PRIM haxeon_native_library *HL_NAME(native_open)( vbyte *path_bytes, int path_length ) {
	return haxeon_native_open_internal(path_bytes,path_length);
}
DEFINE_PRIM(_ABSTRACT(native_library),native_open,_BYTES _I32);

bool haxeon_native_close_internal( haxeon_native_library *library ) {
	if( library == NULL || library->control == NULL ) return false;
	haxeon_native_release_control(library->control);
	library->control = NULL;
	return true;
}

HL_PRIM bool HL_NAME(native_close)( haxeon_native_library *library ) {
	return haxeon_native_close_internal(library);
}
DEFINE_PRIM(_BOOL,native_close,_ABSTRACT(native_library));

haxeon_native_function *haxeon_native_resolve_internal( haxeon_native_library *library, vbyte *symbol_bytes, int symbol_length,
	vbyte *argument_codes, int argument_count, int result_type ) {
	if( library == NULL || library->control == NULL || library->control->handle == NULL ) {
		haxeon_native_set_error("Native library is closed");
		return NULL;
	}
	if( argument_count < 0 || argument_count > HAXEON_NATIVE_MAX_ARGUMENTS || (argument_count > 0 && argument_codes == NULL) ) {
		haxeon_native_set_error("Invalid native call argument signature");
		return NULL;
	}
	char *symbol_name = haxeon_native_string(symbol_bytes,symbol_length);
	if( symbol_name == NULL ) {
		haxeon_native_set_error("Invalid or out-of-memory symbol name");
		return NULL;
	}
	void *symbol = NULL;
	haxeon_native_static_library *linked = haxeon_native_static_handle(library->control->handle);
	if( linked != NULL ) {
		symbol = haxeon_native_static_symbol_named(linked,symbol_name);
		if( symbol == NULL )
			snprintf(haxeon_native_error,sizeof(haxeon_native_error),"The library %s linked into this program has no %s",
				linked->name,symbol_name);
	} else {
#ifdef _WIN32
	symbol = (void *)GetProcAddress((HMODULE)library->control->handle,symbol_name);
	if( symbol == NULL ) haxeon_native_set_error("GetProcAddress failed");
#else
	const char *loader_error = NULL;
	symbol = haxeon_native_dlsym(library->control->handle,symbol_name,&loader_error);
	if( loader_error != NULL ) {
		haxeon_native_set_error(loader_error);
		symbol = NULL;
	}
#endif
	}
	free(symbol_name);
	if( symbol == NULL ) return NULL;
	haxeon_native_function *function = (haxeon_native_function *)hl_gc_alloc_finalizer(sizeof(haxeon_native_function));
	memset(function,0,sizeof(*function));
	function->finalize = haxeon_native_function_finalize;
	function->symbol = symbol;
	function->argument_count = argument_count;
	function->result_type = result_type;
	for( int index = 0; index < argument_count; index++ ) {
		function->argument_types[index] = haxeon_native_ffi_type(argument_codes[index],false);
		if( function->argument_types[index] == NULL ) {
			haxeon_native_set_error("Unsupported native call argument type");
			function->symbol = NULL;
			return NULL;
		}
	}
	ffi_type *ffi_result = haxeon_native_ffi_type(result_type,true);
	if( ffi_result == NULL || ffi_prep_cif(&function->cif,FFI_DEFAULT_ABI,(unsigned int)argument_count,ffi_result,function->argument_types) != FFI_OK ) {
		haxeon_native_set_error("Could not prepare native call signature");
		function->symbol = NULL;
		return NULL;
	}
	function->control = library->control;
	atomic_fetch_add_explicit(&function->control->references, 1, memory_order_relaxed);
	haxeon_native_clear_error();
	return function;
}

HL_PRIM haxeon_native_function *HL_NAME(native_resolve)( haxeon_native_library *library, vbyte *symbol_bytes, int symbol_length,
	vbyte *argument_codes, int argument_count, int result_type ) {
	return haxeon_native_resolve_internal(library,symbol_bytes,symbol_length,argument_codes,argument_count,result_type);
}
DEFINE_PRIM(_ABSTRACT(native_function),native_resolve,_ABSTRACT(native_library) _BYTES _I32 _BYTES _I32 _I32);

/* Why the bridge's last call on this thread failed. */
HL_PRIM vstring *HL_NAME(native_last_error)( void ) {
	return haxeon_native_utf8_size(haxeon_native_error) < 0 ? hx_string_from_utf8("Native call failed with an invalid diagnostic") : hx_string_from_utf8(haxeon_native_error);
}
DEFINE_PRIM(_STRING,native_last_error,_NO_ARG);

HL_PRIM vstring *HL_NAME(native_cxx_last_error)( vstring *library ) {
	if( library == NULL ) hl_error("C++ thunk error lookup requires a library");
	const char *converted = hx_string_utf8(library);
	char *library_name = haxeon_native_string((const vbyte *)converted,(int)strlen(converted));
	if( library_name == NULL ) hl_error("Invalid C++ thunk library name");
	typedef const char *(*haxeon_cxx_last_error_function)( void );
	haxeon_cxx_last_error_function get_error =
		(haxeon_cxx_last_error_function)haxeon_native_loaded_symbol(library_name,"haxeon_cxx_thunk_last_error");
	free(library_name);
	if( get_error == NULL ) hl_error("Could not find haxeon_cxx_thunk_last_error in a loaded C++ thunk library");
	const char *message = get_error();
	vstring *result = NULL;
	if( message != NULL && message[0] != 0 )
		result = haxeon_native_utf8_size(message) < 0 ? hx_string_from_utf8("C++ thunk returned an invalid diagnostic") : hx_string_from_utf8(message);
	return result;
}
DEFINE_PRIM(_STRING,native_cxx_last_error,_STRING);
