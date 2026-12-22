package build.native;

import build.Artifact;
import build.Artifact.ArtifactKind;
import build.ArtifactId;
import build.BuildEnvironment.BuildProfile;
import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionFlags;
import build.execution.ExecutionAction.ActionKind;
import build.execution.ProcessRunner;
import build.Target;
import build.Target.TargetAbi;
import build.Target.TargetOs;
import compiler.core.InternalError;
import haxe.io.Path;
import project.FfiManifest.ResolvedFfiImport;
import project.ResolvedPackage;
import project.ResolvedProject;

/** Resolved identity and directories of a package's CMake tree. */
typedef CMakeTree = {
	final identity:String;
	final source:String;
	final root:Null<String>;
	final buildDirectory:String;
}

/** Delegates an existing CMake project as one coarse native provider. */
class NativeCMakeProvider {
	public static function lowerPackage(resolvedPackage:ResolvedPackage, artifacts:Array<Artifact>,
			context:LoweringContext):{
				actions:Array<ExecutionAction>,
				artifactActions:Map<String, Array<ActionId>>
			} {
		var native = resolvedPackage.manifest.native,
			cmake = native == null ? null : native.cmake;
		if (cmake == null)
			throw new InternalError('Package "${resolvedPackage.name}" has no native.cmake provider');
		if (!context.sharedNative && context.nativeCache != null)
			resolveRealPaths(context);
		var cached = !context.sharedNative && context.nativeCache != null,
			home = cached ? NativeCache.canonical(context.compilerHome) : context.compilerHome,
			scripts = build.Sdk.cmakeDirectory(home),
			layout = context.layout,
			ninja = ninjaAvailable(context.environment.target, context.compilerHome),
			ninjaProgram = ninjaExecutable(home),
			ownTree = tree(resolvedPackage, context),
			source = ownTree.source,
			cmakeInputs = [Path.join([source, "CMakeLists.txt"])].concat(resolvedPackage.nativeCMakeInputs),
			shared = context.sharedNative,
			identity = ownTree.identity,
			sharedRoot = ownTree.root,
			buildDirectory = ownTree.buildDirectory,
			// The packages whose CMake projects this one builds on (the UI package on nativekit's): each is built in its own
			// tree first, and this one finds it there with find_package, as an app's graph has its targets.
			dependencies = cmakeDependencies(resolvedPackage, context),
			dependencyTrees = if (shared) {
				var sharedDeps = context.sharedCMakeDependencies;
				if (sharedDeps != null)
					sharedDeps.get(identity) ?? [];
				else {
					var project = context.project;
					project == null ? [] : (sharedCMakeDependencies([project], context).get(identity) ?? []);
				}
			} else [for (dependency in dependencies) tree(dependency, context)],
			libraryPrefix = context.environment.target.os == TargetOs.Windows ? "" : "lib",
			cmakeLibrary = cmake.library,
			legacyOutput = if (shared) {
				var root = sharedRoot
					?? throw new InternalError('Shared CMake package "${resolvedPackage.name}" has no root');
				cmakeLibrary == null ? Path.join([root, "out", cmake.target]) : Path.join([
					root,
					"out",
					libraryPrefix + cmakeLibrary + context.environment.toolchain.sharedLibrarySuffix
				]);
			} else if (cached) {
			var root = sharedRoot
				?? throw new InternalError('Cached CMake package "${resolvedPackage.name}" has no root');
			cmakeLibrary == null ? Path.join([
				root,
				"out",
				resolvedPackage.name + ".hdll"
			]) : Path.join([
				root,
				"out",
				libraryPrefix + cmakeLibrary + context.environment.toolchain.sharedLibrarySuffix
			]);
		} else {
			cmakeLibrary == null ? layout.haxeonNativeLibraryPath(resolvedPackage.name)
				: layout.cmakeSharedLibraryPath(resolvedPackage.name, cmakeLibrary);
		},
			outputDirectory = Path.directory(legacyOutput),
			outputs = cmake.libraries.length == 0 ? [legacyOutput] : [
				for (name in cmake.libraries)
					Path.join([
						outputDirectory,
						(context.environment.target.os == TargetOs.Windows ? "" : "lib") + name
							+ context.environment.toolchain.sharedLibrarySuffix
					])
			],
			runDirectory = shared ? source : resolvedPackage.root,
			publishedDirectory = layout.packageRoot(resolvedPackage.name),
			publishScript = Path.join([
				scripts,
				"haxeon-publish.cmake"
			]),
			publishId = publishAction(resolvedPackage.name, context),
			configuration = context.environment.profile == BuildProfile.Debug ? "Debug" : "Release",
			// HAXEON_NATIVE_OUTPUT_DIR and HAXEON_TARGET are offered to every project; one that does not read them is no
			// reason for its configure to warn about them.
			configureArguments = [
				"--no-warn-unused-cli",
				"-S",
				source,
				"-B",
				buildDirectory,
				"-DHAXEON_NATIVE_OUTPUT_DIR=" + outputDirectory,
				"-DHAXEON_TARGET=" + context.environment.target.toString(),
				"-DHAXEON_SDK_DIR=" + context.compilerHome,
				"-DCMAKE_BUILD_TYPE="
					+ configuration
			].concat(cached ? publishedRunPath(context, dependencies, dependencyTrees) : [])
			.concat(dependencyTrees.length == 0 ? [] : [
				"-DCMAKE_PREFIX_PATH=" + [for (dependency in dependencyTrees) dependency.buildDirectory].join(";")
			])
			.concat(generatorArguments(context.environment.target, context.compilerHome, home, false)),
			windowsNinja = ninja && context.environment.target.os == TargetOs.Windows,
			configureId = configureAction(identity, context),
			buildId = buildAction(identity, context),
			toolchain = new NativeToolchain(context.environment),
			ccache = compilerLauncher(home, windowsNinja),
			compilerCache = NativeCompilerCache.environment(ccache, context.environment.projectRoot, source);
		// A shared tree is checked under its lock, in the configure step (haxeon-locked.cmake).
		if (!cached)
			discardCacheOfOtherSource(buildDirectory, source);
		var nativeCache = context.nativeCache,
			toolchainSettings = toolchainArguments(home, windowsNinja, ccache),
			entries = initialCacheEntries(context),
			probe = entries == null || nativeCache == null ? null : NativeCache.toolchainProbe(nativeCache, layout,
				context.environment,
				entries, ninjaProgram),
			probeId = probe == null ? null : new ActionId('native-cmake-toolchain:${probe.key}');
		if (probe == null)
			for (argument in toolchainSettings)
				configureArguments.push(argument);
		else {
			configureArguments.push("-C");
			configureArguments.push(probe.initialCache);
		}
		if (cmake.libraries.length > 0) {
			configureArguments.push("-DCMAKE_LIBRARY_OUTPUT_DIRECTORY=" + outputDirectory);
			configureArguments.push("-DCMAKE_RUNTIME_OUTPUT_DIRECTORY=" + outputDirectory);
		}
		if (context.environment.target.os == TargetOs.Windows) {
			configureArguments.push("-DCMAKE_ARCHIVE_OUTPUT_DIRECTORY=" + outputDirectory);
			configureArguments.push("-DCMAKE_ARCHIVE_OUTPUT_DIRECTORY_DEBUG=" + outputDirectory);
			configureArguments.push("-DCMAKE_ARCHIVE_OUTPUT_DIRECTORY_RELEASE=" + outputDirectory);
			configureArguments.push("-DCMAKE_LIBRARY_OUTPUT_DIRECTORY=" + outputDirectory);
			configureArguments.push("-DCMAKE_LIBRARY_OUTPUT_DIRECTORY_DEBUG=" + outputDirectory);
			configureArguments.push("-DCMAKE_LIBRARY_OUTPUT_DIRECTORY_RELEASE=" + outputDirectory);
			configureArguments.push("-DCMAKE_RUNTIME_OUTPUT_DIRECTORY=" + outputDirectory);
			configureArguments.push("-DCMAKE_RUNTIME_OUTPUT_DIRECTORY_DEBUG=" + outputDirectory);
			configureArguments.push("-DCMAKE_RUNTIME_OUTPUT_DIRECTORY_RELEASE=" + outputDirectory);
		}
		// haxeon-native.cmake keeps frame pointers off Windows, for the sampling profiler, and instruments when asked.
		configureArguments.push("-DCMAKE_PROJECT_INCLUDE=" + Path.join([scripts, "haxeon-native.cmake"]));
		for (file in ["haxeon-native.cmake", "haxeon-frame-pointers.cmake"])
			cmakeInputs.push(Path.join([scripts, file]));
		var instrumenting = instrumentArguments(context);
		for (argument in instrumenting)
			configureArguments.push(argument);
		if (instrumenting.length > 0)
			cmakeInputs.push(Path.join([scripts, "haxeon-instrument.cmake"]));
		// Builds in other worktrees and editors use the same shared trees. Each step holds the tree's lock only while it
		// runs (an OS file lock, released when the process ends), so the Haxe compiles of different builds still overlap.
		// A step that another build ran after this one began is skipped under the lock (`EXPECT` names what it leaves).
		// The build step is not preceded by a hash of its source tree: it always runs, and the executor fingerprints it by
		// what it produced (`Executor.fingerprintFor`).
		var lockFile = cached ? sharedRoot + ".lock" : null,
			locked = (command:String, arguments:Array<String>, ?extra:Array<String>) -> {
				if (!cached)
					return Process(command, arguments, runDirectory, compilerCache);
				return Process("cmake", [
					"-DLOCK=" + lockFile,
					"-DHOLDER=haxeon build " + context.environment.projectRoot,
				].concat(extra == null ? [] : extra).concat([
					"-P",
					Path.join([scripts, "haxeon-locked.cmake"]),
					"--",
					command
				]).concat(arguments), runDirectory, compilerCache);
			};
		// A tree's configure needs only what the configures of the trees it builds on generate (their exported targets and
		// package configuration, which CMake writes without checking that the libraries exist); its build needs their libraries.
		// So it configures while they still build.
		var actions:Array<ExecutionAction> = [
			ExecutionAction.create(configureId, [
				for (dependency in dependencyTrees)
					configureAction(dependency.identity, context)
			].concat(probeId == null ? [] : [probeId]), cmakeInputs, [Path.join([
				buildDirectory,
				"CMakeCache.txt"
			])],
				'Configure CMake package $identity',
				locked("cmake", configureArguments, [
					"-DSTEP=configure",
					"-DCACHE_FILE=" + Path.join([buildDirectory, "CMakeCache.txt"]),
					"-DSOURCE=" + source,
					"-DEXPECT=" + Path.join([buildDirectory, "CMakeCache.txt"])
				].concat(probe == null ? [] : [
					"-DSEED=" + Path.join([probe.build, "CMakeFiles"]),
					"-DSEED_MARK=" + probe.marker
				])), new ActionFlags().orderOnly().local().underSharedLock(cached)),
			ExecutionAction.create(buildId, [configureId].concat([
				for (dependency in dependencyTrees)
					buildAction(dependency.identity, context)
			]), [source], outputs,
				'Build CMake target ${cmake.target} -> ${outputs.join(", ")}',
				locked("cmake", [
					"--build",
					buildDirectory,
					"--target",
					cmake.target,
					"--config",
					configuration
				], [
					"-DSTEP=build",
					"-DEXPECT=" + outputs.join(";")
				]),
				new ActionFlags().delegated().jobserver(ninja).local().underSharedLock(cached))
		],
			artifactActions:Map<String, Array<ActionId>> = [];
		// Every package of the project lowers the same probe; the plan keeps one (ActionMerge).
		if (probe != null && probeId != null && entries != null)
			actions.unshift(ExecutionAction.create(probeId, [], [], [probe.marker],
				'Detect the native toolchain for shared CMake trees (${probe.key})', Process("cmake", [
					"-DLOCK=" + probe.root + ".lock",
					"-DHOLDER=haxeon build " + context.environment.projectRoot,
					"-DSTEP=probe",
					"-DPROBE_SOURCE=" + probe.source,
					"-DPROBE_BUILD=" + probe.build,
					"-DPROBE_CACHE=" + probe.initialCache,
					"-DPROBE_ENTRIES=" + entries.join(";"),
					"-DPROBE_MARK=" + probe.marker,
					"-DEXPECT=" + probe.marker,
					"-P",
					Path.join([scripts, "haxeon-locked.cmake"]),
					"--",
					"cmake",
					"-C",
					probe.initialCache,
					"-S",
					probe.source,
					"-B",
					probe.build,
					"-G",
					"Ninja",
					"-DCMAKE_BUILD_TYPE=Release"
				].concat(Path.isAbsolute(ninjaProgram) ? ["-DCMAKE_MAKE_PROGRAM=" + ninjaProgram] : []),
				context.environment.projectRoot, new Map()), new ActionFlags().orderOnly().local().underSharedLock()));
		// The tree's runtime libraries, with the DLLs the package's targets leave beside them, reach the directory that programs
		// and scripts load this project's libraries from. Files that are already identical are left alone, so a library a
		// running program holds is not rewritten.
		if (cached) {
			var published = [for (output in outputs) Path.join([publishedDirectory, Path.withoutDirectory(output)])];
			actions.push(ExecutionAction.create(publishId, [buildId], [publishScript], published,
				'Publish CMake package $identity -> $publishedDirectory',
				locked("cmake", [
					"-DFROM=" + outputDirectory,
					"-DTO=" + publishedDirectory,
					"-DLINK=1",
					"-P",
					publishScript
				], [
					"-DSTEP=publish",
					"-DEXPECT=" + published.join(";")
				]),
				new ActionFlags().delegated().local().underSharedLock()));
		}
		for (artifact in artifacts)
			if (artifact.id.packageId == resolvedPackage.name && artifact.id.kind == ArtifactKind.NativeSharedLibrary)
				artifactActions.set(artifact.id.key(), [cached ? publishId : buildId]);
		for (artifact in artifacts)
			if (artifact.id.packageId == resolvedPackage.name
				&& artifact.id.kind == ArtifactKind.FfiNativeSharedLibrary) {
				var ffiName = artifact.details.get("ffi");
				if (ffiName == null)
					throw new InternalError('CMake FFI shared library ${artifact.id} is missing its FFI name');
				var imports = [
					for (candidate in resolvedPackage.ffiImports)
						if (candidate.config.name == ffiName) candidate
				];
				if (imports.length != 1)
					throw new InternalError('CMake FFI shared library ${artifact.id} refers to missing FFI import $ffiName');
				var ffi:ResolvedFfiImport = imports[0],
					sourceRelative = 'ffi/$ffiName/$ffiName-thunks.cpp',
					thunkSource = layout.ffiThunkSourcePath(resolvedPackage.name, ffiName),
					thunkObject = layout.objectPath(resolvedPackage.name, sourceRelative),
					compileId = new ActionId('native-compile:${artifact.id.key()}'),
					compileDependencies:Array<ActionId> = [],
					compileInputs = [thunkSource, ffi.header].concat(ffi.includes),
					includeDirs = resolvedPackage.includeDirs.concat(ffi.includes);
				compileDependencies.push(new ActionId('ffi-import:'
					+ new ArtifactId(resolvedPackage.name, ArtifactKind.FfiInterface, context.environment.target,
					ffiName).key()));
				actions.push(new ExecutionAction(compileId, compileDependencies, compileInputs, [thunkObject],
					'Compile C++ $thunkSource -> $thunkObject',
					Process(toolchain.compileCommand(thunkSource),
					toolchain.compileArguments(thunkSource, thunkObject, includeDirs, ffi.config.standard),
					resolvedPackage.root, new Map())));
				artifactActions.set(artifact.id.key(), [compileId]);

				var ffiOutput = layout.ffiNativeLibraryPath(resolvedPackage.name, ffiName),
					linkId = new ActionId('native-link:${artifact.id.key()}'),
					linkDependencies:Array<ActionId> = [compileId],
					cmakeLinkInputs = [
						for (output in outputs)
							cmakeLinkInput(outputDirectory, output, context.environment.target.os,
							context.environment.target.abi)
					],
					linkInputs:Array<String> = [thunkObject].concat(cmakeLinkInputs);
				for (dependency in artifact.dependencies)
					if (dependency.kind == ArtifactKind.NativeSharedLibrary)
						linkDependencies.push(cached ? publishId : buildId);
				actions.push(new ExecutionAction(linkId, linkDependencies, linkInputs, [ffiOutput],
					'Link shared library ${resolvedPackage.name} FFI $ffiName -> $ffiOutput',
					Process(toolchain.sharedCommand(),
					toolchain.sharedArguments(ffiOutput, [thunkObject], cmakeLinkInputs, [outputDirectory]),
					resolvedPackage.root, new Map())));
				artifactActions.set(artifact.id.key(), [linkId]);
			}
		return {actions: actions, artifactActions: artifactActions};
	}

	/**
	 * Configure arguments for the instrumented build flavor: `cmake/haxeon-instrument.cmake` compiles the sources in the
	 * manifest's native scope with the compiler's function instrumentation (`/Gh /GH` on MSVC) and links the hooks
	 * HashLink builds; on MSVC it also gives every module a PDB. Only MSVC x64 and Linux have native instrumentation;
	 * elsewhere the flavor builds native code as usual.
	 */
	static function instrumentArguments(context:LoweringContext):Array<String> {
		var instrument = context.environment.instrument,
			target = context.environment.target;
		var msvcX64 = target.os == TargetOs.Windows && target.abi == TargetAbi.Msvc
			&& target.arch == build.Target.TargetArch.X64;
		if (instrument == null || !(msvcX64 || target.os == TargetOs.Linux))
			return [];
		var home = context.compilerHome;
		return [
			"-DHAXEON_INSTRUMENT_HOOKS=" + Path.join([
				build.HashLinkPath.libraryDirectory(home),
				msvcX64 ? "hlprof_penter.lib" : "libhlprof_hooks.a"
			]),
			"-DHAXEON_INSTRUMENT_INCLUDE=" + instrument.nativeInclude.join(";"),
			"-DHAXEON_INSTRUMENT_EXCLUDE=" + instrument.nativeExclude.join(";")
		];
	}

	/** Where a shared CMake tree leaves its runtime libraries, or null when the package has no CMake provider. */
	public static function sharedOutputDirectory(resolvedPackage:ResolvedPackage,
			context:LoweringContext):Null<String> {
		var native = resolvedPackage.manifest.native;
		if (native == null || native.cmake == null)
			return null;
		var root = tree(resolvedPackage, context).root;
		return root == null ? null : Path.join([root, "out"]);
	}

	/**
	 * Where a package's CMake project is configured and built. Workspace builds identify a tree by what it builds, so packages
	 * that request the same (source, target) pair share one configure, one build and one set of runtime libraries. Project
	 * builds share one tree per package with every other project that uses it (NativeCache), named also by the trees of the
	 * packages it builds on, and publish the libraries into the project's native directory. Otherwise a project builds its
	 * own tree beside its libraries. A shared tree is named and configured with real paths, so every route to a directory
	 * gives the same arguments.
	 */
	static function tree(resolvedPackage:ResolvedPackage, context:LoweringContext):CMakeTree {
		var native = resolvedPackage.manifest.native,
			cmake = native == null ? null : native.cmake;
		if (cmake == null)
			throw new InternalError('Package "${resolvedPackage.name}" has no native.cmake provider');
		var cached = !context.sharedNative && context.nativeCache != null,
			sourcePath = Path.normalize(Path.join([resolvedPackage.root, cmake.source])),
			source = cached ? NativeCache.canonical(sourcePath) : sourcePath,
			// CMake rejects a cache created by another generator, so Ninja trees get their own directory.
			buildTree = ninjaAvailable(context.environment.target, context.compilerHome) ? "cmake-ninja" : "cmake";
		if (context.sharedNative) {
			var identity = sharedName(source, cmake.target, context.environment.projectRoot),
				root = context.layout.sharedCMakeRoot(identity);
			return {identity: identity, source: source, root: root, buildDirectory: Path.join([root, buildTree])};
		}
		var nativeCache = context.nativeCache;
		if (!context.sharedNative && nativeCache != null) {
			var dependencies:Array<String> = [];
			for (dependency in cmakeDependencies(resolvedPackage, context)) {
				var dependencyRoot = tree(dependency, context).root;
				if (dependencyRoot != null)
					dependencies.push(dependencyRoot);
			}
			var windowsNinja = ninjaAvailable(context.environment.target, context.compilerHome)
				&& context.environment.target.os == TargetOs.Windows,
				ccache = compilerLauncher(NativeCache.canonical(context.compilerHome), windowsNinja),
				root = NativeCache.treeRoot(nativeCache, context.layout, context.environment, resolvedPackage,
					source,
					cmake.target, dependencies, initialCacheEntries(context), ccache);
			return {
				identity: resolvedPackage.name,
				source: source,
				root: root,
				buildDirectory: Path.join([root, buildTree])
			};
		}
		return {
			identity: resolvedPackage.name,
			source: source,
			root: null,
			buildDirectory: Path.join([context.layout.packageRoot(resolvedPackage.name), buildTree])
		};
	}

	/**
	 * On a Windows host ccache is used for MSVC builds with Ninja only: the Visual Studio generator ignores compiler launchers,
	 * and other targets built there are not measured.
	 */
	static function compilerLauncher(home:String, windowsNinja:Bool):Null<String>
		return Sys.systemName() != "Windows" || windowsNinja ? NativeCompilerCache.executable(home) : null;

	/**
	 * The toolchain a tree is configured with, as `-DNAME=value`: with Ninja on Windows MSVC, as the Visual Studio generator
	 * would use, even when CC or CXX names another compiler; and ccache as the compiler launcher.
	 */
	static function toolchainArguments(home:Null<String>, windowsNinja:Bool, ccache:Null<String>):Array<String> {
		var compilerArgs = if (windowsNinja)
			["-DCMAKE_C_COMPILER=cl", "-DCMAKE_CXX_COMPILER=cl"];
		else if (home != null && ZigToolchain.isRequestedByEnv())
			ZigToolchain.cmakeArguments(home, true);
		else
			[];
		return compilerArgs.concat(NativeCompilerCache.configureArguments(ccache));
	}

	/**
	 * Settings of shared MSVC trees beside the toolchain: try_compile builds Release like the trees, and the DLLs they link
	 * need no manifest, so the linker writes none and mt.exe never runs.
	 */
	static final msvcTreeSettings = [
		"CMAKE_TRY_COMPILE_CONFIGURATION=Release",
		"CMAKE_SHARED_LINKER_FLAGS_INIT=/MANIFEST:NO",
		"CMAKE_MODULE_LINKER_FLAGS_INIT=/MANIFEST:NO"
	];

	/**
	 * The initial cache (`NAME=value` entries) of a shared MSVC tree, or null when the trees of this build take their toolchain
	 * from the command line. Shared MSVC trees detect the toolchain once, in a probe whose results seed each tree's first
	 * configure (NativeCache.toolchainProbe), and take the toolchain from an initial cache rather than the command line, so a
	 * C-only tree does not warn that the C++ settings went unused. The probe and every tree get this one list. An initial
	 * cache only reaches a tree's first configure, so the entries are also part of the tree's name (NativeCache.treeRoot): a
	 * tree configured with other entries is another tree.
	 */
	static function initialCacheEntries(context:LoweringContext):Null<Array<String>> {
		var cached = !context.sharedNative && context.nativeCache != null;
		if (!cached || context.environment.target.os != TargetOs.Windows
			|| !ninjaAvailable(context.environment.target, context.compilerHome))
			return null;
		var ccache = compilerLauncher(NativeCache.canonical(context.compilerHome), true);
		return [for (argument in toolchainArguments(null, true, ccache)) argument.substr(2)].concat(msvcTreeSettings);
	}

	/** The action that publishes the runtime libraries of the CMake package `name` to its directory under `native/`. */
	static function publishAction(name:String, context:LoweringContext):ActionId
		return new ActionId('native-cmake-publish:${name}:${context.environment.target.toString()}');

	/**
	 * An action that removes what earlier builds published under `native/` and this plan no longer publishes, or null when
	 * there is nothing. Programs and scripts put every directory there on their library path, so stale libraries would
	 * otherwise keep being loaded, ahead of the package that now provides them:
	 * - the directory of a package this plan does not write at all (it left the project, or lost its native code);
	 * - the published libraries of a package this plan still writes (native sources, FFI libraries) but that no longer has a
	 *   publish action (it lost its CMake project): the files its `.haxeon-published` record lists, and the record. The
	 *   directory and its other files stay. The actions in `actions` that write into such a directory are replaced by ones
	 *   that run after the prune, since a library the package now builds may have the name it published before.
	 * Only what `haxeon-publish.cmake` made, recorded in `.haxeon-published`, is removed. `kept` names the packages whose
	 * directories this plan writes; `actions` are the plan's actions so far, its publish actions among them.
	 */
	public static function pruneAction(context:LoweringContext, kept:Map<String, Bool>,
			actions:Array<ExecutionAction>):Null<ExecutionAction> {
		if (context.sharedNative || context.nativeCache == null)
			return null;
		var root = Path.directory(context.layout.packageRoot("package"));
		if (root.indexOf(";") >= 0 || !sys.FileSystem.exists(root) || !sys.FileSystem.isDirectory(root))
			return null;
		var publishing = [for (action in actions) action.id.key() => true];
		var stale:Array<String> = [], unpublished:Array<String> = [];
		for (name in sys.FileSystem.readDirectory(root)) {
			var directory = Path.join([root, name]);
			if (name.indexOf(";") >= 0 || !sys.FileSystem.isDirectory(directory)
				|| !sys.FileSystem.exists(Path.join([directory, ".haxeon-published"])))
				continue;
			if (!kept.exists(name))
				stale.push(directory);
			else if (!publishing.exists(publishAction(name, context).key()))
				unpublished.push(directory);
		}
		if (stale.length == 0 && unpublished.length == 0)
			return null;
		stale.sort(Reflect.compare);
		unpublished.sort(Reflect.compare);
		var home = NativeCache.canonical(context.compilerHome),
			id = new ActionId('native-prune:${context.environment.target.toString()}'),
			removes = (stale.length == 0
				? [] : ['the libraries of packages the project no longer builds: ${stale.join(", ")}'])
				.concat(unpublished.length == 0 ? [] : [
					'the libraries no longer published to ${unpublished.join(", ")}'
				]);
		var windows = Sys.systemName() == "Windows";
		function normalizedPath(path:String):String {
			var normalized = Path.normalize(path);
			return windows ? normalized.toLowerCase() : normalized;
		}
		var unpublishedPrefixes = [for (directory in unpublished) normalizedPath(directory) + "/"];
		function writesUnpublished(action:ExecutionAction):Bool {
			for (output in action.outputs) {
				var normalizedOutput = normalizedPath(output);
				for (prefix in unpublishedPrefixes)
					if (StringTools.startsWith(normalizedOutput, prefix))
						return true;
			}
			return false;
		}
		for (index in 0...actions.length) {
			var action = actions[index];
			if (writesUnpublished(action))
				actions[index] = action.with({dependencies: action.dependencies.concat([id])});
		}
		return ExecutionAction.create(id, [], [], [], 'Remove ${removes.join("; and ")}', Process("cmake", [
			"-DPRUNE=" + stale.join(";"),
			"-DUNPUBLISH=" + unpublished.join(";"),
			"-P",
			Path.join([build.Sdk.cmakeDirectory(home), "haxeon-publish.cmake"])
		], context.environment.projectRoot, new Map()), new ActionFlags().delegated());
	}

	/**
	 * Computes the canonical dependency trees for every shared `(source, target)` CMake tree across `projects`.
	 *
	 * Multiple packages may request the same shared `(source, target)` CMake tree (for instance, workspace test projects
	 * sharing a native test fixture, or a test project depending on a package that points at the same CMake tree) while
	 * carrying different unrelated sibling CMake packages in their Haxe dependency graphs. Any CMake dependency that the
	 * shared tree actually requires via `find_package` must be present in every package that uses it; intersecting per
	 * shared tree identity (and excluding self-dependencies) yields canonical, sorted `CMAKE_PREFIX_PATH` entries and
	 * action dependencies so `ActionMerge` deduplicates the shared tree cleanly.
	 */
	public static function sharedCMakeDependencies(projects:Array<ResolvedProject>,
			context:LoweringContext):Map<String, Array<CMakeTree>> {
		var treeByIdentity = new Map<String, CMakeTree>(),
			commonByIdentity = new Map<String, Map<String, Bool>>();
		for (project in projects)
			for (resolvedPackage in project.packages.packages) {
				var native = resolvedPackage.manifest.native;
				if (native == null || native.cmake == null)
					continue;
				var ownTree = tree(resolvedPackage, context),
					depSet = new Map<String, Bool>();
				for (dependency in cmakeDependenciesOf(resolvedPackage, project)) {
					var depTree = tree(dependency, context);
					if (depTree.identity == ownTree.identity)
						continue;
					depSet.set(depTree.identity, true);
					if (!treeByIdentity.exists(depTree.identity))
						treeByIdentity.set(depTree.identity, depTree);
				}
				var existing = commonByIdentity.get(ownTree.identity);
				if (existing == null)
					commonByIdentity.set(ownTree.identity, depSet);
				else {
					var intersected = new Map<String, Bool>();
					for (depId in existing.keys())
						if (depSet.exists(depId))
							intersected.set(depId, true);
					commonByIdentity.set(ownTree.identity, intersected);
				}
			}
		var result = new Map<String, Array<CMakeTree>>();
		for (identity => depSet in commonByIdentity) {
			var depIds = [for (depId in depSet.keys()) depId];
			depIds.sort(Reflect.compare);
			var trees:Array<CMakeTree> = [];
			for (depId in depIds) {
				var depTree = treeByIdentity.get(depId);
				if (depTree != null)
					trees.push(depTree);
			}
			result.set(identity, trees);
		}
		return result;
	}

	/** The packages with a CMake project that `resolvedPackage` depends on, directly or not, by name. */
	static function cmakeDependencies(resolvedPackage:ResolvedPackage, context:LoweringContext):Array<ResolvedPackage> {
		var project = context.project;
		if (project == null)
			throw new InternalError('Package "${resolvedPackage.name}" is lowered without its project');
		return cmakeDependenciesOf(resolvedPackage, project);
	}

	static function cmakeDependenciesOf(resolvedPackage:ResolvedPackage,
			project:ResolvedProject):Array<ResolvedPackage> {
		var packages = project.packages;
		var found:Map<String, ResolvedPackage> = [], seen:Map<String, Bool> = [];
		function visit(names:Array<String>) {
			for (name in names) {
				var dependency = packages.get(name);
				if (dependency == null || seen.exists(name))
					continue;
				seen.set(name, true);
				var native = dependency.manifest.native;
				if (native != null && native.cmake != null)
					found.set(name, dependency);
				visit(dependency.dependencies);
			}
		}
		visit(resolvedPackage.dependencies);
		var names = [for (name in found.keys()) name];
		names.sort(Reflect.compare);
		var result:Array<ResolvedPackage> = [];
		for (name in names) {
			var dependency = found.get(name);
			if (dependency != null)
				result.push(dependency);
		}
		return result;
	}

	/**
	 * Resolves the real paths lowering asks NativeCache for (the SDK and every CMake package's source) with one process, before
	 * the first package asks for them one by one.
	 */
	static function resolveRealPaths(context:LoweringContext):Void {
		var paths = [context.compilerHome], project = context.project;
		if (project != null)
			for (resolvedPackage in project.packages.packages) {
				var native = resolvedPackage.manifest.native;
				if (native != null && native.cmake != null)
					paths.push(Path.normalize(Path.join([resolvedPackage.root, native.cmake.source])));
			}
		NativeCache.resolveAll(paths);
	}

	static function configureAction(identity:String, context:LoweringContext):ActionId
		return new ActionId('native-cmake-configure:$identity:${context.environment.target.toString()}');

	static function buildAction(identity:String, context:LoweringContext):ActionId
		return new ActionId('native-cmake-build:$identity:${context.environment.target.toString()}');

	/**
	 * Run paths for a cached tree's libraries: siblings beside the library itself, then each dependency's cached `out/`
	 * directory relative to the cache root (`../../<dep-tree>/out`), and finally each dependency's published sibling
	 * directory (`../<dep>`). Because `ld.so` and `dyld` resolve symlinks before expanding `$ORIGIN`/`@loader_path`, the
	 * cache-relative entries ensure symlinked libraries load each dependency once from its canonical cached inode, while the
	 * sibling entries remain as fallback for copied layouts.
	 */
	static function publishedRunPath(context:LoweringContext, dependencies:Array<ResolvedPackage>,
			dependencyTrees:Array<CMakeTree>):Array<String> {
		var origin = switch context.environment.target.os {
			case TargetOs.Linux: "$ORIGIN";
			case TargetOs.MacOS: "@loader_path";
			case _: null;
		}
		if (origin == null)
			return [];
		var paths = [origin];
		for (dependency in dependencyTrees)
			if (dependency.root != null)
				paths.push(origin + "/../../" + Path.withoutDirectory(dependency.root) + "/out");
		for (dependency in dependencies)
			paths.push(origin + "/../" + Path.withoutDirectory(context.layout.packageRoot(dependency.name)));
		return [
			"-DCMAKE_BUILD_WITH_INSTALL_RPATH=ON",
			"-DCMAKE_INSTALL_RPATH=" + paths.join(";"),
			"-DCMAKE_INSTALL_RPATH_USE_LINK_PATH=ON"
		];
	}

	/**
	 * A package's CMake tree is named after the package, so a build directory outlives a move of its source (stockkit's
	 * `core` became `native`), and CMake refuses to configure a cache that another source directory generated. The
	 * cache can only be reused by that source, so it is dropped and the configure starts the tree over.
	 */
	/**
	 * Deletes the CMake cache of `buildDirectory` when another source directory generated it (the SDK moved, or a package
	 * resolved elsewhere), since CMake refuses to configure a tree for another source.
	 */
	public static function discardCacheOfOtherSource(buildDirectory:String, source:String):Void {
		var cache = Path.join([buildDirectory, "CMakeCache.txt"]);
		if (!sys.FileSystem.exists(cache))
			return;
		var generated:Null<String> = null;
		for (line in sys.io.File.getContent(cache).split("\n"))
			if (StringTools.startsWith(line, "CMAKE_HOME_DIRECTORY:")) {
				generated = StringTools.trim(line.substr(line.indexOf("=") + 1));
				break;
			}
		if (generated == null || sameDirectory(generated, source))
			return;
		sys.FileSystem.deleteFile(cache);
	}

	static function sameDirectory(first:String, second:String):Bool {
		if (Path.normalize(first) == Path.normalize(second))
			return true;
		return sys.FileSystem.exists(first) && sys.FileSystem.exists(second)
			&& sys.FileSystem.fullPath(first) == sys.FileSystem.fullPath(second);
	}

	/** Stable directory-safe identity of a CMake source and target, relative to the workspace when possible. */
	static function sharedName(source:String, target:String, root:String):String {
		var normalizedRoot = Path.addTrailingSlash(Path.normalize(root)),
			relative = StringTools.startsWith(source, normalizedRoot) ? source.substr(normalizedRoot.length) : source,
			name = new EReg("[^A-Za-z0-9_]+", "g").replace(relative, "-");
		while (StringTools.startsWith(name, "-"))
			name = name.substr(1);
		while (StringTools.endsWith(name, "-"))
			name = name.substr(0, name.length - 1);
		return name + "--" + target;
	}

	#if (target.threaded && !eval)
	static final ninjaVersionsMutex = new sys.thread.Mutex();
	#end
	static final ninjaVersions = new Map<String, String>();

	/**
	 * The Ninja the bootstrap pins under the `.tools` of the SDK's checkout when there is one, otherwise whatever `ninja` resolves
	 * to on PATH (always, for a release).
	 */
	public static function ninjaExecutable(home:String):String {
		var source = build.Sdk.source(home),
			binary = Sys.systemName() == "Windows" ? "ninja.exe" : "ninja",
			pinned = source == null ? null : Path.join([source, ".tools", "ninja", binary]);
		return pinned != null && sys.FileSystem.exists(pinned) ? pinned : "ninja";
	}

	/** Output of `ninja --version`, or null when the executable cannot run. Empty/failed probes are not cached. */
	static function ninjaVersion(executable:String):Null<String> {
		#if (target.threaded && !eval)
		ninjaVersionsMutex.acquire();
		var version = ninjaVersions.get(executable);
		ninjaVersionsMutex.release();
		#else
		var version = ninjaVersions.get(executable);
		#end
		if (version != null)
			return version;
		var output = HostCommand.text(executable, ["--version"]);
		if (output == null || output.length == 0)
			return null;
		#if (target.threaded && !eval)
		ninjaVersionsMutex.acquire();
		ninjaVersions.set(executable, output);
		ninjaVersionsMutex.release();
		#else
		ninjaVersions.set(executable, output);
		#end
		return output;
	}

	/** Ninja 1.13 added the GNU jobserver client, which lets it share Haxeon's token pool. */
	public static function ninjaSupportsJobserver(executable:String):Bool {
		var version = ninjaVersion(executable);
		if (version == null)
			return false;
		var parts = version.split("."),
			major = Std.parseInt(parts[0]),
			minor = parts.length > 1 ? Std.parseInt(parts[1]) : 0;
		return major != null && minor != null && (major > 1 || (major == 1 && minor >= 13));
	}

	/**
	 * The generator a CMake tree for `target` is configured with: Ninja when `ninjaAvailable`, with its executable from
	 * `programHome` (default `home`), and then MSVC as the compiler, as the Visual Studio generator would use, even when CC
	 * or CXX names another; otherwise nothing, which leaves CMake's default.
	 */
	public static function generatorArguments(target:Target, home:String, ?programHome:String,
			includeCompilers:Bool = true):Array<String> {
		if (!ninjaAvailable(target, home))
			return [];
		var program = ninjaExecutable(programHome == null ? home : programHome);
		return ["-G", "Ninja"].concat(Path.isAbsolute(program) ? ["-DCMAKE_MAKE_PROGRAM=" + program] : [])
			.concat(includeCompilers && target.os == TargetOs.Windows ? [
				"-DCMAKE_C_COMPILER=cl",
				"-DCMAKE_CXX_COMPILER=cl"
			] : []);
	}

	/**
	 * Ninja builds in parallel by default, while `cmake --build` on the Makefiles generator is serial
	 * without `-j`. On Windows the Visual Studio generator compiles a project's files one at a time and checks every
	 * project again when nothing changed, so MSVC builds use Ninja too, in the developer environment that
	 * `MsvcEnvironment` provides; the Ninja that Visual Studio ships is on its PATH.
	 * `HAXEON_CMAKE_GENERATOR=default` keeps the platform's default generator.
	 */
	static function ninjaAvailable(target:Target, home:String):Bool {
		if (ProcessRunner.environmentValue("HAXEON_CMAKE_GENERATOR") == "default")
			return false;
		if (target.os == TargetOs.Windows
			&& (target.abi != TargetAbi.Msvc || Sys.systemName() != "Windows" || !MsvcEnvironment.ensure(target.arch)))
			return false;
		return ninjaVersion(ninjaExecutable(home)) != null;
	}

	static function cmakeLinkInput(outputDirectory:String, output:String, os:TargetOs, abi:TargetAbi):String {
		if (os != TargetOs.Windows)
			return output;
		var baseName = Path.withoutExtension(Path.withoutDirectory(output));
		return switch abi {
			case TargetAbi.Msvc: Path.join([outputDirectory, baseName + ".lib"]);
			case TargetAbi.Gnu: Path.join([outputDirectory, "lib" + baseName + ".dll.a"]);
			case _: output;
		};
	}
}
