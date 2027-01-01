package build.native;

import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import project.Sdk;
import std.fs.Files;
import std.process.Environment;

/** Paths to CMake-compatible wrapper scripts around the pinned `zig` binary. */
typedef ZigWrappers = {
	final cc:String;
	final cxx:String;
	final ar:String;
	final ranlib:String;
	final nm:String;
	final objcopy:String;
}

/**
 * Locates and wraps the optional pinned Zig C/C++ toolchain (`haxeon setup zig`), installed under
 * `HAXEON_ZIG_HOME` or `.tools/zig` beside the checkout/SDK.
 */
class ZigToolchain {
	public static inline final VERSION = "0.14.1";

	/** The checksum of the release for a host; a switch, so a command that installs nothing makes no table. */
	static function pinnedSha256(triple:String):Null<String>
		return switch triple {
			case "x86_64-linux": "24aeeec8af16c381934a6cd7d95c807a8cb2cf7df9fa40d359aa884195c4716c";
			case "aarch64-linux": "f7a654acc967864f7a050ddacfaa778c7504a0eca8d2b678839c21eea47c992b";
			case "x86_64-windows": "554f5378228923ffd558eac35e21af020c73789d87afeabf4bfd16f2e6feed2c";
			case "aarch64-windows": "b5aac0ccc40dd91e8311b1f257717d8e3903b5fefb8f659de6d65a840ad1d0e7";
			case "x86_64-macos": "b0f8bdfb9035783db58dd6c19d7dea89892acc3814421853e5752fe4573e5f43";
			case "aarch64-macos": "39f3dc5e79c22088ce878edc821dedb4ca5a1cd9f5ef915e9b3cc3053e8faefa";
			default: null;
		};

	/** Directory where `haxeon setup zig` installs Zig (`HAXEON_ZIG_HOME`, else `<source|sdk>/.tools/zig`). */
	public static function root(sdk:String):String {
		var env = PinnedTool.environment("HAXEON_ZIG_HOME");
		if (env != null)
			return Paths.normalize(env);
		var source = Sdk.source(sdk);
		var base = source != null ? source : sdk;
		return Paths.normalize(Paths.join([base, ".tools", "zig"]));
	}

	/** Path to the `zig` executable inside `root(sdk)`. */
	public static function executable(sdk:String):String
		return Paths.join([root(sdk), isWindows() ? "zig.exe" : "zig"]);

	/** The pinned release for this host; `sha256` is null on a platform without a pinned checksum. */
	public static function releaseAsset():{
		triple:String,
		name:String,
		topDir:String,
		sha256:Null<String>
	} {
		var raw = isWindows()
			? (Environment.variable("PROCESSOR_ARCHITECTURE") ?? "") : (HostCommand.text("uname", ["-m"]) ?? "");
		var arch = switch raw.toLowerCase().trim() {
			case "x86_64", "amd64", "x64": "x86_64";
			case "aarch64", "arm64": "aarch64";
			default: throw new UsageError('Unsupported host architecture for Zig toolchain: "$raw"');
		};
		var triple = '$arch-${isWindows() ? "windows" : (HostSystem.isMac() ? "macos" : "linux")}',
			topDir = 'zig-$triple-$VERSION';
		return {
			triple: triple,
			name: topDir + (isWindows() ? ".zip" : ".tar.xz"),
			topDir: topDir,
			sha256: pinnedSha256(triple)
		};
	}

	/** Whether the pinned Zig binary is installed on disk. */
	public static function isInstalled(sdk:String):Bool
		return HostFiles.exists(executable(sdk));

	/** Whether the user selected the Zig toolchain via `HAXEON_TOOLCHAIN=zig`. */
	public static function isRequestedByEnv():Bool {
		var value = Environment.variable("HAXEON_TOOLCHAIN");
		return value != null && value.toLowerCase() == "zig";
	}

	/**
	 * Ensures the thin CMake wrapper scripts (`zig-cc`, `zig-cxx`, `zig-ar`, `zig-ranlib`, `zig-nm`, `zig-objcopy`) exist
	 * inside `<root>/bin/` and returns their paths, or `null` when Zig is not installed. They are the ones
	 * `cmake/haxeon-zig-toolchain.cmake` writes, which says what the last two do.
	 */
	public static function ensureWrappers(sdk:String):Null<ZigWrappers> {
		var zig = executable(sdk);
		if (!HostFiles.exists(zig))
			return null;
		var binDir = Paths.join([root(sdk), "bin"]);
		if (!HostFiles.exists(binDir))
			HostFiles.createDirectory(binDir);
		function wrapper(tool:String, content:String):String {
			var path = Paths.join([binDir, 'zig-$tool' + (isWindows() ? ".cmd" : "")]);
			writeWrapper(path, content);
			return path;
		}
		return {
			cc: wrapper("cc", subcommand(zig, "cc")),
			cxx: wrapper("cxx", subcommand(zig, "c++")),
			ar: wrapper("ar", subcommand(zig, "ar")),
			ranlib: wrapper("ranlib", subcommand(zig, "ranlib")),
			nm: wrapper("nm", systemTool(zig, "nm")),
			objcopy: wrapper("objcopy", systemTool(zig, "objcopy"))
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
		args.push('-DCMAKE_NM=${wrappers.nm}');
		args.push('-DCMAKE_OBJCOPY=${wrappers.objcopy}');
		return args;
	}

	/** A wrapper that runs one of `zig`'s own commands. */
	static function subcommand(zig:String, name:String):String
		return isWindows() ? '@"${windowsPath(zig)}" $name %*\r\n' : '#!/bin/sh\nexec "$zig" $name "$$@"\n';

	/** A wrapper that runs binutils' or LLVM's `tool` (`nm` or `objcopy`), and does what Zig can without one. */
	static function systemTool(zig:String, tool:String):String {
		var isNm = tool == "nm";
		if (isWindows()) {
			var content = "@echo off\r\n";
			for (candidate in [tool, "llvm-" + tool])
				content +=
					'where /q $candidate\r\nif errorlevel 1 goto no-$candidate\r\n$candidate %*\r\nexit /b\r\n:no-$candidate\r\n';
			return content
				+ (isNm ? "echo zig-nm: Zig has no nm; install binutils or LLVM>&2\r\nexit /b 1\r\n"
				: '"${windowsPath(zig)}" objcopy %*\r\n');
		}
		return '#!/bin/sh\nfor tool in $tool llvm-$tool\ndo\n\tcommand -v "$$tool" >/dev/null 2>&1 && exec "$$tool" "$$@"\ndone\n'
			+ (isNm ? 'echo "zig-nm: Zig has no nm; install binutils or LLVM" >&2\nexit 1\n'
			: 'case " $$* " in\n*" --keep-section"*)\n'
			+ "\techo \"zig-objcopy: Zig's objcopy has no --keep-section; the file keeps its symbols (install binutils or LLVM)\" >&2\n"
			+ '\texit 0 ;;\nesac\nexec "$zig" objcopy "$$@"\n');
	}

	static function windowsPath(path:String):String
		return path.replace("/", "\\");

	static function writeWrapper(path:String, content:String):Void {
		if (HostFiles.exists(path)) {
			try {
				if (HostFiles.readText(path) == content)
					return;
			} catch (_:Exception) {}
		}
		HostFiles.writeText(path, content);
		if (!isWindows())
			_ = Files.setExecutable(path);
	}

	static inline function isWindows():Bool
		return HostSystem.isWindows();
}
