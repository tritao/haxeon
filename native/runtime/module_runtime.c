#include "runtime.h"

/* Room for the module's frames that a re-raised exception names, as text. */
#define MODULE_FRAMES_TEXT 8192

static bool is_prefix( const uchar *text, const uchar *prefix ) {
	while( *prefix ) if( *text++ != *prefix++ ) return false;
	return true;
}

/* Whether `text` names `name`, with or without a "(file:line)" suffix. */
static bool is_frame( const uchar *text, const uchar *name ) {
	while( *name ) if( *text++ != *name++ ) return false;
	return *text == '(' || *text == 0;
}

/* Whether a frame's symbol ("Type.new(file:line)" or "Type.new") is a constructor's. */
static bool is_constructor( const uchar *text ) {
	for( const uchar *c = text; *c; c++ )
		if( c[0] == '.' && c[1] == 'n' && c[2] == 'e' && c[3] == 'w' && (c[4] == '(' || c[4] == 0) ) return true;
	return false;
}

/*
 * Names `count` frames of the module's exception, one "\n  at <symbol>" line each, into `out` (a NUL-terminated host string
 * of `size` units). The frames end with the host's own below the call into the module; the stack the host raises from shows
 * those again, so they are left out from the first frame that stack holds too (an exception kept from an earlier call
 * came through other host frames, and a deep stack is cut at its top: comparing from the bottom would miss both).
 * Named now, while the module that owns the code is held, never later: its code may retire before the host reports.
 */
static void module_frames_text( void **taken, int count, uchar *out, int size ) {
	void *host[HX_MAX_STACK_FRAMES], *frames[HX_MAX_STACK_FRAMES];
	int host_count, length = 0;
	out[0] = 0;
	if( hl_setup.resolve_symbol == NULL || count <= 0 ) return;
	if( count > HX_MAX_STACK_FRAMES ) count = HX_MAX_STACK_FRAMES;
	host_count = hl_setup.capture_stack == NULL ? 0 : hl_setup.capture_stack(host, HX_MAX_STACK_FRAMES);
	for( int i = 0; i < count; i++ ) {
		bool shared = false;
		for( int j = 0; j < host_count && !shared; j++ ) shared = taken[i] == host[j];
		if( shared ) { count = i; break; }
	}
	count = hx_expand_frames(taken, count, frames, HX_MAX_STACK_FRAMES);
	// The frames that made the exception lead it: the call stack's capture, std.Exception's constructor and those of its
	// subclasses, then the runtime's raise for an error it made. Like CallStack's constructor stack, they are left out.
	enum { LEADING, CONSTRUCTORS, NAMED } state = LEADING;
	for( int i = 0; i < count; i++ ) {
		uchar symbol[512];
		int symbol_length = 512;
		uchar *text = hl_setup.resolve_symbol(frames[i], symbol, &symbol_length);
		if( text == NULL ) continue;
		if( state != NAMED ) {
			if( is_frame(text, USTR("std.RuntimeError.raise")) ) { state = NAMED; continue; }
			if( state == LEADING && is_prefix(text, USTR("haxe.CallStack.")) ) continue;
			if( state == LEADING && is_frame(text, USTR("std.Exception.new")) ) { state = CONSTRUCTORS; continue; }
			if( state == CONSTRUCTORS && is_constructor(text) ) continue;
			state = NAMED;
		}
		int needed = 6 + (int)ustrlen(text);
		if( length + needed + 1 > size ) break;
		memcpy(out + length, USTR("\n  at "), 6 * sizeof(uchar));
		memcpy(out + length + 6, text, (needed - 6) * sizeof(uchar));
		length += needed;
		out[length] = 0;
	}
}

/* Whether `value` is a std.Exception, whose fields this file reads. */
static bool is_exception( vdynamic *value ) {
	if( value == NULL ) return false;
	for( hl_type *t = value->t; t != NULL && t->kind == HOBJ; t = t->obj->super )
		if( ucmp(t->obj->name, USTR("std.Exception")) == 0 ) return true;
	return false;
}

/* The field `name` of object `value` when it has one of kind `kind`, or NULL. */
static void *object_field( vdynamic *value, const uchar *name, hl_type_kind kind ) {
	hl_field_lookup *field = NULL;
	int hash = hl_hash_gen(name, true);
	if( value == NULL || value->t->kind != HOBJ ) return NULL;
	for( hl_runtime_obj *rt = hl_get_obj_rt(value->t); rt != NULL && field == NULL; rt = rt->parent )
		field = hl_lookup_find(rt->lookup, rt->nlookup, hash);
	// A field index of zero or less is a method's.
	if( field == NULL || field->field_index <= 0 || field->t->kind != kind ) return NULL;
	return *(void**)((char*)value + field->field_index);
}

/*
 * The frames `std.Exception` took when `exception` was made (its `stackFrames`: a count, then the addresses), or none when
 * it is no such object. An exception kept and thrown again later (an app loop that stores a failure and rethrows it when it
 * stops) carries where it went wrong there; the thread's stack has only the last throw. A `ValueException` wraps a thrown
 * value its catch did not take for an exception (an error the host's runtime made, of the host's own classes), and took
 * the frames of the throw it was caught from, which may be a rethrow: the value it wraps (`native`) is followed to the
 * exception made where the failure happened.
 */
static void exception_frames( vdynamic *exception, void ***frames, int *count ) {
	*frames = NULL;
	*count = 0;
	if( !is_exception(exception) ) return;
	for( int depth = 0; depth < 8; depth++ ) {
		vdynamic *inner = (vdynamic*)object_field(exception, USTR("native"), HDYN);
		if( inner == NULL || inner == exception || !is_exception(inner) ) break;
		exception = inner;
	}
	void **block = (void**)object_field(exception, USTR("stackFrames"), HBYTES);
	if( block == NULL || (int_val)block[0] <= 0 ) return;
	*count = (int)(int_val)block[0];
	if( *count > HX_MAX_STACK_FRAMES ) *count = HX_MAX_STACK_FRAMES;
	*frames = block + 1;
}

static HL_NO_RETURN( void hx_raise_module_exception( vdynamic *exception ) );
static void hx_raise_module_exception( vdynamic *exception ) {
	/* Format the exception into a plain host UTF-16 string while it is still intact,
	   then clear the thread's exception state before any host allocation so no
	   generation-specific type metadata or stale module JIT PCs escape if allocation fails.
	   The module's frames are named first: formatting can throw, and a throw captures the stack again. */
	uchar *volatile formatted = NULL;
	uchar frames[MODULE_FRAMES_TEXT];
	void **taken = NULL;
	int taken_count = 0;
	exception_frames(exception, &taken, &taken_count);
	if( taken == NULL ) {
		hl_thread_info *current = hl_get_thread();
		taken = current->exc_stack_trace;
		taken_count = current->exc_stack_count;
	}
	module_frames_text(taken, taken_count, frames, MODULE_FRAMES_TEXT);
	// Formatting runs the module's code and what follows allocates: the unwritten rest of these must hold nothing stale.
	int written = (int)ustrlen(frames) + 1;
	hx_stack_zero(frames + written, sizeof(frames) - (size_t)written * sizeof(uchar));
	if( exception != NULL ) {
		hl_trap_ctx trap;
		hx_stack_zero(&trap, sizeof(trap));
		vdynamic *format_exc = NULL;
		hl_trap(trap, format_exc, format_failed);
		formatted = hl_to_string(exception);
		hl_endtrap(trap);
		goto format_done;
	format_failed:
		hl_endtrap(trap);
		(void)format_exc;
		formatted = NULL;
	format_done:;
	}
	hl_thread_info *thread = hl_get_thread();
	thread->exc_value = NULL;
	thread->exc_stack_count = 0;
	memset(thread->exc_stack_trace,0,sizeof(thread->exc_stack_trace));
	// An exception that cannot be named still says where it was made.
	uchar *text = formatted != NULL && formatted[0] != 0 ? formatted : (uchar*)USTR("Runtime module call raised an exception");
	int length = (int)ustrlen(text), frames_length = (int)ustrlen(frames);
	vbyte *copy = (vbyte*)hl_gc_alloc_noptr((length + frames_length + 1) * (int)sizeof(uchar));
	memcpy(copy, text, length * sizeof(uchar));
	memcpy((uchar*)copy + length, frames, (frames_length + 1) * sizeof(uchar));
	vdynamic *message = hl_alloc_dynamic(&hlt_bytes);
	message->v.ptr = copy;
	hl_throw_error(HL_ERROR_INVALID_STATE, message);
}

HL_PRIM hl_runtime_module *HL_NAME(load)( vbyte *bytes, int length, vbyte *identity, int identity_length ) {
	hl_runtime_module *runtime = NULL;
	return hl_runtime_module_load(bytes,length,identity,identity_length,&runtime) == HL_RUNTIME_OK ? runtime : NULL;
}
DEFINE_PRIM(_ABSTRACT(hx_module),load,_BYTES _I32 _BYTES _I32);

/* The stable id of the function named `name` (UTF-8, NUL-terminated), or -1. */
HL_PRIM int HL_NAME(function_id)( hl_runtime_module *runtime, vstring *name ) {
	return hl_runtime_module_function_id(runtime,hx_string_utf8(name));
}
DEFINE_PRIM(_I32,function_id,_ABSTRACT(hx_module) _STRING);

HL_PRIM int HL_NAME(call_i32)( hl_runtime_module *runtime, int stable_id ) {
	int result = 0;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_i32(runtime,stable_id,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) hx_raise_module_exception(exception);
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime function call (status %d, stable ID %d)",status,stable_id);
	return result;
}
DEFINE_PRIM(_I32,call_i32,_ABSTRACT(hx_module) _I32);

HL_PRIM void HL_NAME(call_void)( hl_runtime_module *runtime, int stable_id ) {
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_void(runtime,stable_id,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) hx_raise_module_exception(exception);
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime void function call (status %d)",status);
}
DEFINE_PRIM(_VOID,call_void,_ABSTRACT(hx_module) _I32);

HL_PRIM vstring *HL_NAME(call_string)( hl_runtime_module *runtime, int stable_id ) {
	vstring *result = NULL;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_string(runtime,stable_id,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) hx_raise_module_exception(exception);
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime string function call (status %d)",status);
	return result;
}
DEFINE_PRIM(_STRING,call_string,_ABSTRACT(hx_module) _I32);

HL_PRIM hx_bytes *HL_NAME(call_managed_bytes)( hl_runtime_module *runtime, int stable_id ) {
	hx_bytes *source = NULL;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_abstract(runtime,stable_id,USTR("hx_bytes"),(void**)&source,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) hx_raise_module_exception(exception);
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime managed-bytes call (status %d, stable ID %d)",status,stable_id);
	if( source == NULL ) return NULL;
	hx_bytes *result = hx_bytes_make_uninitialized(source->length);
	if( source->length > 0 ) memcpy(result->data,source->data,(size_t)source->length);
	return result;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),call_managed_bytes,_ABSTRACT(hx_module) _I32);

HL_PRIM void HL_NAME(call_string1)( hl_runtime_module *runtime, int stable_id, vstring *argument ) {
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_string1(runtime,stable_id,argument,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) hx_raise_module_exception(exception);
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime string argument function call (status %d)",status);
}
DEFINE_PRIM(_VOID,call_string1,_ABSTRACT(hx_module) _I32 _STRING);

HL_PRIM vdynamic *HL_NAME(call_closure)( hl_runtime_module *runtime, int stable_id ) {
	vclosure *result = NULL;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_closure(runtime,stable_id,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) hx_raise_module_exception(exception);
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime closure function call (status %d)",status);
	return (vdynamic*)result;
}
DEFINE_PRIM(_DYN,call_closure,_ABSTRACT(hx_module) _I32);

HL_PRIM int HL_NAME(call_closure_i32)( hl_runtime_module *runtime, vclosure *closure ) {
	int result = 0;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_retained_closure_i32(runtime,closure,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) hx_raise_module_exception(exception);
	if( status != HL_RUNTIME_OK ) hl_error("Invalid retained runtime closure (status %d)",status);
	return result;
}
DEFINE_PRIM(_I32,call_closure_i32,_ABSTRACT(hx_module) _DYN);

HL_PRIM vdynamic *HL_NAME(call_object)( hl_runtime_module *runtime, int stable_id ) {
	vdynamic *result = NULL, *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_object(runtime,stable_id,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) hx_raise_module_exception(exception);
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime object function call (status %d)",status);
	return result;
}
DEFINE_PRIM(_DYN,call_object,_ABSTRACT(hx_module) _I32);

HL_PRIM int HL_NAME(call_i32_object)( hl_runtime_module *runtime, int stable_id, vdynamic *argument ) {
	int result = 0;
	vdynamic *exception = NULL;
	hl_runtime_status status = hl_runtime_module_call_i32_object(runtime,stable_id,argument,&result,&exception);
	if( status == HL_RUNTIME_EXCEPTION ) hx_raise_module_exception(exception);
	if( status != HL_RUNTIME_OK ) hl_error("Invalid runtime object argument call (status %d)",status);
	return result;
}
DEFINE_PRIM(_I32,call_i32_object,_ABSTRACT(hx_module) _I32 _DYN);

HL_PRIM int HL_NAME(validate_call)( hl_runtime_module *runtime, int stable_id, int shape ) {
	return hl_runtime_module_validate_call(runtime,stable_id,shape);
}
DEFINE_PRIM(_I32,validate_call,_ABSTRACT(hx_module) _I32 _I32);

HL_PRIM int HL_NAME(patch)( hl_runtime_module *runtime, vbyte *bytes, int length ) {
	return hl_runtime_module_apply_hlp(runtime,bytes,length);
}
DEFINE_PRIM(_I32,patch,_ABSTRACT(hx_module) _BYTES _I32);

/* Why the last patch's migrations failed, or NULL. */
HL_PRIM vstring *HL_NAME(patch_message)( hl_runtime_module *runtime ) {
	return hx_string_of_ustr(hl_runtime_module_patch_message(runtime));
}
DEFINE_PRIM(_STRING,patch_message,_ABSTRACT(hx_module));

/* What keeps the module from retiring, or NULL when nothing it allocated is live. */
HL_PRIM vstring *HL_NAME(describe_borrowers)( hl_runtime_module *runtime ) {
	uchar *message = hl_runtime_module_describe_borrowers(runtime);
	vstring *result = hx_string_of_ustr(message);
	free(message);
	return result;
}
DEFINE_PRIM(_STRING,describe_borrowers,_ABSTRACT(hx_module));

HL_PRIM int HL_NAME(allocation_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_allocation_count(runtime);
}
DEFINE_PRIM(_I32,allocation_count,_ABSTRACT(hx_module));

HL_PRIM int HL_NAME(patch_jit_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_jit_count(runtime);
}
DEFINE_PRIM(_I32,patch_jit_count,_ABSTRACT(hx_module));

HL_PRIM vstring *HL_NAME(jit_location)( hl_runtime_module *runtime, int stable_id ) {
	const char *location = hl_runtime_module_resolve_jit_location(runtime,stable_id);
	return location == NULL ? NULL : hx_string_from_utf8(location);
}
DEFINE_PRIM(_STRING,jit_location,_ABSTRACT(hx_module) _I32);

HL_PRIM int HL_NAME(entry_state)( hl_runtime_module *runtime, int stable_id ) {
	return hl_runtime_module_entry_state(runtime,stable_id);
}
DEFINE_PRIM(_I32,entry_state,_ABSTRACT(hx_module) _I32);

HL_PRIM int HL_NAME(calls_directly)( hl_runtime_module *runtime, int caller_id, int callee_id ) {
	return hl_runtime_module_calls_directly(runtime,caller_id,callee_id);
}
DEFINE_PRIM(_I32,calls_directly,_ABSTRACT(hx_module) _I32 _I32);

HL_PRIM int HL_NAME(debug_region_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_debug_region_count(runtime);
}
DEFINE_PRIM(_I32,debug_region_count,_ABSTRACT(hx_module));

HL_PRIM int HL_NAME(retired_allocation_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_retired_allocation_count(runtime);
}
DEFINE_PRIM(_I32,retired_allocation_count,_ABSTRACT(hx_module));

HL_PRIM int HL_NAME(type_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_type_count(runtime);
}
DEFINE_PRIM(_I32,type_count,_ABSTRACT(hx_module));

HL_PRIM int HL_NAME(type_capacity)( hl_runtime_module *runtime ) {
	return hl_runtime_module_type_capacity(runtime);
}
DEFINE_PRIM(_I32,type_capacity,_ABSTRACT(hx_module));

HL_PRIM int HL_NAME(live_allocation_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_live_allocation_count(runtime);
}
DEFINE_PRIM(_I32,live_allocation_count,_ABSTRACT(hx_module));

HL_PRIM int HL_NAME(native_root_count)( hl_runtime_module *runtime ) {
	return hl_runtime_module_native_root_count(runtime);
}
DEFINE_PRIM(_I32,native_root_count,_ABSTRACT(hx_module));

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
DEFINE_PRIM(_VOID,retirement_status,_ABSTRACT(hx_module) _BYTES);

HL_PRIM int HL_NAME(revision)( hl_runtime_module *runtime ) {
	return hl_runtime_module_revision(runtime);
}
DEFINE_PRIM(_I32,revision,_ABSTRACT(hx_module));

HL_PRIM void HL_NAME(set_patch_failure_stage)( hl_runtime_module *runtime, int stage ) {
	hl_runtime_module_set_patch_failure_stage(runtime,stage);
}
DEFINE_PRIM(_VOID,set_patch_failure_stage,_ABSTRACT(hx_module) _I32);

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
DEFINE_PRIM(_I32,dispose,_ABSTRACT(hx_module));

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

/* Non-zero when the HLP patch carries stored-closure guards or cannot be decoded. */
HL_PRIM int HL_NAME(patch_has_guards)( vbyte *bytes, int length ) {
	return hl_runtime_hlp_has_guards((const unsigned char*)bytes,length);
}
DEFINE_PRIM(_I32,patch_has_guards,_BYTES _I32);
