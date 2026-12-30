package compiler.core;

#if !wasm
import std.process.Environment;
import std.process.OperatingSystem;
#end

/**
 * Cross-target process environment helpers for compiler code that also runs on Wasm,
 * where `std.process` is unavailable.
 */
class HostEnv {
	/** The value of the environment variable `name`, or null when unset or on Wasm. */
	public static inline function variable(name:String):Null<String> {
		#if wasm
		return null;
		#else
		return Environment.variable(name);
		#end
	}

	/** Whether the host operating system is Windows (always false on Wasm). */
	public static inline function isWindows():Bool {
		#if wasm
		return false;
		#else
		return Environment.operatingSystem() == OperatingSystem.Windows;
		#end
	}

	/** Path to the running compiler program, or `""` on Wasm. */
	public static inline function programPath():String {
		#if wasm
		return "";
		#else
		return Environment.programPath().toString();
		#end
	}
}
