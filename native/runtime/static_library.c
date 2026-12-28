/*
 * The native libraries a program compiled ahead of time has linked in, by the names its bindings give them. Both ways to a C
 * function look here before they ask the system's loader: the dispatch (native/ffi/native_call.c) and a direct call, which
 * the program's start resolves (native/aot/hlc_main.c).
 */
#include "static_library.h"
#include <string.h>

/* The libraries linked into this executable (haxeon_native_static_library), newest first. */
static haxeon_native_static_library *haxeon_native_static_libraries = NULL;

void haxeon_native_register_static( haxeon_native_static_library *library ) {
	library->next = haxeon_native_static_libraries;
	haxeon_native_static_libraries = library;
}

haxeon_native_static_library *haxeon_native_static_named( const char *name ) {
	haxeon_native_static_library *library = haxeon_native_static_libraries;
	while( library != NULL && strcmp(library->name,name) != 0 ) library = library->next;
	return library;
}

haxeon_native_static_library *haxeon_native_static_handle( void *handle ) {
	haxeon_native_static_library *library = haxeon_native_static_libraries;
	while( library != NULL && (void *)library != handle ) library = library->next;
	return library;
}

void *haxeon_native_static_symbol_named( const haxeon_native_static_library *library, const char *name ) {
	int low = 0, high = library->count - 1;
	while( low <= high ) {
		int middle = low + (high - low) / 2;
		int order = strcmp(name,library->symbols[middle].name);
		if( order == 0 ) return library->symbols[middle].address;
		if( order < 0 ) high = middle - 1;
		else low = middle + 1;
	}
	return NULL;
}
