package cli.dev;

import build.AotCompiler;
import build.HashLinkPath;
import build.execution.CompilerClient;
import build.execution.ProcessRunner;
import build.execution.ProcessStatus;
import compiler.core.InternalError;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon dev aot [--toolchain=NAME] [--no-publish]`: builds the CLI and the compiler ahead of time, one executable
 * (`build.AotCompiler`), from this checkout and publishes it beside the VM with its stamp, which is what a release ships for its
 * platform. `--no-publish` leaves it in `out/aot`, so the haxeon command and the CLI keep running the compiler on the VM while a
 * test compiles with the executable. The executable built before (in `out/aot`, else the one published), current or not,
 * compiles `cli.CompilerExecutable` to C in release mode as every tool artifact (`ToolArtifacts.BUILD_MODE`): it starts
 * at once and runs about twice as fast as the bytecode, and needs no bytecode build of the edited sources first. Its code
 * generation is its own, though, not the sources', so the executable built from that C compiles them again, and only the C
 * files that differ are rebuilt: what is published is what the sources make of themselves, whatever was left in `out/aot`.
 * When there is no executable, or it or the one it built rejects the sources (they use what it does not have, or it
 * compiled them wrongly), or the C it generated does not build (it calls the runtime by names this checkout's no longer
 * has), the checkout's compiler built to bytecode compiles them instead. `cmake/aot` builds the C with the
 * SDK's CMake package (`haxeon_add_c_executable`).
 * `--toolchain` is the C compiler CMake builds with (`CMAKE_C_COMPILER`: `gcc`, `clang`, `clang-cl`, `cl`, or a path); without
 * it CMake chooses, except that an SDK built with MSVC is built with clang-cl, as the Windows release is. The C sources and
 * CMake's build stay in `out/aot`, so a rebuild after an edit compiles only the C files that changed, and a rebuild with the
 * sources unchanged reuses the C (its stamp is `haxeon-aot.c.sources`) and only checks CMake's build.
 */
class AotBuild {
	public static function run(arguments:Array<String>, home:String):Int {
		var toolchain:Null<String> = null, publish = true;
		for (argument in arguments)
			if (StringTools.startsWith(argument, "--toolchain="))
				toolchain = argument.substr("--toolchain=".length);
			else if (argument == "--no-publish")
				publish = false;
			else
				throw new InternalError('Usage: haxeon dev aot [--toolchain=NAME] [--no-publish] (unexpected "$argument")');
		home = Path.normalize(home);
		if (Sys.getEnv("HAXEON_NATIVE_READY") != "1") {
			var nativeStatus = BuildMain.buildNative(new build.BuildEnvironment(home,
				Path.join([home, "out"])));
			if (nativeStatus != 0)
				return nativeStatus;
		}
		var sdk = build.Sdk.ofCheckout(home),
			directory = Path.join([home, "out", "aot"]),
			output = Path.join([directory, AotCompiler.NAME]),
			suffix = Sys.systemName() == "Windows" ? ".exe" : "",
			sourcesFile = Path.join([directory, "sources.txt"]),
			compilerSource = AotCompiler.sources(sdk);
		if (compilerSource == null)
			throw new InternalError('No compiler sources for SDK at $sdk');
		FileSystem.createDirectory(directory);
		var roots = ["src", "lib/portable", "stdlib"], sources = [];
		for (root in roots)
			collectSources(home, root, sources);
		sources.sort((left, right) -> left < right ? -1 : (left > right ? 1 : 0));
		File.saveContent(sourcesFile, sources.join("\n") + "\n");
		var digest = AotCompiler.sourcesDigest(sdk, compilerSource),
			generated = AotCompiler.stampOf('$output.c'),
			arguments = [
				'--build-mode=${ToolArtifacts.BUILD_MODE}',
				"--entry=cli.CompilerExecutable",
				compiler.CompileOptions.COMPAT_HAXE,
				'--sources-file=$sourcesFile',
				"--target=hlc",
				'--output=$output'
			].concat([for (root in roots) '--root=$root']).concat(["--root=stdlib/compat"])
				.concat(build.CompilerSources.packageArguments());
		var environment = CompilerClient.runtimeLibraryEnvironment(sdk),
			cmake = () -> buildC(home, sdk, directory, output, toolchain),
			status = 0;
		if (!FileSystem.exists(generated) || StringTools.trim(File.getContent(generated)) != digest) {
			if (FileSystem.exists(generated))
				FileSystem.deleteFile(generated);
			var previous:Null<String> = null;
			for (candidate in [output + suffix, AotCompiler.executable(sdk)])
				if (previous == null && FileSystem.exists(candidate))
					previous = candidate;
			var byPrevious = previous != null && ProcessRunner.run(previous, arguments, home, environment) == 0;
			if (!byPrevious) {
				if (previous != null)
					Sys.stderr()
						.writeString('note: $previous did not compile these sources; compiling them with the bytecode compiler\n');
				status = compileWithBytecode(home, sdk, arguments, environment);
				if (status != 0)
					return status;
			}
			status = cmake();
			// The C of the previous executable's code generation need not build against this checkout's runtime, whose names
			// it calls natives by: the bytecode compiler, which generates what the sources do, then compiles them instead.
			if (status != 0 && byPrevious) {
				Sys.stderr()
					.writeString('note: the C that $previous generated did not build; compiling the sources with the bytecode compiler\n');
				byPrevious = false;
				status = compileWithBytecode(home, sdk, arguments, environment);
				if (status == 0)
					status = cmake();
			}
			if (status != 0)
				return status;
			// The previous executable generated the C with its own code generation, which need not be what these sources
			// generate: the executable built from it compiles them again, and only the C files that differ are rebuilt. One
			// that cannot (its sources compiled wrongly by the older generation) leaves it to the bytecode compiler.
			if (byPrevious) {
				if (ProcessRunner.run(output + suffix, arguments, home, environment) != 0) {
					Sys.stderr()
						.writeString('note: the executable built by $previous did not compile these sources; compiling them with the bytecode compiler\n');
					status = compileWithBytecode(home, sdk, arguments, environment);
					if (status != 0)
						return status;
				}
				status = cmake();
				if (status != 0)
					return status;
			}
		} else {
			status = cmake();
			if (status != 0)
				return status;
		}
		// A source edited while it compiled would leave a stamp that the executable does not match.
		if (AotCompiler.sourcesDigest(sdk, compilerSource) != digest) {
			Sys.stderr().writeString("The compiler sources changed during the build; run it again\n");
			return 1;
		}
		File.saveContent(generated, digest + "\n");
		if (!publish) {
			Sys.println('Built $output$suffix');
			return 0;
		}
		// The stamp goes first and comes back last, so no moment pairs a new stamp with an old executable. A running worker keeps
		// the executable it started from: it is replaced by rename (cmake/haxeon-replace.cmake).
		var stamp = AotCompiler.stamp(sdk), published = AotCompiler.executable(sdk);
		if (FileSystem.exists(stamp))
			FileSystem.deleteFile(stamp);
		// With MSVC the stack traces read the PDB, which a release ships beside the executable.
		var files = [output + suffix => published];
		if (FileSystem.exists('$output.pdb'))
			files.set('$output.pdb', Path.withoutExtension(published) + ".pdb");
		for (from => to in files) {
			status = ProcessStatus.run("cmake", [
				'-DFROM=$from',
				'-DTO=$to',
				"-P",
				Path.join([home, "cmake", "haxeon-replace.cmake"])
			]);
			if (status != 0)
				return status;
		}
		File.saveContent(stamp + ".tmp", digest + "\n");
		FileSystem.rename(stamp + ".tmp", stamp);
		Sys.println('Published $published');
		return 0;
	}

	/** Compiles with the checkout's compiler built to bytecode, which compiles the sources as they are. */
	static function compileWithBytecode(home:String, sdk:String, arguments:Array<String>,
			environment:Map<String, String>):Int {
		var compiler = new ToolArtifacts(home).resolve({
			main: "compiler.driver.CompilerMain",
			classPaths: [],
			defines: []
		});
		return ProcessRunner.run(HashLinkPath.executable(sdk), [compiler].concat(arguments), home, environment);
	}

	/** Builds the executable `output` from its C with CMake, in `directory`/build; only the C files that changed compile. */
	static function buildC(home:String, sdk:String, directory:String, output:String, toolchain:Null<String>):Int {
		if (toolchain == null && build.native.ZigToolchain.isRequestedByEnv())
			toolchain = "zig";
		if (toolchain == null && msvcSdk(sdk))
			toolchain = "clang-cl";
		var binary = Path.join([directory, "build"]);
		var compilerArgs = toolchain == null ? []
			: toolchain.toLowerCase() == "zig" ? build.native.ZigToolchain.cmakeArguments(sdk, false)
			: ['-DCMAKE_C_COMPILER=$toolchain'];
		var status = ProcessRunner.run("cmake", [
			"-S",
			Path.join([home, "cmake", "aot"]),
			"-B",
			binary,
			"-G",
			"Ninja",
			'-DCMAKE_MAKE_PROGRAM=${build.native.NativeCMakeProvider.ninjaExecutable(sdk)}',
			'-DHaxeon_DIR=${build.Sdk.cmakeDirectory(sdk)}',
			'-DC_SOURCES=$output.c',
			'-DOUTPUT=$output'
		].concat(compilerArgs), home, new Map());
		return status == 0 ? ProcessRunner.run("cmake", ["--build", binary], home, new Map()) : status;
	}

	/** Whether the SDK's libraries are MSVC's (`lib/<target>` with the `msvc` ABI, as `build.Target` spells it). */
	static function msvcSdk(sdk:String):Bool {
		var libraries = Path.join([sdk, "lib"]);
		if (!FileSystem.exists(libraries))
			return false;
		for (target in FileSystem.readDirectory(libraries))
			if (StringTools.endsWith(target, "-msvc"))
				return true;
		return false;
	}

	static function collectSources(home:String, relative:String, into:Array<String>):Void {
		var entries = FileSystem.readDirectory(Path.join([home, relative]));
		for (entry in entries) {
			var child = relative + "/" + entry;
			if (FileSystem.isDirectory(Path.join([home, child])))
				collectSources(home, child, into);
			else if (StringTools.endsWith(entry, ".hx"))
				into.push(child);
		}
	}
}
