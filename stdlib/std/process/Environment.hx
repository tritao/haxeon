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

@:hlNative("haxeon_runtime", "__process_leave_session")
internal extern function nativeLeaveSession():Void;

@:hlNative("haxeon_runtime", "__process_running")
internal extern function nativeRunning(id:Int):Bool;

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
			throw new Exception('the value of the environment variable "$name" is null');
		if (!nativeSetVariable(checkedName(name), value))
			throw new Exception('the environment variable "$name" could not be set');
	}

	/** Removes the environment variable `name`; removing one that is not set does nothing. */
	public static function removeVariable(name:String):Void
		if (!nativeSetVariable(checkedName(name), null))
			throw new Exception('the environment variable "$name" could not be removed');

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

	/**
	 * The directory where the user's programs keep their configuration, as the system names it: on Windows `APPDATA`; on macOS
	 * and iOS `Library/Application Support` in `HOME`; elsewhere `XDG_CONFIG_HOME` when it is an absolute path, else `.config`
	 * in `HOME`. A program keeps its own files in a directory of its name beneath it. Null when the variable it needs is unset or
	 * empty. The directory may not exist.
	 */
	public static function configurationDirectory():Null<Path> {
		switch operatingSystem() {
			case Windows:
				return pathVariable("APPDATA");
			case MacOs, Ios:
				var home = pathVariable("HOME");
				return home == null ? null : home.join("Library/Application Support");
			case _:
				var configured = pathVariable("XDG_CONFIG_HOME");
				if (configured != null && configured.isAbsolute())
					return configured;
				var home = pathVariable("HOME");
				return home == null ? null : home.join(".config");
		}
	}

	/**
	 * The directory where the user's programs keep caches, files they can make again, as the system names it: on Windows
	 * `LOCALAPPDATA`; on macOS and iOS `Library/Caches` in `HOME`; elsewhere `XDG_CACHE_HOME` when it is an absolute path, else
	 * `.cache` in `HOME`. A program keeps its own files in a directory of its name beneath it. Null when the variable it needs is
	 * unset or empty. The directory may not exist.
	 */
	public static function cacheDirectory():Null<Path> {
		switch operatingSystem() {
			case Windows:
				return pathVariable("LOCALAPPDATA");
			case MacOs, Ios:
				var home = pathVariable("HOME");
				return home == null ? null : home.join("Library/Caches");
			case _:
				var configured = pathVariable("XDG_CACHE_HOME");
				if (configured != null && configured.isAbsolute())
					return configured;
				var home = pathVariable("HOME");
				return home == null ? null : home.join(".cache");
		}
	}

	/** The variable `name` as a path, or null when it is unset or empty. */
	static function pathVariable(name:String):Null<Path> {
		var value = nativeVariable(name);
		return value == null || value.isEmpty() ? null : Path.of(value);
	}

	/** The process's id. */
	public static function id():Int
		return nativeId();

	/**
	 * Whether a process with id `id` is running: true too when one exists that this process may not look at. An id is
	 * reused once its process ends, so this says only that some process has it.
	 */
	public static function isRunning(id:Int):Bool
		return nativeRunning(id);

	/**
	 * Makes the process leave the session and process group it was started in, so that stopping the program that started
	 * it, such as a build that stops its whole group when it ends, does not stop it too: for a process meant to outlive its
	 * starter. Nothing on Windows, where a detached child starts in a group of its own.
	 */
	public static function leaveSession():Void
		nativeLeaveSession();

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
			throw new Exception('"$name" is not an environment variable name');
		return name;
	}
}
