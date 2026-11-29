/* What the native-library calls (native_call.c) offer native tracing (native_trace.c). */
#ifndef REALTIME_NATIVE_CALL_H
#define REALTIME_NATIVE_CALL_H
#include "runtime.h"

/* A loaded native library, shared by the calls into it while any holds a reference. */
typedef struct haxeon_native_control {
	void *handle;
	int references;
} haxeon_native_control;

/* The library `library_name` as a call already loaded it, or null. */
REALTIME_INTERNAL haxeon_native_control *haxeon_native_cached_control( const char *library_name );

#ifndef _WIN32
/* `name` in the library `handle`, or null with the loader's message in `error`. */
REALTIME_INTERNAL void *haxeon_native_dlsym( void *handle, const char *name, const char **error );
#endif
#endif
