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
import std.regex.Regex;

/**
 * A console program's release build: the executable compiled ahead of time with the libraries of its native packages beside
 * it, in `build/<platform>/bin/`, the directory to ship, as an app's runner puts its own in `build/<platform>/app/`. An app's
 * runner builds its native packages again in its own CMake graph, since the runner must also build without `haxeon`; a
 * console program has no runner, so its packages are the ones this build already built, and are only copied, but for those
 * that can be linked into the executable (`linkedPackages`).
 */
class ConsoleProgram {
	/**
	 * The CMake tree the program is built in; `bin/` inside it holds what ships. A `development` build (`--aot`) and an
	 * `optimized-debug` one (`nativeDebugInfo`) have trees of their own, so no build mode rebuilds another's.
	 */
	public static function directory(buildDirectory:String, target:Target, development:Bool,
			nativeDebugInfo = false):String
		return Paths.join([
			buildDirectory,
			Target.osName(target.os) + (development ? "-debug" : nativeDebugInfo ? "-optimized-debug" : "")
		]);

	/** Where the executable of the program named `name` is written. */
	public static function executablePath(buildDirectory:String, target:Target, name:String, development:Bool,
			nativeDebugInfo = false):String
		return Paths.join([
			directory(buildDirectory, target, development, nativeDebugInfo),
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
		return [for (resolved in packages) {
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
	}

	/**
	 * Builds the executable from the C the compiler writes at `module` with Ninja (`AotNinjaBuilder`), after the static
	 * libraries linked into it, and publishes the shared libraries that the actions of `executable`'s native dependencies
	 * produced beside it.
	 */
	public static function lower(executable:Artifact, module:String, buildDirectory:String, context:LoweringContext,
			lowered:Array<ExecutionAction>, artifactActions:Map<String, Array<ActionId>>,
			?pruneId:ActionId, ?hxonExports:Map<String, NativeHxonPackageExport>):Array<ExecutionAction> {
		var project = context.project;
		if (project == null)
			throw new InternalError("A console program's release build needs its project");
		var target = context.environment.target,
			sdk = context.compilerHome,
			development = context.developmentMetadata,
			nativeDebugInfo = context.nativeDebugInfo,
			tree = directory(buildDirectory, target, development, nativeDebugInfo),
			output = executablePath(buildDirectory, target, project.rootPackage.name, development, nativeDebugInfo),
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
			cmakeLinked = linked.filter(resolved -> resolved.manifest.native != null
				&& resolved.manifest.native.cmake != null),
			hxonLinked = linked.filter(resolved -> resolved.manifest.native != null
				&& resolved.manifest.native.hxon != null);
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
			staticDir = Paths.join([tree, "static"]),
			cmakeTree = Paths.join([staticDir, "cmake"]),
			staticIds:Array<ActionId> = [],
			staticFiles:Array<String> = [];
		for (resolved in hxonLinked) {
			var loweredStatic = NativeHxonProvider.lowerStaticForAot(resolved, staticDir, context, hxonExports);
			staticActions = staticActions.concat(loweredStatic.actions);
			staticEntries = staticEntries.concat(loweredStatic.entries);
		}
		for (entry in staticEntries) {
			staticIds.push(entry.actionId);
			staticFiles.push(entry.archivePath);
		}
		if (cmakeLinked.length > 0) {
			// After the module: the compile writes natives.txt, and a failed one builds no libraries.
			var loweredCMake = NativeCMakeProvider.lowerStaticForAot(cmakeLinked, cmakeTree, context, moduleActions);
			staticActions = staticActions.concat(loweredCMake.actions);
			staticIds.push(loweredCMake.buildId);
			staticFiles.push(loweredCMake.probe);
		}
		var configureDeps = moduleActions.concat(staticIds),
			configure = ExecutionAction.create(configureId, configureDeps, [module + ".c"].concat(staticFiles),
				[ninjaFile],
				'Generate Ninja build for console program ${project.rootPackage.name}',
				InProcess(["aot-ninja-configure", tree, module + ".c", output], () -> {
					var statics = new StaticInputs(module + ".c", staticDir, target.os == TargetOs.MacOS),
						cmake = cmakeLinked.length == 0 ? null : StaticLinkManifest.read(cmakeTree);
					for (entry in staticEntries) {
						statics.register(entry.library, entry.archivePath, entry.staticSymbols);
						statics.archives.push(entry.archivePath);
						statics.usesCxx = statics.usesCxx || entry.usesCxx;
						for (sysLib in entry.sysLibs)
							if (statics.sysLibs.indexOf(sysLib) < 0)
								statics.sysLibs.push(sysLib);
					}
					if (cmake != null) {
						// The archives are among the manifest's link arguments, in the order they link in.
						for (entry in cmake.entries)
							statics.register(entry.library, entry.archive, entry.pattern);
						for (extra in cmake.sources)
							statics.sources.push(extra);
						statics.usesCxx = statics.usesCxx || cmake.usesCxx;
					}
					statics.writeRegistry();
					AotNinjaBuilder.writeBuildFile({
						sdk: sdk,
						target: target,
						cSourcesDir: module + ".c",
						buildDir: tree,
						outputExecutable: output,
						exports: exports,
						development: development,
						fullDebugInfo: nativeDebugInfo,
						// The libraries and the program are built with the same compilers.
						compilerOverride: cmake == null ? null : cmake.cc,
						linkerOverride: cmake == null || !statics.usesCxx ? null : cmake.cxx,
						ccache: ccache,
						extraSources: statics.sources,
						extraStaticLibs: statics.archives,
						extraSysLibs: statics.sysLibs,
						extraDefines: statics.defines,
						extraLinkFlags: cmake == null ? [] : cmake.flags,
						extraLinkArguments: cmake == null ? [] : cmake.libraries,
						extraLinkInputs: cmake == null ? [] : cmake.inputs,
						usesCxx: statics.usesCxx
					});
					return true;
				}), new ActionFlags().delegated().local()),
					build = ExecutionAction.create(buildId, [configureId].concat(configureDeps),
					[
						ninjaFile,
						module + ".c"
					].concat(staticFiles), [output], 'Build console program -> $output',
					Process(ninjaExe, [
						"-C",
						tree,
						output
					], context.environment.projectRoot, buildEnv),
					new ActionFlags().delegated().local().jobserver(NinjaToolchain.supportsJobserver(ninjaExe)));
		artifactActions.set(key, [buildId, shipId]);
		return staticActions.concat([configure, build, ship]);
	}
}

/** What the statically linked libraries add to a program: their symbol tables, the registry that loads them, and the rest. */
private class StaticInputs {
	public final sources:Array<String> = [];
	public final archives:Array<String> = [];
	public final sysLibs:Array<String> = [];
	public final defines:Array<String> = [];
	public var usesCxx:Bool = false;

	final registered:Array<String> = [];
	final nativesTxt:Null<String>;
	final directory:String;
	final isMac:Bool;

	public function new(cSources:String, directory:String, isMac:Bool) {
		var natives = Paths.join([cSources, "natives.txt"]);
		this.nativesTxt = HostFiles.exists(natives) ? HostFiles.readText(natives) : null;
		this.directory = directory;
		this.isMac = isMac;
	}

	/** Writes the table of the functions of `archive` that the program may call, under the name `library`. */
	public function register(library:String, archive:String, pattern:Null<String>):Void {
		var symbols = NativeStaticSymbols.readArchiveSymbols(archive, isMac),
			kept = NativeStaticSymbols.filterSymbols(symbols, library, nativesTxt, pattern);
		add('$library-symbols.c', NativeStaticSymbols.renderLibrarySymbolsC(library, kept));
		registered.push(library);
	}

	/** The registry the program calls first, when any library is linked. */
	public function writeRegistry():Void {
		if (registered.length == 0)
			return;
		add("static_libraries.c", NativeStaticSymbols.renderRegistryC(registered));
		defines.push("HLC_STATIC_LIBRARIES");
	}

	function add(name:String, text:String):Void {
		var path = Paths.join([directory, name]);
		HostFiles.createDirectory(directory);
		NinjaWriter.writeIfChanged(path, text);
		sources.push(path);
	}
}
