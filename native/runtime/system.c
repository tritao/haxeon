#define HL_GC_WRITE_FAMILY "runtime/system"
#include "runtime.h"
#if defined(__APPLE__)
#include <TargetConditionals.h>
#include <pthread.h>
#include <sys/qos.h>
#elif defined(__linux__) && !defined(__ANDROID__)
#include <sys/syscall.h>
#include <unistd.h>
#endif

extern vbyte *hl_sys_get_env( vbyte *name );
extern bool hl_sys_put_env( vbyte *name, vbyte *value );
extern int hl_sys_command( vbyte *command );
extern void hl_sys_print( vbyte *value );

#if defined(_WIN32)
/* Enables UTF-8 output and ANSI virtual terminal processing on Windows consoles once per process so both haxeon and hl print
 * clean UTF-8 symbols and ANSI colors even when launched outside haxeon_main.c (e.g., hl.exe haxeon-cli.hl). */
static void ensure_windows_console( void ) {
	static volatile LONG initialized = 0;
	if( InterlockedCompareExchange(&initialized, 1, 0) != 0 )
		return;
	SetConsoleOutputCP(CP_UTF8);
	DWORD handles[2] = { STD_OUTPUT_HANDLE, STD_ERROR_HANDLE };
	for( int i = 0; i < 2; i++ ) {
		HANDLE handle = GetStdHandle(handles[i]);
		DWORD mode = 0;
		if( handle != NULL && handle != INVALID_HANDLE_VALUE && GetConsoleMode(handle, &mode) )
			SetConsoleMode(handle, mode | 0x0004 /* ENABLE_VIRTUAL_TERMINAL_PROCESSING */);
	}
}
#endif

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

#if defined(__linux__) && !defined(__ANDROID__) && defined(SYS_sched_setattr)
/* sched_setattr's argument (linux/sched/types.h), named apart from the one newer C libraries declare. */
typedef struct {
	uint32_t size;
	uint32_t sched_policy;
	uint64_t sched_flags;
	int32_t sched_nice;
	uint32_t sched_priority;
	uint64_t sched_runtime;
	uint64_t sched_deadline;
	uint64_t sched_period;
	uint32_t sched_util_min;
	uint32_t sched_util_max;
} realtime_sched_attr;
#define REALTIME_SCHED_FLAG_KEEP_ALL 0x18
#define REALTIME_SCHED_FLAG_UTIL_CLAMP_MIN 0x20
#endif

/*
	How soon the system should run the calling thread's work (std.thread.ThreadUrgency): 1, someone is waiting on it, so the
	fastest cores of a CPU with cores of two kinds and no slowing to save power; 0, as any thread. A hint the system may not take;
	where it has none to give, nothing changes. Linux: the thread's minimum utilization clamp, at its top or back to none, which a
	scheduler aware of core capacity follows by preferring the biggest cores while still running the thread elsewhere when they are
	busy. Apple: the user-interactive or the default quality of service. Windows: out of the execution speed throttling (EcoQoS)
	that puts a thread on the efficient cores, or back to the system's choice. Not on Android, whose app sandbox may end a process
	for a system call bionic does not offer.
*/
HL_PRIM void HL_NAME(__sys_thread_set_urgency)( int level ) {
	bool interactive = level == 1;
#if defined(_WIN32)
#	if defined(THREAD_POWER_THROTTLING_CURRENT_VERSION)
	THREAD_POWER_THROTTLING_STATE state;
	memset(&state,0,sizeof(state));
	state.Version = THREAD_POWER_THROTTLING_CURRENT_VERSION;
	state.ControlMask = interactive ? THREAD_POWER_THROTTLING_EXECUTION_SPEED : 0;
	state.StateMask = 0;
	SetThreadInformation(GetCurrentThread(),ThreadPowerThrottling,&state,sizeof(state));
#	else
	(void)interactive;
#	endif
#elif defined(__APPLE__)
	pthread_set_qos_class_self_np(interactive ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_DEFAULT,0);
#elif defined(__linux__) && !defined(__ANDROID__) && defined(SYS_sched_setattr)
	realtime_sched_attr attr;
	memset(&attr,0,sizeof(attr));
	attr.size = sizeof(attr);
	attr.sched_flags = REALTIME_SCHED_FLAG_KEEP_ALL | REALTIME_SCHED_FLAG_UTIL_CLAMP_MIN;
	attr.sched_util_min = interactive ? 1024 : 0;
	syscall(SYS_sched_setattr,0,&attr,0);
#else
	(void)interactive;
#endif
}
DEFINE_PRIM(_VOID,__sys_thread_set_urgency,_I32);

/*
	After a stack overflow that the calling thread's Haxe code caught ("Stack overflow"), puts back the guard page Windows took
	away, so a later overflow on the thread is again an exception and not the end of the process (hl_stack_overflow_recover).
	Returns whether it did; elsewhere there is nothing to do.
*/
HL_PRIM bool HL_NAME(__sys_thread_recover_stack)( void ) {
	return hl_stack_overflow_recover();
}
DEFINE_PRIM(_BOOL,__sys_thread_recover_stack,_NO_ARG);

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

HL_PRIM vstring *HL_NAME(__sys_get_env)( vstring *name ) {
#if defined(_WIN32)
	ensure_windows_console();
#endif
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
#if defined(_WIN32)
	ensure_windows_console();
	if( value == NULL ) {
		hl_sys_print(NULL);
		return;
	}
	uchar *ustr = (uchar *)realtime_string_ustr(value);
	int len = value->length;
	for( int i = 0; i < len; i++ ) {
		unsigned int c = (unsigned int)ustr[i];
		if( c >= 0xD800u && c <= 0xDBFFu ) {
			if( i + 1 < len && (unsigned int)ustr[i + 1] >= 0xDC00u && (unsigned int)ustr[i + 1] <= 0xDFFFu )
				i++;
			else
				ustr[i] = 0xFFFD;
		} else if( c >= 0xDC00u && c <= 0xDFFFu ) {
			ustr[i] = 0xFFFD;
		}
	}
	hl_sys_print((vbyte *)ustr);
#else
	if( value == NULL ) {
		fputs("null", stdout);
		fflush(stdout);
		return;
	}
	const vbyte *src = (const vbyte *)value->bytes;
	int len = value->byte_length;
	int run_start = 0;
	for( int i = 0; i < len; i++ ) {
		if( src[i] == 0xED && i + 2 < len && src[i + 1] >= 0xA0 && src[i + 1] <= 0xBF
			&& (src[i + 2] & 0xC0) == 0x80 ) {
			if( i > run_start )
				fwrite(src + run_start, 1, (size_t)(i - run_start), stdout);
			fwrite("\xEF\xBF\xBD", 1, 3, stdout);
			i += 2;
			run_start = i + 1;
		}
	}
	if( run_start < len )
		fwrite(src + run_start, 1, (size_t)(len - run_start), stdout);
	fflush(stdout);
#endif
}
DEFINE_PRIM(_VOID,__sys_print,_STRING);
