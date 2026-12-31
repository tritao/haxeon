package cli.dev;

import build.AotCompiler;
import build.HashLinkPath;
import build.execution.CompilerClient;
import build.native.AotNinjaBuilder;
import build.native.MsvcEnvironment;
import build.native.NativeCompilerCache;
import build.native.NativeFileOps;
import build.native.NinjaToolchain;
import build.native.ZigToolchain;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.Console;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import platform.Target;
import platform.Target.TargetAbi;
import platform.Target.TargetOs;
import project.Sdk;
import std.process.Environment;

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
			if (argument.startsWith("--toolchain="))
				toolchain = argument.removePrefix("--toolchain=");
			else if (argument == "--no-publish")
				publish = false;
			else
				throw new InternalError('Usage: haxeon dev aot [--toolchain=NAME] [--no-publish] (unexpected "$argument")');
		home = Paths.normalize(home);
		if (Environment.variable("HAXEON_NATIVE_READY") != "1") {
			var nativeStatus = BuildMain.buildNative(new build.BuildEnvironment(home,
				Paths.join([home, "out"])));
			if (nativeStatus != 0)
				return nativeStatus;
		}
		var sdk = Sdk.ofCheckout(home),
			directory = Paths.join([home, "out", "aot"]),
			output = Paths.join([directory, AotCompiler.NAME]),
			suffix = HostSystem.isWindows() ? ".exe" : "",
			sourcesFile = Paths.join([directory, "sources.txt"]),
			compilerSource = AotCompiler.sources(sdk);
		if (compilerSource == null)
			throw new InternalError('No compiler sources for SDK at $sdk');
		HostFiles.createDirectory(directory);
		var roots = ["src", "stdlib"], sources = [];
		for (root in roots)
			collectSources(home, root, sources);
		sources.sort((left, right) -> left < right ? -1 : (left > right ? 1 : 0));
		HostFiles.writeText(sourcesFile, sources.join("\n") + "\n");
		var digest = AotCompiler.sourcesDigest(sdk, compilerSource),
			generated = AotCompiler.stampOf('$output.c'),
			arguments = [
				'--build-mode=${ToolArtifacts.BUILD_MODE}',
				"--entry=cli.CompilerExecutable",
				'--sources-file=$sourcesFile',
				"--target=hlc",
				'--output=$output'
			].concat([for (root in roots) '--root=$root'])
				.concat(build.CompilerSources.packageArguments());
		var environment = CompilerClient.runtimeLibraryEnvironment(sdk),
			cmake = () -> buildC(home, sdk, directory, output, toolchain),
			status = 0;
		if (!HostFiles.exists(generated) || HostFiles.readText(generated).trim() != digest) {
			if (HostFiles.exists(generated))
				HostFiles.deleteFile(generated);
			var previous:Null<String> = null;
			for (candidate in [output + suffix, AotCompiler.executable(sdk)])
				if (previous == null && HostFiles.exists(candidate))
					previous = candidate;
			var byPrevious = previous != null && ProcessRunner.run(previous, arguments, home, environment) == 0;
			if (!byPrevious) {
				if (previous != null)
					Console.writeError('note: $previous did not compile these sources; compiling them with the bytecode compiler\n');
				status = compileWithBytecode(home, sdk, arguments, environment);
				if (status != 0)
					return status;
			}
			status = cmake();
			// The C of the previous executable's code generation need not build against this checkout's runtime, whose names
			// it calls natives by: the bytecode compiler, which generates what the sources do, then compiles them instead.
			if (status != 0 && byPrevious) {
				Console.writeError('note: the C that $previous generated did not build; compiling the sources with the bytecode compiler\n');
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
					Console.writeError('note: the executable built by $previous did not compile these sources; compiling them with the bytecode compiler\n');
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
			Console.writeError("The compiler sources changed during the build; run it again\n");
			return 1;
		}
		HostFiles.writeText(generated, digest + "\n");
		if (!publish) {
			println('Built $output$suffix');
			return 0;
		}
		// The stamp goes first and comes back last, so no moment pairs a new stamp with an old executable. A running worker keeps
		// the executable it started from: it is replaced by rename (cmake/haxeon-replace.cmake).
		var stamp = AotCompiler.stamp(sdk), published = AotCompiler.executable(sdk);
		if (HostFiles.exists(stamp))
			HostFiles.deleteFile(stamp);
		// With MSVC the stack traces read the PDB, which a release ships beside the executable.
		var files = [output + suffix => published];
		if (HostFiles.exists('$output.pdb'))
			files.set('$output.pdb', Paths.withoutExtension(published) + ".pdb");
		for (from => to in files)
			NativeFileOps.replaceFile(from, to);
		HostFiles.writeText(stamp + ".tmp", digest + "\n");
		HostFiles.rename(stamp + ".tmp", stamp);
		println('Published $published');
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
		var vm = HashLinkPath.compilerVm(sdk);
		return ProcessRunner.run(vm[0], vm.slice(1).concat([compiler]).concat(arguments), home, environment);
	}

	/** Builds the executable `output` from its C directly with Ninja in `directory`/build; only changed C files compile. */
	static function buildC(home:String, sdk:String, directory:String, output:String, toolchain:Null<String>):Int {
		var target = Target.detectHost();
		if (toolchain == null && !ZigToolchain.isRequestedByEnv() && msvcSdk(sdk))
			toolchain = "clang-cl";
		if (target.os == TargetOs.Windows && target.abi == TargetAbi.Msvc && !ZigToolchain.isRequestedByEnv()
			&& HostSystem.isWindows())
			MsvcEnvironment.ensure(target.arch);
		var binary = Paths.join([directory, "build"]),
			suffix = HostSystem.isWindows() ? ".exe" : "",
			exePath = output + suffix,
			ccache = NativeCompilerCache.executable(sdk),
			ninjaExe = NinjaToolchain.require(sdk),
			env = NativeCompilerCache.environment(ccache, [home, '$output.c']);
		AotNinjaBuilder.writeBuildFile({
			sdk: sdk,
			target: target,
			cSourcesDir: '$output.c',
			buildDir: binary,
			outputExecutable: exePath,
			exports: false,
			development: false,
			compilerOverride: toolchain,
			ccache: ccache
		});
		return ProcessRunner.run(ninjaExe, ["-C", binary, exePath], home, env);
	}

	/** Whether the SDK's libraries are MSVC's (`lib/<target>` with the `msvc` ABI, as `platform.Target` spells it). */
	static function msvcSdk(sdk:String):Bool {
		var libraries = Paths.join([sdk, "lib"]);
		if (!HostFiles.exists(libraries))
			return false;
		for (target in HostFiles.readDirectory(libraries))
			if (target.endsWith("-msvc"))
				return true;
		return false;
	}

	static function collectSources(home:String, relative:String, into:Array<String>):Void {
		var entries = HostFiles.readDirectory(Paths.join([home, relative]));
		for (entry in entries) {
			var child = relative + "/" + entry;
			if (HostFiles.isDirectory(Paths.join([home, child])))
				collectSources(home, child, into);
			else if (entry.endsWith(".hx"))
				into.push(child);
		}
	}
}
