/*
 * Copyright (C)2005-2016 Haxe Foundation
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 * FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
 * DEALINGS IN THE SOFTWARE.
 */
#include "runtime.h"

/* Debugging another process, for the debug adapter (runtime.ProcessDebug, src/editor/debug): attaching, waiting for its stops,
   and its memory and registers, on x64 and ARM64 Linux (ptrace), x64 Windows and macOS. It descends from HashLink's src/std/debug.c, by way of
   hashlink-debugger's native module; the VM's own copy of that file traces one thread only on Linux. Addresses and register
   values are 64-bit integers here, as they are another process's. Everything must be called from the thread that attached. */

#if defined(HL_LINUX) && (defined(__i386__) || defined(__x86_64__) || defined(__aarch64__))
#	include <sys/ptrace.h>
#	include <sys/wait.h>
#	include <sys/user.h>
#	include <signal.h>
#	include <errno.h>
#	include <unistd.h> // pread, pwrite
#	include <time.h>
#	include <dirent.h>
#	include <stdlib.h>
#	include <string.h>
#	include <sys/syscall.h>
#	include <fcntl.h>
#	include <stdio.h>
#	define USE_PTRACE
#	if defined(__aarch64__)
#		include <elf.h> // NT_PRSTATUS, NT_PRFPREG
#		include <sys/uio.h>
#		include <stdint.h>
#		define ARM64_PTRACE
#	endif
#endif

#if defined(HL_MAC) && defined(__x86_64__)
#	include <mdbg/mdbg.h>
#   define MAC_DEBUG
#endif

#if defined(HL_WIN)
static HANDLE last_process = NULL, last_thread = NULL;
static int last_pid = -1;
static int last_tid = -1;
static HANDLE OpenPID( int pid ) {
	if( pid == last_pid )
		return last_process;
	CloseHandle(last_process);
	last_pid = pid;
	last_process = OpenProcess(PROCESS_ALL_ACCESS, FALSE, pid);
	return last_process;
}
static HANDLE OpenTID( int tid ) {
	if( tid == last_tid )
		return last_thread;
	CloseHandle(last_thread);
	last_tid = tid;
	last_thread = OpenThread(THREAD_ALL_ACCESS, FALSE, tid);
	return last_thread;
}
static void CleanHandles() {
	last_pid = -1;
	last_tid = -1;
	CloseHandle(last_process);
	CloseHandle(last_thread);
	last_process = NULL;
	last_thread = NULL;
}
#endif

#ifdef USE_PTRACE
// The process being debugged, every thread of it traced. A stop of one thread stops the others before it is reported
// (as a debug event stops a whole process on Windows), so the debugger can read any thread's registers and stack, and
// resuming lets them all go on. Threads it starts are traced from their first instruction (PTRACE_O_TRACECLONE).
//
// Its memory is read and written through /proc/<pid>/mem, which a tracer may use (code pages included) whichever of its
// threads is stopped. `child` says whether this process is its parent, which decides who collects its exit status.
typedef struct {
	int tid;
	bool stopped;        // in a ptrace stop collected here
	bool stop_requested; // a SIGSTOP sent to stop it with the others, or of its attach or start, is yet to arrive
	int event;           // what __debug_wait is yet to report of its stop, or -1
	int signal;          // a signal for the program, delivered when the thread goes on, or 0
#	ifdef ARM64_PTRACE
	// x86's trap flag and debug registers, as the debugger writes them (editor.debug.Api.Register)
	bool step;               // goes on for one instruction
	uint64_t watch_address[4];
	uint64_t dr6, dr7;
#	endif
} traced_thread;

static struct {
	int pid;
	int mem;
	bool child;
	bool dead;           // killed while its threads were stopped, whose exits are yet to be collected
	bool interrupt;      // a stop the debugger asked for is yet to be reported
	struct timespec resumed; // when the debugger last let threads go on
	traced_thread **threads; // each allocated alone, so that a thread's record stays where it is as threads come and go
	int count;
	int capacity;
} tracee = { -1, -1, false, false, false, { 0, 0 }, NULL, 0, 0 };

static void forget_tracee() {
	if( tracee.mem >= 0 ) close(tracee.mem);
	for( int i = 0; i < tracee.count; i++ ) free(tracee.threads[i]);
	free(tracee.threads);
	tracee.pid = -1;
	tracee.mem = -1;
	tracee.child = false;
	tracee.dead = false;
	tracee.interrupt = false;
	tracee.threads = NULL;
	tracee.count = tracee.capacity = 0;
}

static traced_thread *find_thread( int tid ) {
	for( int i = 0; i < tracee.count; i++ )
		if( tracee.threads[i]->tid == tid ) return tracee.threads[i];
	return NULL;
}

// A thread just traced: stopped by the SIGSTOP of its attach or start, yet to arrive.
static void add_thread( int tid ) {
	if( tracee.count == tracee.capacity ) {
		tracee.capacity = tracee.capacity == 0 ? 8 : tracee.capacity * 2;
		tracee.threads = (traced_thread**)realloc(tracee.threads, tracee.capacity * sizeof(traced_thread*));
	}
	traced_thread *t = (traced_thread*)calloc(1, sizeof(traced_thread));
	tracee.threads[tracee.count++] = t;
	t->tid = tid;
	t->stopped = false;
	t->stop_requested = true;
	t->event = -1;
	t->signal = 0;
}

// Forgets the thread at `index`, whose place the last thread takes.
static void remove_thread( int index ) {
	free(tracee.threads[index]);
	tracee.threads[index] = tracee.threads[--tracee.count];
}

// The parent of `pid`, from its /proc stat (a zombie keeps one): "pid (comm) state ppid ...".
static int parent_of( int pid ) {
	char path[64], buf[512];
	snprintf(path, sizeof(path), "/proc/%d/stat", pid);
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if( fd < 0 ) return -1;
	ssize_t n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if( n <= 0 ) return -1;
	buf[n] = 0;
	char *end = strrchr(buf, ')');
	int ppid = -1;
	if( end == NULL || sscanf(end + 1, " %*c %d", &ppid) != 1 ) return -1;
	return ppid;
}

static int process_memory( int pid ) {
	return tracee.pid == pid ? tracee.mem : -1;
}

static long long elapsed_us( struct timespec *since ) {
	struct timespec now;
	clock_gettime(CLOCK_MONOTONIC, &now);
	return (long long)(now.tv_sec - since->tv_sec) * 1000000 + (now.tv_nsec - since->tv_nsec) / 1000;
}

// ptrace reports a stop only through waitpid, which takes no timeout, and SIGCHLD is the process's own (std.process starts
// children), so a stop is looked for again after a sleep. The sleep grows with the time already waited since `since`, up to
// `longest`: a stop that comes soon, as the next breakpoint or a step does, is seen within microseconds of it, and a program
// that runs for long costs a few hundred looks a second.
static void pause_since( struct timespec *since, long long longest ) {
	long long us = elapsed_us(since) / 16;
	if( us < 20 ) us = 20;
	if( us > longest ) us = longest;
	struct timespec pause = { 0, (long)us * 1000 };
	nanosleep(&pause, NULL);
}

// Whether the process has ended: the leader's exit, reported once every other thread is gone, is looked at with WNOWAIT
// and collected only by a tracer that is not the parent, which is what lets the parent hear of it; a parent leaves the
// status to its own wait for its child. (A parent's own waits see the stops too, so the adapter does not wait for its child
// while it traces it: editor.debug.TargetProcess.)
static bool process_ended() {
	siginfo_t info;
	info.si_pid = 0;
	if( waitid(P_PID, tracee.pid, &info, WEXITED | WNOHANG | WNOWAIT) == -1 )
		return errno == ECHILD;
	if( info.si_pid != tracee.pid || (info.si_code != CLD_EXITED && info.si_code != CLD_KILLED && info.si_code != CLD_DUMPED) )
		return false;
	if( !tracee.child ) {
		int status;
		waitpid(tracee.pid, &status, WNOHANG);
	}
	return true;
}

// Collects a stop of `t`: 1 with its waitpid status, 0 when it has none, -1 when the thread is gone. Stops and exits are
// asked for together, as a wait for stops alone fails (ECHILD) on a thread that has exited. A thread's exit is collected;
// the leader's, reported once every other thread is gone, is only looked at and left to process_ended.
static int collect_stop( traced_thread *t, int *status ) {
	bool leader = t->tid == tracee.pid;
	siginfo_t info;
	info.si_pid = 0;
	if( waitid(P_PID, t->tid, &info, WSTOPPED | WEXITED | WNOHANG | __WALL | (leader ? WNOWAIT : 0)) == -1 )
		return errno == EINTR ? 0 : -1;
	if( info.si_pid != t->tid )
		return 0;
	if( info.si_code != CLD_TRAPPED && info.si_code != CLD_STOPPED )
		return leader ? 0 : -1;
	if( leader && waitid(P_PID, t->tid, &info, WSTOPPED | WNOHANG | __WALL) == -1 )
		return errno == EINTR ? 0 : -1;
	// a ptrace stop's si_status is the status waitpid would shift left by 8 (the signal, and an event above it)
	*status = (info.si_status << 8) | 0x7f;
	t->stopped = true;
	return 1;
}

#ifdef ARM64_PTRACE
/*
	ARM64 is made to stop as x86 does, which is what the debugger expects:
	- `brk` leaves the instruction pointer on itself, so it is moved past a breakpoint's (`brk #0`) and the runtime's
	  (`brk #0xf000`, hl_debug_break) when the stop is reported, and left there to hit again when it is not;
	- a watched address stops the thread before the access, which is therefore run with the watch off before the stop is
	  reported;
	- there is no trap flag, and no debug registers a tracer writes one by one: both are kept per thread and applied here
	  (PTRACE_SINGLESTEP, NT_ARM_HW_WATCH).
	The kernel keeps the instruction cache in step with what a tracer writes (PTRACE_POKEDATA, /proc/<pid>/mem).
*/
#ifndef NT_ARM_HW_WATCH
#	define NT_ARM_HW_WATCH 0x403
#endif
#ifndef TRAP_BRKPT
#	define TRAP_BRKPT 1
#endif
#ifndef TRAP_HWBKPT
#	define TRAP_HWBKPT 4
#endif

#define ARM64_CONDITIONS 200 // the register number of pstate (editor.debug.Api.Register)
#define ARM64_WATCHES 4

// The kernel's layouts (asm/ptrace.h), which C libraries name differently.
typedef struct { uint64_t x[31]; uint64_t sp, pc, pstate; } arm64_registers;
typedef struct { uint64_t v[32][2]; uint32_t fpsr, fpcr, pad[2]; } arm64_float_registers;
typedef struct {
	uint32_t info, pad; // the low byte of info is how many watch registers the processor has
	struct { uint64_t address; uint32_t control, pad; } registers[16];
} arm64_watch_registers;

static bool regset( int tid, int type, void *data, size_t size, bool write ) {
	struct iovec io = { data, size };
	return ptrace(write ? PTRACE_SETREGSET : PTRACE_GETREGSET, tid, (void*)(uintptr_t)type, &io) >= 0;
}

// Writes the watches `t` asks for in x86's terms (DR7: two enable bits a slot from bit 0, then from bit 16 four bits of kind
// and length a slot) to the thread, or none when `enabled` is false. False when one cannot be watched.
static bool apply_watches( traced_thread *t, bool enabled ) {
	arm64_watch_registers state;
	if( !regset(t->tid, NT_ARM_HW_WATCH, &state, sizeof(state), false) ) return false;
	int count = state.info & 0xFF;
	if( count > ARM64_WATCHES ) count = ARM64_WATCHES;
	bool ok = true;
	memset(state.registers, 0, sizeof(state.registers));
	for( int i = 0; i < ARM64_WATCHES; i++ ) {
		if( !enabled || (t->dr7 & (3u << (i * 2))) == 0 || t->watch_address[i] == 0 ) continue;
		static const int lengths[4] = { 1, 2, 8, 4 };
		int length = lengths[(t->dr7 >> (18 + i * 4)) & 3];
		int offset = (int)(t->watch_address[i] & 7);
		if( i >= count || offset + length > 8 ) { ok = false; continue; }
		// enabled, for user code, on stores (and loads when DR7 asks for both), of these bytes of the aligned 8
		int access = ((t->dr7 >> (16 + i * 4)) & 3) == 3 ? 3 : 2;
		state.registers[i].address = t->watch_address[i] - offset;
		state.registers[i].control = (uint32_t)(1 | (2 << 1) | (access << 3) | (((1 << length) - 1) << (5 + offset)));
	}
	size_t size = (size_t)((char*)&state.registers[count] - (char*)&state);
	return regset(t->tid, NT_ARM_HW_WATCH, &state, size, true) && ok;
}

// The slot of `t` whose watch an access at `address` trips, or -1: the processor may report any byte of an access that
// overlaps the watched ones.
static int watch_slot( traced_thread *t, uint64_t address ) {
	int found = -1;
	uint64_t closest = 64;
	for( int i = 0; i < ARM64_WATCHES; i++ ) {
		if( (t->dr7 & (3u << (i * 2))) == 0 || t->watch_address[i] == 0 ) continue;
		static const int lengths[4] = { 1, 2, 8, 4 };
		uint64_t start = t->watch_address[i], end = start + lengths[(t->dr7 >> (18 + i * 4)) & 3] - 1;
		uint64_t distance = address < start ? start - address : address > end ? address - end : 0;
		if( distance < closest ) { closest = distance; found = i; }
	}
	return found;
}

// Runs the access `t` stopped before, with its watches off. False when the thread did not get past it.
static bool step_over_watch( traced_thread *t ) {
	apply_watches(t, false);
	bool stepped = false;
	while( ptrace(PTRACE_SINGLESTEP, t->tid, 0, 0) >= 0 ) {
		int status;
		pid_t r;
		do r = waitpid(t->tid, &status, __WALL); while( r < 0 && errno == EINTR );
		if( r != t->tid || !WIFSTOPPED(status) ) break;
		// the stop asked for with the others' arrives before the instruction runs
		if( WSTOPSIG(status) == SIGSTOP && t->stop_requested ) { t->stop_requested = false; continue; }
		if( WSTOPSIG(status) == SIGTRAP ) stepped = true;
		else t->signal = WSTOPSIG(status);
		break;
	}
	apply_watches(t, true);
	return stepped;
}

// What a SIGTRAP of `t` is when it is a breakpoint instruction or a watched access: what stop_event returns, -2 for any
// other trap.
static int arm64_trap( traced_thread *t, bool discard ) {
	siginfo_t info;
	if( ptrace(PTRACE_GETSIGINFO, t->tid, 0, &info) < 0 ) return -2;
	if( info.si_code == TRAP_BRKPT ) {
		arm64_registers regs;
		uint32_t instruction = 0;
		if( !regset(t->tid, NT_PRSTATUS, &regs, sizeof(regs), false) ) return -2;
		if( pread(tracee.mem, &instruction, sizeof(instruction), (off_t)regs.pc) != sizeof(instruction) ) instruction = 0;
		// brk #0 or brk #0xf000; another (__builtin_trap's) is a fault of the program, as `ud2` is on x86
		bool known = instruction == 0xD4200000u || instruction == 0xD43E0000u;
		// left on a brk, the thread hits it again; one the debugger has since removed runs what it replaced
		if( discard ) return -1;
		if( !known ) { t->signal = SIGTRAP; return 3; }
		regs.pc += 4;
		regset(t->tid, NT_PRSTATUS, &regs, sizeof(regs), true);
		return 1;
	}
	if( info.si_code == TRAP_HWBKPT ) {
		int slot = watch_slot(t, (uint64_t)(uintptr_t)info.si_addr);
		if( slot < 0 ) return -2;
		if( !step_over_watch(t) ) return -1;
		t->dr6 |= (uint64_t)1 << slot;
		// a thread that was stepping has made its step; any other is reported as one, for the debugger to read DR6
		int event = t->step ? 1 : 2;
		if( discard ) { t->event = event; return -1; }
		return event;
	}
	return -2;
}
#else
static void rewind_trap( int tid ) {
	struct user_regs_struct regs;
	if( ptrace(PTRACE_GETREGS, tid, 0, &regs) < 0 ) return;
#	ifdef HL_64
	regs.rip--;
#	else
	regs.eip--;
#	endif
	ptrace(PTRACE_SETREGS, tid, 0, &regs);
}
#endif

// What a stop of `t` is for the debugger: the __debug_wait result to report, or -1 when it is none of its business (its
// own SIGSTOP, a thread starting, a signal for the program), recorded so that `t` goes on correctly. `discard` is for a
// thread stopped while another's stop is reported: a breakpoint it ran into is rewound to run into it again, and a fault
// is left to happen again, rather than kept to report later.
static int stop_event( traced_thread *t, int status, bool discard ) {
	int sig = WSTOPSIG(status);
	if( (status >> 16) == PTRACE_EVENT_CLONE ) {
		unsigned long started = 0;
		if( ptrace(PTRACE_GETEVENTMSG, t->tid, 0, &started) >= 0 && find_thread((int)started) == NULL )
			add_thread((int)started);
		return -1;
	}
	if( sig == SIGSTOP && t->stop_requested ) {
		t->stop_requested = false;
		return -1;
	}
#	ifdef ARM64_PTRACE
	if( sig == SIGTRAP ) {
		int event = arm64_trap(t, discard);
		if( event != -2 ) return event;
	}
#	endif
	if( sig == SIGTRAP || sig == SIGSTOP ) {
		if( discard ) {
#			ifndef ARM64_PTRACE
			siginfo_t info;
			if( sig == SIGTRAP && ptrace(PTRACE_GETSIGINFO, t->tid, 0, &info) >= 0 && info.si_code == SI_KERNEL ) {
				rewind_trap(t->tid);
				return -1;
			}
#			endif
			t->event = 1;
			return -1;
		}
		return 1;
	}
	if( sig == SIGSEGV ) {
		if( discard ) return -1;
		t->signal = sig;
		return 3;
	}
	t->signal = sig;
	return -1;
}

// Stops every thread but `except`, collecting their stops; a thread started meanwhile is stopped too.
static void stop_others( traced_thread *except ) {
	int except_tid = except == NULL ? -1 : except->tid;
	for( int i = 0; i < tracee.count; i++ ) {
		traced_thread *t = tracee.threads[i];
		if( t->tid != except_tid && !t->stopped && !t->stop_requested ) {
			syscall(SYS_tgkill, tracee.pid, t->tid, SIGSTOP);
			t->stop_requested = true;
		}
	}
	struct timespec since;
	clock_gettime(CLOCK_MONOTONIC, &since);
	bool running = true;
	while( running ) {
		running = false;
		for( int i = 0; i < tracee.count; i++ ) {
			traced_thread *t = tracee.threads[i];
			if( t->tid == except_tid || t->stopped ) continue;
			int status, r = collect_stop(t, &status);
			if( r < 0 ) {
				remove_thread(i);
				i--;
				continue;
			}
			if( r > 0 ) {
				stop_event(t, status, true);
				// a thread it started is yet to stop
				running = true;
				continue;
			}
			if( t->tid == tracee.pid && process_ended() ) return;
			running = true;
		}
		if( running ) pause_since(&since, 1000);
	}
}

static bool resume_thread( traced_thread *t ) {
	int sig = t->signal;
	t->signal = 0;
	t->stopped = false;
#	ifdef ARM64_PTRACE
	if( t->step ) return ptrace(PTRACE_SINGLESTEP, t->tid, 0, (void*)(int_val)sig) >= 0;
#	endif
	return ptrace(PTRACE_CONT, t->tid, 0, (void*)(int_val)sig) >= 0;
}

// Traces every thread of `pid` and stops them all; the leader's attach stop is the first event reported. The listing is
// read again until it names no thread not yet traced, as a thread may start one before it is traced itself.
static bool tracee_attach( int pid ) {
	forget_tracee(); // a process ended without a stop, whose pid may now be this one's
	tracee.pid = pid;
	tracee.child = parent_of(pid) == getpid();
	char path[64];
	snprintf(path, sizeof(path), "/proc/%d/task", pid);
	bool more = true;
	while( more ) {
		more = false;
		DIR *tasks = opendir(path);
		if( tasks == NULL ) break;
		struct dirent *entry;
		while( (entry = readdir(tasks)) != NULL ) {
			int tid = atoi(entry->d_name);
			if( tid <= 0 || find_thread(tid) != NULL ) continue;
			if( ptrace(PTRACE_ATTACH, tid, 0, 0) < 0 ) continue; // a thread that has ended
			add_thread(tid);
			more = true;
		}
		closedir(tasks);
		stop_others(NULL);
		for( int i = 0; i < tracee.count; i++ )
			// A program this process started ends with it, as on Windows, rather than running on with traps in its code.
			ptrace(PTRACE_SETOPTIONS, tracee.threads[i]->tid, 0,
				(void*)(int_val)(PTRACE_O_TRACECLONE | (tracee.child ? PTRACE_O_EXITKILL : 0)));
	}
	traced_thread *leader = find_thread(pid);
	if( leader == NULL ) {
		for( int i = 0; i < tracee.count; i++ ) ptrace(PTRACE_DETACH, tracee.threads[i]->tid, 0, 0);
		forget_tracee();
		return false;
	}
	leader->event = 1;
	snprintf(path, sizeof(path), "/proc/%d/mem", pid);
	tracee.mem = open(path, O_RDWR | O_CLOEXEC);
	return true;
}

static bool tracee_detach( int pid ) {
	if( tracee.pid != pid ) return false;
	stop_others(NULL);
	bool ok = true;
	for( int i = 0; i < tracee.count; i++ ) {
		traced_thread *t = tracee.threads[i];
		if( ptrace(PTRACE_DETACH, t->tid, 0, (void*)(int_val)t->signal) < 0 ) ok = false;
	}
	forget_tracee();
	return ok;
}

// One look at the process: what __debug_wait returns, -1 when nothing happened.
static int tracee_poll( int pid, int *thread ) {
	*thread = pid;
	if( tracee.pid != pid ) return 0;
	for( int i = 0; i < tracee.count; i++ ) {
		traced_thread *t = tracee.threads[i];
		if( t->event >= 0 ) {
			int event = t->event;
			t->event = -1;
			*thread = t->tid;
			return event;
		}
	}
	if( process_ended() ) return 0;
	if( tracee.interrupt && tracee.count > 0 ) {
		// what the threads ran into meanwhile is reported first
		stop_others(NULL);
		for( int i = 0; i < tracee.count; i++ )
			if( tracee.threads[i]->event >= 0 ) return tracee_poll(pid, thread);
		tracee.interrupt = false;
		traced_thread *t = find_thread(pid);
		*thread = t != NULL ? t->tid : tracee.threads[0]->tid;
		return 6;
	}
	for( int i = 0; i < tracee.count; i++ ) {
		traced_thread *t = tracee.threads[i];
		if( t->stopped ) continue;
		int status, r = collect_stop(t, &status);
		if( r < 0 ) {
			remove_thread(i);
			i--;
			continue;
		}
		if( r == 0 ) continue;
		int event = stop_event(t, status, false);
		if( event < 0 ) {
			resume_thread(t);
			continue;
		}
		int tid = t->tid;
		stop_others(t);
		*thread = tid;
		return event;
	}
	return -1;
}

// Whether the process has not ended. One killed while its threads are stopped is heard of only here, as nothing waits for a
// stopped process: its threads are then taken for running, for the next waits to collect their exits.
static bool tracee_alive( int pid ) {
	if( tracee.pid != pid ) return false;
	char path[64], buf[512];
	snprintf(path, sizeof(path), "/proc/%d/stat", pid);
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if( fd >= 0 ) {
		ssize_t n = read(fd, buf, sizeof(buf) - 1);
		close(fd);
		if( n > 0 ) {
			buf[n] = 0;
			char *end = strrchr(buf, ')');
			if( end != NULL && end[1] == ' ' && end[2] != 'Z' && end[2] != 'X' ) return true;
		}
	}
	tracee.dead = true;
	for( int i = 0; i < tracee.count; i++ ) {
		tracee.threads[i]->stopped = false;
		tracee.threads[i]->event = -1;
	}
	return false;
}

// Stops the running process for the debugger, which the next wait reports (6). Its threads are stopped by that wait rather
// than by a signal sent to the process: a breakpoint hit in the meantime would be reported first, and the signal later, as
// a stop nobody asked for. Nothing goes on until the stop is reported, so the debugger can put a thread that had just run
// into a breakpoint back before it, to hit it again.
static bool tracee_interrupt( int pid ) {
	if( tracee.pid != pid || tracee.count == 0 ) return false;
	tracee.interrupt = true;
	return true;
}

// Lets only `tid` go on, the other threads held, unless one has a stop to report first.
static bool tracee_resume_alone( int pid, int tid ) {
	if( tracee.pid != pid ) return false;
	if( tracee.dead || tracee.interrupt ) return true;
	for( int i = 0; i < tracee.count; i++ )
		if( tracee.threads[i]->event >= 0 ) return true;
	traced_thread *t = find_thread(tid);
	clock_gettime(CLOCK_MONOTONIC, &tracee.resumed);
	return t != NULL && t->stopped && resume_thread(t);
}

// Lets every thread go on, unless one has a stop to report first, which the next wait reports with the threads still
// stopped.
static bool tracee_resume( int pid ) {
	if( tracee.pid != pid ) return false;
	if( tracee.dead || tracee.interrupt ) return true;
	for( int i = 0; i < tracee.count; i++ )
		if( tracee.threads[i]->event >= 0 ) return true;
	bool ok = true;
	clock_gettime(CLOCK_MONOTONIC, &tracee.resumed);
	for( int i = 0; i < tracee.count; i++ ) {
		traced_thread *t = tracee.threads[i];
		if( t->stopped && !resume_thread(t) && t->tid == pid ) ok = false;
	}
	return ok;
}
#endif

// Whether this machine, whose processes it debugs, is a 64-bit ARM.
HL_PRIM bool HL_NAME(__debug_is_arm64)() {
#	if defined(__aarch64__) || defined(_M_ARM64)
	return true;
#	else
	return false;
#	endif
}

HL_PRIM bool HL_NAME(__debug_start)( int pid ) {
#	if defined(HL_WIN)
	last_pid = -1;
	return (bool)DebugActiveProcess(pid);
#	elif defined(MAC_DEBUG)
	return mdbg_session_attach(pid);
#	elif defined(USE_PTRACE)
	return tracee_attach(pid);
#	else
	return false;
#	endif
}


HL_PRIM bool HL_NAME(__debug_stop)( int pid ) {
#	if defined(HL_WIN)
	BOOL b = DebugActiveProcessStop(pid);
	CleanHandles();
	return (bool)b;
#	elif defined(MAC_DEBUG)
	return mdbg_session_detach(pid);
#	elif defined(USE_PTRACE)
	return tracee_detach(pid);
#	else
	return false;
#	endif
}

HL_PRIM bool HL_NAME(__debug_alive)( int pid ) {
#	if defined(HL_WIN)
	DWORD code = 0;
	return GetExitCodeProcess(OpenPID(pid), &code) && code == STILL_ACTIVE;
#	elif defined(MAC_DEBUG)
	return kill(pid,0) == 0;
#	elif defined(USE_PTRACE)
	return tracee_alive(pid);
#	else
	return false;
#	endif
}

HL_PRIM bool HL_NAME(__debug_breakpoint)( int pid ) {
#	if defined(HL_WIN)
	return (bool)DebugBreakProcess(OpenPID(pid));
#	elif defined(MAC_DEBUG)
	return mdbg_session_pause(pid);
#	elif defined(USE_PTRACE)
	return tracee_interrupt(pid);
#	else
	return false;
#	endif
}

HL_PRIM bool HL_NAME(__debug_read)( int pid, int64 address, vbyte *buffer, int size ) {
	vbyte *addr = (vbyte*)(int_val)address;
#	if defined(HL_WIN)
	return (bool)ReadProcessMemory(OpenPID(pid),addr,buffer,size,NULL);
#	elif defined(MAC_DEBUG)
	return mdbg_read_memory(pid, addr, buffer, size);
#	elif defined(USE_PTRACE)
	int fd = process_memory(pid);
	while( fd >= 0 && size > 0 ) {
		ssize_t n = pread(fd, buffer, size, (off_t)(int_val)addr);
		if( n <= 0 ) return false;
		addr += n;
		buffer += n;
		size -= (int)n;
	}
	return fd >= 0;
#	else
	return false;
#	endif
}

HL_PRIM bool HL_NAME(__debug_write)( int pid, int64 address, vbyte *buffer, int size ) {
	vbyte *addr = (vbyte*)(int_val)address;
#	if defined(HL_WIN)
	return (bool)WriteProcessMemory(OpenPID(pid),addr,buffer,size,NULL);
#	elif defined(MAC_DEBUG)
	return mdbg_write_memory(pid, addr, buffer, size);
#	elif defined(USE_PTRACE)
	int fd = process_memory(pid);
	while( fd >= 0 && size > 0 ) {
		ssize_t n = pwrite(fd, buffer, size, (off_t)(int_val)addr);
		if( n <= 0 ) return false;
		addr += n;
		buffer += n;
		size -= (int)n;
	}
	return fd >= 0;
#	else
	return false;
#	endif
}

HL_PRIM bool HL_NAME(__debug_flush)( int pid, int64 address, int size ) {
#	if defined(HL_WIN)
	return (bool)FlushInstructionCache(OpenPID(pid),(void*)(int_val)address,size);
#	elif defined(MAC_DEBUG)
	return true;
#	elif defined(USE_PTRACE)
	return true;
#	else
	return false;
#	endif
}

#ifdef MAC_DEBUG
static int get_reg( int r ) {
	switch( r ) {
		case 0: return REG_RSP;
		case 1: return REG_RBP;
		case 2: return REG_RIP;
		case 3: return REG_RFLAGS;
		case 4: return REG_DR0;
		case 5: return REG_DR1;
		case 6: return REG_DR2;
		case 7: return REG_DR3;
		case 8: return REG_DR6;
		case 9: return REG_DR7;
		case 10: return REG_RAX;
	}
	return -1;
}
#endif

#ifdef ARM64_PTRACE
// The registers the debugger numbers (editor.debug.Api.Register): 0 the stack pointer, 1 the frame pointer (x29), 2 the
// instruction pointer, 3 the flags, of which only bit 8, the single step, is kept; 4 to 7 the watched addresses, 8 and 9
// DR6 and DR7; from 10, x0 to x30 and sp at the even numbers and the low halves of d0 to d31 at the odd ones.
static bool arm64_register( int tid, int r, uint64_t *value, bool write ) {
	traced_thread *t = find_thread(tid);
	if( t == NULL || r < 0 ) return false;
	if( r >= 4 && r <= 9 ) {
		uint64_t *slot = r == 8 ? &t->dr6 : r == 9 ? &t->dr7 : &t->watch_address[r - 4];
		if( !write ) { *value = *slot; return true; }
		*slot = *value;
		return r == 8 || apply_watches(t, true);
	}
	if( r >= 11 && (r & 1) != 0 && r != ARM64_CONDITIONS ) {
		int index = (r - 11) >> 1;
		arm64_float_registers floats;
		if( index >= 32 || !regset(tid, NT_PRFPREG, &floats, sizeof(floats), false) ) return false;
		if( !write ) { *value = floats.v[index][0]; return true; }
		floats.v[index][0] = *value;
		return regset(tid, NT_PRFPREG, &floats, sizeof(floats), true);
	}
	arm64_registers regs;
	if( !regset(tid, NT_PRSTATUS, &regs, sizeof(regs), false) ) return false;
	if( r == 3 ) {
		if( write ) t->step = (*value & 0x100) != 0;
		else *value = (regs.pstate & ~(uint64_t)0x100) | (t->step ? 0x100 : 0);
		return true;
	}
	uint64_t *slot;
	if( r == 0 ) slot = &regs.sp;
	else if( r == 1 ) slot = &regs.x[29];
	else if( r == 2 ) slot = &regs.pc;
	else if( r == ARM64_CONDITIONS ) slot = &regs.pstate;
	else if( r >= 10 && (r & 1) == 0 && (r - 10) >> 1 < 31 ) slot = &regs.x[(r - 10) >> 1];
	else if( r == 10 + 31 * 2 ) slot = &regs.sp;
	else return false;
	if( !write ) { *value = *slot; return true; }
	*slot = *value;
	return regset(tid, NT_PRSTATUS, &regs, sizeof(regs), true);
}
#elif defined(USE_PTRACE)
#	ifdef HL_64
// The odd register numbers from 11 are the low halves of XMM0 to XMM15 (editor.debug.Api.Register.makeFpu), which hold a
// Float, or in their low 32 bits a Float32. ptrace reaches them only as part of the whole FP state.
static bool xmm_register( int tid, int r, uint64_t *value, bool write ) {
	int index = (r - 11) >> 1;
	struct user_fpregs_struct fp;
	if( index >= 16 || ptrace(PTRACE_GETFPREGS, tid, 0, &fp) < 0 ) return false;
	// `xmm_space` has 4 words of 32 bits for each register, the low ones first
	unsigned int *low = &fp.xmm_space[index * 4];
	if( !write ) { memcpy(value, low, sizeof(*value)); return true; }
	memcpy(low, value, sizeof(*value));
	return ptrace(PTRACE_SETFPREGS, tid, 0, &fp) >= 0;
}
#	endif

// Where general or debug register `r` is in the tracee, as an offset into its `struct user`. Whether there is such a
// register is returned apart, since r15 starts `user_regs_struct` at offset 0.
static bool get_reg( int r, void **location ) {
		struct user_regs_struct *regs = NULL;
		struct user *user = NULL;
		switch( r ) {
#		ifdef HL_64
		case 0: *location = &regs->rsp; return true;
		case 1: *location = &regs->rbp; return true;
		case 2: *location = &regs->rip; return true;
		case 10: *location = &regs->rax; return true;
		case 12: *location = &regs->rcx; return true;
		case 14: *location = &regs->rdx; return true;
		case 16: *location = &regs->rbx; return true;
		case 18: *location = &regs->rsp; return true;
		case 20: *location = &regs->rbp; return true;
		case 22: *location = &regs->rsi; return true;
		case 24: *location = &regs->rdi; return true;
		case 26: *location = &regs->r8; return true;
		case 28: *location = &regs->r9; return true;
		case 30: *location = &regs->r10; return true;
		case 32: *location = &regs->r11; return true;
		case 34: *location = &regs->r12; return true;
		case 36: *location = &regs->r13; return true;
		case 38: *location = &regs->r14; return true;
		case 40: *location = &regs->r15; return true;
#		else
		case 0: *location = &regs->esp; return true;
		case 1: *location = &regs->ebp; return true;
		case 2: *location = &regs->eip; return true;
		case 10: *location = &regs->eax; return true;
		case 12: *location = &regs->ecx; return true;
		case 14: *location = &regs->edx; return true;
		case 16: *location = &regs->ebx; return true;
		case 18: *location = &regs->esp; return true;
		case 20: *location = &regs->ebp; return true;
		case 22: *location = &regs->esi; return true;
		case 24: *location = &regs->edi; return true;
#		endif
		case 3: *location = &regs->eflags; return true;
		case 4: *location = &user->u_debugreg[0]; return true;
		case 5: *location = &user->u_debugreg[1]; return true;
		case 6: *location = &user->u_debugreg[2]; return true;
		case 7: *location = &user->u_debugreg[3]; return true;
		case 8: *location = &user->u_debugreg[6]; return true;
		case 9: *location = &user->u_debugreg[7]; return true;
		default: return false;
		}
}
#endif

static int wait_stop( int pid, int *thread, int timeout ) {
#	if defined(HL_WIN)
	DEBUG_EVENT e;
	if( !WaitForDebugEvent(&e,timeout) )
		return -1;
	*thread = e.dwThreadId;
	switch( e.dwDebugEventCode ) {
	case EXCEPTION_DEBUG_EVENT:
		switch( e.u.Exception.ExceptionRecord.ExceptionCode ) {
		case EXCEPTION_BREAKPOINT:
		case 0x4000001F: // STATUS_WX86_BREAKPOINT
			return 1;
		case EXCEPTION_SINGLE_STEP:
		case 0x4000001E: // STATUS_WX86_SINGLE_STEP
			return 2;
		case 0x406D1388: // MS_VC_EXCEPTION (see SetThreadName)
			ContinueDebugEvent(e.dwProcessId, e.dwThreadId, DBG_CONTINUE);
			break;
		case 0xE06D7363: // C++ EH EXCEPTION
		case 0x6BA: // File Dialog EXCEPTION
			ContinueDebugEvent(e.dwProcessId, e.dwThreadId, DBG_EXCEPTION_NOT_HANDLED);
			break;
		case EXCEPTION_STACK_OVERFLOW:
			return 5;
		default:
			return 3;
		}
		break;
	case EXIT_PROCESS_DEBUG_EVENT:
		return 0;
	default:
		ContinueDebugEvent(e.dwProcessId, e.dwThreadId, DBG_CONTINUE);
		break;
	}
	return 4;
#	elif defined(MAC_DEBUG)
	return mdbg_session_wait(pid, thread, timeout);
#	elif defined(USE_PTRACE)
	struct timespec since;
	clock_gettime(CLOCK_MONOTONIC, &since);
	while( true ) {
		int r = tracee_poll(pid, thread);
		long long left = (long long)timeout * 1000 - elapsed_us(&since);
		if( r != -1 || left <= 0 )
			return r;
		pause_since(&tracee.resumed, left < 4000 ? left : 4000);
	}
#	else
	return 0;
#	endif
}

HL_PRIM bool HL_NAME(__debug_resume)( int pid, int thread ) {
#	if defined(HL_WIN)
	return (bool)ContinueDebugEvent(pid, thread, DBG_CONTINUE);
#	elif defined(MAC_DEBUG)
	return mdbg_session_resume(pid);
#	elif defined(USE_PTRACE)
	return tracee_resume(pid);
#	else
	return false;
#	endif
}

// Resumes only `thread`, the others held: for one instruction past a breakpoint whose original byte is back, which no
// other thread may run through meanwhile. Elsewhere than Linux the other threads are not held yet, and go on too.
HL_PRIM bool HL_NAME(__debug_resume_alone)( int pid, int thread ) {
#	if defined(USE_PTRACE)
	return tracee_resume_alone(pid, thread);
#	else
	return HL_NAME(__debug_resume)(pid, thread);
#	endif
}

#ifdef HL_WIN
static DWORD64 *GetContextReg( CONTEXT *c, int reg ) {
	switch( reg ) {
	case 0: return &c->Rsp;
	case 1: return &c->Rbp;
	case 2: return &c->Rip;
	case 4: return &c->Dr0;
	case 5: return &c->Dr1;
	case 6: return &c->Dr2;
	case 7: return &c->Dr3;
	case 8: return &c->Dr6;
	case 9: return &c->Dr7;
	default:
		if( reg & 1 )
			return &c->FltSave.XmmRegisters[(reg-10)>>1].Low;
		return &c->Rax + ((reg - 10) >> 1);
	}
}
#endif

static void *read_register( int pid, int thread, int reg, bool is64 ) {
#	if defined(HL_WIN)
#	ifndef HL_64
	return NULL;
#	else
	if( !is64 ) return NULL;
	CONTEXT c;
	c.ContextFlags = CONTEXT_FULL | CONTEXT_DEBUG_REGISTERS;
	if( !GetThreadContext(OpenTID(thread),&c) )
		return NULL;
	if( reg == 3 )
		return (void*)(int_val)c.EFlags;
	return (void*)*GetContextReg(&c,reg);
#endif
#	elif defined(MAC_DEBUG)
	return mdbg_read_register(pid, thread, get_reg(reg), is64);
#	elif defined(ARM64_PTRACE)
	uint64_t value = 0;
	return arm64_register(thread, reg, &value, false) ? (void*)(uintptr_t)value : NULL;
#	elif defined(USE_PTRACE)
#	ifdef HL_64
	if( reg >= 11 && (reg & 1) != 0 ) {
		uint64_t bits = 0;
		return xmm_register(thread, reg, &bits, false) ? (void*)(uintptr_t)bits : NULL;
	}
#	endif
	void *r;
	if( !get_reg(reg, &r) ) return NULL;
	return (void*)ptrace(PTRACE_PEEKUSER,thread,r,0);
#	else
	return NULL;
#	endif
}

static bool write_register( int pid, int thread, int reg, void *value, bool is64 ) {
#	if defined(HL_WIN)
#	ifndef HL_64
	return NULL;
#	else
	CONTEXT c;
	c.ContextFlags = CONTEXT_FULL | CONTEXT_DEBUG_REGISTERS;
	if( !GetThreadContext(OpenTID(thread),&c) )
		return false;
	if( reg == 3 )
		c.EFlags = (int)(int_val)value;
	else
		*GetContextReg(&c,reg) = (DWORD64)value;
	return (bool)SetThreadContext(OpenTID(thread),&c);
#	endif
#	elif defined(MAC_DEBUG)
	return mdbg_write_register(pid, thread, get_reg(reg), value, is64);
#	elif defined(ARM64_PTRACE)
	uint64_t bits = (uint64_t)(uintptr_t)value;
	return arm64_register(thread, reg, &bits, true);
#	elif defined(USE_PTRACE)
#	ifdef HL_64
	if( reg >= 11 && (reg & 1) != 0 ) {
		uint64_t bits = (uint64_t)(uintptr_t)value;
		return xmm_register(thread, reg, &bits, true);
	}
#	endif
	void *r;
	return get_reg(reg, &r) && ptrace(PTRACE_POKEUSER,thread,r,value) >= 0;
#	else
	return false;
#	endif
}

/* The other threads of the adapter (its client's messages, the program's output) go on, and may collect, during a wait. */
HL_PRIM int HL_NAME(__debug_wait)( int pid, vbyte *thread, int timeout ) {
	int tid = 0;
	hl_blocking(true);
	int result = wait_stop(pid, &tid, timeout);
	hl_blocking(false);
	memcpy(thread, &tid, sizeof(tid));
	return result;
}

HL_PRIM int64 HL_NAME(__debug_read_register)( int pid, int thread, int reg, bool is64 ) {
	return (int64)(int_val)read_register(pid, thread, reg, is64);
}

HL_PRIM bool HL_NAME(__debug_write_register)( int pid, int thread, int reg, int64 value, bool is64 ) {
	return write_register(pid, thread, reg, (void*)(int_val)value, is64);
}

DEFINE_PRIM(_BOOL,__debug_is_arm64,_NO_ARG);
DEFINE_PRIM(_BOOL,__debug_start,_I32);
DEFINE_PRIM(_BOOL,__debug_stop,_I32);
DEFINE_PRIM(_BOOL,__debug_alive,_I32);
DEFINE_PRIM(_BOOL,__debug_breakpoint,_I32);
DEFINE_PRIM(_BOOL,__debug_read,_I32 _I64 _BYTES _I32);
DEFINE_PRIM(_BOOL,__debug_write,_I32 _I64 _BYTES _I32);
DEFINE_PRIM(_BOOL,__debug_flush,_I32 _I64 _I32);
DEFINE_PRIM(_I32,__debug_wait,_I32 _BYTES _I32);
DEFINE_PRIM(_BOOL,__debug_resume,_I32 _I32);
DEFINE_PRIM(_BOOL,__debug_resume_alone,_I32 _I32);
DEFINE_PRIM(_I64,__debug_read_register,_I32 _I32 _I32 _BOOL);
DEFINE_PRIM(_BOOL,__debug_write_register,_I32 _I32 _I32 _I64 _BOOL);
