#include "runtime.h"

/* Each active tracking scope roots its collector without allocating a TLS slot. */
#if defined(_WIN32)
#define HX_REACTIVE_TLS __declspec(thread)
#else
#define HX_REACTIVE_TLS _Thread_local
#endif

static HX_REACTIVE_TLS vdynamic *hx_reactive_collector;
/* Module initialization claims the process-wide application thread. */
static _Atomic(uintptr_t) hx_reactive_owner;

HL_PRIM bool HL_NAME(__reactive_claim_owner)( void ) {
	uintptr_t current = (uintptr_t)&hx_reactive_collector, expected = 0;
	return atomic_compare_exchange_strong(&hx_reactive_owner, &expected, current) || expected == current;
}
DEFINE_PRIM(_BOOL,__reactive_claim_owner,_NO_ARG);

HL_PRIM bool HL_NAME(__reactive_is_owner)( void ) {
	return atomic_load(&hx_reactive_owner) == (uintptr_t)&hx_reactive_collector;
}
DEFINE_PRIM(_BOOL,__reactive_is_owner,_NO_ARG);

HL_PRIM bool HL_NAME(__reactive_is_tracking)( void ) {
	return hx_reactive_collector != NULL;
}
DEFINE_PRIM(_BOOL,__reactive_is_tracking,_NO_ARG);

HL_PRIM vdynamic *HL_NAME(__reactive_current_collector)( void ) {
	return hx_reactive_collector;
}
DEFINE_PRIM(_DYN,__reactive_current_collector,_NO_ARG);

HL_PRIM void HL_NAME(__reactive_set_collector)( vdynamic *value ) {
	if( hx_reactive_collector == NULL && value != NULL )
		hl_add_root(&hx_reactive_collector);
	else if( hx_reactive_collector != NULL && value == NULL )
		hl_remove_root(&hx_reactive_collector);
	hx_reactive_collector = value;
}
DEFINE_PRIM(_VOID,__reactive_set_collector,_DYN);

#undef HX_REACTIVE_TLS
