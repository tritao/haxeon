package runtime;

#if wasm
#error "runtime.ProcessDebug is not available on Wasm: it debugs native processes"
#end

import runtime.RawBytes;
import std.bytes.Bytes;

/**
 * Host bindings for debugging another process (`native/runtime/process_debug.c`): the debug adapter's (`editor.debug`), kept in
 * `stdlib/` so `src/` binds no natives. One process at a time, and always from the thread that started it: the systems tie a
 * debugged process to the thread that attached. x64 and ARM64 Linux, x64 Windows and macOS; elsewhere `start` answers false.
 */
class ProcessDebug {
	/** Whether this machine, and so any process it debugs, is a 64-bit ARM. */
	public static inline function isArm64():Bool
		return nativeIsArm64();

	/** Attaches to the process `pid` and stops it. */
	public static inline function start(pid:Int):Bool
		return nativeStart(pid);

	/** Detaches from the process, which goes on. */
	public static inline function stop(pid:Int):Bool
		return nativeStop(pid);

	/** Whether the process has not ended; one killed while stopped is not heard of otherwise until it is resumed. */
	public static inline function alive(pid:Int):Bool
		return nativeAlive(pid);

	/** Asks the running process to stop. */
	public static inline function breakpoint(pid:Int):Bool
		return nativeBreakpoint(pid);

	/** Reads `size` bytes at `address` of the process into the start of `buffer`. */
	public static function read(pid:Int, address:Int64, buffer:Bytes, size:Int):Bool {
		if (size < 0 || size > buffer.length)
			throw new Exception("The size is outside the buffer");
		return nativeRead(pid, address, buffer.getData(), size);
	}

	/** Writes the first `size` bytes of `buffer` at `address` of the process, its code included. */
	public static function write(pid:Int, address:Int64, buffer:Bytes, size:Int):Bool {
		if (size < 0 || size > buffer.length)
			throw new Exception("The size is outside the buffer");
		return nativeWrite(pid, address, buffer.getData(), size);
	}

	/** Makes the processor see code written at `address`. */
	public static inline function flush(pid:Int, address:Int64, size:Int):Bool
		return nativeFlush(pid, address, size);

	/**
	 * Waits up to `timeout` milliseconds for the process to stop or end, and writes the thread that stopped into the first 4 bytes of
	 * `thread`: -1 nothing yet, 0 ended, 1 a breakpoint, 2 a single step, 3 a fault, 4 an event that needs nothing, 5 a stack overflow, 6 the stop `breakpoint`
	 * asked for (Linux; elsewhere it is reported as a breakpoint).
	 */
	public static function wait(pid:Int, thread:Bytes, timeout:Int):Int {
		if (thread.length < 4)
			throw new Exception("The thread's buffer is too short");
		return nativeWait(pid, thread.getData(), timeout);
	}

	/** Lets the stopped process go on. */
	public static inline function resume(pid:Int, thread:Int):Bool
		return nativeResume(pid, thread);

	/** Lets only `thread` go on, the others held, on Linux; elsewhere as `resume`. */
	public static inline function resumeAlone(pid:Int, thread:Int):Bool
		return nativeResumeAlone(pid, thread);

	/** The register numbered `register` (`editor.debug.Api.Register`) of a stopped thread, or 0 where there is none. */
	public static inline function readRegister(pid:Int, thread:Int, register:Int, is64:Bool):Int64
		return nativeReadRegister(pid, thread, register, is64);

	/** Sets a register of a stopped thread. */
	public static inline function writeRegister(pid:Int, thread:Int, register:Int, value:Int64, is64:Bool):Bool
		return nativeWriteRegister(pid, thread, register, value, is64);

	@:hlNative("haxeon_runtime", "__debug_is_arm64")
	static function nativeIsArm64():Bool
		return false;

	@:hlNative("haxeon_runtime", "__debug_start")
	static function nativeStart(pid:Int):Bool
		return false;

	@:hlNative("haxeon_runtime", "__debug_stop")
	static function nativeStop(pid:Int):Bool
		return false;

	@:hlNative("haxeon_runtime", "__debug_alive")
	static function nativeAlive(pid:Int):Bool
		return false;

	@:hlNative("haxeon_runtime", "__debug_breakpoint")
	static function nativeBreakpoint(pid:Int):Bool
		return false;

	@:hlNative("haxeon_runtime", "__debug_read")
	static function nativeRead(pid:Int, address:Int64, buffer:RawBytes, size:Int):Bool
		return false;

	@:hlNative("haxeon_runtime", "__debug_write")
	static function nativeWrite(pid:Int, address:Int64, buffer:RawBytes, size:Int):Bool
		return false;

	@:hlNative("haxeon_runtime", "__debug_flush")
	static function nativeFlush(pid:Int, address:Int64, size:Int):Bool
		return false;

	@:hlNative("haxeon_runtime", "__debug_wait")
	static function nativeWait(pid:Int, thread:RawBytes, timeout:Int):Int
		return 0;

	@:hlNative("haxeon_runtime", "__debug_resume")
	static function nativeResume(pid:Int, thread:Int):Bool
		return false;

	@:hlNative("haxeon_runtime", "__debug_resume_alone")
	static function nativeResumeAlone(pid:Int, thread:Int):Bool
		return false;

	@:hlNative("haxeon_runtime", "__debug_read_register")
	static function nativeReadRegister(pid:Int, thread:Int, register:Int, is64:Bool):Int64
		return 0;

	@:hlNative("haxeon_runtime", "__debug_write_register")
	static function nativeWriteRegister(pid:Int, thread:Int, register:Int, value:Int64, is64:Bool):Bool
		return false;
}
