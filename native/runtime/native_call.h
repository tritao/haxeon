/* What the native-library calls (native_call.c) offer native tracing (native_trace.c). */
#ifndef REALTIME_NATIVE_CALL_H
#define REALTIME_NATIVE_CALL_H
#include "runtime.h"

/*
 * `symbol` in the library `library_name` names, or null when that library is not loaded or has no such symbol. It finds the
 * library whichever loader opened it, the dispatch's or the VM's for a direct call, and never loads it.
 */
REALTIME_INTERNAL void *haxeon_native_loaded_symbol( const char *library_name, const char *symbol );
#endif
