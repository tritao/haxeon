package build.native;

import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import platform.Target;
import platform.Target.TargetOs;
import project.Sdk;
import std.regex.Regex;

/**
 * How Haxeon runs CMake on a tree, whichever command builds it: the generator, the compilers, ccache with the environment it
 * keys compiles by, and the file CMake includes in the tree's projects. `environment` is for the configure and for every
 * build of the tree, as it is the compiles that read it.
 */
class CMakeInvocation {
	/** The generator: Ninja with the program the bootstrap pins, or nothing, which leaves CMake's default. */
	public final generator:Array<String>;

	/** The compilers and ccache as the launcher of their compiles, each as `-DNAME=value`. */
	public final toolchain:Array<String>;

	/** The variables ccache needs, empty without it (`NativeCompilerCache.environment`). */
	public final environment:Map<String, String>;

	function new(generator:Array<String>, toolchain:Array<String>, environment:Map<String, String>) {
		this.generator = generator;
		this.toolchain = toolchain;
		this.environment = environment;
	}

	/**
	 * The invocation for a tree built for `target` with the SDK at `home`. The directory that `directories`, the Haxeon project's
	 * and those of the sources, share is ccache's base. `ninja` is whether the tree uses Ninja (`NativeCMakeProvider.ninjaAvailable`),
	 * and `withCxx` whether it compiles C++, as CMake warns of a compiler that no project of the tree asks for.
	 */
	public static function forTree(target:Target, home:String, directories:Array<String>, ninja:Bool,
			withCxx:Bool = true):CMakeInvocation {
		var msvc = ninja && target.os == TargetOs.Windows;
		return create(home, directories, ninja, compilerArguments(home, msvc, withCxx), msvc, withCxx);
	}

	/**
	 * As `forTree`, for a C program, always with Ninja, and with the compiler named `compiler` (`zig` for the pinned Zig) or, for
	 * null, the one CMake or `HAXEON_TOOLCHAIN` chooses.
	 */
	public static function forCompiler(compiler:Null<String>, home:String,
			directories:Array<String>):CMakeInvocation {
		var zig = compiler == null ? ZigToolchain.isRequestedByEnv() : compiler.toLowerCase() == "zig",
			compilers = if (zig)
				ZigToolchain.cmakeArguments(home, false);
		else if (compiler == null)
			[];
		else
			['-DCMAKE_C_COMPILER=$compiler'];
		return create(home, directories, true, compilers, compiler == "cl", false);
	}

	/** As `forTree`, for a tree that `emcmake` configures, which gives CMake the compilers itself. */
	public static function forEmscripten(home:String, directories:Array<String>):CMakeInvocation
		return create(home, directories, true, [], false, true);

	static function create(home:String, directories:Array<String>, ninja:Bool, compilers:Array<String>, msvc:Bool,
			withCxx:Bool):CMakeInvocation {
		var ccache = compilerLauncher(home, msvc);
		return new CMakeInvocation(ninja ? ninjaArguments(home) : [],
			compilers.concat(launcherArguments(ccache, withCxx)),
			NativeCompilerCache.environment(ccache, directories));
	}

	/** `-G Ninja` with the pinned program; a bare `ninja` is left to CMake, which reads the setting as a file's path. */
	public static function ninjaArguments(home:String):Array<String> {
		var program = NativeCMakeProvider.ninjaExecutable(home);
		return ["-G", "Ninja"].concat(Paths.isAbsolute(program) ? ["-DCMAKE_MAKE_PROGRAM=" + program] : []);
	}

	/**
	 * The file CMake includes after each `project()` of a tree with native packages: it keeps frame pointers off Windows, for the
	 * sampling profiler, and instruments when asked (`cmake/haxeon-native.cmake`).
	 */
	public static function projectInclude(home:String):String
		return "-DCMAKE_PROJECT_INCLUDE=" + Paths.join([Sdk.cmakeDirectory(home), "haxeon-native.cmake"]);

	/**
	 * On a Windows host ccache is used for MSVC builds with Ninja only: the Visual Studio generator ignores compiler launchers,
	 * and other compilers built with there are not measured.
	 */
	public static function compilerLauncher(home:String, msvc:Bool):Null<String>
		return !HostSystem.isWindows() || msvc ? NativeCompilerCache.executable(home) : null;

	/** MSVC, as the Visual Studio generator would use, even when CC or CXX names another compiler; or Zig when it is asked for. */
	static function compilerArguments(home:String, msvc:Bool, withCxx:Bool):Array<String> {
		if (msvc)
			return ["-DCMAKE_C_COMPILER=cl"].concat(withCxx ? ["-DCMAKE_CXX_COMPILER=cl"] : []);
		return ZigToolchain.isRequestedByEnv() ? ZigToolchain.cmakeArguments(home, withCxx) : [];
	}

	static function launcherArguments(ccache:Null<String>, withCxx:Bool):Array<String> {
		var arguments = NativeCompilerCache.configureArguments(ccache);
		return withCxx ? arguments : arguments.filter(argument -> !argument.startsWith("-DCMAKE_CXX_"));
	}

	/**
	 * Deletes the CMake cache of `buildDirectory` when it was configured with Zig and this invocation is not, or the other way
	 * round. CMake keeps a tree's compilers when it is configured again without naming any, and forgets its other settings
	 * when it is given different ones.
	 */
	public function discardCacheOfOtherToolchain(buildDirectory:String):Void {
		var configured = cacheEntry(buildDirectory, "CMAKE_C_COMPILER");
		if (configured != null
			&& isZig(configured) != toolchain.any(argument -> isZig(argument)))
			HostFiles.deleteFile(cacheFile(buildDirectory));
	}

	static function isZig(compiler:String):Bool
		return Regex.compile("[/\\\\]zig-cc(\\.cmd)?$").unwrap().isMatch(compiler);

	/** The value of `name` in the CMake cache of `buildDirectory`, or null without the entry or the cache. */
	public static function cacheEntry(buildDirectory:String, name:String):Null<String> {
		var cache = cacheFile(buildDirectory);
		if (!HostFiles.exists(cache))
			return null;
		for (line in HostFiles.readText(cache).split("\n"))
			if (line.startsWith(name + ":"))
				{
				var setting = line.splitOnce("=");
				return (setting == null ? line : setting.after).trim();
			}
		return null;
	}

	static function cacheFile(buildDirectory:String):String
		return Paths.join([buildDirectory, "CMakeCache.txt"]);
}
