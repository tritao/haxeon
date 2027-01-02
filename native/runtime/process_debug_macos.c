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
/* macOS (x86-64 mdbg and ARM64 Mach) debugging backend for `runtime.ProcessDebug` (`process_debug.c`). */
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#	define _DARWIN_C_SOURCE 1
#endif
#include "process_debug_internal.h"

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

#if defined(__APPLE__)

HX_INTERNAL bool hx_debug_platform_start( int pid ) {
#if defined(MAC_DEBUG)
	return mdbg_session_attach(pid);
#elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_attach(pid);
#else
	(void)pid;
	return false;
#endif
}

HX_INTERNAL bool hx_debug_platform_stop( int pid ) {
#if defined(MAC_DEBUG)
	return mdbg_session_detach(pid);
#elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_detach(pid);
#else
	(void)pid;
	return false;
#endif
}

HX_INTERNAL bool hx_debug_platform_alive( int pid ) {
#if defined(MAC_DEBUG)
	return kill(pid, 0) == 0;
#elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_alive(pid);
#else
	(void)pid;
	return false;
#endif
}

HX_INTERNAL bool hx_debug_platform_breakpoint( int pid ) {
#if defined(MAC_DEBUG)
	return mdbg_session_pause(pid);
#elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_interrupt(pid);
#else
	(void)pid;
	return false;
#endif
}

HX_INTERNAL bool hx_debug_platform_read( int pid, int64 address, vbyte *buffer, int size ) {
#if defined(MAC_DEBUG)
	vbyte *addr = (vbyte*)(int_val)address;
	debug_session *sess = mdbg_session_get(pid);
	return sess != NULL && size >= 0 && mac_read_memory(sess->task, (mach_vm_address_t)(uintptr_t)addr, buffer, (mach_vm_size_t)size);
#elif defined(MAC_ARM64_DEBUG)
	vbyte *addr = (vbyte*)(int_val)address;
	pthread_mutex_lock(&mac_dbg.lock);
	mach_port_t task = mac_dbg.pid == pid ? mac_dbg.task : MACH_PORT_NULL;
	pthread_mutex_unlock(&mac_dbg.lock);
	return MACH_PORT_VALID(task) && size >= 0 && mac_read_memory(task, (mach_vm_address_t)(uintptr_t)addr, buffer, (mach_vm_size_t)size);
#else
	(void)pid; (void)address; (void)buffer; (void)size;
	return false;
#endif
}

HX_INTERNAL bool hx_debug_platform_write( int pid, int64 address, vbyte *buffer, int size ) {
#if defined(MAC_DEBUG)
	vbyte *addr = (vbyte*)(int_val)address;
	debug_session *sess = mdbg_session_get(pid);
	return sess != NULL && size >= 0 && mac_write_memory(sess->task, (mach_vm_address_t)(uintptr_t)addr, buffer, (mach_vm_size_t)size);
#elif defined(MAC_ARM64_DEBUG)
	vbyte *addr = (vbyte*)(int_val)address;
	pthread_mutex_lock(&mac_dbg.lock);
	mach_port_t task = mac_dbg.pid == pid ? mac_dbg.task : MACH_PORT_NULL;
	pthread_mutex_unlock(&mac_dbg.lock);
	return MACH_PORT_VALID(task) && size >= 0 && mac_write_memory(task, (mach_vm_address_t)(uintptr_t)addr, buffer, (mach_vm_size_t)size);
#else
	(void)pid; (void)address; (void)buffer; (void)size;
	return false;
#endif
}

HX_INTERNAL bool hx_debug_platform_flush( int pid, int64 address, int size ) {
#if defined(MAC_DEBUG)
	(void)pid; (void)address; (void)size;
	return true;
#elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_flush(pid, address, size);
#else
	(void)pid; (void)address; (void)size;
	return false;
#endif
}

HX_INTERNAL int hx_debug_platform_wait( int pid, int *thread, int timeout ) {
#if defined(MAC_DEBUG)
	return mdbg_session_wait(pid, thread, timeout);
#elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_wait(pid, thread, timeout);
#else
	(void)pid; (void)thread; (void)timeout;
	return 0;
#endif
}

HX_INTERNAL bool hx_debug_platform_resume( int pid, int thread ) {
#if defined(MAC_DEBUG)
	(void)thread;
	return mdbg_session_resume(pid);
#elif defined(MAC_ARM64_DEBUG)
	return mac_arm64_resume_impl(pid, thread, false);
#else
	(void)pid; (void)thread;
	return false;
#endif
}

HX_INTERNAL bool hx_debug_platform_resume_alone( int pid, int thread ) {
#if defined(MAC_ARM64_DEBUG)
	return mac_arm64_resume_impl(pid, thread, true);
#else
	return hx_debug_platform_resume(pid, thread);
#endif
}

HX_INTERNAL void *hx_debug_platform_read_register( int pid, int thread, int reg, bool is64 ) {
#if defined(MAC_DEBUG)
	return mdbg_read_register(pid, thread, get_reg(reg), is64);
#elif defined(MAC_ARM64_DEBUG)
	(void)is64;
	uint64_t value = 0;
	return mac_arm64_register(pid, thread, reg, &value, false) ? (void*)(uintptr_t)value : NULL;
#else
	(void)pid; (void)thread; (void)reg; (void)is64;
	return NULL;
#endif
}

HX_INTERNAL bool hx_debug_platform_write_register( int pid, int thread, int reg, void *value, bool is64 ) {
#if defined(MAC_DEBUG)
	return mdbg_write_register(pid, thread, get_reg(reg), value, is64);
#elif defined(MAC_ARM64_DEBUG)
	(void)is64;
	uint64_t bits = (uint64_t)(uintptr_t)value;
	return mac_arm64_register(pid, thread, reg, &bits, true);
#else
	(void)pid; (void)thread; (void)reg; (void)value; (void)is64;
	return false;
#endif
}

#else
typedef int hx_process_debug_macos_unused;
#endif
