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
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#	define _DARWIN_C_SOURCE 1
#endif
#include "runtime.h"
#include "debug_abi_contract.h"

/* Debugging another process, for the debug adapter (runtime.ProcessDebug, src/editor/debug): attaching, waiting for its stops,
   and its memory and registers, on x64 and ARM64 Linux (ptrace), x64 Windows, and x64 and ARM64 macOS (Mach). It descends from
   HashLink's src/std/debug.c, by way of hashlink-debugger's native module; the VM's own copy of that file traces one thread only
   on Linux. Addresses and register values are 64-bit integers here, as they are another process's. Everything must be called
   from the thread that attached. */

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

#if defined(HL_MAC)
#	include <mach/mach.h>
#	include <mach/mach_vm.h>
#	include <mach/vm_prot.h>
#	include <mach/vm_map.h>
#	include <mach/vm_attributes.h>
#	include <mach/exception_types.h>
#	include <signal.h>
#	include <string.h>
#	include <stdint.h>
#	if defined(__x86_64__)
#		include <mdbg/mdbg.h>
#		define MAC_DEBUG
#	elif defined(__aarch64__)
#		include <mach/arm/thread_status.h>
#		include <mach/arm/exception.h>
#		include <mach/ndr.h>
#		include <sys/ptrace.h>
#		include <sys/wait.h>
#		include <sys/sysctl.h>
#		include <pthread.h>
#		include <errno.h>
#		include <stdlib.h>
#		include <unistd.h>
#		include <time.h>
#		define MAC_ARM64_DEBUG
#	endif
#endif

#if defined(MAC_DEBUG) || defined(MAC_ARM64_DEBUG)
// Reads target task memory without terminating the debugger process on unreadable addresses (e.g. stack probes).
static bool mac_read_memory( mach_port_t task, mach_vm_address_t addr, void *dest, mach_vm_size_t size ) {
	if( size == 0 ) return true;
	mach_vm_size_t nread = 0;
	kern_return_t kr = mach_vm_read_overwrite(task, addr, size, (mach_vm_address_t)(uintptr_t)dest, &nread);
	return kr == KERN_SUCCESS && nread == size;
}

// Writes target task memory while preserving each VM region's original protection: writable heap/data/stack pages
// (and MAP_JIT regions) are written directly without altering permissions, avoiding mdbg's old habit of stripping
// VM_PROT_WRITE from data pages; non-writable code pages are made temporarily writable and restored to their exact
// original protection afterwards.
static bool mac_write_memory( mach_port_t task, mach_vm_address_t addr, const void *src, mach_vm_size_t size ) {
	if( size == 0 ) return true;
	const uint8_t *cur_src = (const uint8_t*)src;
	mach_vm_address_t cur_addr = addr;
	mach_vm_size_t remaining = size;
	mach_vm_size_t page_size = (mach_vm_size_t)vm_page_size;
	while( remaining > 0 ) {
		mach_vm_address_t region_addr = cur_addr;
		mach_vm_size_t region_size = 0;
		vm_region_basic_info_data_64_t info;
		mach_msg_type_number_t info_count = VM_REGION_BASIC_INFO_COUNT_64;
		mach_port_t object_name = MACH_PORT_NULL;
		kern_return_t kr = mach_vm_region(task, &region_addr, &region_size, VM_REGION_BASIC_INFO_64,
			(vm_region_info_t)&info, &info_count, &object_name);
		if( MACH_PORT_VALID(object_name) )
			mach_port_deallocate(mach_task_self(), object_name);
		if( kr != KERN_SUCCESS || cur_addr < region_addr || cur_addr >= region_addr + region_size )
			return false;
		mach_vm_size_t avail = (region_addr + region_size) - cur_addr;
		mach_vm_size_t chunk = remaining < avail ? remaining : avail;
		if( (info.protection & VM_PROT_WRITE) != 0 ) {
			kr = mach_vm_write(task, cur_addr, (vm_offset_t)(uintptr_t)cur_src, (mach_msg_type_number_t)chunk);
			if( kr == KERN_SUCCESS ) {
				cur_addr += chunk;
				cur_src += chunk;
				remaining -= chunk;
				continue;
			}
		}
		mach_vm_address_t prot_start = cur_addr & ~(page_size - 1);
		mach_vm_address_t prot_end = (cur_addr + chunk + page_size - 1) & ~(page_size - 1);
		mach_vm_size_t prot_size = prot_end - prot_start;
		// On Apple Silicon ARM64, W^X forbids VM_PROT_WRITE | VM_PROT_EXECUTE on non-MAP_JIT pages.
		vm_prot_t write_prot = (info.protection & ~VM_PROT_EXECUTE) | VM_PROT_READ | VM_PROT_WRITE;
		if( (info.max_protection & VM_PROT_WRITE) == 0 )
			write_prot |= VM_PROT_COPY;
		kr = mach_vm_protect(task, prot_start, prot_size, FALSE, write_prot);
		if( kr != KERN_SUCCESS && (write_prot & VM_PROT_COPY) == 0 )
			kr = mach_vm_protect(task, prot_start, prot_size, FALSE, write_prot | VM_PROT_COPY);
		if( kr != KERN_SUCCESS )
			return false;
		kern_return_t wkr = mach_vm_write(task, cur_addr, (vm_offset_t)(uintptr_t)cur_src, (mach_msg_type_number_t)chunk);
		mach_vm_protect(task, prot_start, prot_size, FALSE, info.protection);
		if( wkr != KERN_SUCCESS )
			return false;
		cur_addr += chunk;
		cur_src += chunk;
		remaining -= chunk;
	}
	return true;
}
#endif

#ifdef MAC_ARM64_DEBUG
/*
	macOS ARM64 (Apple Silicon) Mach debugger. Reports stops with the same x86-style conventions as Linux ARM64_PTRACE:
	- software `brk #0` (0xD4200000) and `brk #0xf000` (0xD43E0000, hl_debug_break) advance PC past the instruction when
	  reported;
	- hardware watchpoints (`ARM_DEBUG_STATE64` __wvr/__wcr, reported as EXC_BREAKPOINT / EXC_ARM_DA_DEBUG) trap before the
	  access, which is stepped over with watches disabled and other threads suspended before reporting;
	- virtual single-step (bit 8 of EFlags) maps to `ARM_DEBUG_STATE64.__mdscr_el1` bit 0 (SS).
*/
#define MAC_ARM64_CONDITIONS 200
#define MAC_ARM64_WATCHES 4
#define MAC_ARM64_MAX_EXC_PORTS 16
#ifndef EXC_ARM_BREAKPOINT
#	define EXC_ARM_BREAKPOINT 1
#endif
#ifndef EXC_ARM_DA_DEBUG
#	define EXC_ARM_DA_DEBUG 0x102
#endif

#pragma pack(push, 4)
typedef struct {
	mach_msg_header_t Head;
	mach_msg_body_t msgh_body;
	mach_msg_port_descriptor_t thread;
	mach_msg_port_descriptor_t task;
	NDR_record_t NDR;
	exception_type_t exception;
	mach_msg_type_number_t codeCnt;
	int64_t code[2];
} mac_arm64_exc_request_t;

typedef struct {
	mach_msg_header_t Head;
	NDR_record_t NDR;
	kern_return_t RetCode;
} mac_arm64_exc_reply_t;
#pragma pack(pop)

typedef struct {
	int tid;
	bool step;
	bool stepping_over_watch;
	int pending_watch_slot;
	uint64_t watch_address[MAC_ARM64_WATCHES];
	uint64_t dr6, dr7;
} mac_arm64_thread_state;

typedef struct {
	mach_msg_type_number_t count;
	exception_mask_t masks[MAC_ARM64_MAX_EXC_PORTS];
	exception_handler_t ports[MAC_ARM64_MAX_EXC_PORTS];
	exception_behavior_t behaviors[MAC_ARM64_MAX_EXC_PORTS];
	thread_state_flavor_t flavors[MAC_ARM64_MAX_EXC_PORTS];
} mac_arm64_saved_exc_ports;

static struct {
	pid_t pid;
	mach_port_t task;
	mach_port_t exc_port;
	mac_arm64_saved_exc_ports saved_ports;
	pthread_t exc_thread;
	bool exc_thread_started;
	pthread_mutex_t lock;
	pthread_cond_t cond;
	bool stopped;
	bool has_event;
	int event;
	int event_tid;
	bool interrupt_req;
	bool detaching;
	bool dead;
	bool ptrace_attached;
	thread_act_t *held_threads;
	int held_count;
	mac_arm64_thread_state **threads;
	int thread_count;
	int thread_capacity;
} mac_dbg = {
	.pid = -1,
	.task = MACH_PORT_NULL,
	.exc_port = MACH_PORT_NULL,
	.lock = PTHREAD_MUTEX_INITIALIZER,
	.cond = PTHREAD_COND_INITIALIZER
};

static uint64_t mac_arm64_get_fp( const arm_thread_state64_t *s ) {
#if defined(__DARWIN_OPAQUE_ARM_THREAD_STATE64) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
	return (uint64_t)arm_thread_state64_get_fp(*s);
#else
	return s->__fp;
#endif
}
static void mac_arm64_set_fp( arm_thread_state64_t *s, uint64_t v ) {
#if defined(__DARWIN_OPAQUE_ARM_THREAD_STATE64) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
	arm_thread_state64_set_fp(*s, (uintptr_t)v);
#else
	s->__fp = v;
#endif
}
static uint64_t mac_arm64_get_lr( const arm_thread_state64_t *s ) {
#if defined(__DARWIN_OPAQUE_ARM_THREAD_STATE64) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
	return (uint64_t)arm_thread_state64_get_lr(*s);
#else
	return s->__lr;
#endif
}
static void mac_arm64_set_lr( arm_thread_state64_t *s, uint64_t v ) {
#if defined(__DARWIN_OPAQUE_ARM_THREAD_STATE64) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
	arm_thread_state64_set_lr_fptr(*s, (void*)(uintptr_t)v);
#else
	s->__lr = v;
#endif
}
static uint64_t mac_arm64_get_sp( const arm_thread_state64_t *s ) {
#if defined(__DARWIN_OPAQUE_ARM_THREAD_STATE64) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
	return (uint64_t)arm_thread_state64_get_sp(*s);
#else
	return s->__sp;
#endif
}
static void mac_arm64_set_sp( arm_thread_state64_t *s, uint64_t v ) {
#if defined(__DARWIN_OPAQUE_ARM_THREAD_STATE64) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
	arm_thread_state64_set_sp(*s, (uintptr_t)v);
#else
	s->__sp = v;
#endif
}
static uint64_t mac_arm64_get_pc( const arm_thread_state64_t *s ) {
#if defined(__DARWIN_OPAQUE_ARM_THREAD_STATE64) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
	return (uint64_t)arm_thread_state64_get_pc(*s);
#else
	return s->__pc;
#endif
}
static void mac_arm64_set_pc( arm_thread_state64_t *s, uint64_t v ) {
#if defined(__DARWIN_OPAQUE_ARM_THREAD_STATE64) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
	arm_thread_state64_set_pc_fptr(*s, (void*)(uintptr_t)v);
#else
	s->__pc = v;
#endif
}

static int mac_arm64_thread_id( thread_act_t th ) {
	thread_identifier_info_data_t info;
	mach_msg_type_number_t count = THREAD_IDENTIFIER_INFO_COUNT;
	if( thread_info(th, THREAD_IDENTIFIER_INFO, (thread_info_t)&info, &count) != KERN_SUCCESS )
		return 0;
	return (int)info.thread_id;
}

static thread_act_t mac_arm64_find_mach_thread( mach_port_t task, int tid ) {
	thread_act_port_array_t list = NULL;
	mach_msg_type_number_t count = 0;
	if( task_threads(task, &list, &count) != KERN_SUCCESS )
		return MACH_PORT_NULL;
	thread_act_t found = MACH_PORT_NULL;
	for( mach_msg_type_number_t i = 0; i < count; i++ ) {
		if( !MACH_PORT_VALID(found) && mac_arm64_thread_id(list[i]) == tid )
			found = list[i];
		else
			mach_port_deallocate(mach_task_self(), list[i]);
	}
	vm_deallocate(mach_task_self(), (vm_address_t)list, count * sizeof(thread_act_t));
	return found;
}

static mac_arm64_thread_state *mac_arm64_get_thread_locked( int tid, bool create ) {
	for( int i = 0; i < mac_dbg.thread_count; i++ )
		if( mac_dbg.threads[i]->tid == tid )
			return mac_dbg.threads[i];
	if( !create ) return NULL;
	if( mac_dbg.thread_count == mac_dbg.thread_capacity ) {
		mac_dbg.thread_capacity = mac_dbg.thread_capacity == 0 ? 8 : mac_dbg.thread_capacity * 2;
		mac_dbg.threads = (mac_arm64_thread_state**)realloc(mac_dbg.threads,
			(size_t)mac_dbg.thread_capacity * sizeof(mac_arm64_thread_state*));
	}
	mac_arm64_thread_state *ts = (mac_arm64_thread_state*)calloc(1, sizeof(mac_arm64_thread_state));
	ts->tid = tid;
	ts->pending_watch_slot = -1;
	mac_dbg.threads[mac_dbg.thread_count++] = ts;
	return ts;
}

static void mac_arm64_release_held_threads_locked( void ) {
	for( int i = 0; i < mac_dbg.held_count; i++ ) {
		if( MACH_PORT_VALID(mac_dbg.held_threads[i]) ) {
			thread_resume(mac_dbg.held_threads[i]);
			mach_port_deallocate(mach_task_self(), mac_dbg.held_threads[i]);
		}
	}
	free(mac_dbg.held_threads);
	mac_dbg.held_threads = NULL;
	mac_dbg.held_count = 0;
}

static void mac_arm64_hold_other_threads_locked( mach_port_t task, int except_tid ) {
	mac_arm64_release_held_threads_locked();
	thread_act_port_array_t list = NULL;
	mach_msg_type_number_t count = 0;
	if( task_threads(task, &list, &count) != KERN_SUCCESS )
		return;
	if( count > 1 ) {
		mac_dbg.held_threads = (thread_act_t*)calloc(count, sizeof(thread_act_t));
		for( mach_msg_type_number_t i = 0; i < count; i++ ) {
			if( mac_arm64_thread_id(list[i]) == except_tid ) {
				mach_port_deallocate(mach_task_self(), list[i]);
			} else if( thread_suspend(list[i]) == KERN_SUCCESS ) {
				mac_dbg.held_threads[mac_dbg.held_count++] = list[i];
			} else {
				mach_port_deallocate(mach_task_self(), list[i]);
			}
		}
	} else {
		for( mach_msg_type_number_t i = 0; i < count; i++ )
			mach_port_deallocate(mach_task_self(), list[i]);
	}
	vm_deallocate(mach_task_self(), (vm_address_t)list, count * sizeof(thread_act_t));
}

static bool mac_arm64_apply_debug_state( thread_act_t th, mac_arm64_thread_state *ts, bool watches_enabled, bool single_step ) {
	arm_debug_state64_t dbg;
	memset(&dbg, 0, sizeof(dbg));
	mach_msg_type_number_t count = ARM_DEBUG_STATE64_COUNT;
	if( thread_get_state(th, ARM_DEBUG_STATE64, (thread_state_t)&dbg, &count) != KERN_SUCCESS )
		return false;
	memset(dbg.__wvr, 0, sizeof(dbg.__wvr));
	memset(dbg.__wcr, 0, sizeof(dbg.__wcr));
	bool ok = true;
	if( watches_enabled && ts != NULL ) {
		for( int i = 0; i < MAC_ARM64_WATCHES; i++ ) {
			if( (ts->dr7 & (3u << (i * 2))) == 0 || ts->watch_address[i] == 0 ) continue;
			static const int lengths[4] = { 1, 2, 8, 4 };
			int length = lengths[(ts->dr7 >> (18 + i * 4)) & 3];
			int offset = (int)(ts->watch_address[i] & 7);
			if( offset + length > 8 ) { ok = false; continue; }
			int access = ((ts->dr7 >> (16 + i * 4)) & 3) == 3 ? 3 : 2;
			dbg.__wvr[i] = ts->watch_address[i] - (uint64_t)offset;
			dbg.__wcr[i] = (uint64_t)(1u | (2u << 1) | ((uint32_t)access << 3) | (((1u << length) - 1u) << (5 + offset)));
		}
	}
	if( single_step )
		dbg.__mdscr_el1 |= 1ULL;
	else
		dbg.__mdscr_el1 &= ~1ULL;
	return thread_set_state(th, ARM_DEBUG_STATE64, (thread_state_t)&dbg, ARM_DEBUG_STATE64_COUNT) == KERN_SUCCESS && ok;
}

static int mac_arm64_watch_slot( mac_arm64_thread_state *t, uint64_t address ) {
	int found = -1;
	uint64_t closest = 64;
	for( int i = 0; i < MAC_ARM64_WATCHES; i++ ) {
		if( (t->dr7 & (3u << (i * 2))) == 0 || t->watch_address[i] == 0 ) continue;
		static const int lengths[4] = { 1, 2, 8, 4 };
		uint64_t start = t->watch_address[i], end = start + (uint64_t)lengths[(t->dr7 >> (18 + i * 4)) & 3] - 1;
		uint64_t distance = address < start ? start - address : address > end ? address - end : 0;
		if( distance < closest ) { closest = distance; found = i; }
	}
	return found;
}

static void mac_arm64_send_reply( const mac_arm64_exc_request_t *req, kern_return_t ret_code ) {
	if( !MACH_PORT_VALID(req->Head.msgh_remote_port) )
		return;
	mac_arm64_exc_reply_t reply;
	memset(&reply, 0, sizeof(reply));
	reply.Head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(req->Head.msgh_bits), 0);
	reply.Head.msgh_size = sizeof(reply);
	reply.Head.msgh_remote_port = req->Head.msgh_remote_port;
	reply.Head.msgh_local_port = MACH_PORT_NULL;
	reply.Head.msgh_id = req->Head.msgh_id + 100;
	reply.NDR = NDR_record;
	reply.RetCode = ret_code;
	mach_msg(&reply.Head, MACH_SEND_MSG, reply.Head.msgh_size, 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
}

static void *mac_arm64_exc_server( void *arg ) {
	(void)arg;
	while( true ) {
		pthread_mutex_lock(&mac_dbg.lock);
		while( mac_dbg.stopped && !mac_dbg.detaching )
			pthread_cond_wait(&mac_dbg.cond, &mac_dbg.lock);
		bool detaching = mac_dbg.detaching;
		mach_port_t exc_port = mac_dbg.exc_port;
		mach_port_t task = mac_dbg.task;
		pid_t pid = mac_dbg.pid;
		pthread_mutex_unlock(&mac_dbg.lock);
		if( detaching || !MACH_PORT_VALID(exc_port) )
			break;

		union {
			mac_arm64_exc_request_t req;
			uint8_t raw[1024];
		} msg;
		memset(&msg, 0, sizeof(msg));
		mach_msg_return_t mr = mach_msg(&msg.req.Head, MACH_RCV_MSG, 0, sizeof(msg),
			exc_port, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
		if( mr != MACH_MSG_SUCCESS )
			break;
		if( msg.req.Head.msgh_id != 2405 || (msg.req.Head.msgh_bits & MACH_MSGH_BITS_COMPLEX) == 0
				|| msg.req.msgh_body.msgh_descriptor_count < 2 )
			continue;

		thread_act_t th = msg.req.thread.name;
		mach_port_t msg_task = msg.req.task.name;
		exception_type_t exc = msg.req.exception;
		int64_t code0 = msg.req.codeCnt >= 1 ? msg.req.code[0] : 0;
		int64_t code1 = msg.req.codeCnt >= 2 ? msg.req.code[1] : 0;
		int tid = MACH_PORT_VALID(th) ? mac_arm64_thread_id(th) : 0;
		kern_return_t ret_code = KERN_SUCCESS;
		int report_event = -1;

		pthread_mutex_lock(&mac_dbg.lock);
		if( mac_dbg.detaching ) {
			if( exc == EXC_SOFTWARE && code0 == EXC_SOFT_SIGNAL )
				ptrace(PT_THUPDATE, pid, (caddr_t)(uintptr_t)th, 0);
			pthread_mutex_unlock(&mac_dbg.lock);
			mac_arm64_send_reply(&msg.req, KERN_SUCCESS);
			if( MACH_PORT_VALID(th) ) mach_port_deallocate(mach_task_self(), th);
			if( MACH_PORT_VALID(msg_task) ) mach_port_deallocate(mach_task_self(), msg_task);
			break;
		}

		mac_arm64_thread_state *ts = tid != 0 ? mac_arm64_get_thread_locked(tid, true) : NULL;

		if( exc == EXC_SOFTWARE && code0 == EXC_SOFT_SIGNAL ) {
			int sig = (int)code1;
			if( sig == SIGSTOP || sig == SIGTRAP ) {
				ptrace(PT_THUPDATE, pid, (caddr_t)(uintptr_t)th, 0);
				task_suspend(task);
				mac_arm64_release_held_threads_locked();
				if( mac_dbg.interrupt_req ) {
					mac_dbg.interrupt_req = false;
					report_event = 6;
				} else {
					report_event = 1;
				}
			} else if( sig == SIGSEGV || sig == SIGBUS ) {
				ptrace(PT_THUPDATE, pid, (caddr_t)(uintptr_t)th, sig);
				task_suspend(task);
				mac_arm64_release_held_threads_locked();
				report_event = 3;
			} else {
				// Deliver program-owned UNIX signals (SIGCHLD, SIGPIPE, SIGALRM, etc.) without stopping.
				ptrace(PT_THUPDATE, pid, (caddr_t)(uintptr_t)th, sig);
			}
		} else if( exc == EXC_BREAKPOINT ) {
			if( code0 == EXC_ARM_DA_DEBUG ) {
				int slot = ts != NULL ? mac_arm64_watch_slot(ts, (uint64_t)code1) : -1;
				if( slot >= 0 ) {
					// Step over the watched access with watches off and all other threads held.
					task_suspend(task);
					mac_arm64_hold_other_threads_locked(task, tid);
					ts->stepping_over_watch = true;
					ts->pending_watch_slot = slot;
					mac_arm64_apply_debug_state(th, ts, false, true);
					task_resume(task);
				} else {
					task_suspend(task);
					mac_arm64_release_held_threads_locked();
					report_event = 2;
				}
			} else if( ts != NULL && ts->stepping_over_watch ) {
				task_suspend(task);
				mac_arm64_release_held_threads_locked();
				int slot = ts->pending_watch_slot;
				ts->stepping_over_watch = false;
				ts->pending_watch_slot = -1;
				bool was_stepping = ts->step;
				ts->step = false;
				ts->dr6 |= (1ULL << slot);
				mac_arm64_apply_debug_state(th, ts, true, false);
				report_event = was_stepping ? 1 : 2;
			} else if( ts != NULL && ts->step ) {
				task_suspend(task);
				mac_arm64_release_held_threads_locked();
				ts->step = false;
				mac_arm64_apply_debug_state(th, ts, true, false);
				report_event = 2;
			} else {
				arm_thread_state64_t regs;
				mach_msg_type_number_t rcount = ARM_THREAD_STATE64_COUNT;
				uint32_t insn = 0;
				bool got_regs = thread_get_state(th, ARM_THREAD_STATE64, (thread_state_t)&regs, &rcount) == KERN_SUCCESS;
				uint64_t pc = got_regs ? mac_arm64_get_pc(&regs) : 0;
				bool read_ok = got_regs && mac_read_memory(task, (mach_vm_address_t)pc, &insn, sizeof(insn));
				bool known = read_ok && (insn == 0xD4200000u || insn == 0xD43E0000u);
				if( known ) {
					mac_arm64_set_pc(&regs, pc + 4);
					thread_set_state(th, ARM_THREAD_STATE64, (thread_state_t)&regs, ARM_THREAD_STATE64_COUNT);
					task_suspend(task);
					mac_arm64_release_held_threads_locked();
					report_event = 1;
				} else if( read_ok && (insn & 0xFFE0001Fu) != 0xD4200000u ) {
					// Breakpoint was removed while this thread's exception was queued; let it run the restored instruction.
				} else {
					task_suspend(task);
					mac_arm64_release_held_threads_locked();
					report_event = 3;
				}
			}
		} else if( exc == EXC_BAD_ACCESS || exc == EXC_BAD_INSTRUCTION || exc == EXC_ARITHMETIC ) {
			if( ts != NULL ) {
				ts->stepping_over_watch = false;
				ts->pending_watch_slot = -1;
			}
			task_suspend(task);
			mac_arm64_release_held_threads_locked();
			report_event = 3;
		} else {
			ret_code = KERN_FAILURE;
		}

		if( report_event >= 0 ) {
			mac_dbg.stopped = true;
			mac_dbg.has_event = true;
			mac_dbg.event = report_event;
			mac_dbg.event_tid = tid;
			pthread_cond_broadcast(&mac_dbg.cond);
		}
		pthread_mutex_unlock(&mac_dbg.lock);

		mac_arm64_send_reply(&msg.req, ret_code);
		if( MACH_PORT_VALID(th) ) mach_port_deallocate(mach_task_self(), th);
		if( MACH_PORT_VALID(msg_task) ) mach_port_deallocate(mach_task_self(), msg_task);
	}
	return NULL;
}

static bool mac_arm64_process_ended( pid_t pid ) {
	siginfo_t info;
	memset(&info, 0, sizeof(info));
	if( waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT) == 0 ) {
		if( info.si_pid == pid && (info.si_code == CLD_EXITED || info.si_code == CLD_KILLED || info.si_code == CLD_DUMPED) )
			return true;
	}
	int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
	struct kinfo_proc kp;
	size_t len = sizeof(kp);
	if( sysctl(mib, 4, &kp, &len, NULL, 0) != 0 || len == 0 )
		return true;
	return kp.kp_proc.p_stat == SZOMB;
}

static bool mac_arm64_detach( int pid );

static bool mac_arm64_attach( int pid ) {
	if( mac_dbg.pid != -1 )
		mac_arm64_detach(mac_dbg.pid);

	mach_port_t task = MACH_PORT_NULL;
	if( task_for_pid(mach_task_self(), (pid_t)pid, &task) != KERN_SUCCESS || !MACH_PORT_VALID(task) )
		return false;

	mach_port_t exc_port = MACH_PORT_NULL;
	if( mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &exc_port) != KERN_SUCCESS ) {
		mach_port_deallocate(mach_task_self(), task);
		return false;
	}
	if( mach_port_insert_right(mach_task_self(), exc_port, exc_port, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS ) {
		mach_port_mod_refs(mach_task_self(), exc_port, MACH_PORT_RIGHT_RECEIVE, -1);
		mach_port_deallocate(mach_task_self(), task);
		return false;
	}

	exception_mask_t mask = EXC_MASK_BREAKPOINT | EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION
		| EXC_MASK_ARITHMETIC | EXC_MASK_SOFTWARE;

	pthread_mutex_lock(&mac_dbg.lock);
	mac_dbg.pid = (pid_t)pid;
	mac_dbg.task = task;
	mac_dbg.exc_port = exc_port;
	mac_dbg.saved_ports.count = MAC_ARM64_MAX_EXC_PORTS;
	if( task_get_exception_ports(task, mask, mac_dbg.saved_ports.masks, &mac_dbg.saved_ports.count,
			mac_dbg.saved_ports.ports, mac_dbg.saved_ports.behaviors, mac_dbg.saved_ports.flavors) != KERN_SUCCESS )
		mac_dbg.saved_ports.count = 0;
	mac_dbg.stopped = false;
	mac_dbg.has_event = false;
	mac_dbg.event = -1;
	mac_dbg.event_tid = 0;
	mac_dbg.interrupt_req = false;
	mac_dbg.detaching = false;
	mac_dbg.dead = false;
	mac_dbg.ptrace_attached = false;
	mac_dbg.exc_thread_started = false;
	pthread_mutex_unlock(&mac_dbg.lock);

	if( task_set_exception_ports(task, mask, exc_port,
			(exception_behavior_t)(EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES), THREAD_STATE_NONE) != KERN_SUCCESS ) {
		mac_arm64_detach(pid);
		return false;
	}

	pthread_mutex_lock(&mac_dbg.lock);
	if( pthread_create(&mac_dbg.exc_thread, NULL, mac_arm64_exc_server, NULL) != 0 ) {
		pthread_mutex_unlock(&mac_dbg.lock);
		mac_arm64_detach(pid);
		return false;
	}
	mac_dbg.exc_thread_started = true;
	pthread_mutex_unlock(&mac_dbg.lock);

	if( ptrace(PT_ATTACHEXC, (pid_t)pid, 0, 0) != 0 ) {
		mac_arm64_detach(pid);
		return false;
	}
	pthread_mutex_lock(&mac_dbg.lock);
	mac_dbg.ptrace_attached = true;
	pthread_mutex_unlock(&mac_dbg.lock);
	return true;
}

static bool mac_arm64_detach( int pid ) {
	pthread_mutex_lock(&mac_dbg.lock);
	if( mac_dbg.pid != pid ) {
		pthread_mutex_unlock(&mac_dbg.lock);
		return false;
	}
	mac_dbg.detaching = true;
	mach_port_t task = mac_dbg.task;
	mach_port_t exc_port = mac_dbg.exc_port;
	bool join_thread = mac_dbg.exc_thread_started;
	bool was_ptrace_attached = mac_dbg.ptrace_attached;
	pthread_t exc_thread = mac_dbg.exc_thread;

	if( MACH_PORT_VALID(task) ) {
		for( mach_msg_type_number_t i = 0; i < mac_dbg.saved_ports.count; i++ ) {
			task_set_exception_ports(task, mac_dbg.saved_ports.masks[i], mac_dbg.saved_ports.ports[i],
				mac_dbg.saved_ports.behaviors[i], mac_dbg.saved_ports.flavors[i]);
			if( MACH_PORT_VALID(mac_dbg.saved_ports.ports[i]) )
				mach_port_deallocate(mach_task_self(), mac_dbg.saved_ports.ports[i]);
		}
		mac_dbg.saved_ports.count = 0;
		mac_arm64_release_held_threads_locked();
		if( mac_dbg.stopped ) {
			task_resume(task);
			mac_dbg.stopped = false;
		}
	}
	if( MACH_PORT_VALID(exc_port) ) {
		mac_dbg.exc_port = MACH_PORT_NULL;
		mach_port_deallocate(mach_task_self(), exc_port);
		mach_port_mod_refs(mach_task_self(), exc_port, MACH_PORT_RIGHT_RECEIVE, -1);
	}
	pthread_cond_broadcast(&mac_dbg.cond);
	pthread_mutex_unlock(&mac_dbg.lock);

	if( join_thread )
		pthread_join(exc_thread, NULL);

	if( was_ptrace_attached )
		ptrace(PT_DETACH, (pid_t)pid, 0, 0);

	pthread_mutex_lock(&mac_dbg.lock);
	if( MACH_PORT_VALID(mac_dbg.task) ) {
		mach_port_deallocate(mach_task_self(), mac_dbg.task);
		mac_dbg.task = MACH_PORT_NULL;
	}
	for( int i = 0; i < mac_dbg.thread_count; i++ )
		free(mac_dbg.threads[i]);
	free(mac_dbg.threads);
	mac_dbg.threads = NULL;
	mac_dbg.thread_count = mac_dbg.thread_capacity = 0;
	mac_dbg.pid = -1;
	mac_dbg.exc_thread_started = false;
	mac_dbg.has_event = false;
	mac_dbg.event = -1;
	mac_dbg.event_tid = 0;
	mac_dbg.interrupt_req = false;
	mac_dbg.detaching = false;
	mac_dbg.dead = false;
	mac_dbg.ptrace_attached = false;
	pthread_mutex_unlock(&mac_dbg.lock);
	return true;
}

static bool mac_arm64_alive( int pid ) {
	pthread_mutex_lock(&mac_dbg.lock);
	bool match = mac_dbg.pid == pid && !mac_dbg.dead;
	pthread_mutex_unlock(&mac_dbg.lock);
	if( !match ) return false;
	if( mac_arm64_process_ended((pid_t)pid) ) {
		pthread_mutex_lock(&mac_dbg.lock);
		if( mac_dbg.pid == pid ) mac_dbg.dead = true;
		pthread_mutex_unlock(&mac_dbg.lock);
		return false;
	}
	return true;
}

static bool mac_arm64_interrupt( int pid ) {
	pthread_mutex_lock(&mac_dbg.lock);
	if( mac_dbg.pid != pid ) {
		pthread_mutex_unlock(&mac_dbg.lock);
		return false;
	}
	if( mac_dbg.stopped ) {
		pthread_mutex_unlock(&mac_dbg.lock);
		return true;
	}
	mac_dbg.interrupt_req = true;
	pthread_mutex_unlock(&mac_dbg.lock);
	return kill((pid_t)pid, SIGSTOP) == 0;
}

static int mac_arm64_wait( int pid, int *thread, int timeout_ms ) {
	*thread = pid;
	struct timespec now, deadline;
	clock_gettime(CLOCK_REALTIME, &now);
	deadline = now;
	if( timeout_ms > 0 ) {
		deadline.tv_sec += timeout_ms / 1000;
		deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
		if( deadline.tv_nsec >= 1000000000L ) {
			deadline.tv_sec++;
			deadline.tv_nsec -= 1000000000L;
		}
	}

	pthread_mutex_lock(&mac_dbg.lock);
	while( true ) {
		if( mac_dbg.pid != pid ) {
			pthread_mutex_unlock(&mac_dbg.lock);
			return 0;
		}
		if( mac_dbg.has_event ) {
			int ev = mac_dbg.event;
			*thread = mac_dbg.event_tid;
			mac_dbg.has_event = false;
			mac_dbg.event = -1;
			pthread_mutex_unlock(&mac_dbg.lock);
			return ev;
		}
		if( mac_dbg.dead || mac_arm64_process_ended((pid_t)pid) ) {
			mac_dbg.dead = true;
			pthread_mutex_unlock(&mac_dbg.lock);
			*thread = pid;
			return 0;
		}
		if( timeout_ms <= 0 ) {
			pthread_mutex_unlock(&mac_dbg.lock);
			return -1;
		}
		clock_gettime(CLOCK_REALTIME, &now);
		if( now.tv_sec > deadline.tv_sec || (now.tv_sec == deadline.tv_sec && now.tv_nsec >= deadline.tv_nsec) ) {
			pthread_mutex_unlock(&mac_dbg.lock);
			return -1;
		}
		// Wake periodically (20ms) to notice process exit, which produces no Mach exception.
		struct timespec slice = now;
		slice.tv_nsec += 20000000L;
		if( slice.tv_nsec >= 1000000000L ) {
			slice.tv_sec++;
			slice.tv_nsec -= 1000000000L;
		}
		if( slice.tv_sec > deadline.tv_sec || (slice.tv_sec == deadline.tv_sec && slice.tv_nsec > deadline.tv_nsec) )
			slice = deadline;
		pthread_cond_timedwait(&mac_dbg.cond, &mac_dbg.lock, &slice);
	}
}

static bool mac_arm64_resume_impl( int pid, int tid, bool alone ) {
	pthread_mutex_lock(&mac_dbg.lock);
	if( mac_dbg.pid != pid || !MACH_PORT_VALID(mac_dbg.task) ) {
		pthread_mutex_unlock(&mac_dbg.lock);
		return false;
	}
	if( mac_dbg.dead || !mac_dbg.stopped ) {
		pthread_mutex_unlock(&mac_dbg.lock);
		return true;
	}
	for( int i = 0; i < mac_dbg.thread_count; i++ ) {
		mac_arm64_thread_state *ts = mac_dbg.threads[i];
		if( ts->step ) {
			thread_act_t th = mac_arm64_find_mach_thread(mac_dbg.task, ts->tid);
			if( MACH_PORT_VALID(th) ) {
				mac_arm64_apply_debug_state(th, ts, true, true);
				mach_port_deallocate(mach_task_self(), th);
			}
		}
	}
	mac_arm64_release_held_threads_locked();
	if( alone )
		mac_arm64_hold_other_threads_locked(mac_dbg.task, tid);
	kern_return_t kr = task_resume(mac_dbg.task);
	mac_dbg.stopped = false;
	pthread_cond_broadcast(&mac_dbg.cond);
	pthread_mutex_unlock(&mac_dbg.lock);
	return kr == KERN_SUCCESS;
}

static bool mac_arm64_flush( int pid, int64 address, int size ) {
	pthread_mutex_lock(&mac_dbg.lock);
	mach_port_t task = mac_dbg.pid == pid ? mac_dbg.task : MACH_PORT_NULL;
	pthread_mutex_unlock(&mac_dbg.lock);
	if( !MACH_PORT_VALID(task) || size < 0 )
		return false;
	if( size > 0 ) {
		vm_machine_attribute_val_t val = MATTR_VAL_ICACHE_FLUSH;
		mach_vm_machine_attribute(task, (mach_vm_address_t)(uintptr_t)address, (mach_vm_size_t)size, MATTR_CACHE, &val);
	}
	return true;
}

static bool mac_arm64_register( int pid, int tid, int r, uint64_t *value, bool write ) {
	if( r < 0 ) return false;
	pthread_mutex_lock(&mac_dbg.lock);
	if( mac_dbg.pid != pid || !MACH_PORT_VALID(mac_dbg.task) ) {
		pthread_mutex_unlock(&mac_dbg.lock);
		return false;
	}
	mach_port_t task = mac_dbg.task;
	thread_act_t th = mac_arm64_find_mach_thread(task, tid);
	if( !MACH_PORT_VALID(th) ) {
		pthread_mutex_unlock(&mac_dbg.lock);
		return false;
	}
	bool ok = false;
	if( r >= 4 && r <= 9 ) {
		mac_arm64_thread_state *ts = mac_arm64_get_thread_locked(tid, true);
		uint64_t *slot = r == 8 ? &ts->dr6 : r == 9 ? &ts->dr7 : &ts->watch_address[r - 4];
		if( !write ) {
			*value = *slot;
			ok = true;
		} else {
			*slot = *value;
			ok = r == 8 || mac_arm64_apply_debug_state(th, ts, true, ts->step);
		}
	} else if( r >= 11 && (r & 1) != 0 ) {
		int index = (r - 11) >> 1;
		arm_neon_state64_t neon;
		mach_msg_type_number_t count = ARM_NEON_STATE64_COUNT;
		if( index < 32 && thread_get_state(th, ARM_NEON_STATE64, (thread_state_t)&neon, &count) == KERN_SUCCESS ) {
			if( !write ) {
				memcpy(value, &neon.__v[index], sizeof(uint64_t));
				ok = true;
			} else {
				memcpy(&neon.__v[index], value, sizeof(uint64_t));
				ok = thread_set_state(th, ARM_NEON_STATE64, (thread_state_t)&neon, ARM_NEON_STATE64_COUNT) == KERN_SUCCESS;
			}
		}
	} else {
		arm_thread_state64_t regs;
		mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
		if( thread_get_state(th, ARM_THREAD_STATE64, (thread_state_t)&regs, &count) == KERN_SUCCESS ) {
			if( r == 3 ) {
				mac_arm64_thread_state *ts = mac_arm64_get_thread_locked(tid, true);
				if( write ) {
					ts->step = (*value & 0x100) != 0;
					ok = mac_arm64_apply_debug_state(th, ts, true, ts->step);
				} else {
					*value = ((uint64_t)regs.__cpsr & ~(uint64_t)0x100) | (ts->step ? 0x100 : 0);
					ok = true;
				}
			} else if( r == 0 || r == 10 + 31 * 2 ) {
				if( !write ) { *value = mac_arm64_get_sp(&regs); ok = true; }
				else { mac_arm64_set_sp(&regs, *value); ok = thread_set_state(th, ARM_THREAD_STATE64, (thread_state_t)&regs, ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS; }
			} else if( r == 1 || r == 10 + 29 * 2 ) {
				if( !write ) { *value = mac_arm64_get_fp(&regs); ok = true; }
				else { mac_arm64_set_fp(&regs, *value); ok = thread_set_state(th, ARM_THREAD_STATE64, (thread_state_t)&regs, ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS; }
			} else if( r == 2 ) {
				if( !write ) { *value = mac_arm64_get_pc(&regs); ok = true; }
				else { mac_arm64_set_pc(&regs, *value); ok = thread_set_state(th, ARM_THREAD_STATE64, (thread_state_t)&regs, ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS; }
			} else if( r == 10 + 30 * 2 ) {
				if( !write ) { *value = mac_arm64_get_lr(&regs); ok = true; }
				else { mac_arm64_set_lr(&regs, *value); ok = thread_set_state(th, ARM_THREAD_STATE64, (thread_state_t)&regs, ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS; }
			} else if( r == MAC_ARM64_CONDITIONS ) {
				if( !write ) { *value = (uint64_t)regs.__cpsr; ok = true; }
				else { regs.__cpsr = (uint32_t)(*value); ok = thread_set_state(th, ARM_THREAD_STATE64, (thread_state_t)&regs, ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS; }
			} else if( r >= 10 && (r & 1) == 0 && ((r - 10) >> 1) < 29 ) {
				int index = (r - 10) >> 1;
				if( !write ) { *value = regs.__x[index]; ok = true; }
				else { regs.__x[index] = *value; ok = thread_set_state(th, ARM_THREAD_STATE64, (thread_state_t)&regs, ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS; }
			}
		}
	}
	mach_port_deallocate(mach_task_self(), th);
	pthread_mutex_unlock(&mac_dbg.lock);
	return ok;
}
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
#	elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_attach(pid);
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
#	elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_detach(pid);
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
#	elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_alive(pid);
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
#	elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_interrupt(pid);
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
	debug_session *sess = mdbg_session_get(pid);
	return sess != NULL && size >= 0 && mac_read_memory(sess->task, (mach_vm_address_t)(uintptr_t)addr, buffer, (mach_vm_size_t)size);
#	elif defined(MAC_ARM64_DEBUG)
	pthread_mutex_lock(&mac_dbg.lock);
	mach_port_t task = mac_dbg.pid == pid ? mac_dbg.task : MACH_PORT_NULL;
	pthread_mutex_unlock(&mac_dbg.lock);
	return MACH_PORT_VALID(task) && size >= 0 && mac_read_memory(task, (mach_vm_address_t)(uintptr_t)addr, buffer, (mach_vm_size_t)size);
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
	debug_session *sess = mdbg_session_get(pid);
	return sess != NULL && size >= 0 && mac_write_memory(sess->task, (mach_vm_address_t)(uintptr_t)addr, buffer, (mach_vm_size_t)size);
#	elif defined(MAC_ARM64_DEBUG)
	pthread_mutex_lock(&mac_dbg.lock);
	mach_port_t task = mac_dbg.pid == pid ? mac_dbg.task : MACH_PORT_NULL;
	pthread_mutex_unlock(&mac_dbg.lock);
	return MACH_PORT_VALID(task) && size >= 0 && mac_write_memory(task, (mach_vm_address_t)(uintptr_t)addr, buffer, (mach_vm_size_t)size);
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
#	elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_flush(pid, address, size);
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
#	elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_wait(pid, thread, timeout);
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
#	elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_resume_impl(pid, thread, false);
#	elif defined(USE_PTRACE)
	return tracee_resume(pid);
#	else
	return false;
#	endif
}

// Resumes only `thread`, the others held: for one instruction past a breakpoint whose original byte is back, which no
// other thread may run through meanwhile. On Windows and x86-64 macOS the other threads are not held yet, and go on too.
HL_PRIM bool HL_NAME(__debug_resume_alone)( int pid, int thread ) {
#	if defined(USE_PTRACE)
	return tracee_resume_alone(pid, thread);
#	elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_resume_impl(pid, thread, true);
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
#	elif defined(MAC_ARM64_DEBUG)
	uint64_t value = 0;
	return mac_arm64_register(pid, thread, reg, &value, false) ? (void*)(uintptr_t)value : NULL;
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
#	elif defined(MAC_ARM64_DEBUG)
	uint64_t bits = (uint64_t)(uintptr_t)value;
	return mac_arm64_register(pid, thread, reg, &bits, true);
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
