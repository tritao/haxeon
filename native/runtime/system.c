#define HL_GC_WRITE_FAMILY "runtime/system"
#include "runtime.h"
#if defined(_WIN32)
/* Version 2 binds EnumProcessModules to kernel32's K32EnumProcessModules (Windows 7), so nothing links psapi.lib. */
#define PSAPI_VERSION 2
#include <psapi.h>
#endif
#include <stdatomic.h>
#if !defined(_WIN32)
#include <pthread.h>
#include <unistd.h>
#endif
#if defined(__APPLE__)
#include <TargetConditionals.h>
#include <mach-o/dyld.h>
#include <sys/qos.h>
#elif defined(__linux__) && !defined(__ANDROID__)
#include <sys/syscall.h>
#endif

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
   it signals `exit`. Because `exit` lives on the C heap with an atomic refcount (2: one for the exiting thread, one for the
   GC handle's finalizer), fire-and-forget threads never UAF if their handle is collected before exit. */
typedef struct {
	bool done;
	_Atomic int references;
#if defined(_WIN32)
	HANDLE event;
#else
	pthread_mutex_t mutex;
	pthread_cond_t cond;
#endif
} hx_thread_exit;

typedef struct {
	void (*finalize)( void * );
	hx_thread_exit *exit;
} hx_thread_exit_handle;

static void hx_thread_exit_release( hx_thread_exit *exit ) {
	if( exit == NULL )
		return;
	if( atomic_fetch_sub_explicit(&exit->references, 1, memory_order_acq_rel) == 1 ) {
#if defined(_WIN32)
		CloseHandle(exit->event);
#else
		pthread_cond_destroy(&exit->cond);
		pthread_mutex_destroy(&exit->mutex);
#endif
		free(exit);
	}
}

static void hx_thread_exit_finalize( void *ptr ) {
	hx_thread_exit_handle *handle = (hx_thread_exit_handle *)ptr;
	if( handle->exit != NULL ) {
		hx_thread_exit_release(handle->exit);
		handle->exit = NULL;
	}
}

typedef struct {
	vclosure *run;
	hl_semaphore *started;
	hx_thread_exit *exit;
} hx_thread_start;

static void hx_thread_entry( hx_thread_start *given ) {
	hx_thread_start start = *given;
	hl_register_thread(&start + 1);
	hl_semaphore_release(start.started);
	start.started = NULL;
	hl_jit_thread_init();
	bool failed = false;
	vdynamic *exception = hl_dyn_call_safe(start.run,NULL,0,&failed);
	if( failed )
		hl_print_uncaught_exception(exception);
	hx_thread_exit *exit = start.exit;
	hl_unregister_thread();
#if defined(_WIN32)
	exit->done = true;
	SetEvent(exit->event);
#else
	pthread_mutex_lock(&exit->mutex);
	exit->done = true;
	pthread_cond_broadcast(&exit->cond);
	pthread_mutex_unlock(&exit->mutex);
#endif
	hx_thread_exit_release(exit);
}

/* Starts a thread running `run`, once it is registered with the collector; the handle __sys_thread_await_exit waits on. */
HL_PRIM hl_semaphore *HL_NAME(__sys_thread_spawn)( vclosure *run ) {
	hx_thread_exit *exit = (hx_thread_exit *)calloc(1, sizeof(hx_thread_exit));
	if( exit == NULL )
		hl_error("Could not allocate thread exit state");
	atomic_init(&exit->references, 2);
#if defined(_WIN32)
	exit->event = CreateEvent(NULL, TRUE, FALSE, NULL);
	if( exit->event == NULL ) {
		free(exit);
		hl_error("Could not create thread exit event");
	}
#else
	if( pthread_mutex_init(&exit->mutex, NULL) != 0 ) {
		free(exit);
		hl_error("Could not create thread exit mutex");
	}
	if( pthread_cond_init(&exit->cond, NULL) != 0 ) {
		pthread_mutex_destroy(&exit->mutex);
		free(exit);
		hl_error("Could not create thread exit condition");
	}
#endif
	hx_thread_exit_handle *handle = (hx_thread_exit_handle *)hl_gc_alloc_finalizer(sizeof(hx_thread_exit_handle));
	handle->finalize = hx_thread_exit_finalize;
	handle->exit = exit;
	hx_thread_start start = { run, hl_semaphore_alloc(0), exit };
	if( hl_thread_start(hx_thread_entry,&start,false) == NULL ) {
		hx_thread_exit_release(exit);
		hl_error("Could not start a thread");
	}
	hl_semaphore_acquire(start.started);
	return (hl_semaphore *)handle;
}
DEFINE_PRIM(_ABSTRACT(hl_semaphore),__sys_thread_spawn,_FUN(_VOID,_NO_ARG));

/* Waits until the thread __sys_thread_spawn started has left the collector's threads. */
HL_PRIM void HL_NAME(__sys_thread_await_exit)( hl_semaphore *exited ) {
	hx_thread_exit_handle *handle = (hx_thread_exit_handle *)exited;
	if( handle == NULL || handle->exit == NULL )
		return;
	hx_thread_exit *exit = handle->exit;
	hl_blocking(true);
#if defined(_WIN32)
	WaitForSingleObject(exit->event, INFINITE);
#else
	pthread_mutex_lock(&exit->mutex);
	while( !exit->done )
		pthread_cond_wait(&exit->cond, &exit->mutex);
	pthread_mutex_unlock(&exit->mutex);
#endif
	hl_blocking(false);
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
} hx_sched_attr;
#define HX_SCHED_FLAG_KEEP_ALL 0x18
#define HX_SCHED_FLAG_UTIL_CLAMP_MIN 0x20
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
	hx_sched_attr attr;
	memset(&attr,0,sizeof(attr));
	attr.size = sizeof(attr);
	attr.sched_flags = HX_SCHED_FLAG_KEEP_ALL | HX_SCHED_FLAG_UTIL_CLAMP_MIN;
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
	return hx_string_from_utf8("Windows");
#elif defined(__APPLE__)
	return hx_string_from_utf8("Mac");
#elif defined(__linux__)
	return hx_string_from_utf8("Linux");
#elif defined(__FreeBSD__) || defined(__NetBSD__) || defined(__OpenBSD__)
	return hx_string_from_utf8("BSD");
#else
	return hx_string_from_utf8("Unknown");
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

#if defined(_WIN32)
/* The file of `module` as a malloc'd path, or NULL when it cannot be read (it was unloaded meanwhile). */
static wchar_t *hx_module_path( HMODULE module ) {
	/* GetModuleFileNameW cuts a path that does not fit and answers the buffer's size; 32768 units hold any path. */
	for( DWORD size = MAX_PATH; size <= 32768; size *= 2 ) {
		wchar_t *path = (wchar_t *)malloc(size * sizeof(wchar_t));
		if( path == NULL )
			return NULL;
		DWORD length = GetModuleFileNameW(module,path,size);
		if( length > 0 && length < size )
			return path;
		free(path);
		if( length == 0 )
			return NULL;
	}
	return NULL;
}
#endif

/*
	The files of the images this process has loaded, the executable among them, in the loader's order
	(std.build.CodeIdentity.mappedLibraries). Windows and Apple systems; empty elsewhere, where Linux programs read
	/proc/self/maps instead.
*/
HL_PRIM varray *HL_NAME(__sys_loaded_libraries)( void ) {
#if defined(_WIN32)
	HMODULE *modules = NULL;
	DWORD capacity = 256 * sizeof(HMODULE), needed = 0;
	for(;;) {
		HMODULE *grown = (HMODULE *)realloc(modules,capacity);
		if( grown == NULL ) {
			free(modules);
			hl_error("Could not list the loaded libraries");
		}
		modules = grown;
		if( !EnumProcessModules(GetCurrentProcess(),modules,capacity,&needed) ) {
			needed = 0;
			break;
		}
		if( needed <= capacity )
			break;
		capacity = needed;
	}
	int listed = (int)(needed / sizeof(HMODULE)), count = 0;
	wchar_t **paths = listed == 0 ? NULL : (wchar_t **)malloc(listed * sizeof(wchar_t *));
	for( int index = 0; paths != NULL && index < listed; index++ ) {
		wchar_t *path = hx_module_path(modules[index]);
		if( path != NULL )
			paths[count++] = path;
	}
	free(modules);
	varray *result = hl_alloc_array(hl_string_type,count);
	vstring **target = hl_aptr(result,vstring *);
	for( int index = 0; index < count; index++ ) {
		hl_gc_store_ref(&target[index],hx_string_from_platform((vbyte *)paths[index]),hl_string_type);
		free(paths[index]);
	}
	free(paths);
	return result;
#elif defined(__APPLE__)
	/* Another thread may load or unload an image meanwhile: a name past the end is NULL, so the names are collected first. */
	uint32_t listed = _dyld_image_count();
	int count = 0;
	const char **names = listed == 0 ? NULL : (const char **)malloc(listed * sizeof(char *));
	for( uint32_t index = 0; names != NULL && index < listed; index++ ) {
		const char *name = _dyld_get_image_name(index);
		if( name != NULL && name[0] != 0 )
			names[count++] = name;
	}
	varray *result = hl_alloc_array(hl_string_type,count);
	vstring **target = hl_aptr(result,vstring *);
	for( int index = 0; index < count; index++ )
		hl_gc_store_ref(&target[index],hx_string_from_utf8(names[index]),hl_string_type);
	free(names);
	return result;
#else
	return hl_alloc_array(hl_string_type,0);
#endif
}
DEFINE_PRIM(_ARR,__sys_loaded_libraries,_NO_ARG);

/*
	The process environment. Reading it while another thread writes it is undefined in the C library (setenv may move
	`environ` and free values; the Windows C runtime reuses the buffers _wgetenv answers), so the runtime's readers and
	writers share one lock. Nothing allocates on the collector's heap while holding it: a collection waits for every
	thread, and one blocked on this lock would never arrive. Readers copy what they need, release, then make Strings.
*/
#if defined(_WIN32)
static SRWLOCK environment_lock = SRWLOCK_INIT;
#else
static pthread_rwlock_t environment_lock = PTHREAD_RWLOCK_INITIALIZER;

void hx_environment_lock_shared( void ) {
	if( pthread_rwlock_rdlock(&environment_lock) != 0 )
		hl_error("Could not lock the environment");
}

void hx_environment_unlock_shared( void ) {
	pthread_rwlock_unlock(&environment_lock);
}
#endif

HL_PRIM vstring *HL_NAME(__sys_get_env)( vstring *name ) {
#if defined(_WIN32)
	ensure_windows_console();
	const wchar_t *argument = (const wchar_t *)hx_string_ustr(name);
	wchar_t stack[512];
	wchar_t *value = stack;
	DWORD capacity = 512, length, error;
	bool failed = false;
	AcquireSRWLockShared(&environment_lock);
	for(;;) {
		SetLastError(ERROR_SUCCESS);
		length = GetEnvironmentVariableW(argument,value,capacity);
		error = GetLastError();
		if( length < capacity )
			break;
		/* It did not fit: `length` is the room it needs, its end included. */
		if( value != stack ) free(value);
		capacity = length;
		value = (wchar_t *)malloc((size_t)capacity * sizeof(wchar_t));
		if( value == NULL ) {
			failed = true;
			break;
		}
	}
	ReleaseSRWLockShared(&environment_lock);
	if( failed )
		hl_error("Could not read the environment");
	vstring *result = length == 0 && error == ERROR_ENVVAR_NOT_FOUND ? NULL : hx_string_from_platform((vbyte *)value);
	if( value != stack ) free(value);
	return result;
#else
	char *argument = hx_utf8_copy(name);
	hx_environment_lock_shared();
	const char *found = getenv(argument);
	char *value = found == NULL ? NULL : strdup(found);
	bool failed = found != NULL && value == NULL;
	hx_environment_unlock_shared();
	free(argument);
	if( failed )
		hl_error("Could not read the environment");
	vstring *result = hx_string_from_utf8(value);
	free(value);
	return result;
#endif
}
DEFINE_PRIM(_STRING,__sys_get_env,_STRING);

HL_PRIM varray *HL_NAME(__sys_environment)( void ) {
#if defined(_WIN32)
	/* A block of its own, so only taking it needs the lock. */
	AcquireSRWLockShared(&environment_lock);
	LPWCH environment = GetEnvironmentStringsW();
	ReleaseSRWLockShared(&environment_lock);
	int count = 0;
	if( environment != NULL )
		for( const wchar_t *entry = environment; *entry != 0; entry += wcslen(entry) + 1 ) count++;
	varray *result = hl_alloc_array(hl_string_type,count);
	vstring **target = hl_aptr(result,vstring *);
	int index = 0;
	if( environment != NULL ) {
		for( const wchar_t *entry = environment; *entry != 0; entry += wcslen(entry) + 1 )
			hl_gc_store_ref(&target[index++],hx_string_from_platform((vbyte *)entry),hl_string_type);
		FreeEnvironmentStringsW(environment);
	}
#else
	extern char **environ;
	int count = 0;
	hx_environment_lock_shared();
	for( char **entry = environ; entry != NULL && *entry != NULL; entry++ ) count++;
	char **entries = count == 0 ? NULL : (char **)malloc((size_t)count * sizeof(char *));
	int copied = 0;
	while( entries != NULL && copied < count && (entries[copied] = strdup(environ[copied])) != NULL )
		copied++;
	hx_environment_unlock_shared();
	if( copied < count ) {
		for( int index = 0; index < copied; index++ ) free(entries[index]);
		free(entries);
		hl_error("Could not read the environment");
	}
	varray *result = hl_alloc_array(hl_string_type,count);
	vstring **target = hl_aptr(result,vstring *);
	for( int index = 0; index < count; index++ ) {
		hl_gc_store_ref(&target[index],hx_string_from_utf8(entries[index]),hl_string_type);
		free(entries[index]);
	}
	free(entries);
#endif
	return result;
}
DEFINE_PRIM(_ARR,__sys_environment,_NO_ARG);

/* Sets `name` to `value`, or removes it when `value` is NULL (on Windows, when it is empty too). */
HL_PRIM bool HL_NAME(__sys_put_env)( vstring *name, vstring *value ) {
#if defined(_WIN32)
	const wchar_t *name_units = (const wchar_t *)hx_string_ustr(name);
	const wchar_t *value_units = value == NULL ? L"" : (const wchar_t *)hx_string_ustr(value);
	size_t name_length = wcslen(name_units), value_length = wcslen(value_units);
	wchar_t *entry = (wchar_t *)malloc((name_length + value_length + 2) * sizeof(wchar_t));
	if( entry == NULL )
		return false;
	memcpy(entry,name_units,name_length * sizeof(wchar_t));
	entry[name_length] = L'=';
	memcpy(entry + name_length + 1,value_units,(value_length + 1) * sizeof(wchar_t));
	/* _wputenv updates both the C runtime's environment and the process's. */
	AcquireSRWLockExclusive(&environment_lock);
	bool result = _wputenv(entry) == 0;
	ReleaseSRWLockExclusive(&environment_lock);
	free(entry);
	return result;
#else
	char *name_bytes = hx_utf8_copy(name);
	char *value_bytes = value == NULL ? NULL : hx_utf8_copy(value);
	if( pthread_rwlock_wrlock(&environment_lock) != 0 )
		hl_error("Could not lock the environment");
	bool result = value_bytes == NULL ? unsetenv(name_bytes) == 0 : setenv(name_bytes,value_bytes,1) == 0;
	pthread_rwlock_unlock(&environment_lock);
	free(name_bytes);
	free(value_bytes);
	return result;
#endif
}
DEFINE_PRIM(_BOOL,__sys_put_env,_STRING _STRING);

HL_PRIM int HL_NAME(__sys_command)( vstring *command ) {
	char *owned;
	vbyte *argument = hx_platform_argument(command,&owned);
	int result = hl_sys_command(argument);
	free(owned);
	return result;
}
DEFINE_PRIM(_I32,__sys_command,_STRING);

#if !defined(_WIN32) && !defined(__ANDROID__)
/* Whether a print flushes the standard output at once, as hl_sys_print decides: on a terminal, or when HL_STDOUT_FLUSH=1
   asks for it. Redirected output otherwise keeps stdio's buffering, which the VM flushes at exit and before it blocks.
   When the write ends with a newline and HL_STDOUT_FLUSH is not set, terminal stdout is already line-buffered by stdio so
   skip the eager isatty() ioctl syscall. */
static bool print_flushes( bool ends_with_newline ) {
	static int override_flag = -1;
	if( override_flag < 0 ) {
		const char *override = getenv("HL_STDOUT_FLUSH");
		override_flag = (override != NULL && strcmp(override, "1") == 0) ? 1 : 0;
	}
	if( override_flag ) return true;
	if( ends_with_newline ) return false;
	static int is_tty = -1;
	if( is_tty < 0 ) is_tty = isatty(fileno(stdout)) ? 1 : 0;
	return is_tty != 0;
}
#endif

/* Windows and Android print through hl_sys_print, which writes the console's UTF-16 and Android's log; elsewhere the
   UTF-8 bytes are written as they are, by hl_sys_print's rules: blocking, and flushed when it would flush them. */
HL_PRIM void HL_NAME(__sys_print)( vstring *value ) {
#if defined(_WIN32) || defined(__ANDROID__)
#if defined(_WIN32)
	ensure_windows_console();
#endif
	if( value == NULL ) {
		hl_sys_print(NULL);
		return;
	}
	uchar *ustr = (uchar *)hx_string_ustr(value);
	int len = (int)ustrlen(ustr);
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
		bool flushes = print_flushes(false);
		hl_blocking(true);
		fputs("null", stdout);
		if( flushes ) fflush(stdout);
		hl_blocking(false);
		return;
	}
	// The collector may move the text while this thread blocks.
	vbyte *pinned = (vbyte *)value->bytes;
	const vbyte *src = pinned;
	int len = value->length;
	bool flushes = print_flushes(len > 0 && src[len - 1] == '\n');
	int run_start = 0;
	hl_gc_pin(pinned);
	hl_blocking(true);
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
	if( flushes ) fflush(stdout);
	hl_blocking(false);
	hl_gc_unpin(pinned);
#endif
}
DEFINE_PRIM(_VOID,__sys_print,_STRING);
