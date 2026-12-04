#define HL_GC_WRITE_FAMILY "runtime/system"
#include "runtime.h"
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

extern vbyte *hl_sys_get_env( vbyte *name );
extern bool hl_sys_put_env( vbyte *name, vbyte *value );
extern int hl_sys_command( vbyte *command );
extern void hl_sys_print( vbyte *value );

HL_PRIM double HL_NAME(__sys_monotonic_time)( void ) {
#if defined(_WIN32)
	LARGE_INTEGER counter, frequency;
	if( !QueryPerformanceFrequency(&frequency) || !QueryPerformanceCounter(&counter) )
		hl_error("Could not read the monotonic clock");
	return (double)counter.QuadPart / (double)frequency.QuadPart;
#else
	struct timespec time;
	if( clock_gettime(CLOCK_MONOTONIC, &time) != 0 )
		hl_error("Could not read the monotonic clock");
	return (double)time.tv_sec + (double)time.tv_nsec / 1000000000.0;
#endif
}
DEFINE_PRIM(_F64,__sys_monotonic_time,_NO_ARG);

/* A thread std.thread.Thread starts: it runs `run` registered with the collector, then leaves the collector's threads before
   it posts `exited`. Whoever waits for `exited` knows no collection will scan the thread's stack again; a thread the runtime
   starts itself only says it finished once it has left. */
typedef struct {
	vclosure *run;
	hl_semaphore *started;
	hl_semaphore *exited;
} realtime_thread_start;

static void realtime_thread_entry( realtime_thread_start *given ) {
	realtime_thread_start start = *given;
	hl_register_thread(&start + 1);
	hl_semaphore_release(start.started);
	start.started = NULL;
	hl_jit_thread_init();
	bool failed = false;
	vdynamic *exception = hl_dyn_call_safe(start.run,NULL,0,&failed);
	if( failed )
		hl_print_uncaught_exception(exception);
	/* The caller keeps the semaphore alive until it has waited on it, so posting it needs no registration. */
	hl_semaphore *exited = start.exited;
	hl_unregister_thread();
	hl_semaphore_release(exited);
}

/* Starts a thread running `run`, once it is registered with the collector; the semaphore __sys_thread_await_exit waits on. */
HL_PRIM hl_semaphore *HL_NAME(__sys_thread_spawn)( vclosure *run ) {
	realtime_thread_start start = { run, hl_semaphore_alloc(0), hl_semaphore_alloc(0) };
	if( hl_thread_start(realtime_thread_entry,&start,false) == NULL )
		hl_error("Could not start a thread");
	hl_semaphore_acquire(start.started);
	return start.exited;
}
DEFINE_PRIM(_ABSTRACT(hl_semaphore),__sys_thread_spawn,_FUN(_VOID,_NO_ARG));

/* Waits until the thread __sys_thread_spawn started has left the collector's threads. */
HL_PRIM void HL_NAME(__sys_thread_await_exit)( hl_semaphore *exited ) {
	hl_semaphore_acquire(exited);
	hl_semaphore_release(exited);
}
DEFINE_PRIM(_VOID,__sys_thread_await_exit,_ABSTRACT(hl_semaphore));

HL_PRIM vstring *HL_NAME(__sys_system_name)( void ) {
#if defined(_WIN32)
	return realtime_string_from_utf8("Windows");
#elif defined(__APPLE__)
	return realtime_string_from_utf8("Mac");
#elif defined(__linux__)
	return realtime_string_from_utf8("Linux");
#elif defined(__FreeBSD__) || defined(__NetBSD__) || defined(__OpenBSD__)
	return realtime_string_from_utf8("BSD");
#else
	return realtime_string_from_utf8("Unknown");
#endif
}
DEFINE_PRIM(_STRING,__sys_system_name,_NO_ARG);

/* The operating system, as the index of std.process.OperatingSystem's case: Windows, MacOs, Ios, Linux, Android, Bsd,
 * Unknown. __sys_system_name keeps Haxe's coarser names. */
HL_PRIM int HL_NAME(__sys_operating_system)( void ) {
#if defined(_WIN32)
	return 0;
#elif defined(__APPLE__) && TARGET_OS_IPHONE
	return 2;
#elif defined(__APPLE__)
	return 1;
#elif defined(__ANDROID__)
	return 4;
#elif defined(__linux__)
	return 3;
#elif defined(__FreeBSD__) || defined(__NetBSD__) || defined(__OpenBSD__)
	return 5;
#else
	return 6;
#endif
}
DEFINE_PRIM(_I32,__sys_operating_system,_NO_ARG);

/* Byte-framed stdio protocols must bypass the Windows CRT newline translation. */
HL_PRIM void HL_NAME(__sys_binary_stdio)( void ) {
#if defined(_WIN32)
	if( _setmode(_fileno(stdin),_O_BINARY) == -1 || _setmode(_fileno(stdout),_O_BINARY) == -1 )
		hl_error("Could not switch standard streams to binary mode");
#endif
}
DEFINE_PRIM(_VOID,__sys_binary_stdio,_NO_ARG);

HL_PRIM vstring *HL_NAME(__sys_get_env)( vstring *name ) {
	char *owned;
	vbyte *argument = realtime_platform_argument(name,&owned);
	vbyte *result = hl_sys_get_env(argument);
	free(owned);
	return realtime_string_from_platform(result);
}
DEFINE_PRIM(_STRING,__sys_get_env,_STRING);

HL_PRIM varray *HL_NAME(__sys_environment)( void ) {
#if defined(_WIN32)
	LPWCH environment = GetEnvironmentStringsW();
	int count = 0;
	if( environment != NULL )
		for( const wchar_t *entry = environment; *entry != 0; entry += wcslen(entry) + 1 ) count++;
	varray *result = hl_alloc_array(hl_string_type,count);
	vstring **target = hl_aptr(result,vstring *);
	int index = 0;
	if( environment != NULL ) {
		for( const wchar_t *entry = environment; *entry != 0; entry += wcslen(entry) + 1 )
			hl_gc_store_ref(&target[index++],realtime_string_from_platform((vbyte *)entry),hl_string_type);
		FreeEnvironmentStringsW(environment);
	}
#else
	extern char **environ;
	int count = 0;
	for( char **entry = environ; entry != NULL && *entry != NULL; entry++ ) count++;
	varray *result = hl_alloc_array(hl_string_type,count);
	vstring **target = hl_aptr(result,vstring *);
	for( int index = 0; index < count; index++ )
		hl_gc_store_ref(&target[index],realtime_string_from_utf8(environ[index]),hl_string_type);
#endif
	return result;
}
DEFINE_PRIM(_ARR,__sys_environment,_NO_ARG);

HL_PRIM bool HL_NAME(__sys_put_env)( vstring *name, vstring *value ) {
	char *owned_name, *owned_value = NULL;
	vbyte *name_argument = realtime_platform_argument(name,&owned_name);
	vbyte *value_argument = value == NULL ? NULL : realtime_platform_argument(value,&owned_value);
	bool result = hl_sys_put_env(name_argument,value_argument);
	free(owned_name);
	free(owned_value);
	return result;
}
DEFINE_PRIM(_BOOL,__sys_put_env,_STRING _STRING);

HL_PRIM int HL_NAME(__sys_command)( vstring *command ) {
	char *owned;
	vbyte *argument = realtime_platform_argument(command,&owned);
	int result = hl_sys_command(argument);
	free(owned);
	return result;
}
DEFINE_PRIM(_I32,__sys_command,_STRING);

HL_PRIM void HL_NAME(__sys_print)( vstring *value ) {
	/* Unlike paths and process strings, sys_print always accepts HashLink's
	   UTF-16 string representation and performs its own console conversion. */
	hl_sys_print((vbyte *)realtime_string_ustr(value));
}
DEFINE_PRIM(_VOID,__sys_print,_STRING);
