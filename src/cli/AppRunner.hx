package cli;

import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import build.ProjectBuild;
import build.native.CMakeInvocation;
import build.native.CMakeToolchain;
import build.native.MsvcEnvironment;
import build.native.NativeHxonCMake;
import build.native.NativeHxonModel;
import build.native.ZigToolchain;
import compiler.core.JsonText;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import platform.Target;
import platform.Target.TargetAbi;
import platform.Target.TargetArch;
import platform.Target.TargetOs;
import project.PackageManifest.AppManifest;
import project.ResolvedProject;
import project.Sdk;
import runtime.NumberText;
import std.process.Environment;
import std.text.StringBuilder;

/**
 * An app's build through its runner project (docs/design/PROJECT_BUILDS.md): the generated fragment the runner includes
 * (`build/generated/PLATFORM/haxeon.cmake`), and the runner's CMake build, which makes the app's executable from the SDK's VM,
 * the compiled module and every native package in one graph.
 */
class AppRunner {
	/** The runner template version written by `haxeon create` and checked by `haxeon build`. */
	public static inline final RUNNER_VERSION = 1;

	/** The oldest runner version this Haxeon builds with. */
	public static inline final MIN_RUNNER_VERSION = 1;

	/** The file each runner directory records its template version in. */
	public static inline final RUNNER_VERSION_FILE = ".haxeon-runner-version";

	/** The file an ejected runner records its template file digests in, for in-place `--update-runner`. */
	public static inline final RUNNER_MANIFEST_FILE = ".haxeon-runner-manifest";

	/** The platform this machine builds for, as `[app].platforms` names it. */
	public static function hostPlatform():String
		return Target.osName(Target.detectHost().os);

	/**
	 * The runner directory of `platform`: the app's ejected `<platform>/` directory when present (checked against
	 * `MIN_RUNNER_VERSION`), or the SDK-managed runner materialized into `build/generated/<platform>/runner/`.
	 */
	public static function runnerDirectory(project:ResolvedProject, app:AppManifest, home:String,
			platform:String):String {
		if (app.platforms.indexOf(platform) < 0)
			throw new UsageError('This app does not build for $platform ([app].platforms is [${app.platforms.join(", ")}]); '
				+ 'add "$platform" to [app].platforms in haxeon.toml');
		var directory = ejectedRunner(project, platform);
		if (directory != null) {
			checkRunnerVersion(directory, platform);
			return directory;
		}
		var managed = Paths.join([
			ProjectBuild.outputDirectory(project, false),
			"generated",
			platform,
			"runner"
		]);
		ProjectCreator.materializeRunner(project, app, home, platform, managed);
		return managed;
	}

	/** The app's ejected runner of `platform`, its `<platform>/` directory, or null when the SDK manages it. */
	public static function ejectedRunner(project:ResolvedProject, platform:String):Null<String> {
		var directory = Paths.join([project.root, platform]);
		var entry = switch platform {
			case "android": "settings.gradle";
			case "web": "index.html";
			case _: "CMakeLists.txt";
		};
		return HostFiles.exists(Paths.join([directory, entry])) ? directory : null;
	}

	/**
	 * Checks an ejected runner's recorded version (`.haxeon-runner-version`), when present. Older runners without the file are
	 * accepted as version 1 so existing apps keep building; a runner older than `MIN_RUNNER_VERSION` fails with upgrade
	 * instructions (`--update-runner`).
	 */
	public static function checkRunnerVersion(directory:String, platform:String):Void {
		var versionPath = Paths.join([directory, RUNNER_VERSION_FILE]);
		if (!HostFiles.exists(versionPath))
			return;
		var raw = HostFiles.readText(versionPath).trim(),
			parsed = NumberText.parseIntPrefix(raw);
		if (parsed == null || parsed < MIN_RUNNER_VERSION)
			throw new UsageError('This app\'s $platform runner is version ${parsed == null ? '"$raw"' : '$parsed'}, '
				+ 'but this Haxeon requires at least version $MIN_RUNNER_VERSION; '
				+ 'update it in place with: haxeon create . --update-runner --platforms $platform '
				+ '(or remove $platform/ to use the SDK-managed runner)');
		if (parsed > RUNNER_VERSION)
			throw new UsageError('This app\'s $platform runner is version $parsed, newer than this Haxeon (runner version $RUNNER_VERSION); '
				+ 'upgrade Haxeon to build it');
	}

	/** The executable the runner's build makes: in a bundle on macOS (cmake/sdk/HaxeonApp.cmake). */
	public static function executable(project:ResolvedProject, platform:String):String {
		var directory = Paths.join([buildDirectory(project, platform), "app"]), name = project.rootPackage.name;
		return switch platform {
			case "windows": Paths.join([directory, name + ".exe"]);
			case "macos": Paths.join([directory, name + ".app", "Contents", "MacOS", name]);
			case _: Paths.join([directory, name]);
		};
	}

	/** Ensures the host platform's native toolchain environment is initialized (must run before spawning threads). */
	public static function ensureToolchain(platform:String):Void {
		if (platform == "windows" && !MsvcEnvironment.ensure(Target.detectHost().arch))
			throw new UsageError("Building a Windows app needs MSVC: install Visual Studio's C++ tools");
	}

	/** CMake target names for every native package in `project`, matching `fragmentText`. */
	public static function nativeTargets(project:ResolvedProject):Array<String> {
		var targets:Array<String> = [];
		for (resolved in project.packages.packages) {
			var native = resolved.manifest.native;
			if (native == null)
				continue;
			if (native.cmake != null)
				targets.push(native.cmake.target);
			else if (resolved.nativeSources.length > 0)
				targets.push(sourceTarget(resolved.name));
		}
		return targets;
	}

	/**
	 * Configures the runner and builds its native package targets only, without touching the app's module or executable link.
	 * Safe to run concurrently with HL bytecode compilation because native targets do not read `main.hl`.
	 */
	public static function prepareNative(project:ResolvedProject, home:String, platform:String, module:String,
			quiet:Bool):Int {
		var app = project.manifest.app;
		if (app == null)
			return 0;
		var targets = nativeTargets(project);
		if (targets.length == 0)
			return 0;
		var runner = runnerDirectory(project, app, home, platform),
			fragment = writeFragment(project, app, home, platform, module, false),
			binary = buildDirectory(project, platform),
			configured = configureIfNeeded(project, runner, binary, fragment, home, quiet);
		if (configured != 0)
			return configured;
		return ProcessRunner.run(CMakeToolchain.require(home), ["--build", binary, "--target"].concat(targets),
			project.root, invocation(project, home).environment, !quiet);
	}

	/**
	 * Writes the fragment for `platform` and builds the runner: configured once, then built by CMake, which decides what is out of
	 * date. `module` is the compiled program: bytecode the VM runs, or with `aheadOfTime` the C written at `module.c/`, which the
	 * runner compiles into the executable. Returns the build's exit status.
	 */
	public static function build(project:ResolvedProject, home:String, platform:String, module:String, aheadOfTime:Bool,
			quiet:Bool, optimizedDebug = false):Int {
		var app = project.manifest.app;
		if (app == null)
			throw new UsageError("This project is not an app: it has no [app] section");
		var runner = runnerDirectory(project, app, home, platform),
			fragment = writeFragment(project, app, home, platform, module, aheadOfTime, optimizedDebug);
		// The SDK's Windows libraries are MSVC's (HaxeonConfig.cmake selects lib/windows-ARCH-msvc), so the runner builds with
		// MSVC, in its developer environment, whatever compiler comes first on PATH.
		ensureToolchain(platform);
		// A configure that failed leaves the cache without Ninja's graph, and switching between the SDK-managed runner and an
		// ejected runner changes CMAKE_HOME_DIRECTORY; either way, configure fresh.
		var binary = buildDirectory(project, platform),
			configured = configureIfNeeded(project, runner, binary, fragment, home, quiet);
		if (configured != 0)
			return configured;
		return ProcessRunner.run(CMakeToolchain.require(home), ["--build", binary], project.root,
			invocation(project, home).environment, !quiet);
	}

	/** How CMake runs on the runner's tree, whose graph has the app's native packages. */
	static function invocation(project:ResolvedProject, home:String):CMakeInvocation
		return CMakeInvocation.forTree(Target.detectHost(), home, sourceDirectories(project), true);

	/** The project's directory and those of its native packages, whose sources its runners compile. */
	static function sourceDirectories(project:ResolvedProject):Array<String>
		return [project.root].concat([
			for (resolved in project.packages.packages)
				if (resolved.manifest.native != null) resolved.root
		]);

	static function configureIfNeeded(project:ResolvedProject, runner:String, binary:String, fragment:String,
			home:String, quiet:Bool):Int {
		var invocation = invocation(project, home);
		invocation.discardCacheOfOtherToolchain(binary);
		if (!needsReconfigure(binary, runner))
			return 0;
		return ProcessRunner.run(CMakeToolchain.require(home), [
			"-S",
			runner,
			"-B",
			binary,
			"-DCMAKE_BUILD_TYPE=Release",
			'-DHAXEON_GENERATED_DIR=${Paths.directory(fragment)}',
			CMakeInvocation.projectInclude(home)
		].concat(invocation.generator).concat(invocation.toolchain), project.root, invocation.environment, !quiet);
	}

	public static function writeFragment(project:ResolvedProject, app:AppManifest, home:String, platform:String,
			module:String, aheadOfTime:Bool = false, optimizedDebug = false):String {
		var generatedDir = Paths.join([
			ProjectBuild.outputDirectory(project, false),
			"generated",
			platform
		]),
			fragment = Paths.join([generatedDir, "haxeon.cmake"]);
		writeIfChanged(fragment,
			fragmentText(project, app, home, platform, module, aheadOfTime, optimizedDebug, generatedDir));
		return fragment;
	}

	/**
	 * The directory of the native host a web app's page loads beside its program, or null when no package the app depends on has
	 * native code. The host directory holds `host.js`, `host.wasm` and the `haxeon_memory_contract.json` the program is compiled
	 * against, and is bundled as the page's `host/`. `wasm32` uses a partitioned (v1) host with NativeKit's bounded allocator;
	 * `wasm-gc` uses a host-managed (v2) host with Emscripten's own native allocator. It is the SDK's prebuilt host when that
	 * has every native package of the app, and otherwise the host the app's web runner builds from the generated fragment with
	 * Emscripten (`prepareWebHost`).
	 */
	public static function webHost(project:ResolvedProject, home:String, target:Target):Null<String> {
		var needsHost = false, prebuilt = true, usesAudio = false;
		for (resolved in project.packages.packages) {
			var native = resolved.manifest.native;
			if (native == null)
				continue;
			needsHost = true;
			if (native.cmake == null || PREBUILT_HOST_TARGETS.indexOf(native.cmake.target) < 0)
				prebuilt = false;
			else if (native.cmake.target == "nativekit_audio")
				usesAudio = true;
		}
		if (!needsHost)
			return null;
		var app = project.manifest.app;
		if (app != null && app.webTrimHost && emcmake(home) != null)
			prebuilt = false;
		var wasmGc = isWasmGc(target);
		if (prebuilt) {
			var preferred = prebuiltWebHost(home, app, usesAudio, wasmGc);
			if (HostFiles.exists(Paths.join([preferred, CONTRACT])))
				return preferred;
			// Fall back to a prebuilt v1 host on older SDKs without host-gc when Emscripten is unavailable.
			if (wasmGc && emcmake(home) == null) {
				var legacy = prebuiltWebHost(home, app, usesAudio, false);
				if (HostFiles.exists(Paths.join([legacy, CONTRACT])))
					return legacy;
			}
		}
		return Paths.join([webNativeDirectory(project, target), "host"]);
	}

	static function prebuiltWebHost(home:String, app:Null<AppManifest>, usesAudio:Bool, wasmGc:Bool):String {
		var prefix = wasmGc ? "host-gc" : "host";
		if (app != null && app.webText == "skribidi")
			return Paths.join([home, "platforms", "web", '$prefix-skribidi']);
		var uiHost = Paths.join([home, "platforms", "web", '$prefix-ui']);
		return !usesAudio && HostFiles.exists(Paths.join([uiHost, CONTRACT])) ? uiHost : Paths.join([
			home,
			"platforms",
			"web",
			prefix
		]);
	}

	/**
	 * Configures the native host of the app's web runner (`web/CMakeLists.txt`) with Emscripten's emcmake, when `host` is the
	 * one its build makes (`webHost`), so that the host's memory contract is there for the program's compile. The build itself
	 * follows the program's (`bundleWeb`), whose imports are the host's exports.
	 */
	public static function prepareWebHost(project:ResolvedProject, app:AppManifest, home:String, target:Target,
			host:String, module:String, quiet:Bool):Void {
		if (!builtByRunner(project, target, host))
			return;
		var binary = webNativeDirectory(project, target);
		var runner = runnerDirectory(project, app, home, "web");
		if (!HostFiles.exists(Paths.join([runner, "CMakeLists.txt"])))
			throw new UsageError('The SDK\'s prebuilt web host lacks native packages this app depends on (${hostPackages(project).join(", ")}), '
				+ 'which its web runner builds with web/CMakeLists.txt; restore it with: haxeon create . --update-runner --platforms web');
		var fragment = writeFragment(project, app, home, "web", module);
		if (!needsReconfigure(binary, runner))
			return;
		var emcmake = emcmake(home);
		if (emcmake == null)
			throw new UsageError('Building this web app\'s native packages (${hostPackages(project).join(", ")}) needs Emscripten, which '
				+ 'the SDK\'s prebuilt web host does not replace: install emsdk (https://emscripten.org/docs/getting_started/) and put '
				+ 'emcmake on PATH or set EMSDK');
		var invocation = CMakeInvocation.forEmscripten(home, sourceDirectories(project));
		var memoryMode = isWasmGc(target) ? "host-managed" : "partitioned";
		var status = ProcessRunner.run(emcmake, [
			CMakeToolchain.require(home),
			"-S",
			runner,
			"-B",
			binary,
			"-DCMAKE_BUILD_TYPE=Release",
			"-DCMAKE_C_FLAGS_RELEASE=-Oz -DNDEBUG",
			"-DCMAKE_CXX_FLAGS_RELEASE=-Oz -DNDEBUG",
			'-DHAXEON_WEB_MEMORY_MODE=$memoryMode',
			'-DHAXEON_GENERATED_DIR=${Paths.directory(fragment)}'
		].concat(invocation.generator).concat(invocation.toolchain), project.root, invocation.environment, !quiet);
		if (status != 0)
			throw new UsageError('Configuring the web app\'s native host with Emscripten failed (status $status)');
	}

	/**
	 * Stages the page under `build/web/TARGET/`: the web runner's files, the SDK's `haxeon-host.js`, the program as `main.wasm`
	 * and, with a native host, that host as `host/`. A host the app's runner builds is built here first, exporting the C
	 * functions the program imports from the native packages' libraries. Returns the page.
	 */
	public static function bundleWeb(project:ResolvedProject, app:AppManifest, home:String, target:Target,
			module:String,
			host:Null<String>, quiet:Bool, release:Bool = false):String {
		var platform = "web",
			runner = runnerDirectory(project, app, home, platform),
			targetName = target.toString(),
			bundle = Paths.join([buildDirectory(project, platform), targetName]),
			binary = webNativeDirectory(project, target);
		HostFiles.createDirectory(bundle);
		for (entry in HostFiles.readDirectory(runner))
			// The host's CMake project and runner metadata are not part of the page.
			if (entry != "CMakeLists.txt" && !entry.startsWith(".haxeon-runner-"))
				copy(Paths.join([runner, entry]), Paths.join([bundle, entry]), project);
		var bundledModule = Paths.join([bundle, "main.wasm"]);
		if (module != bundledModule)
			HostFiles.copy(module, bundledModule);
		if (release && (targetName == "wasm32" || targetName == "wasm-gc"))
			optimizeWasmModule(home, bundledModule, project.root, targetName == "wasm-gc");
		writeIfChanged(Paths.join([bundle, "haxeon-host.js"]),
			compiler.backend.wasm.WasmHostEmitter.emitFromBytes(HostFiles.readBytes(bundledModule), true));
		if (host != null && builtByRunner(project, target, host)) {
			writeIfChanged(webExports(project), JsonText.strings(hostExports(project, bundledModule)) + "\n");
			var invocation = CMakeInvocation.forEmscripten(home, sourceDirectories(project));
			if (ProcessRunner.run(CMakeToolchain.require(home), ["--build", binary], project.root,
				invocation.environment, !quiet) != 0)
				throw new UsageError('Building the web app\'s native host in $binary failed');
		} else
			writeFragment(project, app, home, platform, module);
		if (host != null)
			copy(host, Paths.join([bundle, "host"]), project);
		writeIfChanged(Paths.join([bundle, "haxeon-build.js"]), 'export const target = "$targetName";\n'
			+ 'export const module = new URL("./main.wasm", import.meta.url);\n');
		return Paths.join([bundle, "index.html"]);
	}

	/** The native targets of the SDK's prebuilt web host (scripts/build-web-sdk.sh). */
	static final PREBUILT_HOST_TARGETS = ["haxeon_nativekit", "nativekit_canvas", "nativekit_ui", "nativekit_audio"];

	/** The memory contract's file in a host directory. */
	static inline final CONTRACT = "haxeon_memory_contract.json";

	static inline function isWasmGc(target:Target):Bool
		return target.toString() == "wasm-gc";

	/** The CMake build of the app's web native host, whose `host/` is the host directory. */
	static function webNativeDirectory(project:ResolvedProject, target:Target):String
		return Paths.join([buildDirectory(project, "web"), isWasmGc(target) ? "native-wasm-gc" : "native"]);

	/** Whether `host` is the one the app's web runner builds, not the SDK's prebuilt host. */
	static function builtByRunner(project:ResolvedProject, target:Target, host:String):Bool
		return Paths.normalize(Paths.directory(host)) == Paths.normalize(webNativeDirectory(project, target));

	/** The JSON list of the host's exports, which the fragment names as HAXEON_WEB_EXPORTS. */
	static function webExports(project:ResolvedProject):String
		return Paths.join([ProjectBuild.outputDirectory(project, false), "generated", "web", "host-exports.json"]);

	static function hostPackages(project:ResolvedProject):Array<String>
		return [
			for (resolved in project.packages.packages)
				if (resolved.manifest.native != null) resolved.name
		];

	/**
	 * What the host exports, as Emscripten names C functions: malloc and free, which haxeon-host.js allocates the program's
	 * native memory with, and each function the program at `module` imports from a native package's library (an import module
	 * is the library an HXI interface names). The contract's functions are the SDK's, exported by their source.
	 */
	static function hostExports(project:ResolvedProject, module:String):Array<String> {
		var names = new Map<String, Bool>();
		for (resolved in project.packages.packages) {
			var native = resolved.manifest.native;
			if (native == null)
				continue;
			if (native.cmake != null)
				for (library in libraries(native.cmake))
					names.set(library, true);
			else if (native.hxon != null)
				for (library in hxonLibraries(native.hxon))
					names.set(library, true);
			else if (resolved.nativeSources.length > 0)
				names.set(resolved.name, true);
		}
		var exports = ["_malloc", "_free"];
		for (entry in wasmImports(HostFiles.readBytes(module)))
			if (entry.isFunction && names.exists(entry.module) && exports.indexOf("_" + entry.name) < 0)
				exports.push("_" + entry.name);
		std.Comparison.sort(exports);
		return exports;
	}

	/** The libraries a package's CMake project builds for the program to bind: those its manifest names, or its target. */
	static function libraries(cmake:project.PackageManifest.NativeCMakeManifest):Array<String>
		return cmake.libraries.length > 0 ? cmake.libraries : [cmake.target];

	/** The libraries a package's `native.hxon` builds for the program to bind: those its manifest names, or its target. */
	static function hxonLibraries(hxon:project.PackageManifest.NativeHxonManifest):Array<String>
		return hxon.libraries.length > 0 ? hxon.libraries : [hxon.target];

	/** A valid CMake target name for a plain `[native]` source package without `[native.cmake]`. */
	static function sourceTarget(packageName:String):String {
		var buffer = new StringBuilder();
		for (code in packageName.utf16Units()) {
			var ok = (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code)
				|| (code >= "0".code && code <= "9".code) || code == "_".code || code == "-".code;
			buffer.appendChar(ok ? code : "_".code);
		}
		return "haxeon_native_" + buffer.toString();
	}

	/**
	 * Emscripten's emcmake, or null without one: EMSDK's, then the first on PATH, then the emsdk a checkout's
	 * vendor/nativekit/tools/setup-web.sh installs, which builds the SDK's prebuilt host.
	 */
	static function emcmake(home:String):Null<String> {
		var name = HostSystem.isWindows() ? "emcmake.bat" : "emcmake",
			candidates:Array<String> = [],
			emsdk = Environment.variable("EMSDK");
		if (emsdk != null && emsdk != "")
			candidates.push(Paths.join([emsdk, "upstream", "emscripten", name]));
		var path = Environment.variable("PATH");
		if (path != null)
			for (directory in path.split(HostSystem.isWindows() ? ";" : ":"))
				if (directory != "")
					candidates.push(Paths.join([directory, name]));
		var source = Sdk.source(home);
		if (source != null)
			candidates.push(Paths.join([
				source,
				"vendor",
				"nativekit",
				".tools",
				"emsdk",
				"upstream",
				"emscripten",
				name
			]));
		for (candidate in candidates)
			if (HostFiles.exists(candidate) && !HostFiles.isDirectory(candidate))
				return candidate;
		return null;
	}

	/** Binaryen's wasm-opt, or null when unavailable: alongside emsdk first, then on PATH. */
	static function wasmOpt(home:String):Null<String> {
		var name = HostSystem.isWindows() ? "wasm-opt.exe" : "wasm-opt",
			candidates:Array<String> = [],
			emsdk = Environment.variable("EMSDK");
		if (emsdk != null && emsdk != "")
			candidates.push(Paths.join([emsdk, "upstream", "bin", name]));
		var emcmakePath = emcmake(home);
		if (emcmakePath != null)
			candidates.push(Paths.join([Paths.directory(Paths.directory(emcmakePath)), "bin", name]));
		var path = Environment.variable("PATH");
		if (path != null)
			for (directory in path.split(HostSystem.isWindows() ? ";" : ":"))
				if (directory != "")
					candidates.push(Paths.join([directory, name]));
		for (candidate in candidates)
			if (HostFiles.exists(candidate) && !HostFiles.isDirectory(candidate))
				return candidate;
		return null;
	}

	static function optimizeWasmModule(home:String, modulePath:String, cwd:String, wasmGc:Bool):Void {
		var tool = wasmOpt(home);
		if (tool == null)
			return;
		var optimized = modulePath + ".opt";
		var args = [
			"-Oz",
			"--enable-bulk-memory",
			"--enable-sign-ext",
			"--enable-mutable-globals",
			"--enable-nontrapping-float-to-int",
			"--enable-multivalue",
			"--enable-reference-types",
			"--enable-exception-handling",
			"--enable-gc"
		];
		if (wasmGc)
			args.push("--closed-world");
		args.push("--merge-similar-functions");
		args.push("--strip-debug");
		args.push(modulePath);
		args.push("-o");
		args.push(optimized);
		var status = ProcessRunner.run(tool, args, cwd, new Map(), false);
		if (status == 0 && HostFiles.exists(optimized)) {
			HostFiles.copy(optimized, modulePath);
			HostFiles.deleteFile(optimized);
		} else if (HostFiles.exists(optimized)) {
			HostFiles.deleteFile(optimized);
		}
	}

	/**
	 * The imports of a WebAssembly module, from its import section: each one's module, name and whether it is a function. Value
	 * types of the GC proposal (wasm-gc) are read as far as an import needs: a reference type's heap type.
	 */
	static function wasmImports(bytes:std.bytes.Bytes):Array<{module:String, name:String, isFunction:Bool}> {
		var position = 8;
		if (bytes.length < 8 || bytes.getInt32(0) != 0x6d736100)
			throw new UsageError("The program is not a WebAssembly module");
		function unsigned():Int {
			var result = 0, shift = 0, byte;
			do {
				byte = bytes.get(position++);
				result |= (byte & 0x7f) << shift;
				shift += 7;
			} while (byte & 0x80 != 0);
			return result;
		}
		function name():String {
			var length = unsigned(), text = bytes.getString(position, length);
			position += length;
			return text;
		}
		function limits():Void {
			var flags = bytes.get(position++);
			unsigned();
			if (flags & 1 != 0)
				unsigned();
		}
		// A value or reference type: one byte, or a nullable or non-null reference's prefix and its heap type (a signed LEB).
		function valueType():Void {
			var code = bytes.get(position++);
			if (code == 0x63 || code == 0x64)
				unsigned();
		}
		var imports = [];
		while (position < bytes.length) {
			var id = bytes.get(position++), size = unsigned(), end = position + size;
			if (id == 2) {
				for (_ in 0...unsigned()) {
					var module = name(), field = name(), kind = bytes.get(position++);
					switch kind {
						case 0 | 4:
							if (kind == 4)
								position++;
							unsigned();
						case 1:
							valueType();
							limits();
						case 2:
							limits();
						case 3:
							valueType();
							position++;
						case _:
							throw new UsageError('The program imports $module.$field as an unknown kind ($kind)');
					}
					imports.push({module: module, name: field, isFunction: kind == 0});
				}
				break;
			}
			position = end;
		}
		return imports;
	}

	static function copy(source:String, destination:String, project:ResolvedProject):Void {
		if (HostFiles.isDirectory(source)) {
			switch std.fs.Files.copyTree(source, destination) {
				case Ok():
				case Err(error):
					throw new UsageError('Could not copy $source into the web bundle at $destination: ${error.describe()}');
			}
			return;
		}
		HostFiles.createDirectory(Paths.directory(destination));
		HostFiles.copy(source, destination);
	}

	static function buildDirectory(project:ResolvedProject, platform:String):String
		return Paths.join([ProjectBuild.outputDirectory(project, false), platform]);

	/**
	 * Whether `binary` needs a fresh CMake configure for `runner`: when the cache or Ninja graph is missing, or when the
	 * cached `CMAKE_HOME_DIRECTORY` points at a different runner directory (for example, after `--eject` or removing an
	 * ejected runner). In the latter case the stale cache and Ninja file are removed so CMake reconfigures cleanly.
	 */
	static function needsReconfigure(binary:String, runner:String):Bool {
		var cache = Paths.join([binary, "CMakeCache.txt"]),
			ninjaFile = Paths.join([binary, "build.ninja"]);
		if (!HostFiles.exists(cache) || !HostFiles.exists(ninjaFile))
			return true;
		var cachedSource = CMakeInvocation.cacheEntry(binary, "CMAKE_HOME_DIRECTORY");
		if (cachedSource != null && Paths.normalize(cachedSource) != Paths.normalize(runner)) {
			HostFiles.deleteFile(cache);
			if (HostFiles.exists(ninjaFile))
				HostFiles.deleteFile(ninjaFile);
			return true;
		}
		return false;
	}

	/**
	 * The fragment: data only (docs/design/SDK_LAYOUT.md). The app's fields and module, the SDK's CMake package as a hint for the
	 * runner's find_package(Haxeon), and each native package, dependencies first, for haxeon_add_app (or the web's
	 * haxeon_add_web_host, which also reads the host's exports) to add to the graph.
	 */
	static function fragmentText(project:ResolvedProject, app:AppManifest, home:String, platform:String, module:String,
			aheadOfTime:Bool, optimizedDebug:Bool, generatedDir:String):String {
		var lines = [
			"# Generated by haxeon build for this app's runner (docs/design/PROJECT_BUILDS.md); written again by every build, so",
			"# edits are lost. The runner's CMakeLists.txt includes it, then find_package(Haxeon) and haxeon_add_app read it.",
			'set(HAXEON_APP_NAME ${quote(app.name)})',
			'set(HAXEON_APP_ID ${quote(app.id)})',
			'set(HAXEON_APP_VERSION ${quote(app.version)})',
			// One of the two: the bytecode the VM runs, or the program's C, compiled ahead of time.
			'set(HAXEON_MODULE ${aheadOfTime ? '""' : quote(module)})',
			'set(HAXEON_MODULE_C ${aheadOfTime ? quote(module + ".c") : '""'})',
			// An optimized-debug build keeps full debug information (HaxeonApp.cmake).
			'set(HAXEON_MODULE_OPTIMIZED_DEBUG ${optimizedDebug ? "ON" : "OFF"})',
			// The program's build id, which the app keeps beside its program (`ProgramIdentity.current`).
			'set(HAXEON_BUILD_ID ${quote(module + ".build-id")})',
			'set(Haxeon_DIR ${quote(Sdk.cmakeDirectory(home))})'
		];
		if (platform == "web") {
			lines.push('set(HAXEON_WEB_EXPORTS ${quote(webExports(project))})');
			if (app.webText == "skribidi")
				lines.push('set(NKCANVAS_WEB_CANVAS_TEXT OFF CACHE BOOL "" FORCE)');
			else
				lines.push('set(NKCANVAS_EMBED_DEFAULT_FONT OFF CACHE BOOL "" FORCE)');
		}
		var packageTargets = new Map<String, String>();
		for (resolved in project.packages.packages) {
			var native = resolved.manifest.native;
			if (native == null)
				continue;
			if (native.cmake != null)
				packageTargets.set(resolved.name, native.cmake.target);
			else if (native.hxon != null)
				packageTargets.set(resolved.name, native.hxon.target);
			else if (resolved.nativeSources.length > 0)
				packageTargets.set(resolved.name, sourceTarget(resolved.name));
		}
		var runnerTarget = platformTarget(platform),
			runnerEnv = BuildEnvironment.ofProject(project, BuildProfile.Release, runnerTarget),
			compilerKind = NativeHxonModel.detectCompilerKind(runnerEnv,
				platform != "web" && platform != "android" && ZigToolchain.isRequestedByEnv());
		var names:Array<String> = [];
		for (resolved in project.packages.packages) {
			var native = resolved.manifest.native;
			if (native == null)
				continue;
			if (native.cmake != null) {
				names.push(resolved.name);
				var prefix = 'HAXEON_PACKAGE_${resolved.name}';
				lines.push('set(${prefix}_SOURCE ${quote(Paths.join([resolved.root, native.cmake.source]))})');
				lines.push('set(${prefix}_TARGET ${native.cmake.target})');
				lines.push('set(${prefix}_LIBRARIES ${libraries(native.cmake).join(" ")})');
			} else if (native.hxon != null) {
				var hxon = native.hxon,
					hxonPath = resolved.nativeHxonFile != null ? resolved.nativeHxonFile
						: Paths.normalize(Paths.join([resolved.root, hxon.file])),
					model = NativeHxonModel.load(hxonPath, runnerEnv, compilerKind),
					closure = model.orderedClosure(hxon.target),
					rootTarget = model.target(hxon.target);
				if (rootTarget == null)
					throw new UsageError('$hxonPath has no target "${hxon.target}"');
				var generatedCMakeDir = Paths.join([generatedDir, "hxon-cmake", resolved.name]);
				NativeHxonCMake.writePackage(generatedCMakeDir, model, closure, rootTarget, hxon.library,
					resolved.name, runnerTarget, home, packageTargets);
				names.push(resolved.name);
				var prefix = 'HAXEON_PACKAGE_${resolved.name}';
				lines.push('set(${prefix}_SOURCE ${quote(generatedCMakeDir)})');
				lines.push('set(${prefix}_TARGET ${hxon.target})');
				lines.push('set(${prefix}_LIBRARIES ${hxonLibraries(hxon).join(" ")})');
			} else if (resolved.nativeSources.length > 0) {
				names.push(resolved.name);
				var prefix = 'HAXEON_PACKAGE_${resolved.name}',
					target = sourceTarget(resolved.name),
					sources = [for (source in resolved.nativeSources) quote(source)],
					includes = [for (directory in resolved.includeDirs) quote(directory)];
				lines.push('set(${prefix}_SOURCES ${sources.join(" ")})');
				lines.push('set(${prefix}_INCLUDES ${includes.join(" ")})');
				if (native.standard != null && native.standard != "")
					lines.push('set(${prefix}_STANDARD ${quote(native.standard)})');
				lines.push('set(${prefix}_TARGET $target)');
				lines.push('set(${prefix}_LIBRARIES $target)');
			}
		}
		lines.push('set(HAXEON_PACKAGES ${names.join(" ")})');
		return lines.join("\n") + "\n";
	}

	static function platformTarget(platform:String):Target {
		var host = Target.detectHost();
		return switch platform {
			case "web": new Target(TargetOs.Wasm, TargetArch.Wasm32, TargetAbi.Wasm);
			case "android": new Target(TargetOs.Android, TargetArch.Arm64, TargetAbi.Android);
			case "linux": host.os == TargetOs.Linux ? host : new Target(TargetOs.Linux, host.arch, TargetAbi.Gnu);
			case "windows": host.os == TargetOs.Windows
				? host : new Target(TargetOs.Windows, host.arch, TargetAbi.Msvc);
			case "macos": host.os == TargetOs.MacOS ? host : new Target(TargetOs.MacOS, host.arch, TargetAbi.Darwin);
			default: host;
		};
	}

	static function quote(text:String):String
		return '"' + text.replace("\\", "/").replace("\"", "\\\"") + '"';

	static function writeIfChanged(path:String, text:String):Void {
		if (HostFiles.exists(path) && HostFiles.readText(path) == text)
			return;
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, text);
	}
}
