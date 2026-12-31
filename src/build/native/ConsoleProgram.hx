package build.native;

import build.Artifact;
import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionFlags;
import build.native.NativeHxonProvider.NativeHxonPackageExport;
import build.native.NativeHxonProvider.NativeHxonStaticEntry;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import platform.Target;
import platform.Target.TargetAbi;
import platform.Target.TargetOs;
import project.ResolvedPackage;
import project.ResolvedProject;
import project.Sdk;
import std.regex.Regex;

/**
 * A console program's release build: the executable compiled ahead of time with the libraries of its native packages beside
 * it, in `build/<platform>/bin/`, the directory to ship, as an app's runner puts its own in `build/<platform>/app/`. An app's
 * runner builds its native packages again in its own CMake graph, since the runner must also build without `haxeon`; a
 * console program has no runner, so its packages are the ones this build already built, and are only copied, but for those
 * that can be linked into the executable (`linkedPackages`).
 */
class ConsoleProgram {
	/** The CMake tree the program is built in; `bin/` inside it holds what ships. */
	public static function directory(buildDirectory:String, target:Target):String
		return Paths.join([buildDirectory, Target.osName(target.os)]);

	/** Where the executable of the program named `name` is written. */
	public static function executablePath(buildDirectory:String, target:Target, name:String):String
		return Paths.join([
			directory(buildDirectory, target),
			"bin",
			name + (target.os == TargetOs.Windows ? ".exe" : "")
		]);

	/**
	 * The packages of `project` whose native libraries are linked into the executable rather than shipped beside it: those whose
	 * CMake project names static targets (`NativeCMakeManifest.staticTargets`), on desktop platforms. A package that other native code of the project builds on stays shared, so there is one copy.
	 */
	public static function linkedPackages(project:ResolvedProject, target:Target):Array<ResolvedPackage> {
		if (target.os != TargetOs.Linux && target.os != TargetOs.MacOS && target.os != TargetOs.Windows)
			return [];
		var packages = project.packages.packages;
		function buildsOn(user:ResolvedPackage, name:String):Bool
			return user.dependencies.any(dependency -> {
				var resolved = project.packages.get(dependency);
				dependency == name || (resolved != null && buildsOn(resolved, name));
			});
		var candidates = [for (resolved in packages) {
			var native = resolved.manifest.native,
				cmake = native == null ? null : native.cmake,
				hxon = native == null ? null : native.hxon,
				hasStatic = (cmake != null && cmake.staticTargets.keys().hasNext())
					|| (hxon != null && hxon.staticTargets.keys().hasNext());
			if (hasStatic && resolved.ffiImports.length == 0
				&& !packages.any(user -> (user.manifest.native != null || user.nativeSources.length > 0)
				&& buildsOn(user, resolved.name)))
				resolved;
		}];
		var hasCMakeStatic = candidates.any(resolved -> resolved.manifest.native != null
			&& resolved.manifest.native.cmake != null
			&& resolved.manifest.native.cmake.staticTargets.keys().hasNext());
		if (hasCMakeStatic)
			return [
				for (resolved in candidates)
					if (resolved.manifest.native != null && resolved.manifest.native.cmake != null
					&& resolved.manifest.native.cmake.staticTargets.keys().hasNext())
					resolved
			];
		return candidates;
	}

	/** `packages` as the `STATIC_PACKAGES` of `cmake/aot`. */
	static function staticPackages(packages:Array<ResolvedPackage>):String {
		var entries:Array<String> = [];
		for (resolved in packages) {
			var native = resolved.manifest.native,
				cmake = native == null ? null : native.cmake;
			if (cmake == null)
				continue;
			var libraries = [for (library => target in cmake.staticTargets) '$library=$target'];
			std.Comparison.sort(libraries);
			entries.push([
				resolved.name,
				Paths.normalize(Paths.join([resolved.root, cmake.source]))
			].concat(libraries).join("|"));
		}
		return entries.join(";");
	}

	/**
	 * Configures the SDK's `cmake/aot` project for the C the compiler writes at `module`, builds the executable, and publishes
	 * the shared libraries that the actions of `executable`'s native dependencies produced beside it.
	 */
	public static function lower(executable:Artifact, module:String, buildDirectory:String, context:LoweringContext,
			lowered:Array<ExecutionAction>, artifactActions:Map<String, Array<ActionId>>,
			?pruneId:ActionId, ?hxonExports:Map<String, NativeHxonPackageExport>):Array<ExecutionAction> {
		var project = context.project;
		if (project == null)
			throw new InternalError("A console program's release build needs its project");
		var target = context.environment.target,
			sdk = context.compilerHome,
			cmake = Sdk.cmakeDirectory(sdk),
			source = Paths.join([cmake, "aot"]),
			tree = directory(buildDirectory, target),
			output = executablePath(buildDirectory, target, project.rootPackage.name),
			shipped = Paths.directory(output),
			key = executable.id.key(),
			configureId = new ActionId('program-configure:$key'),
			buildId = new ActionId('program-build:$key'),
			shipId = new ActionId('program-ship:$key'),
			moduleActions:Array<ActionId> = [],
			libraryActions:Array<ActionId> = [];
		for (dependency in executable.dependencies) {
			var actions = artifactActions.get(dependency.key());
			if (actions == null)
				throw new InternalError('No lowered action for required artifact $dependency');
			if (dependency.kind == ArtifactKind.CModule)
				moduleActions = moduleActions.concat(actions);
			else
				libraryActions = libraryActions.concat(actions);
		}
		// The libraries are whatever those actions declare; one action can also declare an import library or a stamp.
		var libraries:Array<String> = [],
			library = Regex.compile("\\.(so(\\.[0-9]+)*|dylib|dll|hdll)$").unwrap(),
			libraryKeys = [for (id in libraryActions) id.key()];
		for (action in lowered)
			if (libraryKeys.indexOf(action.id.key()) >= 0)
				for (file in action.outputs)
					if (library.isMatch(file) && libraries.indexOf(file) < 0)
						libraries.push(file);
		std.Comparison.sort(libraries);
		var from:Array<String> = [];
		for (file in libraries)
			if (from.indexOf(Paths.directory(file)) < 0)
				from.push(Paths.directory(file));
		// One publish for every library, so its record of what it copied covers them all: a library no longer needed is
		// removed again. Wait for `native-prune` when present so stale libraries are gone before shipping.
		var shipDependencies = pruneId == null ? libraryActions : libraryActions.concat([pruneId]),
			ship = ExecutionAction.create(shipId, shipDependencies, libraries,
				[for (file in libraries) Paths.join([shipped, Paths.withoutDirectory(file)])].concat([Paths.join([
					shipped,
					".haxeon-published"
				])]),
				'Ship native libraries -> $shipped',
				InProcess(["ship-native-libraries", shipped].concat(from),
				() -> NativeFileOps.publishLibraries(from, shipped)),
				new ActionFlags().delegated().local());
		var linked = linkedPackages(project, target),
			hasCMakeStatic = linked.any(resolved -> resolved.manifest.native != null
				&& resolved.manifest.native.cmake != null
				&& resolved.manifest.native.cmake.staticTargets.keys().hasNext());
		if (!hasCMakeStatic) {
			if (target.os == TargetOs.Windows && target.abi == TargetAbi.Msvc && !ZigToolchain.isRequestedByEnv()
				&& HostSystem.isWindows())
				MsvcEnvironment.ensure(target.arch);
			var ninjaExe = NinjaToolchain.require(sdk),
				ccache = NativeCompilerCache.executable(sdk),
				buildEnv = NativeCompilerCache.environment(ccache, [context.environment.projectRoot, module + ".c"]),
				ninjaFile = Paths.join([tree, "build.ninja"]),
				exports = libraries.length > 0,
				staticActions:Array<ExecutionAction> = [],
				staticEntries:Array<NativeHxonStaticEntry> = [],
				staticDir = Paths.join([tree, "static"]);
			for (resolved in linked) {
				var loweredStatic = NativeHxonProvider.lowerStaticForAot(resolved, staticDir, context, hxonExports);
				staticActions = staticActions.concat(loweredStatic.actions);
				staticEntries = staticEntries.concat(loweredStatic.entries);
			}
			var configureDeps = moduleActions.concat([for (entry in staticEntries) entry.actionId]),
				configureInputs = [module + ".c"].concat([for (entry in staticEntries) entry.archivePath]),
				configure = ExecutionAction.create(configureId, configureDeps, configureInputs, [ninjaFile],
					'Generate Ninja build for console program ${project.rootPackage.name}',
					InProcess(["aot-ninja-configure", tree, module + ".c", output], () -> {
						var extraSources:Array<String> = [],
							extraStaticLibs:Array<String> = [],
							extraSysLibs:Array<String> = [],
							extraDefines:Array<String> = [],
							usesCxx = false;
						if (staticEntries.length > 0) {
							HostFiles.createDirectory(staticDir);
							var nativesPath = Paths.join([module + ".c", "natives.txt"]),
								nativesTxt = HostFiles.exists(nativesPath) ? HostFiles.readText(nativesPath) : null,
								isMac = target.os == TargetOs.MacOS,
								registeredLibs:Array<String> = [];
							for (entry in staticEntries) {
								var allSymbols = NativeStaticSymbols.readArchiveSymbols(entry.archivePath, isMac),
									kept = NativeStaticSymbols.filterSymbols(allSymbols, entry.library, nativesTxt,
										entry.staticSymbols),
									symbolsPath = Paths.join([staticDir, '${entry.library}-symbols.c']),
									symbolsText = NativeStaticSymbols.renderLibrarySymbolsC(entry.library, kept);
								if (!HostFiles.exists(symbolsPath) || HostFiles.readText(symbolsPath) != symbolsText)
									HostFiles.writeText(symbolsPath, symbolsText);
								extraSources.push(symbolsPath);
								extraStaticLibs.push(entry.archivePath);
								registeredLibs.push(entry.library);
								if (entry.usesCxx)
									usesCxx = true;
								for (sysLib in entry.sysLibs)
									if (extraSysLibs.indexOf(sysLib) < 0)
										extraSysLibs.push(sysLib);
							}
							var registryPath = Paths.join([staticDir, "static_libraries.c"]),
								registryText = NativeStaticSymbols.renderRegistryC(registeredLibs);
							if (!HostFiles.exists(registryPath) || HostFiles.readText(registryPath) != registryText)
								HostFiles.writeText(registryPath, registryText);
							extraSources.push(registryPath);
							extraDefines.push("HLC_STATIC_LIBRARIES");
						}
						AotNinjaBuilder.writeBuildFile({
							sdk: sdk,
							target: target,
							cSourcesDir: module + ".c",
							buildDir: tree,
							outputExecutable: output,
							exports: exports,
							development: false,
							ccache: ccache,
							extraSources: extraSources,
							extraStaticLibs: extraStaticLibs,
							extraSysLibs: extraSysLibs,
							extraDefines: extraDefines,
							usesCxx: usesCxx
						});
						return true;
					}),
						new ActionFlags().delegated().local()),
						build = ExecutionAction.create(buildId, [configureId].concat(configureDeps),
						[
							ninjaFile,
							module + ".c"
						].concat([for (entry in staticEntries) entry.archivePath]),
						[output], 'Build console program -> $output',
						Process(ninjaExe, [
							"-C",
							tree,
							output
						], context.environment.projectRoot, buildEnv),
						new ActionFlags().delegated().local().jobserver(NinjaToolchain.supportsJobserver(ninjaExe)));
			artifactActions.set(key, [buildId, shipId]);
			return staticActions.concat([configure, build, ship]);
		}
		// Static CMake packages (e.g. nativekit_io) still use cmake/aot.
		NativeCMakeProvider.discardCacheOfOtherSource(tree, source);
		var cmakeExe = CMakeToolchain.require(sdk),
			linkedSources = [
				for (resolved in linked)
					if (resolved.manifest.native != null && resolved.manifest.native.cmake != null)
					Paths.join([resolved.root, resolved.manifest.native.cmake.source])
			],
			ninja = NativeCMakeProvider.ninjaAvailable(target, sdk),
			// The program is C; the packages linked into it have C++.
			invocation = CMakeInvocation.forTree(target, sdk, [context.environment.projectRoot].concat(linkedSources),
				ninja, true),
			configureArguments = [
				"-S",
				source,
				"-B",
				tree,
				"-DHaxeon_DIR=" + cmake,
				"-DC_SOURCES=" + module + ".c",
				"-DOUTPUT=" + Paths.join([shipped, project.rootPackage.name]),
				// The libraries beside it may be HashLink libraries, which find the VM's functions in the executable.
				"-DEXPORTS=" + (libraries.length == 0 ? "OFF" : "ON"),
				"-DSTATIC_PACKAGES=" + staticPackages(linked),
				"-DCMAKE_BUILD_TYPE=Release",
				CMakeInvocation.projectInclude(sdk)
			].concat(invocation.generator).concat(invocation.toolchain),
			configure = new ExecutionAction(configureId, moduleActions, [
				Paths.join([source, "CMakeLists.txt"]),
				Paths.join([cmake, "HaxeonConfig.cmake"]),
				Paths.join([cmake, "HaxeonTarget.cmake"]),
				Paths.join([cmake, "HaxeonApp.cmake"])
			].concat([for (directory in linkedSources) Paths.join([
				directory,
				"CMakeLists.txt"
			])]), [Paths.join([
				tree,
				"CMakeCache.txt"
			])], 'Configure console program ${project.rootPackage.name}',
				Process(cmakeExe, configureArguments, context.environment.projectRoot, invocation.environment), false,
				false, false, null, false),
			build = new ExecutionAction(buildId, [configureId].concat(moduleActions), [module + ".c"], [output],
				'Build console program -> $output',
				Process(cmakeExe, ["--build", tree], context.environment.projectRoot, invocation.environment),
				true, true, ninja, null, false);
		artifactActions.set(key, [buildId, shipId]);
		invocation.discardCacheOfOtherToolchain(tree);
		return [configure, build, ship];
	}
}
