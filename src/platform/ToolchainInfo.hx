package platform;

import compiler.core.InternalError;
import compiler.core.Paths;
import platform.Target.TargetAbi;
import platform.Target.TargetArch;
import std.process.Environment;

/** The C toolchain that builds native code for one target, and how it names what it makes. */
class ToolchainInfo {
	public final cCompiler:String;
	public final cxxCompiler:String;
	public final linker:String;
	public final archiver:String;
	public final targetTriple:Null<String>;
	public final sysroot:Null<String>;
	public final compileFlags:Array<String>;
	public final linkFlags:Array<String>;
	public final objectSuffix:String;
	public final staticLibrarySuffix:String;
	public final sharedLibrarySuffix:String;

	/**
	 * Whether the C compiler is Clang rather than GCC; they take different flags to instrument functions. Where the target does
	 * not tell, the compiler is asked when this is first read, as only an instrumented build needs to know.
	 */
	public var clang(get, never):Bool;

	var knownClang:Null<Bool>;

	public function new(cCompiler:String, cxxCompiler:String, archiver:String, objectSuffix:String,
			staticLibrarySuffix:String, sharedLibrarySuffix:String,
			?linker:String, ?targetTriple:String, ?sysroot:String, ?compileFlags:Array<String>,
			?linkFlags:Array<String>, ?clang:Bool) {
		this.knownClang = clang;
		this.cCompiler = cCompiler;
		this.cxxCompiler = cxxCompiler;
		this.linker = linker == null ? cxxCompiler : linker;
		this.archiver = archiver;
		this.targetTriple = targetTriple;
		this.sysroot = sysroot;
		this.compileFlags = compileFlags == null ? [] : compileFlags.copy();
		this.linkFlags = linkFlags == null ? [] : linkFlags.copy();
		this.objectSuffix = objectSuffix;
		this.staticLibrarySuffix = staticLibrarySuffix;
		this.sharedLibrarySuffix = sharedLibrarySuffix;
	}

	function get_clang():Bool {
		var known = knownClang;
		if (known == null)
			knownClang = known = isClang(cCompiler);
		return known;
	}

	public static function detect(target:Target):ToolchainInfo {
		return switch target.os {
			case Windows:
				if (target.abi == TargetAbi.Gnu) new ToolchainInfo("x86_64-w64-mingw32-gcc", "x86_64-w64-mingw32-g++",
					"x86_64-w64-mingw32-ar", ".o", ".a",
					".dll", "x86_64-w64-mingw32-g++", "x86_64-w64-mingw32");
				else new ToolchainInfo("cl", "cl", "lib", ".obj", ".lib", ".dll", "cl");
			case MacOS:
				var flags = target.arch == TargetArch.Arm64 ? ["-arch", "arm64"] : target.arch == TargetArch.X86 ? [
					"-arch",
					"i386"
				] : [];
				new ToolchainInfo("clang", "clang++", "ar", ".o", ".a", ".dylib", "clang++", null, null, flags, flags,
					true);
			case Linux:
				if (target.arch == TargetArch.Arm64) new ToolchainInfo("aarch64-linux-gnu-gcc", "aarch64-linux-gnu-g++",
					"aarch64-linux-gnu-ar", ".o", ".a",
					".so", "aarch64-linux-gnu-g++", "aarch64-linux-gnu");
				else new ToolchainInfo("cc", "c++", "ar", ".o", ".a", ".so");
			case Android:
				androidToolchain(target);
			case Wasm:
				new ToolchainInfo("clang", "clang++", "llvm-ar", ".o", ".a", ".wasm", "wasm-ld", "wasm32-wasi", null,
					["--target=wasm32-wasi"],
					["--target=wasm32-wasi"]);
			case Other(_):
				new ToolchainInfo("cc", "c++", "ar", ".o", ".a", ".so");
		};
	}

	static function androidToolchain(target:Target):ToolchainInfo {
		var ndk = Environment.variable("ANDROID_NDK_HOME");
		if (ndk == null || ndk == "")
			ndk = Environment.variable("ANDROID_NDK_ROOT");
		var hostTag = switch HostSystem.systemName() {
			case "Windows": "windows-x86_64";
			case "Mac": "darwin-arm64";
			case _: "linux-x86_64";
		};
		var triple = switch target.arch {
			case TargetArch.Arm64: "aarch64-linux-android21";
			case TargetArch.X64: "x86_64-linux-android21";
			case TargetArch.X86: "i686-linux-android21";
			case _: throw new InternalError("Android requires an x86, x86_64, or arm64 architecture");
		};
		var bin = ndk == null || ndk == "" ? "" : Paths.join([ndk, "toolchains", "llvm", "prebuilt", hostTag, "bin"]),
			compiler = bin == "" ? "clang" : Paths.join([bin, "clang"]),
			cxx = bin == "" ? "clang++" : Paths.join([bin, "clang++"]),
			archiver = bin == "" ? "llvm-ar" : Paths.join([bin, "llvm-ar"]),
			flags = ["--target=" + triple];
		return new ToolchainInfo(compiler, cxx, archiver, ".o", ".a", ".so", cxx, triple, ndk, flags, flags, true);
	}

	/** Whether `command --version` names Clang; false when the command does not run, as for a missing cross compiler. */
	static function isClang(command:String):Bool {
		#if wasm
		return false;
		#else
		try {
			var process = ProcessStatus.start(command, ["--version"]);
			var output = ProcessStatus.readAll(ProcessStatus.output(process)).toString();
			ProcessStatus.readAll(ProcessStatus.errors(process));
			ProcessStatus.wait(process);
			process.close();
			return output.contains("clang");
		} catch (_) {
			return false;
		}
		#end
	}
}
