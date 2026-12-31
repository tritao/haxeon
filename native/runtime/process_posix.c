#include "process_platform.h"

/* std.process's child processes on POSIX systems (child_processes.c says what they promise). */
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <pthread.h>
#include <time.h>
#ifdef __ANDROID__
#include <dlfcn.h>
#endif
#if defined(__linux__)
#include <sys/syscall.h>
#endif
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__NetBSD__) || defined(__OpenBSD__)
#include <sys/event.h>
#define HX_CHILD_KQUEUE 1
#endif
extern char **environ;

typedef struct hx_child_process {
	void (*finalize)(void *);
	int stdin_fd, stdout_fd, stderr_fd;
	/* A descriptor readable once the child exits (Linux's pidfd), or -1. */
	int exit_fd;
	int pid;
	int process_group;
	bool owns_process_group;
	/* The exit, once known: a code (kind 0) or, on POSIX, the signal that ended the child (kind 1). */
	int exit_kind, exit_value;
	bool closed, exited, detached;
} hx_child_process;

static int hx_child_kind_of(int error) {
	switch (error) {
	case ENOENT: case ENOTDIR: case ENOEXEC: return HX_CHILD_NOT_FOUND;
	case EACCES: case EPERM: return HX_CHILD_PERMISSION_DENIED;
	case EPIPE: return HX_CHILD_INPUT_CLOSED;
	case ENOTSUP: return HX_CHILD_UNSUPPORTED;
	default: return HX_CHILD_IO;
	}
}

static bool hx_child_fail(int error) {
	return hx_child_refuse(hx_child_kind_of(error), error);
}

static void hx_child_record_status(hx_child_process *p, int status) {
	if (WIFSIGNALED(status)) {
		p->exit_kind = 1;
		p->exit_value = WTERMSIG(status);
	} else {
		p->exit_kind = 0;
		p->exit_value = WEXITSTATUS(status);
	}
	p->exited = true;
}

/* Whether the child has exited, recording how; false while it runs, or after recording a failure to ask. */
static bool hx_child_reap(hx_child_process *p, bool wait) {
	if (p->exited) return true;
	int status;
	pid_t result;
	do { result = waitpid(p->pid, &status, wait ? 0 : WNOHANG); } while (result < 0 && errno == EINTR);
	if (result == 0) return false;
	if (result < 0) return hx_child_fail(errno);
	hx_child_record_status(p, status);
	return true;
}

static void hx_child_fd_close(int *fd) {
	if (*fd >= 0) close(*fd);
	*fd = -1;
}

static void hx_child_cleanup(void *value) {
	hx_child_process *p = value;
	if (p->closed) return;
	/* Explicit ownership: close never leaves a live child or a zombie behind, unless it was started detached. */
	if (!p->detached && !hx_child_reap(p, false)) {
		(void)kill(p->owns_process_group ? -p->process_group : p->pid, SIGKILL);
		(void)hx_child_reap(p, true);
	}
	/* What the child started in its group goes with it. */
	if (!p->detached && p->owns_process_group) (void)kill(-p->process_group, SIGKILL);
	hx_child_fd_close(&p->stdin_fd);
	hx_child_fd_close(&p->stdout_fd);
	hx_child_fd_close(&p->stderr_fd);
	hx_child_fd_close(&p->exit_fd);
	p->closed = true;
}

static bool hx_child_pipe(int fds[2]) {
#ifdef __linux__
	if (pipe2(fds, O_CLOEXEC) != 0) return false;
#else
	if (pipe(fds) != 0) return false;
#endif
	for (int i = 0; i < 2; i++) {
		/* Avoid colliding with stdio even when the parent closed fd 0/1/2. */
		if (fds[i] < 3) {
			int replacement = fcntl(fds[i], F_DUPFD, 3);
			close(fds[i]);
			fds[i] = replacement;
		}
		if (fds[i] < 0 || fcntl(fds[i], F_SETFD, FD_CLOEXEC) < 0) {
			int saved = errno;
			if (fds[0] >= 0) close(fds[0]);
			if (fds[1] >= 0) close(fds[1]);
			fds[0] = fds[1] = -1;
			errno = saved;
			return false;
		}
	}
	return true;
}

/* A descriptor that becomes readable when `pid` exits, or -1 where the kernel has none. */
static int hx_child_exit_descriptor(pid_t pid) {
#if defined(__linux__) && defined(SYS_pidfd_open)
	int fd = (int)syscall(SYS_pidfd_open, pid, 0);
	if (fd >= 0) fcntl(fd, F_SETFD, FD_CLOEXEC);
	return fd < 0 ? -1 : fd;
#else
	(void)pid;
	return -1;
#endif
}

static int64_t hx_child_now_ms(void) {
	struct timespec now;
	clock_gettime(CLOCK_MONOTONIC, &now);
	return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

int hx_child_platform_name_start(void) {
	return 0;
}

bool hx_child_platform_directory_exists(vstring *directory) {
	char *path = hx_utf8_copy(directory);
	struct stat info;
	bool exists = stat(path, &info) == 0 && S_ISDIR(info.st_mode);
	free(path);
	return exists;
}

hx_child_process *hx_child_platform_spawn(vstring *command, varray *arguments, vstring *cwd, varray *keys,
	varray *values, int stdio, int flags) {
	int modes[3] = {stdio & 3, (stdio >> 2) & 3, (stdio >> 4) & 3};
	bool detached = (flags & HX_CHILD_DETACHED) != 0;
	bool group = (flags & HX_CHILD_GROUP) != 0;
	int count = arguments == NULL ? 0 : arguments->size;
	int overrides = keys == NULL ? 0 : keys->size;
	bool replace = (flags & HX_CHILD_REPLACE_ENVIRONMENT) != 0;
	/* Copy all managed values before creating any OS resources. */
	char *program = hx_utf8_copy(command);
	char *directory = cwd == NULL ? NULL : hx_utf8_copy(cwd);
	char **argv = calloc((size_t)count + 2, sizeof(char *));
	/* The environment is read as one: a write meanwhile may move `environ`. */
	int inherited = 0;
	hx_environment_lock_shared();
	if (!replace) while (environ[inherited] != NULL) inherited++;
	char **env = calloc((size_t)inherited + overrides + 1, sizeof(char *));
	if (env != NULL) for (int i = 0; i < inherited; i++) env[i] = strdup(environ[i]);
	hx_environment_unlock_shared();
	if (!argv || !env) {
		for (int i = 0; env != NULL && i < inherited; i++) free(env[i]);
		free(program); free(directory); free(argv); free(env);
		hl_error("Could not allocate process launch configuration");
	}
	argv[0] = program;
	for (int i = 0; i < count; i++) argv[i + 1] = hx_utf8_copy(hl_aptr(arguments, vstring *)[i]);
	int env_count = inherited, error = 0;
	for (int i = 0; i < overrides; i++) {
		char *key = hx_utf8_copy(hl_aptr(keys, vstring *)[i]);
		char *value = hx_utf8_copy(hl_aptr(values, vstring *)[i]);
		size_t length = strlen(key);
		char *entry = malloc(length + strlen(value) + 2);
		if (entry == NULL) error = ENOMEM;
		else {
			sprintf(entry, "%s=%s", key, value);
			int slot = 0;
			while (slot < env_count && !(strncmp(env[slot], key, length) == 0 && env[slot][length] == '=')) slot++;
			if (slot < env_count) free(env[slot]); else env_count++;
			env[slot] = entry;
		}
		free(key); free(value);
	}
	int pipes[3][2] = {{-1,-1},{-1,-1},{-1,-1}};
	posix_spawn_file_actions_t actions;
	posix_spawnattr_t spawn_attributes;
	bool actions_ready = false;
	bool attributes_ready = false;
	pid_t pid = -1;
	for (int i = 0; i < 3 && error == 0; i++)
		if (modes[i] == HX_CHILD_PIPE && !hx_child_pipe(pipes[i])) error = errno;
	/* Only the parent's ends are nonblocking. Child stdio remains ordinary blocking I/O. */
	int parent_ends[3] = {pipes[0][1], pipes[1][0], pipes[2][0]};
	for (int i = 0; i < 3 && error == 0; i++)
		if (parent_ends[i] >= 0 && fcntl(parent_ends[i], F_SETFL, O_NONBLOCK) < 0) error = errno;
	if (error == 0) { error = posix_spawn_file_actions_init(&actions); actions_ready = error == 0; }
	if (error == 0) { error = posix_spawnattr_init(&spawn_attributes); attributes_ready = error == 0; }
	short spawn_flags = 0;
	if (error == 0 && group) {
		error = posix_spawnattr_setpgroup(&spawn_attributes, 0);
		spawn_flags |= POSIX_SPAWN_SETPGROUP;
	}
#ifdef __APPLE__
	/* The child gets its stdio and nothing else: a descriptor the parent opened without O_CLOEXEC (a lock, a socket)
	   must not outlive the parent in it. Linux has no such flag; its descriptors are opened O_CLOEXEC. */
	spawn_flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
	if (error == 0 && spawn_flags != 0) error = posix_spawnattr_setflags(&spawn_attributes, spawn_flags);
	for (int i = 0; i < 3 && error == 0; i++) {
		if (modes[i] == HX_CHILD_PIPE) error = posix_spawn_file_actions_adddup2(&actions, pipes[i][i == 0 ? 0 : 1], i);
		else if (modes[i] == HX_CHILD_DISCARD)
			error = posix_spawn_file_actions_addopen(&actions, i, "/dev/null", i == 0 ? O_RDONLY : O_WRONLY, 0);
#ifdef __APPLE__
		/* An inherited stream is named, or POSIX_SPAWN_CLOEXEC_DEFAULT closes it too. */
		else error = posix_spawn_file_actions_addinherit_np(&actions, i);
#endif
	}
	for (int i = 0; i < 3 && error == 0; i++)
		for (int j = 0; j < 2 && error == 0; j++)
			if (pipes[i][j] >= 0) error = posix_spawn_file_actions_addclose(&actions, pipes[i][j]);
	if (error == 0 && directory != NULL && directory[0] != 0) {
#if defined(__ANDROID__) && __ANDROID_API__ < 34
		/* Android's C library declares it from API 34. A build for an older API looks it up, so a device that has it still
		   starts the child in its directory and an older one reports that a working directory is not supported. */
		typedef int (*addchdir_fn)(posix_spawn_file_actions_t *, const char *);
		addchdir_fn addchdir = (addchdir_fn)dlsym(RTLD_DEFAULT, "posix_spawn_file_actions_addchdir_np");
		error = addchdir ? addchdir(&actions, directory) : ENOTSUP;
#elif defined(__linux__) || defined(__APPLE__)
		error = posix_spawn_file_actions_addchdir_np(&actions, directory);
#else
		error = ENOTSUP;
#endif
	}
	if (error == 0) {
		/* posix_spawnp reads this process's PATH. */
		hx_environment_lock_shared();
		error = posix_spawnp(&pid, program, &actions, &spawn_attributes, argv, env);
		hx_environment_unlock_shared();
	}
	if (attributes_ready) posix_spawnattr_destroy(&spawn_attributes);
	if (actions_ready) posix_spawn_file_actions_destroy(&actions);
	for (int i = 0; i <= count; i++) free(argv[i]);
	for (int i = 0; i < env_count; i++) free(env[i]);
	free(argv); free(env); free(directory);
	if (error != 0) {
		for (int i = 0; i < 3; i++) for (int j = 0; j < 2; j++) if (pipes[i][j] >= 0) close(pipes[i][j]);
		hx_child_fail(error);
		return NULL;
	}
	if (pipes[0][0] >= 0) close(pipes[0][0]);
	if (pipes[1][1] >= 0) close(pipes[1][1]);
	if (pipes[2][1] >= 0) close(pipes[2][1]);
	hx_child_process *p = hl_gc_alloc_finalizer(sizeof(hx_child_process));
	memset(p, 0, sizeof(*p));
	p->finalize = hx_child_cleanup;
	p->stdin_fd = parent_ends[0]; p->stdout_fd = parent_ends[1]; p->stderr_fd = parent_ends[2];
	p->exit_fd = hx_child_exit_descriptor(pid);
	p->pid = pid; p->process_group = group ? pid : getpgrp(); p->owns_process_group = group;
	p->detached = detached;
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
	int *fd = stream == 0 ? &p->stdout_fd : &p->stderr_fd;
	if (*fd < 0) hl_error("The process's output is not piped");
	ssize_t count;
	do { count = read(*fd, bytes->data + offset, (size_t)length); } while (count < 0 && errno == EINTR);
	if (count > 0) return (int)count;
	if (count == 0) return -1;
	if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
	hx_child_fail(errno);
	return -3;
}

int hx_child_platform_write(hx_child_process *p, hx_bytes *bytes, int offset, int length) {
	if (p->stdin_fd < 0) hl_error("The process's input is closed or not piped");
	if (length == 0) return 0;
	/* Suppress SIGPIPE only for this thread/write, preserving the caller's signal policy. */
	sigset_t blocked, previous, pending;
	sigemptyset(&blocked); sigaddset(&blocked, SIGPIPE);
	if (pthread_sigmask(SIG_BLOCK, &blocked, &previous) != 0) hl_error("Could not block SIGPIPE");
	sigpending(&pending);
	bool already_pending = sigismember(&pending, SIGPIPE) == 1;
	ssize_t count;
	do { count = write(p->stdin_fd, bytes->data + offset, (size_t)length); } while (count < 0 && errno == EINTR);
	int saved = errno;
	if (count < 0 && saved == EPIPE && !already_pending) {
		/* sigwait is portable to macOS; EPIPE guarantees this thread generated SIGPIPE. */
		int signal_number;
		sigpending(&pending);
		if (sigismember(&pending, SIGPIPE) == 1) sigwait(&blocked, &signal_number);
	}
	pthread_sigmask(SIG_SETMASK, &previous, NULL);
	if (count >= 0) return (int)count;
	if (saved == EAGAIN || saved == EWOULDBLOCK) return 0;
	hx_child_fail(saved);
	return -1;
}

void hx_child_platform_close_stdin(hx_child_process *p) {
	hx_child_fd_close(&p->stdin_fd);
}

/* What of `wanted` is known ready without waiting (only the exit; the descriptors are polled), or -1 after a failure. */
int hx_child_platform_ready(hx_child_process *p, int wanted) {
	int ready = 0;
	if (wanted & HX_CHILD_EXIT) {
		if (hx_child_reap(p, false)) ready |= HX_CHILD_EXIT;
		else if (hx_child_kind != HX_CHILD_OK) return -1;
	}
	return ready;
}

int hx_child_platform_wait(hx_child_process *p, int wanted, int milliseconds) {
	int ready = 0;
	int64_t deadline = milliseconds < 0 ? 0 : hx_child_now_ms() + milliseconds;
	bool exit_wanted = (wanted & HX_CHILD_EXIT) != 0;
	for (;;) {
		int remaining = -1;
		if (milliseconds >= 0) {
			int64_t left = deadline - hx_child_now_ms();
			if (left <= 0) return 0;
			remaining = left > 0x7fffffff ? 0x7fffffff : (int)left;
		}
#ifdef HX_CHILD_KQUEUE
		int queue = kqueue();
		if (queue < 0) { hx_child_fail(errno); return -1; }
		struct kevent changes[4], events[4];
		int count = 0;
		if ((wanted & HX_CHILD_STDOUT) && p->stdout_fd >= 0)
			EV_SET(&changes[count++], p->stdout_fd, EVFILT_READ, EV_ADD | EV_ONESHOT, 0, 0, (void *)(intptr_t)HX_CHILD_STDOUT);
		if ((wanted & HX_CHILD_STDERR) && p->stderr_fd >= 0)
			EV_SET(&changes[count++], p->stderr_fd, EVFILT_READ, EV_ADD | EV_ONESHOT, 0, 0, (void *)(intptr_t)HX_CHILD_STDERR);
		if ((wanted & HX_CHILD_STDIN) && p->stdin_fd >= 0)
			EV_SET(&changes[count++], p->stdin_fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, (void *)(intptr_t)HX_CHILD_STDIN);
		if (exit_wanted)
			EV_SET(&changes[count++], p->pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, (void *)(intptr_t)HX_CHILD_EXIT);
		if (count == 0) {
			close(queue);
			if (milliseconds < 0) hl_error("A process wait has nothing to wait for");
			usleep((useconds_t)remaining * 1000);
			return 0;
		}
		struct timespec timeout = {remaining / 1000, (long)(remaining % 1000) * 1000000};
		hl_blocking(true);
		int got = kevent(queue, changes, count, events, 4, milliseconds < 0 ? NULL : &timeout);
		hl_blocking(false);
		int saved = errno;
		close(queue);
		if (got < 0) {
			if (saved == EINTR) continue;
			hx_child_fail(saved); return -1;
		}
		for (int i = 0; i < got; i++) {
			int bit = (int)(intptr_t)events[i].udata;
			if (events[i].flags & EV_ERROR) {
				/* A child that is already gone cannot be watched: it has exited, and reaping says how. */
				if (bit == HX_CHILD_EXIT && events[i].data == ESRCH) continue;
				if (events[i].data != 0) { hx_child_fail((int)events[i].data); return -1; }
			}
			if (bit != HX_CHILD_EXIT) ready |= bit;
		}
#else
		struct pollfd fds[4];
		int bits[4], count = 0;
		if ((wanted & HX_CHILD_STDOUT) && p->stdout_fd >= 0) {
			fds[count] = (struct pollfd){p->stdout_fd, POLLIN, 0}; bits[count++] = HX_CHILD_STDOUT;
		}
		if ((wanted & HX_CHILD_STDERR) && p->stderr_fd >= 0) {
			fds[count] = (struct pollfd){p->stderr_fd, POLLIN, 0}; bits[count++] = HX_CHILD_STDERR;
		}
		if ((wanted & HX_CHILD_STDIN) && p->stdin_fd >= 0) {
			fds[count] = (struct pollfd){p->stdin_fd, POLLOUT, 0}; bits[count++] = HX_CHILD_STDIN;
		}
		int slice = remaining;
		if (exit_wanted) {
			if (p->exit_fd >= 0) { fds[count] = (struct pollfd){p->exit_fd, POLLIN, 0}; bits[count++] = HX_CHILD_EXIT; }
			/* Without a descriptor for the exit, look again at short intervals. */
			else slice = remaining < 0 || remaining > 10 ? 10 : remaining;
		}
		if (count == 0 && !exit_wanted && milliseconds < 0) hl_error("A process wait has nothing to wait for");
		hl_blocking(true);
		int got = poll(fds, (nfds_t)count, slice);
		hl_blocking(false);
		if (got < 0) {
			if (errno == EINTR) continue;
			hx_child_fail(errno); return -1;
		}
		for (int i = 0; i < count; i++)
			if (fds[i].revents != 0 && bits[i] != HX_CHILD_EXIT) ready |= bits[i];
#endif
		int known = hx_child_platform_ready(p, wanted);
		if (known < 0) return -1;
		ready |= known;
		if (ready != 0) return ready;
	}
}

bool hx_child_platform_exit_status(hx_child_process *p, int32_t *kind, int32_t *value) {
	if (!hx_child_reap(p, false)) return false;
	*kind = p->exit_kind;
	*value = p->exit_value;
	return true;
}

int hx_child_platform_pid(hx_child_process *p) {
	return (int)p->pid;
}

void hx_child_platform_signal(hx_child_process *p, bool force) {
	if (hx_child_reap(p, false)) return;
	if (kill(p->owns_process_group ? -p->process_group : p->pid, force ? SIGKILL : SIGTERM) < 0 && errno != ESRCH)
		hl_error("Could not signal process: %s", hl_to_utf16(strerror(errno)));
}

vstring *hx_child_platform_error_message(void) {
	if (hx_child_code == 0) return hx_string_from_utf8("the process failed");
	return hx_string_from_utf8(strerror(hx_child_code));
}
