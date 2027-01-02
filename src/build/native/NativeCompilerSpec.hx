package build.native;

import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import platform.Target;
import platform.Target.TargetAbi;
import platform.Target.TargetArch;
import platform.Target.TargetOs;
import std.process.Environment;

/**
 * What the direct Ninja emitters (`AotNinjaBuilder`, `NativeHxonNinja`) agree on: which tools compile and link, how a
 * dialect spells defines, include directories and compile rules, and the flags and system libraries of
 * `cmake/sdk/HaxeonTarget.cmake`.
 */
class NativeCompilerSpec {
	/** `HAXEON_C_MODULE_OPTIONS` with MSVC's `cl` or `clang-cl`. */
	public static final AOT_MSVC_FLAGS = ["/Z7", "/w"];

	/** What `clang-cl` adds to `AOT_MSVC_FLAGS`. */
	public static final AOT_CLANG_CL_FLAGS = [
		"-gline-tables-only",
		"/clang:-fwrapv",
		"/clang:-fno-strict-aliasing",
		"/clang:-fno-optimize-sibling-calls",
		"/clang:-ffp-contract=off",
		"/clang:-fno-math-errno"
	];

	/** `HAXEON_C_MODULE_OPTIONS` with GCC, Clang or Zig. */
	public static final AOT_GNU_FLAGS = [
		"-g1",
		"-fwrapv",
		"-fno-strict-aliasing",
		"-fno-optimize-sibling-calls",
		"-ffp-contract=off",
		"-fno-math-errno",
		"-fvisibility=hidden",
		"-w"
	];

	/** What GCC adds to `AOT_GNU_FLAGS`. */
	public static final AOT_GCC_FLAGS = ["-fno-crossjumping", "-fno-tree-slp-vectorize"];

	/** What GCC for AArch64 adds to `AOT_GCC_FLAGS`. */
	public static final AOT_GCC_ARM64_FLAGS = ["-fno-schedule-fusion"];

	/** Linker flag for an ELF program or library to find the libraries beside it, escaped for Ninja and the shell. */
	public static inline final ORIGIN_RPATH = "-Wl,-rpath,'$$ORIGIN'";

	/**
	 * The flags of generated C and the SDK sources compiled with it, apart from language standard and optimization.
	 *
	 * These are the only debug-information flags a compile gets (ADR 0026), as `HaxeonTarget.cmake` says for CMake:
	 *
	 * | Tools                    | release                       | development, optimized-debug |
	 * | ------------------------ | ----------------------------- | ---------------------------- |
	 * | GCC, Clang, Zig          | `-g1`                         | `-g`                         |
	 * | `clang-cl`               | `/Z7` `-gline-tables-only`    | `/Z7`                        |
	 * | MSVC `cl`                | `/Z7`                         | `/Z7`                        |
	 *
	 * A release build keeps line tables and inline records, which the stack traces read. With `fullDebugInfo`, a
	 * development or an optimized-debug build, it has all of it, the variables and types a debugger shows. `/Z7` is full by
	 * itself: only `-gline-tables-only` reduces it.
	 */
	public static function aotModuleFlags(msvc:Bool, clang:Bool, arch:TargetArch,
			fullDebugInfo:Bool):Array<String> {
		var flags:Array<String>;
		if (msvc)
			flags = clang ? AOT_MSVC_FLAGS.concat(AOT_CLANG_CL_FLAGS) : AOT_MSVC_FLAGS.copy();
		else if (clang)
			flags = AOT_GNU_FLAGS.copy();
		else {
			flags = AOT_GNU_FLAGS.concat(AOT_GCC_FLAGS);
			if (arch == TargetArch.Arm64)
				flags = flags.concat(AOT_GCC_ARM64_FLAGS);
		}
		return !fullDebugInfo
			? flags : [for (flag in flags) if (flag != "-gline-tables-only") flag == "-g1" ? "-g" : flag];
	}

	/** `HAXEON_VM_SYSTEM_LIBRARIES`, as `NinjaWriter.formatSysLibs` takes them. */
	public static function vmSystemLibraries(os:TargetOs):Array<String>
		return switch os {
			case Windows: ["advapi32", "bcrypt", "ws2_32", "user32", "winmm", "dbghelp", "dxguid"];
			case MacOS: ["dl", "m", "pthread", "framework:CoreServices"];
			case _: ["dl", "m", "pthread"];
		};

	/** Whether the target's tools take MSVC command lines; Zig never does. */
	public static function targetsMsvc(target:Target, zigActive:Bool):Bool
		return target.os == TargetOs.Windows && target.abi == TargetAbi.Msvc && !zigActive;

	/** The installed Zig toolchain's wrappers, or a `UsageError` saying how to install it. */
	public static function requireZig(sdk:String):ZigToolchain.ZigWrappers {
		var wrappers = ZigToolchain.ensureWrappers(sdk);
		if (wrappers == null)
			throw new UsageError('Zig toolchain is not installed at ${ZigToolchain.root(sdk)}; install it with: haxeon setup zig');
		return wrappers;
	}

	/** The C compiler: `overrideName`, else Zig's when selected, else `CC`, else the target's usual one. */
	public static function resolveCompiler(overrideName:Null<String>, target:Target, sdk:String,
			zigActive:Bool):String {
		if (overrideName != null && overrideName != "")
			return overrideName;
		if (zigActive)
			return requireZig(sdk).cc;
		var envCc = Environment.variable("CC");
		if (envCc != null && envCc != "")
			return envCc;
		if (targetsMsvc(target, false))
			return "cl";
		return target.os == TargetOs.MacOS ? "clang" : "cc";
	}

	/** The C++ driver that links what `cc` compiled, when some of it is C++. */
	public static function resolveCxxLinker(cc:String, target:Target, sdk:String, zigActive:Bool):String {
		if (zigActive)
			return requireZig(sdk).cxx;
		var envCxx = Environment.variable("CXX");
		if (envCxx != null && envCxx != "")
			return envCxx;
		if (cc.endsWith("clang"))
			return cc + "++";
		if (cc.endsWith("gcc"))
			return cc.removeSuffix("gcc") + "g++";
		return target.os == TargetOs.MacOS ? "clang++" : "c++";
	}

	public static function isMsvcCompiler(cc:String):Bool {
		var base = compilerName(cc);
		return base == "cl" || base == "clang-cl";
	}

	/** Whether `cc` is Clang, by its name or else by what `--version` says. */
	public static function isClangCompiler(cc:String):Bool {
		if (compilerName(cc).contains("clang"))
			return true;
		var out = HostCommand.cachedText(cc, ["--version"]);
		return out != null && out.toLowerCase().contains("clang");
	}

	static function compilerName(cc:String):String
		return Paths.withoutExtension(Paths.withoutDirectory(cc)).toLowerCase();

	/**
	 * `-fuse-ld` for mold or lld where `cc` can link with one, or null. A development build links the whole program again
	 * after every edit, which GNU ld takes most of that time to do.
	 */
	public static function fastLinkerFlag(cc:String):Null<String> {
		for (linker in ["mold", "lld"])
			if (HostCommand.cachedText(cc, ['-fuse-ld=$linker', "-Wl,--version"], ['ld.$linker']) != null)
				return '-fuse-ld=$linker';
		return null;
	}

	/**
	 * `-fuse-ld=lld` where `cc` can link with LLVM's linker, or null. Unlike GNU ld, `lld` runs `--gc-sections` before
	 * `--as-needed` (dropping `libm.so.6` when dead VM code was its only user) and packs ELF segments tightly (smaller
	 * release binaries).
	 */
	public static function releaseLinkerFlag(cc:String):Null<String>
		return HostCommand.cachedText(cc, ["-fuse-ld=lld", "-Wl,--version"], ["ld.lld"]) != null
			? "-fuse-ld=lld" : null;

	/** An `objcopy` that runs on this host, or null without one. */
	public static function resolveObjcopy(sdk:String, zigActive:Bool):Null<String> {
		if (zigActive) {
			var objcopy = requireZig(sdk).objcopy;
			if (HostFiles.exists(objcopy))
				return objcopy;
		}
		for (name in ["objcopy", "llvm-objcopy"])
			if (HostCommand.cachedText(name, ["--version"]) != null)
				return name;
		return null;
	}

	/** A `dsymutil` that runs on this host, as Xcode's command line tools have it, or null without one. */
	public static function resolveDsymutil():Null<String>
		return HostCommand.cachedText("dsymutil", ["--version"]) != null ? "dsymutil" : null;

	public static function define(name:String, msvc:Bool):String
		return (msvc ? "/D" : "-D") + NinjaWriter.shellArg(name, msvc);

	public static function includeDirectory(path:String, msvc:Bool):String
		return (msvc ? "/I" : "-I") + NinjaWriter.shellArg(path, msvc);

	/** The command prefix that runs a compile through `ccache`, or nothing without one. */
	public static function ccachePrefix(ccache:Null<String>, msvc:Bool):String
		return ccache == null ? "" : NinjaWriter.shellArg(ccache, msvc) + " ";

	/**
	 * Writes the Ninja rule `name`, which compiles with the tool and flags in the variables `compiler` and `flags` and
	 * records the headers each source includes.
	 */
	public static function compileRule(ninja:NinjaWriter, name:String, compiler:String, flags:String,
			description:String, msvc:Bool, ccachePrefix:String):Void {
		if (msvc)
			ninja.rule(name, '$ccachePrefix$$$compiler /nologo /showIncludes $$$flags /c $$in /Fo$$out',
				'$description $$out', "msvc");
		else
			ninja.rule(name, '$ccachePrefix$$$compiler $$$flags -MD -MF $$out.d -c $$in -o $$out', '$description $$out',
				"gcc", "$out.d");
	}

	/**
	 * The linker that goes with MSVC's `cl` or `clang-cl` for `arch`, as a full path: Ninja would run a bare `link` from
	 * `PATH`, where Git Bash puts GNU coreutils' `link` ahead of MSVC's.
	 *
	 * `cl` links with the `link.exe` beside it, beside the first `cl.exe` on `PATH` when `cc` is a bare name. `clang-cl`
	 * links with MSVC's too, from the developer environment (`VCToolsInstallDir`) or beside the `cl.exe` on `PATH`, and
	 * without either with the `lld-link.exe` beside it. Only a machine with none of these gets the bare name.
	 */
	public static function resolveMsvcLinker(cc:String, arch:TargetArch):String {
		var compiler = Paths.normalize(cc),
			name = Paths.withoutDirectory(compiler),
			bare = name == compiler,
			directory = bare ? directoryOnPath(name.toLowerCase().endsWith(".exe") ? name : name + ".exe")
				: Paths.directory(compiler);
		var linker = if (compilerName(compiler) == "clang-cl")
			toolsetLinker(arch)
			?? fileIn(directoryOnPath("cl.exe"), "link.exe")
			?? fileIn(directory, "lld-link.exe")
			?? fileIn(directory, "link.exe");
		else
			fileIn(directory, "link.exe") ?? toolsetLinker(arch) ?? fileIn(directoryOnPath("cl.exe"), "link.exe");
		return linker ?? "link";
	}

	/** MSVC's `link.exe` for `arch` in the developer environment's toolset, or null without one. */
	static function toolsetLinker(arch:TargetArch):Null<String> {
		var tools = Environment.variable("VCToolsInstallDir"),
			host = MsvcEnvironment.archName(MsvcEnvironment.hostArch()),
			target = MsvcEnvironment.archName(arch);
		if (tools == null || tools.trim() == "" || host == null || target == null)
			return null;
		return fileIn(Paths.join([Paths.normalize(tools), "bin", "Host" + host, target]), "link.exe");
	}

	/** The first directory of `PATH` with the file `name`, or null without one. */
	static function directoryOnPath(name:String):Null<String> {
		var search = Environment.variable("PATH");
		if (search == null)
			return null;
		for (entry in search.split(HostSystem.isWindows() ? ";" : ":")) {
			if (entry.isEmpty())
				continue;
			var directory = Paths.normalize(entry);
			if (fileIn(directory, name) != null)
				return directory;
		}
		return null;
	}

	static function fileIn(directory:Null<String>, name:String):Null<String> {
		if (directory == null)
			return null;
		var path = Paths.join([directory, name]);
		return HostFiles.exists(path) && !HostFiles.isDirectory(path) ? path : null;
	}

	/** Writes a Ninja rule that runs the MSVC `linker` with `options`, passing the objects in a response file. */
	public static function msvcLinkRule(ninja:NinjaWriter, name:String, linker:String, options:String):Void
		ninja.rule(name, '${NinjaWriter.shellArg(linker, true)} /nologo $options $$ldflags @$$out.rsp $$libs',
			"LINK $out",
			null, null, "$out.rsp", "$in_newline");
}
