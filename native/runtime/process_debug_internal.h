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
/* Internal contract between runtime.ProcessDebug's HashLink bindings (`process_debug.c`) and the operating system backends
   (`process_debug_linux.c`, `process_debug_macos.c`, `process_debug_win32.c`), of which the build compiles one. */
#ifndef HX_PROCESS_DEBUG_INTERNAL_H
#define HX_PROCESS_DEBUG_INTERNAL_H

#include "runtime.h"

HX_INTERNAL bool hx_debug_platform_start( int pid );
HX_INTERNAL bool hx_debug_platform_stop( int pid );
HX_INTERNAL bool hx_debug_platform_alive( int pid );
HX_INTERNAL bool hx_debug_platform_breakpoint( int pid );
HX_INTERNAL bool hx_debug_platform_read( int pid, int64 address, vbyte *buffer, int size );
HX_INTERNAL bool hx_debug_platform_write( int pid, int64 address, vbyte *buffer, int size );
HX_INTERNAL bool hx_debug_platform_flush( int pid, int64 address, int size );
HX_INTERNAL int hx_debug_platform_wait( int pid, int *thread, int timeout );
HX_INTERNAL bool hx_debug_platform_resume( int pid, int thread );
HX_INTERNAL bool hx_debug_platform_resume_alone( int pid, int thread );
HX_INTERNAL void *hx_debug_platform_read_register( int pid, int thread, int reg, bool is64 );
HX_INTERNAL bool hx_debug_platform_write_register( int pid, int thread, int reg, void *value, bool is64 );

#endif
