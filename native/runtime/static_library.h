/* The native libraries linked into a program compiled ahead of time (static_library.c). */
#ifndef HX_STATIC_LIBRARY_H
#define HX_STATIC_LIBRARY_H

/* One function of a library linked into the executable. */
typedef struct {
	const char *name;
	void *address;
} haxeon_native_static_symbol;

/*
 * A native library linked into a program compiled ahead of time instead of loaded beside it. `name` is the one its bindings
 * give it (`@library`), and `symbols` the functions the program may call, in strcmp's order, which its build generates
 * (cmake/haxeon-static-symbols.cmake) and registers at the start of the program.
 */
typedef struct haxeon_native_static_library {
	const char *name;
	const haxeon_native_static_symbol *symbols;
	int count;
	struct haxeon_native_static_library *next;
} haxeon_native_static_library;

/* Makes `library`, which must outlive the program, the one `library->name` opens. Not for use once threads run. */
void haxeon_native_register_static( haxeon_native_static_library *library );

/* The library linked in as `name`, or null. */
haxeon_native_static_library *haxeon_native_static_named( const char *name );

/* `handle` as a library linked in, or null when the system's loader opened it. */
haxeon_native_static_library *haxeon_native_static_handle( void *handle );

/* The function `name` of `library`, or null when it has none. */
void *haxeon_native_static_symbol_named( const haxeon_native_static_library *library, const char *name );
#endif
