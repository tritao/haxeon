#include "process_platform.h"

/* std.process's child processes on Windows (child_processes.c says what they promise). */
#include <windows.h>
#include <wchar.h>

/* Output read through an overlapped pipe, so a wait can include it: one read is kept in flight into `buffer`. */
typedef struct {
	HANDLE pipe, event;
	OVERLAPPED overlapped;
	unsigned char buffer[16384];
	DWORD available, offset;
	bool pending, ended;
} hx_child_stream;

typedef struct hx_child_process {
	void (*finalize)(void *);
	HANDLE stdin_pipe;
	hx_child_stream *out[2];
	HANDLE writer_thread;
	HANDLE process, job;
	DWORD pid;
	CRITICAL_SECTION write_mutex;
	/* Signalled when the writer has work: bytes queued or stdin to close. */
	CONDITION_VARIABLE write_ready;
	/* Set when the writer has made room in the queue, or failed. */
	HANDLE write_space;
	unsigned char *write_queue;
	size_t write_length, write_inflight, write_capacity;
	bool write_close_requested, write_failed, write_mutex_ready, stdin_piped;
	/* The exit, once known: a code (kind 0) or, on POSIX, the signal that ended the child (kind 1). */
	int exit_kind, exit_value;
	bool closed, exited, detached;
} hx_child_process;

static int hx_child_kind_of(DWORD error) {
	switch (error) {
	case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND: case ERROR_BAD_EXE_FORMAT: case ERROR_INVALID_NAME:
		return HX_CHILD_NOT_FOUND;
	case ERROR_ACCESS_DENIED: return HX_CHILD_PERMISSION_DENIED;
	case ERROR_DIRECTORY: return HX_CHILD_DIRECTORY_NOT_FOUND;
	case ERROR_BROKEN_PIPE: case ERROR_NO_DATA: case ERROR_PIPE_NOT_CONNECTED: return HX_CHILD_INPUT_CLOSED;
	default: return HX_CHILD_IO;
	}
}

static bool hx_child_fail(DWORD error) {
	return hx_child_refuse(hx_child_kind_of(error), (int)error);
}

static wchar_t *hx_child_wide(vstring *value) {
	char *utf8 = hx_utf8_copy(value);
	int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, NULL, 0);
	if (length <= 0) { free(utf8); return NULL; }
	wchar_t *result = malloc((size_t)length * sizeof(wchar_t));
	if (result == NULL || MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, result, length) != length) {
		free(utf8); free(result); return NULL;
	}
	free(utf8);
	return result;
}

/* The room `value` takes quoted for a program's command line (the C runtime's rules), and the quoting itself. */
static size_t hx_child_quote_size(const wchar_t *value) {
	size_t size = 2, slashes = 0;
	for (const wchar_t *at = value; ; at++) {
		if (*at == L'\\') { slashes++; continue; }
		if (*at == L'"') size += slashes * 2 + 2;
		else if (*at == 0) { size += slashes * 2; break; }
		else size += slashes + 1;
		slashes = 0;
	}
	return size;
}

static wchar_t *hx_child_quote(wchar_t *out, const wchar_t *value) {
	*out++ = L'"';
	size_t slashes = 0;
	for (const wchar_t *at = value; ; at++) {
		if (*at == L'\\') { slashes++; continue; }
		if (*at == L'"') {
			for (size_t i = 0; i < slashes * 2 + 1; i++) *out++ = L'\\';
			*out++ = L'"';
		} else if (*at == 0) {
			for (size_t i = 0; i < slashes * 2; i++) *out++ = L'\\';
			break;
		} else {
			for (size_t i = 0; i < slashes; i++) *out++ = L'\\';
			*out++ = *at;
		}
		slashes = 0;
	}
	*out++ = L'"';
	return out;
}

/* Puts `c` at `out[*size]` unless `out` is NULL (a measuring pass), and counts it. */
static void hx_child_put(wchar_t *out, size_t *size, wchar_t c) {
	if (out != NULL) out[*size] = c;
	(*size)++;
}

/* Whether `c` needs quotes on cmd.exe's command line: every ASCII character but letters, digits and the few cmd.exe
   reads as text, and the control characters. */
static bool hx_child_batch_special(wchar_t c) {
	if (c >= 0x80) return c <= 0x9F;
	if ((c >= L'0' && c <= L'9') || (c >= L'a' && c <= L'z') || (c >= L'A' && c <= L'Z')) return false;
	return c == 0 || wcschr(L"#$*+-./:?@\\_", c) == NULL;
}

/*
 * `value` as an argument of a batch script on cmd.exe's command line, written at `out` unless it is NULL; answers
 * its length. cmd.exe runs `& | < > ( ) ^` outside quotes as its own syntax and expands `%NAME%` anywhere, before the
 * script sees its arguments, so the C runtime's quoting does not keep them literal (BatBadBut). The value is quoted
 * unless it is only plain characters, with a `"` doubled so cmd.exe's own idea of what is quoted stays in step with the
 * script's, and each `%` written `%%cd:~,%`: `%cd:~,%` is an empty part of the current directory, which leaves the `%`
 * itself and keeps cmd.exe from reading a variable name across it. The rules of Rust's standard library. A value
 * holding `\r` or `\n`, which cmd.exe cannot carry, is refused before.
 */
static size_t hx_child_batch_argument(wchar_t *out, const wchar_t *value) {
	size_t length = wcslen(value), size = 0, slashes = 0;
	/* Quoted when empty, which would vanish, or ending in `\`, which `"%~1"` in the script would read as escaping. */
	bool quote = length == 0 || value[length - 1] == L'\\';
	for (size_t i = 0; i < length && !quote; i++) quote = hx_child_batch_special(value[i]);
	if (quote) hx_child_put(out, &size, L'"');
	for (size_t i = 0; i < length; i++) {
		wchar_t c = value[i];
		if (c == L'\\') slashes++;
		else {
			if (c == L'"') {
				for (size_t j = 0; j < slashes; j++) hx_child_put(out, &size, L'\\');
				hx_child_put(out, &size, L'"');
			} else if (c == L'%') {
				for (const wchar_t *at = L"%%cd:~,"; *at != 0; at++) hx_child_put(out, &size, *at);
			}
			slashes = 0;
		}
		hx_child_put(out, &size, c);
	}
	if (quote) {
		for (size_t j = 0; j < slashes; j++) hx_child_put(out, &size, L'\\');
		hx_child_put(out, &size, L'"');
	}
	return size;
}

/* `path` made whole as Windows opens it (relative to this process's directory, a trailing `.` or space dropped), or
   NULL when it cannot be. */
static wchar_t *hx_child_full_path(const wchar_t *path) {
	DWORD size = GetFullPathNameW(path, 0, NULL, NULL);
	while (size > 0) {
		wchar_t *full = malloc((size_t)size * sizeof(wchar_t));
		if (full == NULL) { SetLastError(ERROR_NOT_ENOUGH_MEMORY); return NULL; }
		DWORD written = GetFullPathNameW(path, size, full, NULL);
		if (written > 0 && written < size) return full;
		free(full);
		size = written;
	}
	return NULL;
}

/* Whether `path` (made whole) names a batch script, which Windows would run through cmd.exe. */
static bool hx_child_is_batch(const wchar_t *path) {
	const wchar_t *extension = wcsrchr(path, L'.');
	return extension != NULL && wcspbrk(extension, L"\\/") == NULL &&
		(_wcsicmp(extension, L".bat") == 0 || _wcsicmp(extension, L".cmd") == 0);
}

/* The path of System32's cmd.exe, which runs a batch script rather than whatever `ComSpec` or the PATH name. */
static wchar_t *hx_child_command_interpreter(void) {
	UINT size = GetSystemDirectoryW(NULL, 0);
	if (size == 0) return NULL;
	wchar_t *path = malloc(((size_t)size + 8) * sizeof(wchar_t));
	if (path == NULL) { SetLastError(ERROR_NOT_ENOUGH_MEMORY); return NULL; }
	UINT written = GetSystemDirectoryW(path, size);
	if (written == 0 || written >= size) { free(path); return NULL; }
	wcscpy(path + written, L"\\cmd.exe");
	return path;
}

/* This thread's last error, or `otherwise` when a failed call left none. */
static DWORD hx_child_last_error(DWORD otherwise) {
	DWORD error = GetLastError();
	return error != ERROR_SUCCESS ? error : otherwise;
}

/* Whether the child has exited, recording how; false while it runs, or after recording a failure to ask. */
static bool hx_child_reap(hx_child_process *p, DWORD milliseconds) {
	if (p->exited) return true;
	DWORD result = WaitForSingleObject(p->process, milliseconds);
	if (result == WAIT_TIMEOUT) return false;
	DWORD code = 0;
	if (result != WAIT_OBJECT_0 || !GetExitCodeProcess(p->process, &code)) return hx_child_fail(GetLastError());
	p->exit_kind = 0;
	p->exit_value = (int)code;
	p->exited = true;
	return true;
}

static void hx_child_handle_close(HANDLE *handle) {
	if (*handle != NULL && *handle != INVALID_HANDLE_VALUE) CloseHandle(*handle);
	*handle = NULL;
}

static void hx_child_stream_free(hx_child_stream **slot) {
	hx_child_stream *s = *slot;
	if (s == NULL) return;
	if (s->pending) {
		DWORD count;
		CancelIoEx(s->pipe, &s->overlapped);
		GetOverlappedResult(s->pipe, &s->overlapped, &count, TRUE);
	}
	hx_child_handle_close(&s->pipe);
	hx_child_handle_close(&s->event);
	free(s);
	*slot = NULL;
}

static void hx_child_cleanup(void *value) {
	hx_child_process *p = value;
	if (p->closed) return;
	/* Closing a kill-on-close job also ends what the child started, even when the child itself has exited. */
	if (p->job != NULL) TerminateJobObject(p->job, 1);
	else if (!p->detached && !p->exited) TerminateProcess(p->process, 1);
	if (!p->detached) (void)hx_child_reap(p, INFINITE);
	if (p->write_mutex_ready) {
		EnterCriticalSection(&p->write_mutex);
		p->write_close_requested = true;
		WakeConditionVariable(&p->write_ready);
		LeaveCriticalSection(&p->write_mutex);
	}
	if (p->writer_thread != NULL) {
		/* A child that still runs (detached) may leave its input unread; the writer must not wait on it. */
		CancelSynchronousIo(p->writer_thread);
		WaitForSingleObject(p->writer_thread, INFINITE);
		hx_child_handle_close(&p->writer_thread);
	}
	hx_child_handle_close(&p->stdin_pipe);
	hx_child_stream_free(&p->out[0]);
	hx_child_stream_free(&p->out[1]);
	hx_child_handle_close(&p->process);
	hx_child_handle_close(&p->job);
	hx_child_handle_close(&p->write_space);
	if (p->write_mutex_ready) DeleteCriticalSection(&p->write_mutex);
	free(p->write_queue);
	p->closed = true;
}

static DWORD WINAPI hx_child_writer(void *value) {
	hx_child_process *p = value;
	unsigned char buffer[16384];
	/* Through HashLink, so a profiling session records the name even if the writer exits before its next thread list. */
	hl_thread_set_name(hl_thread_current(), "std.process.stdin");
	for (;;) {
		EnterCriticalSection(&p->write_mutex);
		size_t amount = p->write_length < sizeof(buffer) ? p->write_length : sizeof(buffer);
		if (amount != 0) {
			memcpy(buffer, p->write_queue, amount);
			memmove(p->write_queue, p->write_queue + amount, p->write_length - amount);
			p->write_length -= amount;
			p->write_inflight += amount;
			LeaveCriticalSection(&p->write_mutex);
			DWORD offset = 0;
			while (offset < amount) {
				DWORD written = 0;
				if (!WriteFile(p->stdin_pipe, buffer + offset, (DWORD)(amount - offset), &written, NULL) || written == 0) {
					EnterCriticalSection(&p->write_mutex);
					p->write_failed = true; p->write_inflight -= amount;
					hx_child_handle_close(&p->stdin_pipe);
					LeaveCriticalSection(&p->write_mutex);
					SetEvent(p->write_space);
					return 0;
				}
				offset += written;
			}
			EnterCriticalSection(&p->write_mutex);
			p->write_inflight -= amount;
			LeaveCriticalSection(&p->write_mutex);
			SetEvent(p->write_space);
			continue;
		}
		if (!p->write_close_requested) {
			/* Nothing queued: wait for bytes or a close rather than polling. */
			SleepConditionVariableCS(&p->write_ready, &p->write_mutex, INFINITE);
			LeaveCriticalSection(&p->write_mutex);
			continue;
		}
		LeaveCriticalSection(&p->write_mutex);
		hx_child_handle_close(&p->stdin_pipe);
		return 0;
	}
}

/* A pipe whose read end the child inherits, for its input. */
static bool hx_child_input_pipe(HANDLE *child_read, HANDLE *parent_write) {
	SECURITY_ATTRIBUTES attributes = {sizeof(attributes), NULL, TRUE};
	if (!CreatePipe(child_read, parent_write, &attributes, 0)) return false;
	SetHandleInformation(*parent_write, HANDLE_FLAG_INHERIT, 0);
	return true;
}

/* A pipe for the child's output: the parent reads its end overlapped, the child inherits the other. */
static bool hx_child_output_pipe(hx_child_stream **stream, HANDLE *child_write) {
	static volatile LONG serial = 0;
	wchar_t name[96];
	swprintf(name, 96, L"\\\\.\\pipe\\std-process-%lu-%ld", (unsigned long)GetCurrentProcessId(),
		(long)InterlockedIncrement(&serial));
	HANDLE read_end = CreateNamedPipeW(name, PIPE_ACCESS_INBOUND | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
		PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 65536, 65536, 0, NULL);
	if (read_end == INVALID_HANDLE_VALUE) return false;
	SECURITY_ATTRIBUTES attributes = {sizeof(attributes), NULL, TRUE};
	HANDLE write_end = CreateFileW(name, GENERIC_WRITE, 0, &attributes, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
	hx_child_stream *s = calloc(1, sizeof(hx_child_stream));
	HANDLE event = CreateEventW(NULL, TRUE, FALSE, NULL);
	if (write_end == INVALID_HANDLE_VALUE || s == NULL || event == NULL) {
		DWORD error = GetLastError();
		CloseHandle(read_end);
		if (write_end != INVALID_HANDLE_VALUE) CloseHandle(write_end);
		if (event != NULL) CloseHandle(event);
		free(s);
		SetLastError(error == 0 ? ERROR_NOT_ENOUGH_MEMORY : error);
		return false;
	}
	s->pipe = read_end;
	s->event = event;
	s->overlapped.hEvent = event;
	*stream = s;
	*child_write = write_end;
	return true;
}

/* A handle the child inherits as one of its standard streams: this process's own, or one that discards. */
static HANDLE hx_child_stdio_handle(int mode, DWORD which) {
	SECURITY_ATTRIBUTES attributes = {sizeof(attributes), NULL, TRUE};
	if (mode == HX_CHILD_INHERIT) {
		HANDLE own = GetStdHandle(which), copy = NULL;
		if (own != NULL && own != INVALID_HANDLE_VALUE &&
			DuplicateHandle(GetCurrentProcess(), own, GetCurrentProcess(), &copy, 0, TRUE, DUPLICATE_SAME_ACCESS))
			return copy;
		/* A process without that stream (a windowed app) gives the child none either. */
	}
	return CreateFileW(L"NUL", which == STD_INPUT_HANDLE ? GENERIC_READ : GENERIC_WRITE,
		FILE_SHARE_READ | FILE_SHARE_WRITE, &attributes, OPEN_EXISTING, 0, NULL);
}

/* Keeps a read in flight, or takes the one that completed, without waiting: false after recording a failure. */
static bool hx_child_stream_fill(hx_child_stream *s) {
	if (s->ended || s->offset < s->available) return true;
	if (!s->pending) {
		s->offset = s->available = 0;
		if (!ReadFile(s->pipe, s->buffer, sizeof(s->buffer), NULL, &s->overlapped)) {
			DWORD error = GetLastError();
			if (error == ERROR_BROKEN_PIPE || error == ERROR_PIPE_NOT_CONNECTED || error == ERROR_HANDLE_EOF) {
				s->ended = true;
				return true;
			}
			if (error != ERROR_IO_PENDING) return hx_child_fail(error);
		}
		s->pending = true;
	}
	DWORD count = 0;
	if (!GetOverlappedResult(s->pipe, &s->overlapped, &count, FALSE)) {
		DWORD error = GetLastError();
		if (error == ERROR_IO_INCOMPLETE) return true;
		s->pending = false;
		if (error == ERROR_BROKEN_PIPE || error == ERROR_PIPE_NOT_CONNECTED || error == ERROR_HANDLE_EOF) {
			s->ended = true;
			return true;
		}
		return hx_child_fail(error);
	}
	s->pending = false;
	s->available = count;
	return true;
}

static bool hx_child_stream_ready(hx_child_stream *s) {
	return s->ended || s->offset < s->available;
}

int hx_child_platform_name_start(void) {
	/* Windows' own =C: entries (a drive's working directory) start with '='; it ends any other name. */
	int first = 1;
	return first;
}

bool hx_child_platform_directory_exists(vstring *directory) {
	wchar_t *path = hx_child_wide(directory);
	if (path == NULL) return false;
	DWORD attributes = GetFileAttributesW(path);
	free(path);
	return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

static void hx_child_free_environment(wchar_t **entries, int count, wchar_t *block) {
	if (entries != NULL) {
		for (int i = 0; i < count; i++) free(entries[i]);
		free(entries);
	}
	free(block);
}

static int hx_child_environment_compare(const void *left, const void *right) {
	const wchar_t *const *left_entry = left;
	const wchar_t *const *right_entry = right;
	return _wcsicmp(*left_entry, *right_entry);
}

static bool hx_child_environment_grow(wchar_t ***entries, int count, int *capacity) {
	if (count < *capacity) return true;
	int next = *capacity == 0 ? 32 : *capacity * 2;
	wchar_t **grown = realloc(*entries, (size_t)next * sizeof(wchar_t *));
	if (grown == NULL) return false;
	*entries = grown;
	*capacity = next;
	return true;
}

/* The child's environment block: this process's with `keys` set to `values`, or only those when `replace`. NULL with
   `*failed` false means the child inherits this process's environment unchanged. */
static wchar_t *hx_child_environment(varray *keys, varray *values, bool replace, bool *failed) {
	*failed = false;
	int overrides = keys == NULL ? 0 : keys->size;
	if (overrides == 0 && !replace) return NULL;
	wchar_t **entries = NULL, *block = NULL;
	int count = 0, capacity = 0;
	if (!replace) {
		LPWCH inherited = GetEnvironmentStringsW();
		if (inherited == NULL) { *failed = true; return NULL; }
		for (const wchar_t *at = inherited; *at != 0; at += wcslen(at) + 1) {
			size_t length = wcslen(at) + 1;
			if (!hx_child_environment_grow(&entries, count, &capacity) ||
				(entries[count] = malloc(length * sizeof(wchar_t))) == NULL) {
				FreeEnvironmentStringsW(inherited); hx_child_free_environment(entries, count, NULL);
				*failed = true; return NULL;
			}
			memcpy(entries[count++], at, length * sizeof(wchar_t));
		}
		FreeEnvironmentStringsW(inherited);
	}
	for (int index = 0; index < overrides; index++) {
		wchar_t *key = hx_child_wide(hl_aptr(keys, vstring *)[index]);
		wchar_t *value = hx_child_wide(hl_aptr(values, vstring *)[index]);
		size_t key_length = key == NULL ? 0 : wcslen(key), value_length = value == NULL ? 0 : wcslen(value);
		wchar_t *entry = key == NULL || value == NULL ? NULL : malloc((key_length + value_length + 2) * sizeof(wchar_t));
		if (entry == NULL) {
			free(key); free(value); hx_child_free_environment(entries, count, NULL);
			*failed = true; return NULL;
		}
		memcpy(entry, key, key_length * sizeof(wchar_t)); entry[key_length] = L'=';
		memcpy(entry + key_length + 1, value, (value_length + 1) * sizeof(wchar_t));
		int slot = 0;
		while (slot < count) {
			const wchar_t *separator = wcschr(entries[slot], L'=');
			if (separator != NULL && (size_t)(separator - entries[slot]) == key_length &&
				_wcsnicmp(entries[slot], key, key_length) == 0) break;
			slot++;
		}
		if (slot == count) {
			if (!hx_child_environment_grow(&entries, count, &capacity)) {
				free(entry); free(key); free(value); hx_child_free_environment(entries, count, NULL);
				*failed = true; return NULL;
			}
			count++;
		} else free(entries[slot]);
		entries[slot] = entry;
		free(key); free(value);
	}
	qsort(entries, (size_t)count, sizeof(*entries), hx_child_environment_compare);
	size_t total = 1;
	for (int i = 0; i < count; i++) total += wcslen(entries[i]) + 1;
	block = calloc(total + 1, sizeof(wchar_t));
	if (block == NULL) { hx_child_free_environment(entries, count, NULL); *failed = true; return NULL; }
	wchar_t *cursor = block;
	for (int i = 0; i < count; i++) {
		size_t length = wcslen(entries[i]) + 1;
		memcpy(cursor, entries[i], length * sizeof(wchar_t)); cursor += length;
	}
	*cursor = 0;
	hx_child_free_environment(entries, count, NULL);
	return block;
}

/* Whether a detached child may leave the job this process runs in. Asking is one cheap call; trying and retrying after
   ERROR_ACCESS_DENIED made every detached start create the process twice inside a job that forbids breakaway. */
static bool hx_child_may_break_away(void) {
	static int known = -1;
	if (known >= 0) return known != 0;
	BOOL inJob = FALSE;
	int allowed = 1;
	if (IsProcessInJob(GetCurrentProcess(), NULL, &inJob) && inJob) {
		JOBOBJECT_EXTENDED_LIMIT_INFORMATION current = {0};
		allowed = QueryInformationJobObject(NULL, JobObjectExtendedLimitInformation, &current, sizeof(current), NULL) &&
			(current.BasicLimitInformation.LimitFlags & (JOB_OBJECT_LIMIT_BREAKAWAY_OK | JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK)) != 0;
	}
	known = allowed ? 1 : 0;
	return allowed != 0;
}

/* The value of `name` the child starts with when the start sets it, else this process's; NULL when neither has one.
   `*failed` is set when it could not be read. */
static wchar_t *hx_child_variable(varray *keys, varray *values, const wchar_t *name, bool *failed) {
	/* A later change of the same variable wins, as in the child's environment block. */
	for (int index = (keys == NULL ? 0 : keys->size) - 1; index >= 0; index--) {
		wchar_t *key = hx_child_wide(hl_aptr(keys, vstring *)[index]);
		if (key == NULL) { *failed = true; return NULL; }
		bool match = _wcsicmp(key, name) == 0;
		free(key);
		if (!match) continue;
		wchar_t *value = hx_child_wide(hl_aptr(values, vstring *)[index]);
		if (value == NULL) *failed = true;
		return value;
	}
	DWORD size = GetEnvironmentVariableW(name, NULL, 0);
	while (size > 0) {
		wchar_t *value = malloc((size_t)size * sizeof(wchar_t));
		if (value == NULL) { *failed = true; return NULL; }
		DWORD written = GetEnvironmentVariableW(name, value, size);
		if (written > 0 && written < size) return value;
		free(value);
		/* Changed in between: `written` is the room it needs now. */
		size = written;
	}
	return NULL;
}

/* The next entry of the `;`-separated list at `*cursor` into `out` (room for the whole list), with the double quotes
   that may enclose a PATH directory dropped; a `;` inside them is part of the entry. False at the end of the list. */
static bool hx_child_next_entry(const wchar_t **cursor, wchar_t *out) {
	const wchar_t *at = *cursor;
	if (*at == 0) return false;
	bool quoted = false;
	size_t length = 0;
	for (; *at != 0 && (quoted || *at != L';'); at++) {
		if (*at == L'"') quoted = !quoted;
		else out[length++] = *at;
	}
	out[length] = 0;
	*cursor = *at == 0 ? at : at + 1;
	return true;
}

/* Whether `path` names a file (not a directory). */
static bool hx_child_is_file(const wchar_t *path) {
	DWORD attributes = GetFileAttributesW(path);
	return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

/*
 * Where `program`, named without a directory or drive, is: the first file in the PATH's directories, in their order, as
 * named when it has an extension and then with each PATHEXT extension added, as a shell looks. Windows' own search
 * looks in System32 before the PATH, so a name such as `bash` or `find` would start System32's program however the
 * PATH is ordered. The PATH and PATHEXT are the child's when the start sets them, else this process's. `*found` is the
 * program's path, or stays NULL when there is no PATH at all and Windows searches. Answers ERROR_SUCCESS,
 * ERROR_FILE_NOT_FOUND when the PATH does not hold the program, or ERROR_NOT_ENOUGH_MEMORY.
 */
static DWORD hx_child_locate(const wchar_t *program, varray *keys, varray *values, wchar_t **found) {
	*found = NULL;
	if (wcspbrk(program, L"\\/:") != NULL) return ERROR_SUCCESS;
	bool failed = false;
	wchar_t *path = hx_child_variable(keys, values, L"PATH", &failed);
	wchar_t *extensions = failed ? NULL : hx_child_variable(keys, values, L"PATHEXT", &failed);
	if (failed || path == NULL) { free(path); free(extensions); return failed ? ERROR_NOT_ENOUGH_MEMORY : ERROR_SUCCESS; }
	const wchar_t *suffixes = extensions != NULL && extensions[0] != 0 ? extensions : L".COM;.EXE;.BAT;.CMD";
	size_t name_length = wcslen(program), path_length = wcslen(path), suffixes_length = wcslen(suffixes);
	wchar_t *directory = malloc((path_length + 1) * sizeof(wchar_t));
	wchar_t *suffix = malloc((suffixes_length + 1) * sizeof(wchar_t));
	wchar_t *candidate = malloc((path_length + name_length + suffixes_length + 2) * sizeof(wchar_t));
	DWORD error = directory == NULL || suffix == NULL || candidate == NULL ? ERROR_NOT_ENOUGH_MEMORY : ERROR_FILE_NOT_FOUND;
	bool has_extension = wcschr(program, L'.') != NULL;
	for (const wchar_t *entries = path; error == ERROR_FILE_NOT_FOUND && hx_child_next_entry(&entries, directory); ) {
		size_t length = wcslen(directory);
		if (length == 0) continue;
		memcpy(candidate, directory, length * sizeof(wchar_t));
		if (directory[length - 1] != L'\\' && directory[length - 1] != L'/') candidate[length++] = L'\\';
		memcpy(candidate + length, program, (name_length + 1) * sizeof(wchar_t));
		length += name_length;
		if (has_extension && hx_child_is_file(candidate)) { error = ERROR_SUCCESS; break; }
		for (const wchar_t *list = suffixes; hx_child_next_entry(&list, suffix); ) {
			if (suffix[0] == 0) continue;
			memcpy(candidate + length, suffix, (wcslen(suffix) + 1) * sizeof(wchar_t));
			if (hx_child_is_file(candidate)) { error = ERROR_SUCCESS; break; }
		}
	}
	free(path); free(extensions); free(directory); free(suffix);
	if (error == ERROR_SUCCESS) *found = candidate; else free(candidate);
	return error;
}

hx_child_process *hx_child_platform_spawn(vstring *command, varray *arguments, vstring *cwd, varray *keys,
	varray *values, int stdio, int flags) {
	int modes[3] = {stdio & 3, (stdio >> 2) & 3, (stdio >> 4) & 3};
	bool detached = (flags & HX_CHILD_DETACHED) != 0;
	int count = arguments == NULL ? 0 : arguments->size;
	bool verbatim = (flags & HX_CHILD_VERBATIM) != 0;
	wchar_t *program = hx_child_wide(command);
	wchar_t *directory = hx_string_length(cwd) == 0 ? NULL : hx_child_wide(cwd);
	wchar_t **argv = calloc((size_t)count + 1, sizeof(wchar_t *));
	if (program == NULL || (hx_string_length(cwd) > 0 && directory == NULL) || argv == NULL) {
		free(program); free(directory); free(argv); hl_error("Could not allocate process launch configuration");
	}
	/* The program's own path when it is looked up on the PATH; its command line keeps the name as given. */
	wchar_t *application;
	DWORD located = hx_child_locate(program, keys, values, &application);
	if (located != ERROR_SUCCESS) {
		free(program); free(directory); free(argv);
		if (located == ERROR_NOT_ENOUGH_MEMORY) hl_error("Could not allocate process launch configuration");
		hx_child_fail(located);
		return NULL;
	}
	/* Windows runs a batch script as `cmd.exe /c` with the command line, where cmd.exe would read its syntax and expand
	   variables in the arguments. It starts here as Rust's standard library starts one: System32's cmd.exe, without
	   AutoRun commands or `!` expansion, as `/e:ON /v:OFF /d /s /c ""script" arguments"` with each argument escaped for
	   cmd.exe. The script is named by its whole path, as cmd.exe would look a bare name up again and resolve a relative
	   one in the child's directory. */
	static const wchar_t interpreter_prefix[] = L"cmd.exe /e:ON /v:OFF /d /s /c \"\"";
	wchar_t *script = hx_child_full_path(application != NULL ? application : program);
	/* Why the start is refused: a system error, or ERROR_BAD_ARGUMENTS for an argument a batch script cannot take. */
	DWORD refusal = script != NULL ? ERROR_SUCCESS : hx_child_last_error(ERROR_INVALID_NAME);
	if (script != NULL && !hx_child_is_batch(script)) { free(script); script = NULL; }
	else if (script != NULL) {
		free(application);
		application = hx_child_command_interpreter();
		/* A file name holds no `"`, which would end the quoted name early. */
		if (wcschr(script, L'"') != NULL) refusal = ERROR_INVALID_NAME;
		else if (application == NULL) refusal = hx_child_last_error(ERROR_FILE_NOT_FOUND);
	}
	size_t command_size = script != NULL ? wcslen(interpreter_prefix) + wcslen(script) + 2
		: hx_child_quote_size(program);
	command_size++;
	for (int i = 0; i < count && refusal == ERROR_SUCCESS; i++) {
		argv[i] = hx_child_wide(hl_aptr(arguments, vstring *)[i]);
		if (argv[i] == NULL) {
			for (int j = 0; j < i; j++) free(argv[j]);
			free(program); free(application); free(script); free(directory); free(argv);
			hl_error("Invalid UTF-8 process argument");
		}
		if (verbatim) command_size += wcslen(argv[i]) + 1;
		else if (script == NULL) command_size += hx_child_quote_size(argv[i]) + 1;
		/* cmd.exe ends its command at a line break, and the rest would run as a command of its own. */
		else if (wcspbrk(argv[i], L"\r\n") != NULL) refusal = ERROR_BAD_ARGUMENTS;
		else command_size += hx_child_batch_argument(NULL, argv[i]) + 1;
	}
	if (refusal != ERROR_SUCCESS) {
		for (int i = 0; i < count; i++) free(argv[i]);
		free(program); free(application); free(script); free(directory); free(argv);
		if (refusal == ERROR_NOT_ENOUGH_MEMORY) hl_error("Could not allocate process launch configuration");
		if (refusal == ERROR_BAD_ARGUMENTS) hx_child_refuse(HX_CHILD_UNSUPPORTED, (int)refusal);
		else hx_child_fail(refusal);
		return NULL;
	}
	wchar_t *command_line = calloc(command_size, sizeof(wchar_t));
	bool environment_failed;
	wchar_t *environment = hx_child_environment(keys, values, (flags & HX_CHILD_REPLACE_ENVIRONMENT) != 0,
		&environment_failed);
	if (command_line == NULL || environment_failed) {
		for (int i = 0; i < count; i++) free(argv[i]);
		free(program); free(application); free(script); free(directory); free(argv); free(command_line);
		free(environment);
		hl_error("Could not allocate process launch configuration");
	}
	wchar_t *cursor = command_line;
	if (script != NULL) {
		size_t length = wcslen(interpreter_prefix);
		memcpy(cursor, interpreter_prefix, length * sizeof(wchar_t));
		cursor += length;
		length = wcslen(script);
		memcpy(cursor, script, length * sizeof(wchar_t));
		cursor += length;
		*cursor++ = L'"';
	} else cursor = hx_child_quote(cursor, program);
	for (int i = 0; i < count; i++) {
		*cursor++ = L' ';
		if (verbatim) {
			size_t length = wcslen(argv[i]);
			memcpy(cursor, argv[i], length * sizeof(wchar_t));
			cursor += length;
		} else if (script != NULL) cursor += hx_child_batch_argument(cursor, argv[i]);
		else cursor = hx_child_quote(cursor, argv[i]);
	}
	if (script != NULL) *cursor++ = L'"';
	*cursor = 0;
	for (int i = 0; i < count; i++) free(argv[i]);
	free(argv); free(program); free(script);
	/* The child's ends of its three streams, and the parent's ends of the piped ones. */
	HANDLE child_ends[3] = {NULL, NULL, NULL}, parent_stdin = NULL;
	hx_child_stream *outputs[2] = {NULL, NULL};
	DWORD error = ERROR_SUCCESS;
	static const DWORD which[3] = {STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE};
	for (int i = 0; i < 3 && error == ERROR_SUCCESS; i++) {
		bool made;
		if (modes[i] != HX_CHILD_PIPE) {
			child_ends[i] = hx_child_stdio_handle(modes[i], which[i]);
			made = child_ends[i] != INVALID_HANDLE_VALUE;
			if (!made) child_ends[i] = NULL;
		} else if (i == 0) made = hx_child_input_pipe(&child_ends[0], &parent_stdin);
		else made = hx_child_output_pipe(&outputs[i - 1], &child_ends[i]);
		if (!made) error = GetLastError();
	}
	LPPROC_THREAD_ATTRIBUTE_LIST attributes = NULL;
	bool attributes_ready = false;
	if (error == ERROR_SUCCESS) {
		SIZE_T attribute_bytes = 0;
		InitializeProcThreadAttributeList(NULL, 1, 0, &attribute_bytes);
		attributes = malloc(attribute_bytes);
		attributes_ready = attributes != NULL && InitializeProcThreadAttributeList(attributes, 1, 0, &attribute_bytes);
		/* The child inherits its three streams and no other handle this process holds. */
		if (!attributes_ready || !UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
			child_ends, sizeof(child_ends), NULL, NULL)) error = attributes == NULL ? ERROR_NOT_ENOUGH_MEMORY : GetLastError();
	}
	HANDLE job = NULL;
	if (error == ERROR_SUCCESS && !detached) {
		JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
		limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_BREAKAWAY_OK;
		job = CreateJobObjectW(NULL, NULL);
		if (job == NULL || !SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)))
			error = GetLastError();
	}
	PROCESS_INFORMATION information = {0};
	BOOL started = FALSE;
	if (error == ERROR_SUCCESS) {
		STARTUPINFOEXW startup = {0};
		startup.StartupInfo.cb = sizeof(startup);
		startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
		startup.StartupInfo.hStdInput = child_ends[0];
		startup.StartupInfo.hStdOutput = child_ends[1];
		startup.StartupInfo.hStdError = child_ends[2];
		startup.lpAttributeList = attributes;
		DWORD creation = EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED |
			(detached ? CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP | (hx_child_may_break_away() ? CREATE_BREAKAWAY_FROM_JOB : 0) : 0);
		started = CreateProcessW(application, command_line, NULL, NULL, TRUE, creation, environment, directory,
			&startup.StartupInfo, &information);
		error = started ? ERROR_SUCCESS : GetLastError();
		// A job that does not allow breakaway (a sandbox, a CI runner, some terminals) refuses CREATE_BREAKAWAY_FROM_JOB
		// with ERROR_ACCESS_DENIED. The detached child then starts inside that job instead: it still outlives this
		// process, but not the job.
		if (!started && detached && error == ERROR_ACCESS_DENIED) {
			started = CreateProcessW(application, command_line, NULL, NULL, TRUE, creation & ~CREATE_BREAKAWAY_FROM_JOB,
				environment, directory, &startup.StartupInfo, &information);
			error = started ? ERROR_SUCCESS : GetLastError();
		}
	}
	if (attributes_ready) DeleteProcThreadAttributeList(attributes);
	free(attributes);
	for (int i = 0; i < 3; i++) hx_child_handle_close(&child_ends[i]);
	free(application); free(directory); free(command_line); free(environment);
	if (started && job != NULL && !AssignProcessToJobObject(job, information.hProcess)) {
		error = GetLastError(); TerminateProcess(information.hProcess, 1); WaitForSingleObject(information.hProcess, INFINITE);
		started = FALSE;
	}
	if (started && ResumeThread(information.hThread) == (DWORD)-1) {
		error = GetLastError();
		if (job != NULL) TerminateJobObject(job, 1); else TerminateProcess(information.hProcess, 1);
		WaitForSingleObject(information.hProcess, INFINITE); started = FALSE;
	}
	if (information.hThread != NULL) CloseHandle(information.hThread);
	if (!started) {
		if (information.hProcess != NULL) CloseHandle(information.hProcess);
		if (job != NULL) CloseHandle(job);
		hx_child_handle_close(&parent_stdin);
		hx_child_stream_free(&outputs[0]);
		hx_child_stream_free(&outputs[1]);
		hx_child_fail(error);
		return NULL;
	}
	hx_child_process *p = hl_gc_alloc_finalizer(sizeof(hx_child_process));
	memset(p, 0, sizeof(*p));
	p->finalize = hx_child_cleanup; p->stdin_pipe = parent_stdin; p->out[0] = outputs[0]; p->out[1] = outputs[1];
	p->process = information.hProcess; p->job = job; p->pid = information.dwProcessId; p->detached = detached;
	p->stdin_piped = parent_stdin != NULL;
	if (p->stdin_piped) {
		p->write_capacity = 1024u * 1024u;
		p->write_queue = malloc(p->write_capacity);
		p->write_space = CreateEventW(NULL, FALSE, FALSE, NULL);
		if (p->write_queue == NULL || p->write_space == NULL || !InitializeCriticalSectionAndSpinCount(&p->write_mutex, 4000)) {
			hx_child_cleanup(p); hl_error("Could not initialize process streaming pipes");
		}
		InitializeConditionVariable(&p->write_ready);
		p->write_mutex_ready = true;
		p->writer_thread = CreateThread(NULL, 0, hx_child_writer, p, 0, NULL);
		if (p->writer_thread == NULL) {
			hx_child_cleanup(p); hl_error("Could not start process stdin writer");
		}
	}
	hx_child_succeed();
	return p;
}

bool hx_child_platform_closed(hx_child_process *p) {
	return p->closed;
}

void hx_child_platform_close(hx_child_process *p) {
	hx_child_cleanup(p);
}

int hx_child_platform_read(hx_child_process *p, hx_bytes *bytes, int offset, int length, int stream) {
	hx_child_stream *s = p->out[stream];
	if (s == NULL) hl_error("The process's output is not piped");
	if (!hx_child_stream_fill(s)) return -3;
	if (s->offset < s->available) {
		DWORD amount = s->available - s->offset;
		if (amount > (DWORD)length) amount = (DWORD)length;
		memcpy(bytes->data + offset, s->buffer + s->offset, amount);
		s->offset += amount;
		return (int)amount;
	}
	return s->ended ? -1 : -2;
}

int hx_child_platform_write(hx_child_process *p, hx_bytes *bytes, int offset, int length) {
	if (!p->stdin_piped) hl_error("The process's input is not piped");
	if (length == 0) return 0;
	EnterCriticalSection(&p->write_mutex);
	if (p->write_close_requested) { LeaveCriticalSection(&p->write_mutex); hl_error("The process's input is closed"); }
	if (p->write_failed) {
		LeaveCriticalSection(&p->write_mutex);
		hx_child_refuse(HX_CHILD_INPUT_CLOSED, ERROR_BROKEN_PIPE);
		return -1;
	}
	size_t available = p->write_capacity - p->write_length - p->write_inflight;
	size_t accepted = (size_t)length < available ? (size_t)length : available;
	if (accepted != 0) {
		memcpy(p->write_queue + p->write_length, bytes->data + offset, accepted);
		p->write_length += accepted;
		WakeConditionVariable(&p->write_ready);
	}
	LeaveCriticalSection(&p->write_mutex);
	return (int)accepted;
}

void hx_child_platform_close_stdin(hx_child_process *p) {
	if (p->write_mutex_ready) {
		EnterCriticalSection(&p->write_mutex);
		p->write_close_requested = true;
		WakeConditionVariable(&p->write_ready);
		LeaveCriticalSection(&p->write_mutex);
	}
}

/* What of `wanted` is known ready without waiting or -1 after a failure. */
int hx_child_platform_ready(hx_child_process *p, int wanted) {
	int ready = 0;
	for (int i = 0; i < 2; i++) {
		int bit = i == 0 ? HX_CHILD_STDOUT : HX_CHILD_STDERR;
		hx_child_stream *s = p->out[i];
		if ((wanted & bit) == 0 || s == NULL) continue;
		if (!hx_child_stream_fill(s)) return -1;
		if (hx_child_stream_ready(s)) ready |= bit;
	}
	if ((wanted & HX_CHILD_STDIN) && p->stdin_piped) {
		EnterCriticalSection(&p->write_mutex);
		if (p->write_failed || p->write_length + p->write_inflight < p->write_capacity) ready |= HX_CHILD_STDIN;
		LeaveCriticalSection(&p->write_mutex);
	}
	if (wanted & HX_CHILD_EXIT) {
		if (hx_child_reap(p, 0)) ready |= HX_CHILD_EXIT;
		else if (hx_child_kind != HX_CHILD_OK) return -1;
	}
	return ready;
}

int hx_child_platform_wait(hx_child_process *p, int wanted, int milliseconds) {
	int ready = 0;
	ULONGLONG deadline = milliseconds < 0 ? 0 : GetTickCount64() + (ULONGLONG)milliseconds;
	while (ready == 0) {
		HANDLE handles[4];
		DWORD count = 0;
		for (int i = 0; i < 2; i++) {
			int bit = i == 0 ? HX_CHILD_STDOUT : HX_CHILD_STDERR;
			if ((wanted & bit) && p->out[i] != NULL && p->out[i]->pending) handles[count++] = p->out[i]->event;
		}
		if ((wanted & HX_CHILD_STDIN) && p->stdin_piped) handles[count++] = p->write_space;
		if (wanted & HX_CHILD_EXIT) handles[count++] = p->process;
		DWORD timeout = INFINITE;
		if (milliseconds >= 0) {
			ULONGLONG now = GetTickCount64();
			if (now >= deadline) return 0;
			timeout = (DWORD)(deadline - now);
		}
		if (count == 0) {
			/* Nothing that can become ready: only the time can run out. */
			if (milliseconds < 0) hl_error("A process wait has nothing to wait for");
			Sleep(timeout);
			return 0;
		}
		hl_blocking(true);
		DWORD result = WaitForMultipleObjects(count, handles, FALSE, timeout);
		hl_blocking(false);
		if (result == WAIT_FAILED) { hx_child_fail(GetLastError()); return -1; }
		if (result == WAIT_TIMEOUT) return 0;
		ready = hx_child_platform_ready(p, wanted);
	}
	return ready;
}

bool hx_child_platform_exit_status(hx_child_process *p, int32_t *kind, int32_t *value) {
	if (!hx_child_reap(p, 0)) return false;
	*kind = p->exit_kind;
	*value = p->exit_value;
	return true;
}

int hx_child_platform_pid(hx_child_process *p) {
	return (int)p->pid;
}

void hx_child_platform_signal(hx_child_process *p, bool force) {
	(void)force;
	if (hx_child_reap(p, 0)) return;
	BOOL stopped = p->job != NULL ? TerminateJobObject(p->job, 1) : TerminateProcess(p->process, 1);
	/* A child that exited meanwhile refuses with ERROR_ACCESS_DENIED. */
	if (!stopped && GetLastError() != ERROR_ACCESS_DENIED) hl_error("Could not end process: %d", (int)GetLastError());
}

vstring *hx_child_platform_error_message(void) {
	wchar_t *message = NULL;
	DWORD length = FormatMessageW(FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
		NULL, (DWORD)hx_child_code, 0, (wchar_t *)&message, 0, NULL);
	if (length == 0) return hx_string_from_utf8("unknown Windows error");
	while (length > 0 && (message[length - 1] == L'\r' || message[length - 1] == L'\n' || message[length - 1] == L'.'))
		length--;
	message[length] = 0;
	vstring *result = hx_string_of_ustr((const uchar *)message);
	LocalFree(message);
	return result;
}
