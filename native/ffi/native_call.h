/* What the native-library calls (native/ffi/native_call.c) offer native tracing (native_trace.c). */
#ifndef HX_NATIVE_CALL_H
#define HX_NATIVE_CALL_H
#include "../runtime/runtime.h"

/*
 * `symbol` in the library `library_name` names, or null when that library is not loaded or has no such symbol. It finds the
 * library whichever loader opened it, the dispatch's or the VM's for a direct call, and never loads it.
 */
HX_INTERNAL void *haxeon_native_loaded_symbol( const char *library_name, const char *symbol );
#endif
