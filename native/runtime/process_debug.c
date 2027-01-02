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
#include "process_debug_internal.h"
#include "debug_abi_contract.h"

/* Debugging another process, for the debug adapter (runtime.ProcessDebug, src/editor/debug): attaching, waiting for its stops,
   and its memory and registers, on x64 and ARM64 Linux (`process_debug_linux.c`), x64 Windows (`process_debug_win32.c`), and
   x64 and ARM64 macOS (`process_debug_macos.c`). It descends from HashLink's src/std/debug.c, by way of hashlink-debugger's
   native module; the VM's own copy of that file traces one thread only on Linux. Addresses and register values are 64-bit
   integers here, as they are another process's. Everything must be called from the thread that attached. */

#if !defined(HL_WIN) && !defined(__APPLE__) && !defined(HL_LINUX)
/* Fallback stubs for operating systems without a process-debugging backend (e.g. BSD, Wasm). */
HX_INTERNAL bool hx_debug_platform_start( int pid ) { (void)pid; return false; }
HX_INTERNAL bool hx_debug_platform_stop( int pid ) { (void)pid; return false; }
HX_INTERNAL bool hx_debug_platform_alive( int pid ) { (void)pid; return false; }
HX_INTERNAL bool hx_debug_platform_breakpoint( int pid ) { (void)pid; return false; }
HX_INTERNAL bool hx_debug_platform_read( int pid, int64 address, vbyte *buffer, int size ) {
	(void)pid; (void)address; (void)buffer; (void)size;
	return false;
}
HX_INTERNAL bool hx_debug_platform_write( int pid, int64 address, vbyte *buffer, int size ) {
	(void)pid; (void)address; (void)buffer; (void)size;
	return false;
}
HX_INTERNAL bool hx_debug_platform_flush( int pid, int64 address, int size ) {
	(void)pid; (void)address; (void)size;
	return false;
}
HX_INTERNAL int hx_debug_platform_wait( int pid, int *thread, int timeout ) {
	(void)pid; (void)thread; (void)timeout;
	return 0;
}
HX_INTERNAL bool hx_debug_platform_resume( int pid, int thread ) { (void)pid; (void)thread; return false; }
HX_INTERNAL bool hx_debug_platform_resume_alone( int pid, int thread ) { (void)pid; (void)thread; return false; }
HX_INTERNAL void *hx_debug_platform_read_register( int pid, int thread, int reg, bool is64 ) {
	(void)pid; (void)thread; (void)reg; (void)is64;
	return NULL;
}
HX_INTERNAL bool hx_debug_platform_write_register( int pid, int thread, int reg, void *value, bool is64 ) {
	(void)pid; (void)thread; (void)reg; (void)value; (void)is64;
	return false;
}
#endif

// Whether this machine, whose processes it debugs, is a 64-bit ARM.
HL_PRIM bool HL_NAME(__debug_is_arm64)( void ) {
#if defined(__aarch64__) || defined(_M_ARM64)
	return true;
#else
	return false;
#endif
}

HL_PRIM bool HL_NAME(__debug_start)( int pid ) {
	return hx_debug_platform_start(pid);
}

HL_PRIM bool HL_NAME(__debug_stop)( int pid ) {
	return hx_debug_platform_stop(pid);
}

HL_PRIM bool HL_NAME(__debug_alive)( int pid ) {
	return hx_debug_platform_alive(pid);
}

HL_PRIM bool HL_NAME(__debug_breakpoint)( int pid ) {
	return hx_debug_platform_breakpoint(pid);
}

HL_PRIM bool HL_NAME(__debug_read)( int pid, int64 address, vbyte *buffer, int size ) {
	return hx_debug_platform_read(pid, address, buffer, size);
}

HL_PRIM bool HL_NAME(__debug_write)( int pid, int64 address, vbyte *buffer, int size ) {
	return hx_debug_platform_write(pid, address, buffer, size);
}

HL_PRIM bool HL_NAME(__debug_flush)( int pid, int64 address, int size ) {
	return hx_debug_platform_flush(pid, address, size);
}

/* The other threads of the adapter (its client's messages, the program's output) go on, and may collect, during a wait. */
HL_PRIM int HL_NAME(__debug_wait)( int pid, vbyte *thread, int timeout ) {
	int tid = 0;
	hl_blocking(true);
	int result = hx_debug_platform_wait(pid, &tid, timeout);
	hl_blocking(false);
	memcpy(thread, &tid, sizeof(tid));
	return result;
}

HL_PRIM bool HL_NAME(__debug_resume)( int pid, int thread ) {
	return hx_debug_platform_resume(pid, thread);
}

// Resumes only `thread`, the others held: for one instruction past a breakpoint whose original byte is back, which no
// other thread may run through meanwhile. On Windows and x86-64 macOS the other threads are not held yet, and go on too.
HL_PRIM bool HL_NAME(__debug_resume_alone)( int pid, int thread ) {
	return hx_debug_platform_resume_alone(pid, thread);
}

HL_PRIM int64 HL_NAME(__debug_read_register)( int pid, int thread, int reg, bool is64 ) {
	return (int64)(int_val)hx_debug_platform_read_register(pid, thread, reg, is64);
}

HL_PRIM bool HL_NAME(__debug_write_register)( int pid, int thread, int reg, int64 value, bool is64 ) {
	return hx_debug_platform_write_register(pid, thread, reg, (void*)(int_val)value, is64);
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
