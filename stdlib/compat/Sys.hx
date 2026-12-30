/*
 * Copyright (C)2005-2019 Haxe Foundation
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
 * FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 * IN THE SOFTWARE.
 */
@:hlNative("std", "sys_time")
internal extern function sysTime():Float;

@:hlNative("haxeon_runtime", "__sys_monotonic_time")
internal extern function sysMonotonicTime():Float;

@:hlNative("std", "sys_cpu_time")
internal extern function sysCpuTime():Float;

@:hlNative("std", "sys_thread_cpu_time")
internal extern function sysThreadCpuTime():Float;

@:hlNative("std", "sys_process_memory")
internal extern function sysProcessMemory():Float;

#if !wasm
@:hlNative("haxeon_runtime", "__sys_get_cwd")
internal extern function sysGetCwd():String;

/** std.fs's native, bound here too so a program that uses Sys does not load std.fs. */
@:hlNative("haxeon_runtime", "__fs_absolute")
internal extern function sysFullPath(path:String):String;

@:hlNative("haxeon_runtime", "__sys_exe_path")
internal extern function sysExecutablePath():String;

@:hlNative("haxeon_runtime", "__sys_program_path")
internal extern function sysProgramPath():String;

@:hlNative("haxeon_runtime", "__sys_get_env")
internal extern function sysGetEnv(name:String):Null<String>;

@:hlNative("haxeon_runtime", "__sys_environment")
internal extern function sysEnvironment():Array<String>;

@:hlNative("haxeon_runtime", "__sys_system_name")
internal extern function sysSystemName():String;
#else
// Wasm has no host process: the path operations use the session's in-memory filesystem, the
// environment is empty, and there is no executable path.
internal function sysGetCwd():String
	return runtime.MemoryFileSystem.getCwd();

internal function sysFullPath(path:String):String
	return runtime.MemoryFileSystem.normalize(path);

internal function sysExecutablePath():String
	return "";

internal function sysProgramPath():String
	return "";

internal function sysGetEnv(name:String):Null<String>
	return null;

internal function sysEnvironment():Array<String>
	return [];

internal function sysSystemName():String
	return "Web";
#end

@:hlNative("std", "sys_getpid")
internal extern function sysGetPid():Int;

@:hlNative("std", "sys_exit")
internal extern function sysExit(code:Int):Void;

#if wasmgc
// The host's arguments are strings in linear memory, which a Wasm GC program does not have.
internal function sysArgs():Array<String>
	return [];
#elseif wasm
internal function sysArgs():Array<String>
	return [for (index in 0...runtime.wasm.HaxeonHost.argument_count()) runtime.wasm.HaxeonHost.argument(index)];
#else
@:hlNative("haxeon_runtime", "__sys_args")
internal extern function sysArgs():Array<String>;
#end

#if !wasm
@:hlNative("haxeon_runtime", "__sys_set_cwd")
internal extern function sysSetCwd(path:String):Bool;
#else
internal function sysSetCwd(path:String):Bool
	return runtime.MemoryFileSystem.setCwd(path);
#end

#if !wasm
@:hlNative("haxeon_runtime", "__sys_put_env")
internal extern function sysPutEnv(name:String, value:Null<String>):Bool;

@:hlNative("haxeon_runtime", "__sys_command")
internal extern function sysCommand(command:String):Int;
#else
// Wasm has no process environment to set, and no shell to run a command in.
internal function sysPutEnv(name:String, value:Null<String>):Bool
	return false;

internal function sysCommand(command:String):Int
	throw new Exception('Sys.command: a Wasm module has no shell to run "$command" in');
#end

@:hlNative("std", "sys_sleep")
internal extern function sysSleep(seconds:Float):Void;

@:hlNative("std", "sys_get_char")
internal extern function sysGetChar(echo:Bool):Int;

#if wasm
internal function sysPrint(value:String):Void
	runtime.wasm.HaxeonHost.print(value);
#else
internal function sysPrint(value:String):Void
	__sys_print(value);
#end

/** The process and its host: time, environment, files and directories, the console, and running commands. */
class Sys {
	/**
	 * The current time, in seconds since the Unix epoch, with a fractional part. It follows the system clock, which can
	 * jump: measure elapsed time with `monotonicTime`.
	 */
	public static inline function time():Float
		return sysTime();

	/** Monotonic seconds from an unspecified epoch, for elapsed time and deadlines. */
	public static inline function monotonicTime():Float
		return sysMonotonicTime();

	/** The CPU time the process has used, user and system, in seconds. */
	public static inline function cpuTime():Float
		return sysCpuTime();

	/** The CPU time the calling thread has used, in seconds. */
	public static inline function threadCpuTime():Float
		return sysThreadCpuTime();

	/**
	 * The process's resident memory (its working set), in bytes, on Windows; 0 on the other platforms, which do not
	 * report it.
	 */
	public static inline function processMemory():Float
		return sysProcessMemory();

	/** The working directory, as an absolute path. On Wasm it is the session's in-memory filesystem's. */
	public static inline function getCwd():String
		return sysGetCwd();

	/** `path` as an absolute, normalized path, resolved against the working directory. */
	public static inline function fullPath(path:String):String
		return sysFullPath(path);

	/** Path of the loaded program (the .hl module on HashLink). */
	public static inline function programPath():String
		return sysProgramPath();

	/**
	 * The path of the executable running the program: the VM on HashLink, the app's own executable when it embeds one.
	 * Empty on Wasm.
	 */
	public static inline function executablePath():String
		return sysExecutablePath();

	/**
	 * The value of the environment variable `name`, or null when it is not set. Always null on Wasm, which has no
	 * environment.
	 */
	public static inline function getEnv(name:String):Null<String>
		return sysGetEnv(name);

	/** Returns a snapshot of the host process environment. */
	public static function environment():Map<String, String> {
		var result:Map<String, String> = new Map();
		for (entry in sysEnvironment()) {
			var separator = entry.utf8Bytes().indexOf("=");
			if (separator > 0)
				result.set(entry.utf8Bytes().take(separator), entry.utf8Bytes().drop(separator + 1));
		}
		return result;
	}

	/**
	 * The operating system: `"Windows"`, `"Mac"` (iOS too), `"Linux"` (Android too), `"BSD"`, or `"Unknown"`; `"Web"` on
	 * Wasm.
	 */
	public static inline function systemName():String
		return sysSystemName();

	/** The process's id. */
	public static inline function getPid():Int
		return sysGetPid();

	/** Ends the process with an exit code, without returning. */
	public static inline function exit(code:Int):Void
		sysExit(code);

	/** The arguments the program was started with, without the program's own path. */
	public static inline function args():Array<String>
		return sysArgs();

	/** Makes `path` the working directory. Returns whether it could. */
	public static inline function setCwd(path:String):Bool
		return sysSetCwd(path);

	/**
	 * Sets the environment variable `name` to `value` for this process and those it starts. Returns whether it could:
	 * never on Wasm, which has no process environment.
	 */
	public static inline function putEnv(name:String, value:String):Bool
		return sysPutEnv(name, value);

	/**
	 * Runs `command` through the system's shell and waits for it, returning its exit code. Each of `args` reaches the
	 * command as one argument; without them, `command` is passed to the shell as written. On Unix, when `args` is
	 * supplied (even when empty), `command` and each argument are quoted with `haxe.SysTools.quoteUnixArg`. On Windows,
	 * as in Haxe's HashLink target, the program and each argument are quoted for the C runtime's parser and have
	 * `cmd.exe`'s metacharacters escaped with `"^"`, which `cmd.exe` removes again. Note that `cmd.exe` cannot reliably
	 * transport embedded `\r` or `\n` characters in arguments, and invoking `.bat`/`.cmd` scripts subjects arguments to
	 * an extra shell parsing pass (including `%VAR%` expansion). Prefer `std.process.Command` (or `sys.io.Process`) to
	 * start a program without a shell or to capture its output. Throws on Wasm, which has no shell.
	 */
	public static function command(command:String, ?args:Array<String>):Int {
		if (args == null)
			return sysCommand(command);
		if (systemName() == "Windows") {
			var parts = [haxe.SysTools.quoteWinArg(command.split("/").join("\\"), true)];
			for (argument in args)
				parts.push(haxe.SysTools.quoteWinArg(argument == null ? "" : argument, true));
			return sysCommand(parts.join(" "));
		}
		var parts = [haxe.SysTools.quoteUnixArg(command)];
		for (argument in args)
			parts.push(haxe.SysTools.quoteUnixArg(argument == null ? "" : argument));
		return sysCommand(parts.join(" "));
	}

	/** Suspends the calling thread for `seconds`. */
	public static inline function sleep(seconds:Float):Void
		sysSleep(seconds);

	/**
	 * Reads one character from the terminal without waiting for a line, echoing it when `echo` is true, and returns its
	 * code.
	 */
	public static inline function getChar(echo:Bool):Int
		return sysGetChar(echo);

	/** Writes `value`, as `Std.string` gives it, to the standard output. */
	public static inline function print(value:Dynamic):Void
		sysPrint(Std.string(value));

	/** Writes `value`, as `Std.string` gives it, and a newline to the standard output. */
	public static inline function println(value:Dynamic):Void
		sysPrint(Std.string(value) + "\n");

	/** The standard output, to write to as a stream: `std.io.Stdio.stdout()` as Haxe's API has it. */
	public static function stdout():haxe.io.Output
		return new sys.io.FileOutput(std.io.Stdio.stdout(), null);

	/** The standard error output, to write to as a stream: `std.io.Stdio.stderr()` as Haxe's API has it. */
	public static function stderr():haxe.io.Output
		return new sys.io.FileOutput(std.io.Stdio.stderr(), null);

	/**
	 * The standard input, to read from as a stream: `std.io.Stdio.stdin()` as Haxe's API has it. It is one stream for the
	 * whole program, since it holds what it has read ahead.
	 */
	public static function stdin():haxe.io.Input {
		var stream = stdinStream;
		if (stream == null) {
			stdinLock.acquire();
			stream = stdinStream;
			if (stream == null) {
				stream = new sys.io.FileInput(std.io.Stdio.stdin(), null);
				stdinStream = stream;
			}
			stdinLock.release();
		}
		return stream;
	}

	/*
	 * Made the first time it is asked for, under `stdinLock`, as std.io.Stdio makes its streams: not at startup, which would
	 * keep the input stream and its reader in every program that prints.
	 */
	static final stdinLock = new std.thread.Mutex();
	static var stdinStream:Null<sys.io.FileInput>;
}
