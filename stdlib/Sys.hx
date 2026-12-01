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
extern function sysTime():Float;

@:hlNative("haxeon_runtime", "__sys_monotonic_time")
extern function sysMonotonicTime():Float;

@:hlNative("std", "sys_cpu_time")
extern function sysCpuTime():Float;

@:hlNative("std", "sys_thread_cpu_time")
extern function sysThreadCpuTime():Float;

@:hlNative("std", "sys_process_memory")
extern function sysProcessMemory():Float;

#if !wasm
@:hlNative("haxeon_runtime", "__sys_get_cwd")
extern function sysGetCwd():String;

@:hlNative("haxeon_runtime", "__sys_full_path")
extern function sysFullPath(path:String):String;

@:hlNative("haxeon_runtime", "__sys_exe_path")
extern function sysExecutablePath():String;

@:hlNative("haxeon_runtime", "__sys_program_path")
extern function sysProgramPath():String;

@:hlNative("haxeon_runtime", "__sys_get_env")
extern function sysGetEnv(name:String):Null<String>;

@:hlNative("haxeon_runtime", "__sys_environment")
extern function sysEnvironment():Array<String>;

@:hlNative("haxeon_runtime", "__sys_system_name")
extern function sysSystemName():String;

@:hlNative("haxeon_runtime", "__sys_exists")
extern function sysExists(path:String):Bool;

@:hlNative("haxeon_runtime", "__sys_is_dir")
extern function sysIsDir(path:String):Bool;

@:hlNative("haxeon_runtime", "__sys_read_dir")
extern function sysReadDir(path:String):Array<String>;
#else
// Wasm has no host process: the path operations use the session's in-memory filesystem, the
// environment is empty, and there is no executable path.
function sysGetCwd():String
	return runtime.MemoryFileSystem.getCwd();

function sysFullPath(path:String):String
	return runtime.MemoryFileSystem.normalize(path);

function sysExecutablePath():String
	return "";

function sysProgramPath():String
	return "";

function sysGetEnv(name:String):Null<String>
	return null;

function sysEnvironment():Array<String>
	return [];

function sysSystemName():String
	return "Web";

function sysExists(path:String):Bool
	return runtime.MemoryFileSystem.exists(path);

function sysIsDir(path:String):Bool
	return runtime.MemoryFileSystem.isDirectory(path);

function sysReadDir(path:String):Array<String>
	return runtime.MemoryFileSystem.readDirectory(path);
#end

@:hlNative("std", "sys_getpid")
extern function sysGetPid():Int;

@:hlNative("std", "sys_exit")
extern function sysExit(code:Int):Void;

#if wasmgc
function sysArgs():Array<String>
	return [];
#else
@:hlNative("haxeon_runtime", "__sys_args")
extern function sysArgs():Array<String>;
#end

#if !wasm
@:hlNative("haxeon_runtime", "__sys_set_cwd")
extern function sysSetCwd(path:String):Bool;
#else
function sysSetCwd(path:String):Bool
	return runtime.MemoryFileSystem.setCwd(path);
#end

@:hlNative("haxeon_runtime", "__sys_put_env")
extern function sysPutEnv(name:String, value:String):Bool;

#if !wasm
@:hlNative("haxeon_runtime", "__sys_create_dir")
extern function sysCreateDir(path:String, mode:Int):Bool;

@:hlNative("haxeon_runtime", "__sys_remove_dir")
extern function sysRemoveDir(path:String):Bool;

@:hlNative("haxeon_runtime", "__sys_delete")
extern function sysDelete(path:String):Bool;

@:hlNative("haxeon_runtime", "__sys_rename")
extern function sysRename(path:String, newPath:String):Bool;
#else

/** `mkdir` semantics: the parent must already exist. The mode is ignored. */
function sysCreateDir(path:String, mode:Int):Bool
	return runtime.MemoryFileSystem.createDirectory(path, false);

function sysRemoveDir(path:String):Bool
	return runtime.MemoryFileSystem.deleteDirectory(path);

function sysDelete(path:String):Bool
	return runtime.MemoryFileSystem.deleteFile(path);

function sysRename(path:String, newPath:String):Bool
	return runtime.MemoryFileSystem.rename(path, newPath);
#end

@:hlNative("haxeon_runtime", "__sys_command")
extern function sysCommand(command:String):Int;

@:hlNative("std", "sys_sleep")
extern function sysSleep(seconds:Float):Void;

@:hlNative("std", "sys_get_char")
extern function sysGetChar(echo:Bool):Int;

#if wasm
function sysPrint(value:String):Void
	haxeon.wasm.HaxeonHost.print(value);
#else
@:hlNative("haxeon_runtime", "__sys_print")
extern function sysPrint(value:String):Void;
#end

#if wasm
function sysStdout():sys.io.FileOutput
	return sys.io.FileOutput.host(false);

function sysStderr():sys.io.FileOutput
	return sys.io.FileOutput.host(true);
#else
@:hlNative("haxeon_runtime", "__sys_stdout")
extern function sysStdoutHandle():hl.Abstract<"realtime_file_output">;

@:hlNative("haxeon_runtime", "__sys_stderr")
extern function sysStderrHandle():hl.Abstract<"realtime_file_output">;

function sysStdout():sys.io.FileOutput
	return new sys.io.FileOutput(sysStdoutHandle());

function sysStderr():sys.io.FileOutput
	return new sys.io.FileOutput(sysStderrHandle());

@:hlNative("haxeon_runtime", "__sys_stdin")
extern function sysStdinHandle():hl.Abstract<"realtime_file_input">;
#end

/** Supported host and process operations exposed through HashLink. */
class Sys {
	public static inline function time():Float
		return sysTime();

	/** Monotonic seconds from an unspecified epoch, for elapsed time and deadlines. */
	public static inline function monotonicTime():Float
		return sysMonotonicTime();

	public static inline function cpuTime():Float
		return sysCpuTime();

	public static inline function threadCpuTime():Float
		return sysThreadCpuTime();

	public static inline function processMemory():Float
		return sysProcessMemory();

	public static inline function getCwd():String
		return sysGetCwd();

	public static inline function fullPath(path:String):String
		return sysFullPath(path);

	/** Path of the loaded program (the .hl module on HashLink). */
	public static inline function programPath():String
		return sysProgramPath();

	public static inline function executablePath():String
		return sysExecutablePath();

	public static inline function getEnv(name:String):Null<String>
		return sysGetEnv(name);

	/** Returns a snapshot of the host process environment. */
	public static function environment():Map<String, String> {
		var result:Map<String, String> = new Map();
		for (entry in sysEnvironment()) {
			var separator = entry.indexOf("=");
			if (separator > 0)
				result.set(entry.substr(0, separator), entry.substr(separator + 1));
		}
		return result;
	}

	public static inline function systemName():String
		return sysSystemName();

	public static inline function exists(path:String):Bool
		return sysExists(path);

	public static inline function isDir(path:String):Bool
		return sysIsDir(path);

	public static inline function readDir(path:String):Array<String>
		return sysReadDir(path);

	public static inline function getPid():Int
		return sysGetPid();

	/** Ends the process with an exit code, without returning. */
	public static inline function exit(code:Int):Void
		sysExit(code);

	public static inline function args():Array<String>
		return sysArgs();

	public static inline function setCwd(path:String):Bool
		return sysSetCwd(path);

	public static inline function putEnv(name:String, value:String):Bool
		return sysPutEnv(name, value);

	public static inline function createDir(path:String, mode:Int):Bool
		return sysCreateDir(path, mode);

	public static inline function removeDir(path:String):Bool
		return sysRemoveDir(path);

	public static inline function delete(path:String):Bool
		return sysDelete(path);

	public static inline function rename(path:String, newPath:String):Bool
		return sysRename(path, newPath);

	/**
	 * Runs `command`, with `args` as exactly its arguments. The runtime hands the line to the shell (cmd.exe on Windows),
	 * so as in Haxe's HashLink target the Windows line is quoted for the C runtime's parser and has cmd.exe's meta
	 * characters escaped with "^", which cmd.exe removes again.
	 */
	public static function command(command:String, ?args:Array<String>):Int {
		if (args == null)
			return sysCommand(command);
		if (systemName() == "Windows")
			return sysCommand([for (part in [command.split("/").join("\\")].concat(args)) haxe.SysTools.quoteWinArg(part, true)].join(" "));
		if (args.length == 0)
			return sysCommand(command);
		var parts = [command];
		for (argument in args)
			parts.push(quoteCommandArgument(argument));
		return sysCommand(parts.join(" "));
	}

	static function quoteCommandArgument(value:String):String {
		var argument = value == null ? "" : value;
		return "'" + argument.split("'").join("'\\''") + "'";
	}

	public static inline function sleep(seconds:Float):Void
		sysSleep(seconds);

	public static inline function getChar(echo:Bool):Int
		return sysGetChar(echo);

	public static inline function print(value:Dynamic):Void
		sysPrint(Std.string(value));

	public static inline function println(value:Dynamic):Void
		sysPrint(Std.string(value) + "\n");

	public static inline function stdout():sys.io.FileOutput
		return sysStdout();

	public static inline function stderr():sys.io.FileOutput
		return sysStderr();

	public static function stdin():sys.io.FileInput {
		#if wasm
		return new sys.io.FileInput();
		#else
		return new sys.io.FileInput(sysStdinHandle());
		#end
	}
}
