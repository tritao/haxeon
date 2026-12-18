package build.native;

import build.Sdk;
import compiler.core.UsageError;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/** Paths to CMake-compatible wrapper scripts around the pinned `zig` binary. */
typedef ZigWrappers = {
	final cc:String;
	final cxx:String;
	final ar:String;
	final ranlib:String;
}

/**
 * Locates and wraps the optional pinned Zig C/C++ toolchain (`haxeon setup zig`), installed under
 * `HAXEON_ZIG_HOME` or `.tools/zig` beside the checkout/SDK.
 */
class ZigToolchain {
	public static inline final VERSION = "0.14.1";

	/** Directory where `haxeon setup zig` installs Zig (`HAXEON_ZIG_HOME`, else `<source|sdk>/.tools/zig`). */
	public static function root(sdk:String):String {
		var env = Sys.getEnv("HAXEON_ZIG_HOME");
		if (env != null && env != "")
			return Path.normalize(env);
		var source = Sdk.source(sdk);
		var base = source != null ? source : sdk;
		return Path.normalize(Path.join([base, ".tools", "zig"]));
	}

	/** Path to the `zig` executable inside `root(sdk)`. */
	public static function executable(sdk:String):String
		return Path.join([root(sdk), isWindows() ? "zig.exe" : "zig"]);

	/** Whether the pinned Zig binary is installed on disk. */
	public static function isInstalled(sdk:String):Bool
		return FileSystem.exists(executable(sdk));

	/** Whether the user selected the Zig toolchain via `HAXEON_TOOLCHAIN=zig`. */
	public static function isRequestedByEnv():Bool {
		var value = Sys.getEnv("HAXEON_TOOLCHAIN");
		return value != null && value.toLowerCase() == "zig";
	}

	/**
	 * Ensures the thin CMake wrapper scripts (`zig-cc`, `zig-cxx`, `zig-ar`, `zig-ranlib`) exist inside
	 * `<root>/bin/` and returns their paths, or `null` when Zig is not installed.
	 */
	public static function ensureWrappers(sdk:String):Null<ZigWrappers> {
		var zig = executable(sdk);
		if (!FileSystem.exists(zig))
			return null;
		var binDir = Path.join([root(sdk), "bin"]);
		if (!FileSystem.exists(binDir))
			FileSystem.createDirectory(binDir);
		var ext = isWindows() ? ".cmd" : "";
		var cc = Path.join([binDir, "zig-cc" + ext]),
			cxx = Path.join([binDir, "zig-cxx" + ext]),
			ar = Path.join([binDir, "zig-ar" + ext]),
			ranlib = Path.join([binDir, "zig-ranlib" + ext]);
		writeWrapper(cc, zig, "cc");
		writeWrapper(cxx, zig, "c++");
		writeWrapper(ar, zig, "ar");
		writeWrapper(ranlib, zig, "ranlib");
		return {
			cc: cc,
			cxx: cxx,
			ar: ar,
			ranlib: ranlib
		};
	}

	/**
	 * CMake `-D` arguments selecting the installed Zig C/C++ toolchain, or a `UsageError` telling the user
	 * to run `haxeon setup zig` when it is not installed yet.
	 */
	public static function cmakeArguments(sdk:String, includeCxx:Bool = true):Array<String> {
		var wrappers = ensureWrappers(sdk);
		if (wrappers == null)
			throw new UsageError('Zig toolchain is not installed at ${root(sdk)}; install it with: haxeon setup zig');
		var args = ['-DCMAKE_C_COMPILER=${wrappers.cc}'];
		if (includeCxx)
			args.push('-DCMAKE_CXX_COMPILER=${wrappers.cxx}');
		args.push('-DCMAKE_AR=${wrappers.ar}');
		args.push('-DCMAKE_RANLIB=${wrappers.ranlib}');
		return args;
	}

	static function writeWrapper(path:String, zig:String, subcommand:String):Void {
		var content = isWindows() ? '@"${zig}" $subcommand %*\r\n' : '#!/bin/sh\nexec "${zig}" $subcommand "$@"\n';
		if (FileSystem.exists(path)) {
			try {
				if (File.getContent(path) == content)
					return;
			} catch (_:haxe.Exception) {}
		}
		File.saveContent(path, content);
		if (!isWindows())
			Sys.command("chmod", ["+x", path]);
	}

	static inline function isWindows():Bool
		return Sys.systemName() == "Windows";
}
