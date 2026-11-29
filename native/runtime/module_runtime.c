#include "runtime.h"

static HL_NO_RETURN( void realtime_raise_module_exception( void ) );
static void realtime_raise_module_exception( void ) {
	/* A module exception owns generation-specific type metadata. Never let that
	   value escape into the host exception machinery after the call returns. */
	hl_thread_info *thread = hl_get_thread();
	thread->exc_value = NULL;
	thread->exc_stack_count = 0;
	memset(thread->exc_stack_trace,0,sizeof(thread->exc_stack_trace));
	hl_error("Runtime module call raised an exception");
}

HL_PRIM hl_runtime_module *HL_NAME(load)( vbyte *bytes, int length, vbyte *identity, int identity_length ) {
	hl_runtime_module *runtime = NULL;
	return hl_runtime_module_load(bytes,length,identity,identity_length,&runtime) == HL_RUNTIME_OK ? runtime : NULL;
}
DEFINE_PRIM(_ABSTRACT(realtime_module),load,_BYTES _I32 _BYTES _I32);

/* The stable id of the function named `name` (UTF-8, NUL-terminated), or -1. */
HL_PRIM int HL_NAME(function_id)( hl_runtime_module *runtime, vbyte *name ) {
	return hl_runtime_module_function_id(runtime,(const char*)name);
}
DEFINE_PRIM(_I32,function_id,_ABSTRACT(realtime_module) _BYTES);

HL_PRIM int HL_NAME(call_i32)( hl_runtime_module *runtime, int stable_id ) {
	int result = 0;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_i32(runtime,stable_id,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) realtime_raise_module_exception();
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime function call (status %d, stable ID %d)",status,stable_id);
	return result;
}
DEFINE_PRIM(_I32,call_i32,_ABSTRACT(realtime_module) _I32);

HL_PRIM void HL_NAME(call_void)( hl_runtime_module *runtime, int stable_id ) {
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_void(runtime,stable_id,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) realtime_raise_module_exception();
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime void function call (status %d)",status);
}
DEFINE_PRIM(_VOID,call_void,_ABSTRACT(realtime_module) _I32);

HL_PRIM vbyte *HL_NAME(call_bytes)( hl_runtime_module *runtime, int stable_id ) {
	vbyte *result = NULL;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_bytes(runtime,stable_id,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) realtime_raise_module_exception();
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime string function call (status %d)",status);
	return result;
}
DEFINE_PRIM(_BYTES,call_bytes,_ABSTRACT(realtime_module) _I32);

HL_PRIM realtime_bytes *HL_NAME(call_managed_bytes)( hl_runtime_module *runtime, int stable_id ) {
	realtime_bytes *source = NULL;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_abstract(runtime,stable_id,USTR("realtime_bytes"),(void**)&source,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) realtime_raise_module_exception();
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime managed-bytes call (status %d, stable ID %d)",status,stable_id);
	if( source == NULL ) return NULL;
	realtime_bytes *result = realtime_bytes_make(source->length);
	if( source->length > 0 ) memcpy(result->data,source->data,(size_t)source->length);
	return result;
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),call_managed_bytes,_ABSTRACT(realtime_module) _I32);

HL_PRIM void HL_NAME(call_bytes1)( hl_runtime_module *runtime, int stable_id, vbyte *argument ) {
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_bytes1(runtime,stable_id,argument,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) realtime_raise_module_exception();
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime string argument function call (status %d)",status);
}
DEFINE_PRIM(_VOID,call_bytes1,_ABSTRACT(realtime_module) _I32 _BYTES);

HL_PRIM vdynamic *HL_NAME(call_closure)( hl_runtime_module *runtime, int stable_id ) {
	vclosure *result = NULL;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_closure(runtime,stable_id,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) realtime_raise_module_exception();
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime closure function call (status %d)",status);
	return (vdynamic*)result;
}
DEFINE_PRIM(_DYN,call_closure,_ABSTRACT(realtime_module) _I32);

HL_PRIM int HL_NAME(call_closure_i32)( hl_runtime_module *runtime, vclosure *closure ) {
	int result = 0;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_retained_closure_i32(runtime,closure,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) realtime_raise_module_exception();
	if( status != HL_RUNTIME_OK ) hl_error("Invalid retained runtime closure (status %d)",status);
	return result;
}
DEFINE_PRIM(_I32,call_closure_i32,_ABSTRACT(realtime_module) _DYN);

HL_PRIM vdynamic *HL_NAME(call_object)( hl_runtime_module *runtime, int stable_id ) {
	vdynamic *result = NULL, *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_object(runtime,stable_id,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) realtime_raise_module_exception();
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime object function call (status %d)",status);
	return result;
}
DEFINE_PRIM(_DYN,call_object,_ABSTRACT(realtime_module) _I32);

HL_PRIM int HL_NAME(call_i32_object)( hl_runtime_module *runtime, int stable_id, vdynamic *argument ) {
	int result = 0;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_i32_object(runtime,stable_id,argument,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) realtime_raise_module_exception();
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime object argument call (status %d)",status);
	return result;
}
DEFINE_PRIM(_I32,call_i32_object,_ABSTRACT(realtime_module) _I32 _DYN);

HL_PRIM int HL_NAME(validate_call)( hl_runtime_module *runtime, int stable_id, int shape ) {
	return hl_runtime_module_validate_call(runtime,stable_id,shape);
}
DEFINE_PRIM(_I32,validate_call,_ABSTRACT(realtime_module) _I32 _I32);

HL_PRIM int HL_NAME(patch)( hl_runtime_module *runtime, vbyte *bytes, int length ) {
	return hl_runtime_module_apply_hlp(runtime,bytes,length);
}
DEFINE_PRIM(_I32,patch,_ABSTRACT(realtime_module) _BYTES _I32);

/* Why the last patch's migrations failed, as a managed copy, or NULL. */
HL_PRIM vbyte *HL_NAME(patch_message)( hl_runtime_module *runtime ) {
	const uchar *message = hl_runtime_module_patch_message(runtime);
	int length;
	vbyte *bytes;
	if( message == NULL ) return NULL;
	length = ustrlen(message);
	bytes = (vbyte*)hl_gc_alloc_noptr((length + 1) * sizeof(uchar));
	memcpy(bytes,message,(length + 1) * sizeof(uchar));
	return bytes;
}
DEFINE_PRIM(_BYTES,patch_message,_ABSTRACT(realtime_module));

/* What keeps the module from retiring, as a managed copy, or NULL when nothing it allocated is live. */
HL_PRIM vbyte *HL_NAME(describe_borrowers)( hl_runtime_module *runtime ) {
	uchar *message = hl_runtime_module_describe_borrowers(runtime);
	int length;
	vbyte *bytes;
	if( message == NULL ) return NULL;
	length = ustrlen(message);
	bytes = (vbyte*)hl_gc_alloc_noptr((length + 1) * sizeof(uchar));
	memcpy(bytes,message,(length + 1) * sizeof(uchar));
	free(message);
	return bytes;
}
DEFINE_PRIM(_BYTES,describe_borrowers,_ABSTRACT(realtime_module));

HL_PRIM int HL_NAME(allocation_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_allocation_count(runtime);
}
DEFINE_PRIM(_I32,allocation_count,_ABSTRACT(realtime_module));

HL_PRIM int HL_NAME(patch_jit_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_jit_count(runtime);
}
DEFINE_PRIM(_I32,patch_jit_count,_ABSTRACT(realtime_module));

HL_PRIM vbyte *HL_NAME(jit_location)( hl_runtime_module *runtime, int stable_id ) {
	const char *location = hl_runtime_module_resolve_jit_location(runtime,stable_id);
	int length;
	vbyte *bytes;
	if( location == NULL ) return NULL;
	length = (int)strlen(location);
	bytes = (vbyte*)hl_gc_alloc_noptr((length + 1) * 2);
	for(int i=0;i<length;i++) {
		bytes[i * 2] = (vbyte)location[i];
		bytes[i * 2 + 1] = 0;
	}
	bytes[length * 2] = 0;
	bytes[length * 2 + 1] = 0;
	return bytes;
}
DEFINE_PRIM(_BYTES,jit_location,_ABSTRACT(realtime_module) _I32);

HL_PRIM int HL_NAME(entry_state)( hl_runtime_module *runtime, int stable_id ) {
	return hl_runtime_module_entry_state(runtime,stable_id);
}
DEFINE_PRIM(_I32,entry_state,_ABSTRACT(realtime_module) _I32);

HL_PRIM int HL_NAME(calls_directly)( hl_runtime_module *runtime, int caller_id, int callee_id ) {
	return hl_runtime_module_calls_directly(runtime,caller_id,callee_id);
}
DEFINE_PRIM(_I32,calls_directly,_ABSTRACT(realtime_module) _I32 _I32);

HL_PRIM int HL_NAME(debug_region_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_debug_region_count(runtime);
}
DEFINE_PRIM(_I32,debug_region_count,_ABSTRACT(realtime_module));

HL_PRIM int HL_NAME(retired_allocation_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_retired_allocation_count(runtime);
}
DEFINE_PRIM(_I32,retired_allocation_count,_ABSTRACT(realtime_module));

HL_PRIM int HL_NAME(type_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_type_count(runtime);
}
DEFINE_PRIM(_I32,type_count,_ABSTRACT(realtime_module));

HL_PRIM int HL_NAME(type_capacity)( hl_runtime_module *runtime ) {
	return hl_runtime_module_type_capacity(runtime);
}
DEFINE_PRIM(_I32,type_capacity,_ABSTRACT(realtime_module));

HL_PRIM int HL_NAME(live_allocation_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_live_allocation_count(runtime);
}
DEFINE_PRIM(_I32,live_allocation_count,_ABSTRACT(realtime_module));

HL_PRIM int HL_NAME(native_root_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_native_root_count(runtime);
}
DEFINE_PRIM(_I32,native_root_count,_ABSTRACT(realtime_module));

HL_PRIM void HL_NAME(retirement_status)( hl_runtime_module *runtime, vbyte *out ) {
	hl_module_retirement_status status;
	int fields[4];
	if( out == NULL ) return;
	hl_runtime_module_retirement_status_get(runtime,&status);
	fields[0] = status.live_managed_allocations;
	fields[1] = status.owned_native_roots;
	fields[2] = status.registry_readers;
	fields[3] = status.flags;
	memcpy(out,fields,sizeof(fields));
}
DEFINE_PRIM(_VOID,retirement_status,_ABSTRACT(realtime_module) _BYTES);

HL_PRIM int HL_NAME(revision)( hl_runtime_module *runtime ) {
	return hl_runtime_module_revision(runtime);
}
DEFINE_PRIM(_I32,revision,_ABSTRACT(realtime_module));

HL_PRIM void HL_NAME(set_patch_failure_stage)( hl_runtime_module *runtime, int stage ) {
	hl_runtime_module_set_patch_failure_stage(runtime,stage);
}
DEFINE_PRIM(_VOID,set_patch_failure_stage,_ABSTRACT(realtime_module) _I32);

#ifdef _MSC_VER
#	define RUNTIME_NOINLINE __declspec(noinline)
#else
#	define RUNTIME_NOINLINE __attribute__((noinline))
#endif

/*
 * Zeroes the unused stack below the caller. Whether a module can retire is decided by a collection, which scans the
 * stack conservatively: the frames of the call that decides start in memory earlier calls left, and an uninitialized
 * word there that still points into the module (a closure's environment, say) kept it from retiring.
 */
static RUNTIME_NOINLINE void clear_stack_below( void ) {
	volatile unsigned char words[65536];
	for(int i=0;i<(int)sizeof(words);i++) words[i] = 0;
}

HL_PRIM void HL_NAME(clear_unused_stack)() {
	clear_stack_below();
}
DEFINE_PRIM(_VOID,clear_unused_stack,_NO_ARG);

HL_PRIM int HL_NAME(dispose)( hl_runtime_module *runtime ) {
	return hl_runtime_module_release(runtime);
}
DEFINE_PRIM(_I32,dispose,_ABSTRACT(realtime_module));

HL_PRIM int HL_NAME(retry_failed_retirements)() {
	return hl_runtime_failed_retirements_retry();
}
DEFINE_PRIM(_I32,retry_failed_retirements,_NO_ARG);

HL_PRIM int HL_NAME(failed_retirement_count)() {
	return hl_runtime_failed_retirements_count();
}
DEFINE_PRIM(_I32,failed_retirement_count,_NO_ARG);

/* A live patch's base revision, revision and function count, packed, or -1 for bytes that are not a patch. */
HL_PRIM int HL_NAME(inspect_patch)( vbyte *bytes, int length ) {
	int base_revision, revision, function_count;
	hl_runtime_status status = hl_runtime_hlp_summary(bytes,length,&base_revision,&revision,&function_count);
	if( status != HL_RUNTIME_OK || base_revision > 0x3FF || revision > 0x3FF || function_count > 0xFFF ) return -1;
	return (base_revision << 22) | (revision << 12) | function_count;
}





DEFINE_PRIM(_I32,inspect_patch,_BYTES _I32);
