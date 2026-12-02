package std.process;

#if wasm
#error "std.process is not available on Wasm: a Wasm module has no process environment of its own"
#end
import std.fs.Path;

@:hlNative("haxeon_runtime", "__sys_args")
internal extern function nativeArguments():Array<String>;

@:hlNative("haxeon_runtime", "__sys_get_env")
internal extern function nativeVariable(name:String):Null<String>;

@:hlNative("haxeon_runtime", "__sys_environment")
internal extern function nativeVariables():Array<String>;

@:hlNative("haxeon_runtime", "__sys_put_env")
internal extern function nativeSetVariable(name:String, value:Null<String>):Bool;

@:hlNative("haxeon_runtime", "__sys_exe_path")
internal extern function nativeExecutablePath():String;

@:hlNative("haxeon_runtime", "__sys_program_path")
internal extern function nativeProgramPath():String;

@:hlNative("haxeon_runtime", "__sys_system_name")
internal extern function nativeSystemName():String;

@:hlNative("haxeon_runtime", "__sys_operating_system")
internal extern function nativeOperatingSystem():Int;
@:hlNative("std", "sys_getpid")
internal extern function nativeId():Int;

@:hlNative("std", "sys_exit")
internal extern function nativeExit(code:Int):Void;

/**
 * This process: the arguments it was started with, its environment variables (which the children it starts inherit),
 * its executable and its id. The working directory is `std.fs.Files.workingDirectory`.
 */
class Environment {
	/** The arguments the program was started with, without the program's own path. */
	public static function arguments():Array<String>
		return nativeArguments();

	/** The value of the environment variable `name`, or null when it is not set. */
	public static function variable(name:String):Null<String>
		return nativeVariable(checkedName(name));

	/** Every environment variable, by name. */
	public static function variables():Map<String, String> {
		var result:Map<String, String> = [];
		for (entry in nativeVariables()) {
			// A Windows entry such as "=C:" (a drive's directory) starts with its separator; it is not a variable.
			var separator = entry.isEmpty() ? null : entry.find("=", entry.indexAfter(entry.startIndex()));
			if (separator != null)
				result.set(entry.slice(entry.startIndex(), separator), entry.slice(entry.indexAfter(separator)));
		}
		return result;
	}

	/** Sets the environment variable `name` to `value`, for this process and the children it starts from now on. */
	public static function setVariable(name:String, value:String):Void {
		if (value == null)
			throw new Exception('std.process.Environment: the value of "$name" is null');
		if (!nativeSetVariable(checkedName(name), value))
			throw new Exception('std.process.Environment: "$name" could not be set');
	}

	/** Removes the environment variable `name`; removing one that is not set does nothing. */
	public static function removeVariable(name:String):Void
		if (!nativeSetVariable(checkedName(name), null))
			throw new Exception('std.process.Environment: "$name" could not be removed');

	/** The path of the program's executable (the HashLink VM, for a program it runs). */
	public static function executablePath():Path
		return Path.of(nativeExecutablePath());

	/**
	 * The program that runs: its `.hl` module on the HashLink VM, or the executable a program compiled ahead of time is.
	 * Starting `executablePath()` with it (when the two differ) runs the program again.
	 */
	public static function programPath():Path
		return Path.of(nativeProgramPath());

	/** The operating system the program runs on. */
	public static function operatingSystem():OperatingSystem
		return switch nativeOperatingSystem() {
			case 0: Windows;
			case 1: MacOs;
			case 2: Ios;
			case 3: Linux;
			case 4: Android;
			case 5: Bsd;
			case _: Unknown;
		};

	/**
	 * The directory for temporary files, as the system names it: on Windows the first of the `TMP`, `TEMP` and `USERPROFILE`
	 * variables that is set, as `GetTempPath` reads them; elsewhere `TMPDIR`, or `/tmp`. The directory may not exist.
	 */
	public static function temporaryDirectory():Path {
		var names = operatingSystem() == Windows ? ["TMP", "TEMP", "USERPROFILE"] : ["TMPDIR"];
		for (name in names) {
			var value = nativeVariable(name);
			if (value != null && !value.isEmpty())
				return Path.of(value);
		}
		return Path.of(operatingSystem() == Windows ? "C:/Windows/Temp" : "/tmp");
	}

	/** The process's id. */
	public static function id():Int
		return nativeId();

	/** Ends the process with exit code `code`, without returning. */
	public static function exit(code:Int):Void
		nativeExit(code);

	/** Whether variable names are compared ignoring case, as on Windows. */
	internal static function namesIgnoreCase():Bool
		return nativeSystemName() == "Windows";

	/**
	 * Whether `name` can name a variable: not empty, and no `=`, which ends a name, but on Windows as its first character
	 * (the system's own `=C:`, a drive's working directory).
	 */
	internal static function isName(name:Null<String>):Bool
		return name != null && !name.isEmpty()
			&& name.find("=", nativeSystemName() == "Windows" ? name.indexAfter(name.startIndex()) : name.startIndex())
			== null;

	static function checkedName(name:String):String {
		if (!isName(name))
			throw new Exception('std.process.Environment: "$name" is not a variable name');
		return name;
	}
}
