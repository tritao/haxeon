package cli.dev;

import build.HashLinkPath;
import build.execution.CompilerClient;
import build.native.AotNinjaBuilder;
import build.native.MsvcEnvironment;
import build.native.NativeCompilerCache;
import build.native.NinjaToolchain;
import build.native.ZigToolchain;
import compiler.BuildModes;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import platform.Target;
import platform.Target.TargetAbi;
import platform.Target.TargetOs;
import std.process.Environment;

/** How `AotProgram.link` builds an executable from the C of a program. */
typedef AotLinkOptions = {
	final target:Target;
	final cSources:String;
	final buildDirectory:String;
	/** The executable, with the platform's suffix. */
	final executable:String;
	final development:Bool;
	/** An optimized build with full debug information (`--optimized-debug`). */
	final ?optimizedDebug:Bool;
	final exports:Bool;
	final toolchain:Null<String>;
	final compileFlags:Array<String>;
	final linkFlags:Array<String>;
}

/**
 * `haxeon dev aot --entry=NAME --output=PATH`: compiles a program ahead of time into the executable PATH (PATH.exe on
 * Windows) with this checkout's compiler and SDK, without a project: the compiler writes its C at PATH.c/, which Ninja
 * builds in PATH.build/ (`AotNinjaBuilder`).
 *
 *   --release, --development, --optimized-debug
 *                              optimized (the default), built to be debugged (ADR 0026: nothing inlined, every Haxe local a
 *                              C variable of its name, and full debug information), or optimized with the latter two
 *   --exports                  keeps and exports the whole VM, for native libraries that find it in the executable
 *   --toolchain=NAME           the C compiler; without it CC or the platform's, clang-cl for an SDK built with MSVC
 *   --target=TRIPLE            the SDK's libraries to link (lib/TRIPLE), the host's by default
 *   --build-dir=DIR            where Ninja builds instead of PATH.build
 *   --c-flag=FLAG, --link-flag=FLAG
 *                              flags of each C compile or of the link, one each, which may be repeated
 *   --c-sources=DIR            builds the C already in DIR instead of compiling a program
 *
 * Every other argument is the compiler's: `--root=DIR`, `--ffi-interface=FILE`, further source files, and so on.
 */
class AotProgram {
	/** Whether `arguments` of `haxeon dev aot` ask for a program's executable rather than the compiler's. */
	public static function requested(arguments:Array<String>):Bool
		return arguments.any(argument -> argument.startsWith("--entry=") || argument.startsWith("--output=")
			|| argument.startsWith("--c-sources="));

	public static function run(arguments:Array<String>, home:String, sdk:String):Int {
		var entry:Null<String> = null,
			output:Null<String> = null,
			cSources:Null<String> = null,
			buildDirectory:Null<String> = null,
			toolchain:Null<String> = null,
			target = Target.detectHost(),
			development = false,
			optimizedDebug = false,
			exports = false,
			compileFlags:Array<String> = [],
			linkFlags:Array<String> = [],
			compilerArguments:Array<String> = [];
		for (argument in arguments)
			if (argument.startsWith("--entry="))
				entry = argument.removePrefix("--entry=");
			else if (argument.startsWith("--output="))
				output = argument.removePrefix("--output=");
			else if (argument.startsWith("--c-sources="))
				cSources = argument.removePrefix("--c-sources=");
			else if (argument.startsWith("--build-dir="))
				buildDirectory = argument.removePrefix("--build-dir=");
			else if (argument.startsWith("--toolchain="))
				toolchain = argument.removePrefix("--toolchain=");
			else if (argument.startsWith("--target="))
				target = Target.parse(argument.removePrefix("--target="));
			else if (argument.startsWith("--c-flag="))
				compileFlags.push(argument.removePrefix("--c-flag="));
			else if (argument.startsWith("--link-flag="))
				linkFlags.push(argument.removePrefix("--link-flag="));
			else if (argument == "--release" || argument == "--development" || argument == "--optimized-debug") {
				development = argument == "--development";
				optimizedDebug = argument == "--optimized-debug";
			}
			else if (argument == "--exports")
				exports = true;
			else
				compilerArguments.push(argument);
		if (output == null || output == "")
			throw new UsageError("haxeon dev aot needs --output=PATH for a program's executable");
		if ((entry == null) == (cSources == null))
			throw new UsageError("haxeon dev aot builds a program from --entry=NAME or from --c-sources=DIR, one of the two");
		if (cSources != null && compilerArguments.length > 0)
			throw new UsageError('haxeon dev aot compiles nothing with --c-sources, and takes no "${compilerArguments[0]}"');
		var directory = cli.Cli.invokedFrom,
			path = cli.Cli.resolvePath(output, directory),
			sources = cSources == null ? '$path.c' : cli.Cli.resolvePath(cSources, directory);
		if (entry != null) {
			var status = compile(home, sdk, [
				'--build-mode=${development ? BuildModes.DEVELOPMENT : optimizedDebug ? BuildModes.OPTIMIZED_DEBUG : BuildModes.RELEASE}',
				'--entry=$entry',
				"--target=hlc",
				'--output=$path'
			].concat(development ? ["--no-inline"] : []).concat(compilerArguments),
				CompilerClient.runtimeLibraryEnvironment(sdk), directory);
			if (status != 0)
				return status;
		}
		var executable = path + (target.os == TargetOs.Windows ? ".exe" : ""),
			status = link(home, sdk, {
				target: target,
				cSources: sources,
				buildDirectory: buildDirectory == null ? '$path.build' : cli.Cli.resolvePath(buildDirectory, directory),
				executable: executable,
				development: development,
				optimizedDebug: optimizedDebug,
				exports: exports,
				toolchain: toolchain,
				compileFlags: compileFlags,
				linkFlags: linkFlags
			});
		if (status == 0)
			println('Built $executable');
		return status;
	}

	/**
	 * Compiles with the checkout's compiler built to bytecode, which compiles the sources as they are (`HAXEON_COMPILER_HL`
	 * names a build of it to use instead), from the directory `cwd`.
	 */
	public static function compile(home:String, sdk:String, arguments:Array<String>, environment:Map<String, String>,
			cwd:String):Int {
		var compiler = Environment.variable("HAXEON_COMPILER_HL");
		if (compiler == null || !HostFiles.exists(compiler))
			compiler = new ToolArtifacts(home).resolve({
				main: "compiler.driver.CompilerMain",
				classPaths: [],
				defines: []
			});
		var vm = HashLinkPath.compilerVm(sdk);
		return ProcessRunner.run(vm[0], vm.slice(1).concat([compiler]).concat(arguments), cwd, environment);
	}

	/** Builds an executable from its C with Ninja; only changed C files compile. */
	public static function link(home:String, sdk:String, options:AotLinkOptions):Int {
		var target = options.target,
			toolchain = options.toolchain;
		if (toolchain == null && !ZigToolchain.isRequestedByEnv() && msvcSdk(sdk))
			toolchain = "clang-cl";
		if (target.os == TargetOs.Windows && target.abi == TargetAbi.Msvc && !ZigToolchain.isRequestedByEnv()
			&& HostSystem.isWindows())
			MsvcEnvironment.ensure(target.arch);
		var ccache = NativeCompilerCache.executable(sdk),
			ninjaExe = NinjaToolchain.require(sdk),
			env = NativeCompilerCache.environment(ccache, [home, options.cSources]);
		AotNinjaBuilder.writeBuildFile({
			sdk: sdk,
			target: target,
			cSourcesDir: options.cSources,
			buildDir: options.buildDirectory,
			outputExecutable: options.executable,
			exports: options.exports,
			development: options.development,
			fullDebugInfo: options.optimizedDebug == true,
			compilerOverride: toolchain,
			ccache: ccache,
			extraCompileFlags: options.compileFlags,
			extraLinkFlags: options.linkFlags
		});
		return ProcessRunner.run(ninjaExe, ["-C", options.buildDirectory, options.executable], home, env);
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
}
