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
/* Windows debugging backend for `runtime.ProcessDebug` (`process_debug.c`). */
#include "process_debug_internal.h"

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

static void CleanHandles( void ) {
	last_pid = -1;
	last_tid = -1;
	CloseHandle(last_process);
	CloseHandle(last_thread);
	last_process = NULL;
	last_thread = NULL;
}

#ifdef HL_64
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
			return &c->FltSave.XmmRegisters[(reg - 10) >> 1].Low;
		return &c->Rax + ((reg - 10) >> 1);
	}
}
#endif

HX_INTERNAL bool hx_debug_platform_start( int pid ) {
	last_pid = -1;
	return (bool)DebugActiveProcess(pid);
}

HX_INTERNAL bool hx_debug_platform_stop( int pid ) {
	BOOL b = DebugActiveProcessStop(pid);
	CleanHandles();
	return (bool)b;
}

HX_INTERNAL bool hx_debug_platform_alive( int pid ) {
	DWORD code = 0;
	return GetExitCodeProcess(OpenPID(pid), &code) && code == STILL_ACTIVE;
}

HX_INTERNAL bool hx_debug_platform_breakpoint( int pid ) {
	return (bool)DebugBreakProcess(OpenPID(pid));
}

HX_INTERNAL bool hx_debug_platform_read( int pid, int64 address, vbyte *buffer, int size ) {
	vbyte *addr = (vbyte*)(int_val)address;
	return (bool)ReadProcessMemory(OpenPID(pid), addr, buffer, size, NULL);
}

HX_INTERNAL bool hx_debug_platform_write( int pid, int64 address, vbyte *buffer, int size ) {
	vbyte *addr = (vbyte*)(int_val)address;
	return (bool)WriteProcessMemory(OpenPID(pid), addr, buffer, size, NULL);
}

HX_INTERNAL bool hx_debug_platform_flush( int pid, int64 address, int size ) {
	return (bool)FlushInstructionCache(OpenPID(pid), (void*)(int_val)address, size);
}

HX_INTERNAL int hx_debug_platform_wait( int pid, int *thread, int timeout ) {
	(void)pid;
	DEBUG_EVENT e;
	if( !WaitForDebugEvent(&e, timeout) )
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
}

HX_INTERNAL bool hx_debug_platform_resume( int pid, int thread ) {
	return (bool)ContinueDebugEvent(pid, thread, DBG_CONTINUE);
}

HX_INTERNAL bool hx_debug_platform_resume_alone( int pid, int thread ) {
	return hx_debug_platform_resume(pid, thread);
}

HX_INTERNAL void *hx_debug_platform_read_register( int pid, int thread, int reg, bool is64 ) {
	(void)pid;
#ifndef HL_64
	(void)thread; (void)reg; (void)is64;
	return NULL;
#else
	if( !is64 ) return NULL;
	CONTEXT c;
	c.ContextFlags = CONTEXT_FULL | CONTEXT_DEBUG_REGISTERS;
	if( !GetThreadContext(OpenTID(thread), &c) )
		return NULL;
	if( reg == 3 )
		return (void*)(int_val)c.EFlags;
	return (void*)*GetContextReg(&c, reg);
#endif
}

HX_INTERNAL bool hx_debug_platform_write_register( int pid, int thread, int reg, void *value, bool is64 ) {
	(void)pid; (void)is64;
#ifndef HL_64
	(void)thread; (void)reg; (void)value;
	return false;
#else
	CONTEXT c;
	c.ContextFlags = CONTEXT_FULL | CONTEXT_DEBUG_REGISTERS;
	if( !GetThreadContext(OpenTID(thread), &c) )
		return false;
	if( reg == 3 )
		c.EFlags = (int)(int_val)value;
	else
		*GetContextReg(&c, reg) = (DWORD64)value;
	return (bool)SetThreadContext(OpenTID(thread), &c);
#endif
}

#else
typedef int hx_process_debug_win32_unused;
#endif
