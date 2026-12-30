#include "process_platform.h"

/* Child processes for std.process: started with each standard stream piped, inherited or discarded, read and written
   without blocking, and waited for (output, room for input, or the exit) with a timeout. A failure the program can meet
   (no such program, a missing directory, a child that stopped reading) is recorded on the thread for std.process to
   report as a ProcessError; a misuse (an empty command, a closed child) throws. The system calls are in process_posix.c and
   process_win32.c, of which the build compiles one. */

HX_CHILD_TLS int hx_child_kind;
HX_CHILD_TLS int hx_child_code;

bool hx_child_succeed(void) {
	hx_child_kind = HX_CHILD_OK;
	hx_child_code = 0;
	return true;
}

bool hx_child_refuse(int kind, int code) {
	hx_child_kind = kind;
	hx_child_code = code;
	return false;
}

static void hx_child_check(hx_child_process *p) {
	if (p == NULL || hx_child_platform_closed(p)) hl_error("Process is closed");
}

/* Whether `directory` names a directory: a missing one is told apart from a missing program before starting. */
static bool hx_child_directory_exists(vstring *directory) {
	if (hx_string_length(directory) == 0) return true;
	return hx_child_platform_directory_exists(directory);
}

static void hx_child_validate(vstring *command, varray *arguments, varray *keys, varray *values) {
	if (hx_string_length(command) == 0) hl_error("Process command cannot be empty");
	if ((keys == NULL ? 0 : keys->size) != (values == NULL ? 0 : values->size))
		hl_error("Process environment keys/values differ in length");
	for (int i = 0; keys != NULL && i < keys->size; i++) {
		vstring *key = hl_aptr(keys, vstring *)[i], *value = hl_aptr(values, vstring *)[i];
		if (hx_string_length(key) == 0) hl_error("An environment variable needs a name");
		const uchar *name = hx_string_ustr(key);
		int first = hx_child_platform_name_start();
		int name_length = hx_string_length(key);
		for (int at = first; at < name_length; at++)
			if (name[at] == '=') hl_error("An environment variable name holds '='");
		if (value == NULL) hl_error("An environment variable's value is null");
	}
	for (int i = 0; arguments != NULL && i < arguments->size; i++) {
		vstring *argument = hl_aptr(arguments, vstring *)[i];
		if (argument == NULL) hl_error("A process argument is null");
	}
}

/*
 * Starts `command` with `arguments` in `cwd` (empty: this process's). `keys` and `values` change the environment the
 * child inherits, or are its whole environment with HX_CHILD_REPLACE_ENVIRONMENT. `stdio` holds the mode of
 * stdin, stdout and stderr in bits 0-1, 2-3 and 4-5. Answers null after recording why the child could not start. What
 * this process has written goes out first, so a child that shares its output writes after it, as with HashLink's own
 * processes.
 */
HL_PRIM hx_child_process *HL_NAME(__child_spawn)(vstring *command, varray *arguments, vstring *cwd, varray *keys,
	varray *values, int stdio, int flags) {
	hx_child_validate(command, arguments, keys, values);
	if (!hx_child_directory_exists(cwd)) {
		hx_child_refuse(HX_CHILD_DIRECTORY_NOT_FOUND, 0);
		return NULL;
	}
	fflush(stdout);
	fflush(stderr);
	return hx_child_platform_spawn(command, arguments, cwd, keys, values, stdio, flags);
}
DEFINE_PRIM(_ABSTRACT(hx_child_process),__child_spawn,_STRING _ARR _STRING _ARR _ARR _I32 _I32);

/* Reads what is there without waiting: how many bytes, -1 at the end, -2 when none are ready, -3 after a failure. */
static int hx_child_read(hx_child_process *p, hx_bytes *bytes, int offset, int length, int stream) {
	hx_child_check(p);
	hx_bytes_bounds(bytes, offset, length);
	hx_child_succeed();
	if (length == 0) return 0;
	return hx_child_platform_read(p, bytes, offset, length, stream);
}

HL_PRIM int HL_NAME(__child_read_stdout)(hx_child_process *p, hx_bytes *bytes, int offset, int length) {
	return hx_child_read(p, bytes, offset, length, 0);
}
DEFINE_PRIM(_I32,__child_read_stdout,_ABSTRACT(hx_child_process) _ABSTRACT(hx_bytes) _I32 _I32);

HL_PRIM int HL_NAME(__child_read_stderr)(hx_child_process *p, hx_bytes *bytes, int offset, int length) {
	return hx_child_read(p, bytes, offset, length, 1);
}
DEFINE_PRIM(_I32,__child_read_stderr,_ABSTRACT(hx_child_process) _ABSTRACT(hx_bytes) _I32 _I32);

/* Writes what the pipe takes without waiting: how many bytes (0 when it is full), or -1 after a failure. */
HL_PRIM int HL_NAME(__child_write)(hx_child_process *p, hx_bytes *bytes, int offset, int length) {
	hx_child_check(p);
	hx_bytes_bounds(bytes, offset, length);
	hx_child_succeed();
	return hx_child_platform_write(p, bytes, offset, length);
}
DEFINE_PRIM(_I32,__child_write,_ABSTRACT(hx_child_process) _ABSTRACT(hx_bytes) _I32 _I32);

/* Closes the child's input, so it reads its end; closing it again does nothing. */
HL_PRIM void HL_NAME(__child_close_stdin)(hx_child_process *p) {
	hx_child_check(p);
	hx_child_platform_close_stdin(p);
}
DEFINE_PRIM(_VOID,__child_close_stdin,_ABSTRACT(hx_child_process));

/*
 * Waits up to `milliseconds` (negative: without limit) for what `wanted` names: output to read (or its end), room to
 * write input, or the exit. Answers what is ready, 0 when the time ran out, -1 after a failure.
 */
HL_PRIM int HL_NAME(__child_wait)(hx_child_process *p, int wanted, int milliseconds) {
	hx_child_check(p);
	hx_child_succeed();
	int ready = hx_child_platform_ready(p, wanted);
	if (ready != 0) return ready;
	return hx_child_platform_wait(p, wanted, milliseconds);
}
DEFINE_PRIM(_I32,__child_wait,_ABSTRACT(hx_child_process) _I32 _I32);

/* Writes how the child exited to `out` (Int32 kind at 0: 0 a code, 1 a signal; Int32 value at 4), or answers false
   while it runs or after recording a failure to ask. */
HL_PRIM bool HL_NAME(__child_exit_status)(hx_child_process *p, hx_bytes *out) {
	hx_child_check(p);
	if (out == NULL || out->length < 8) hl_error("exit status buffer is too small");
	hx_child_succeed();
	int32_t kind, value;
	if (!hx_child_platform_exit_status(p, &kind, &value)) return false;
	memcpy(out->data, &kind, 4);
	memcpy(out->data + 4, &value, 4);
	return true;
}
DEFINE_PRIM(_BOOL,__child_exit_status,_ABSTRACT(hx_child_process) _ABSTRACT(hx_bytes));

HL_PRIM int HL_NAME(__child_pid)(hx_child_process *p) {
	hx_child_check(p);
	return hx_child_platform_pid(p);
}
DEFINE_PRIM(_I32,__child_pid,_ABSTRACT(hx_child_process));

/* Asks the child to stop (SIGTERM to it, or its group), or with `force` ends it at once (SIGKILL); Windows ends the
   child and what it started either way. A child that has exited is left as it is. */
HL_PRIM void HL_NAME(__child_signal)(hx_child_process *p, bool force) {
	hx_child_check(p);
	hx_child_platform_signal(p, force);
}
DEFINE_PRIM(_VOID,__child_signal,_ABSTRACT(hx_child_process) _BOOL);

/* Releases the child: ends and reaps it when it still runs (unless it was started detached), and closes its pipes. */
HL_PRIM void HL_NAME(__child_close)(hx_child_process *p) {
	if (p != NULL) hx_child_platform_close(p);
}
DEFINE_PRIM(_VOID,__child_close,_ABSTRACT(hx_child_process));

HL_PRIM int HL_NAME(__child_error)(void) {
	return hx_child_kind;
}
DEFINE_PRIM(_I32,__child_error,_NO_ARG);

HL_PRIM int HL_NAME(__child_error_code)(void) {
	return hx_child_code;
}
DEFINE_PRIM(_I32,__child_error_code,_NO_ARG);

/* The system's description of the last failure's code. */
HL_PRIM vstring *HL_NAME(__child_error_message)(void) {
	return hx_child_platform_error_message();
}
DEFINE_PRIM(_STRING,__child_error_message,_NO_ARG);
