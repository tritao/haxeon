/* The contract between std.process's natives (child_processes.c) and their operating system halves (process_posix.c,
   process_win32.c). Each half defines the child's structure and the hx_child_platform_* operations. */
#ifndef HX_PROCESS_PLATFORM_H
#define HX_PROCESS_PLATFORM_H
#include "runtime.h"

#if defined(_MSC_VER)
#define HX_CHILD_TLS __declspec(thread)
#else
#define HX_CHILD_TLS _Thread_local
#endif

#if defined(_WIN32)
#define HX_CHILD_API
#else
#define HX_CHILD_API __attribute__((visibility("hidden")))
#endif

/* Why an operation failed: std.process.ProcessError's cases, in their order (TimedOut is std.process's own). */
enum {
	HX_CHILD_OK,
	HX_CHILD_NOT_FOUND,
	HX_CHILD_PERMISSION_DENIED,
	HX_CHILD_DIRECTORY_NOT_FOUND,
	HX_CHILD_INPUT_CLOSED,
	HX_CHILD_UNSUPPORTED,
	HX_CHILD_IO
};

/* What a standard stream of the child is: std.process.Redirect's cases, in their order. */
enum { HX_CHILD_PIPE, HX_CHILD_INHERIT, HX_CHILD_DISCARD };

/* How a child starts. */
enum {
	HX_CHILD_DETACHED = 1,
	/* The child leads a process group of its own, which terminating and closing it end as a whole. */
	HX_CHILD_GROUP = 2,
	/* Windows: the arguments follow the program on its command line as given, unquoted (a shell's command line). */
	HX_CHILD_VERBATIM = 4,
	/* The environment given is the whole of the child's, not changes to this process's. */
	HX_CHILD_REPLACE_ENVIRONMENT = 8
};

/* What a wait waits for, and what it answers ready. */
enum { HX_CHILD_STDOUT = 1, HX_CHILD_STDERR = 2, HX_CHILD_STDIN = 4, HX_CHILD_EXIT = 8 };

typedef struct hx_child_process hx_child_process;

extern HX_CHILD_TLS int hx_child_kind;
extern HX_CHILD_TLS int hx_child_code;

HX_CHILD_API bool hx_child_succeed(void);
HX_CHILD_API bool hx_child_refuse(int kind, int code);

/* Where an environment variable's name may first hold '=': after the first character on Windows. */
HX_CHILD_API int hx_child_platform_name_start(void);
/* Whether the non-empty `directory` names a directory. */
HX_CHILD_API bool hx_child_platform_directory_exists(vstring *directory);
/* Starts the child __child_spawn has validated; NULL after recording why it could not. */
HX_CHILD_API hx_child_process *hx_child_platform_spawn(vstring *command, varray *arguments, vstring *cwd, varray *keys,
	varray *values, int stdio, int flags);
HX_CHILD_API bool hx_child_platform_closed(hx_child_process *p);
/* Releases an open or closed child (__child_close). */
HX_CHILD_API void hx_child_platform_close(hx_child_process *p);
/* __child_read_* on an open child, for a range within `bytes` that is not empty. */
HX_CHILD_API int hx_child_platform_read(hx_child_process *p, hx_bytes *bytes, int offset, int length, int stream);
/* __child_write on an open child, for a range within `bytes`. */
HX_CHILD_API int hx_child_platform_write(hx_child_process *p, hx_bytes *bytes, int offset, int length);
HX_CHILD_API void hx_child_platform_close_stdin(hx_child_process *p);
/* What of `wanted` is known ready without waiting, or -1 after a failure. */
HX_CHILD_API int hx_child_platform_ready(hx_child_process *p, int wanted);
/* __child_wait once nothing of `wanted` is ready yet. */
HX_CHILD_API int hx_child_platform_wait(hx_child_process *p, int wanted, int milliseconds);
/* How the child exited, without waiting; false while it runs or after recording a failure to ask. */
HX_CHILD_API bool hx_child_platform_exit_status(hx_child_process *p, int32_t *kind, int32_t *value);
HX_CHILD_API int hx_child_platform_pid(hx_child_process *p);
HX_CHILD_API void hx_child_platform_signal(hx_child_process *p, bool force);
/* The system's description of the last failure's code. */
HX_CHILD_API vstring *hx_child_platform_error_message(void);

#endif
