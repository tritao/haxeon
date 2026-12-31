package build;

import build.Artifact.ArtifactKind.CModule;
import build.Artifact.ArtifactKind.CompilationUnit;
import build.Artifact.ArtifactKind.Diagnostics;
import build.Artifact.ArtifactKind.Executable;
import build.Artifact.ArtifactKind.FfiInterface;
import build.Artifact.ArtifactKind.FfiNativeSharedLibrary;
import build.Artifact.ArtifactKind.GeneratedSource;
import build.Artifact.ArtifactKind.HashLinkModule;
import build.Artifact.ArtifactKind.NativeObject;
import build.Artifact.ArtifactKind.NativeRuntime;
import build.Artifact.ArtifactKind.NativeSharedLibrary;
import build.Artifact.ArtifactKind.NativeStaticLibrary;
import build.Artifact.ArtifactKind.WasmModule;
import build.NativeArtifactDemand.NativeArtifactDemand;
import build.native.ConsoleProgram;
import compiler.core.DynamicJson;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.Target;
import project.ResolvedProject;
import project.ShaderInputs;

/** Pure entry points for producing the first logical build graphs. */
class BuildPlanner {
	public static function nativeRuntime(environment:BuildEnvironment, ?variant:String):BuildPlan {
		var id = new ArtifactId("haxeon", NativeRuntime, environment.target,
			variant == null ? '${environment.profile}' : variant);
		return new BuildPlan([id], [new Artifact(id)]);
	}

	public static function module(packageId:String, target:Target, kind:Artifact.ArtifactKind,
			?dependencies:Array<ArtifactId>):BuildPlan {
		var id = new ArtifactId(packageId, kind, target);
		return new BuildPlan([id], [new Artifact(id, dependencies)]);
	}

	/**
	 * The plan of `project`'s build; with `aheadOfTime` a native target's program is C (`CModule`) rather than bytecode, and
	 * with `consoleProgram` too that C becomes an executable that ships with the shared libraries the module loads.
	 */
	public static function project(project:ResolvedProject, intent:BuildIntent, target:Target,
			nativeDemand:NativeArtifactDemand, aheadOfTime:Bool = false, nativesFromHost:Bool = false,
			consoleProgram:Bool = false, skipUnsupportedWasmNative:Bool = false):BuildPlan {
		NativeTargetSupport.validate(project, target, nativesFromHost, skipUnsupportedWasmNative);
		var artifacts:Array<Artifact> = [],
			nativeShared = new Map<String, ArtifactId>(),
			nativeStatic = new Map<String, ArtifactId>(),
			ffiByPackage = new Map<String, Array<ArtifactId>>(),
			ffiArtifacts:Array<ArtifactId> = [],
			generatedByPackage = new Map<String, Array<ArtifactId>>(),
			generatedArtifacts:Array<ArtifactId> = [],
			ffiNativeLibraries:Array<ArtifactId> = [];
		for (resolvedPackage in project.packages.packages) {
			for (ffi in resolvedPackage.ffiImports) {
				var ffiId = new ArtifactId(resolvedPackage.name, FfiInterface, target, ffi.config.name);
				artifacts.push(new Artifact(ffiId, [], [
					"manifest" => relativePath(resolvedPackage.root, ffi.manifestPath),
					"name" => ffi.config.name
				]));
				ffiArtifacts.push(ffiId);
				var pkgFfi = ffiByPackage.get(resolvedPackage.name);
				if (pkgFfi == null) {
					pkgFfi = [];
					ffiByPackage.set(resolvedPackage.name, pkgFfi);
				}
				pkgFfi.push(ffiId);
			}
			for (gen in resolvedPackage.generators) {
				var genId = new ArtifactId(resolvedPackage.name, GeneratedSource, target, gen.config.name);
				artifacts.push(new Artifact(genId, [], [
					"kind" => gen.config.kind,
					"input" => relativePath(resolvedPackage.root, gen.inputPath),
					"package" => gen.config.packageName,
					"name" => gen.config.name
				]));
				generatedArtifacts.push(genId);
				var pkgGen = generatedByPackage.get(resolvedPackage.name);
				if (pkgGen == null) {
					pkgGen = [];
					generatedByPackage.set(resolvedPackage.name, pkgGen);
				}
				pkgGen.push(genId);
			}
		}
		// What a console program's executable has linked in, its own build makes.
		var linked = aheadOfTime && consoleProgram && intent != Check
			? [for (resolved in ConsoleProgram.linkedPackages(project, target)) resolved.name] : [];
		for (resolvedPackage in project.packages.packages) {
			if (linked.indexOf(resolvedPackage.name) >= 0)
				continue;
			var thunkImports = [for (ffi in resolvedPackage.ffiImports) if (ffi.config.cxxThunks) ffi];
			if (resolvedPackage.nativeSources.length == 0 && resolvedPackage.manifest.native == null
				&& thunkImports.length == 0)
				continue;
			if (skipUnsupportedWasmNative
				&& NativeTargetSupport.isSkippedForWasm(resolvedPackage.manifest.native, target))
				continue;
			var objects:Array<ArtifactId> = [],
				baseObjects:Array<ArtifactId> = [],
				thunkObjects:Map<String, ArtifactId> = [];
			if (NativeArtifactDemands.includes(nativeDemand, NativeStaticLibrary)
				|| NativeArtifactDemands.includes(nativeDemand, NativeSharedLibrary))
				for (source in resolvedPackage.nativeSources) {
					var relative = relativePath(resolvedPackage.root, source),
						id = new ArtifactId(resolvedPackage.name, NativeObject, target, relative),
						details:Map<String, String> = ["source" => relative];
					if (resolvedPackage.manifest.native != null && resolvedPackage.manifest.native.standard != null)
						details.set("standard", resolvedPackage.manifest.native.standard);
					artifacts.push(new Artifact(id, [], details));
					baseObjects.push(id);
					objects.push(id);
				}
			for (ffi in thunkImports) {
				var source = 'ffi/${ffi.config.name}/${ffi.config.name}-thunks.cpp',
					id = new ArtifactId(resolvedPackage.name, NativeObject, target, 'ffi:${ffi.config.name}'),
					ffiId = new ArtifactId(resolvedPackage.name, FfiInterface, target, ffi.config.name),
					details:Map<String, String> = [
						"source" => source,
						"ffi" => ffi.config.name,
						"language" => "c++",
						"standard" => ffi.config.standard
					];
				artifacts.push(new Artifact(id, [ffiId], details));
				thunkObjects.set(ffi.config.name, id);
				objects.push(id);
			}
			if (NativeArtifactDemands.includes(nativeDemand, FfiNativeSharedLibrary))
				for (ffi in thunkImports) {
					var thunkObject = thunkObjects.get(ffi.config.name);
					if (thunkObject == null)
						throw new InternalError('Missing generated thunk object for FFI import ${ffi.config.name}');
					var ffiLibraryId = new ArtifactId(resolvedPackage.name, FfiNativeSharedLibrary, target,
						ffi.config.name),
						ffiDependencies = baseObjects.concat([thunkObject]);
					if (resolvedPackage.manifest.native != null
						&& (resolvedPackage.manifest.native.cmake != null
						|| resolvedPackage.manifest.native.cargo != null
						|| resolvedPackage.manifest.native.hxon != null))
						ffiDependencies.push(new ArtifactId(resolvedPackage.name, NativeSharedLibrary, target));
					artifacts.push(new Artifact(ffiLibraryId, ffiDependencies, [
						"library" => resolvedPackage.name,
						"ffi" => ffi.config.name
					]));
					ffiNativeLibraries.push(ffiLibraryId);
				}
			if (resolvedPackage.nativeSources.length > 0
				&& NativeArtifactDemands.includes(nativeDemand, NativeStaticLibrary)) {
				var staticId = new ArtifactId(resolvedPackage.name, NativeStaticLibrary, target);
				nativeStatic.set(resolvedPackage.name, staticId);
				artifacts.push(new Artifact(staticId, objects, ["library" => resolvedPackage.name]));
			}
			if (NativeArtifactDemands.includes(nativeDemand, NativeSharedLibrary)) {
				var sharedId = new ArtifactId(resolvedPackage.name, NativeSharedLibrary, target);
				nativeShared.set(resolvedPackage.name, sharedId);
				var sharedDetails:Map<String, String> = ["library" => resolvedPackage.name];
				var cmake = resolvedPackage.manifest.native != null ? resolvedPackage.manifest.native.cmake : null;
				if (cmake != null) {
					sharedDetails.set("cmake.source", cmake.source);
					sharedDetails.set("cmake.target", cmake.target);
					var library = cmake.library;
					if (library != null)
						sharedDetails.set("cmake.library", library);
					if (cmake.libraries.length > 0)
						sharedDetails.set("cmake.libraries", DynamicJson.stringify(cmake.libraries));
				}
				var cargo = resolvedPackage.manifest.native != null ? resolvedPackage.manifest.native.cargo : null;
				if (cargo != null) {
					sharedDetails.set("cargo.manifest", cargo.manifest);
					sharedDetails.set("cargo.library", cargo.library);
					if (cargo.cratePackage != null)
						sharedDetails.set("cargo.package", cargo.cratePackage);
					if (cargo.features.length > 0)
						sharedDetails.set("cargo.features", DynamicJson.stringify(cargo.features));
				}
				var hxon = resolvedPackage.manifest.native != null ? resolvedPackage.manifest.native.hxon : null;
				if (hxon != null) {
					sharedDetails.set("hxon.file", hxon.file);
					sharedDetails.set("hxon.target", hxon.target);
					var library = hxon.library;
					if (library != null)
						sharedDetails.set("hxon.library", library);
					if (hxon.libraries.length > 0)
						sharedDetails.set("hxon.libraries", DynamicJson.stringify(hxon.libraries));
				}
				artifacts.push(new Artifact(sharedId, objects, sharedDetails));
			}
		}

		var libraryRequirements:Array<ArtifactId> = [];
		for (resolvedPackage in project.packages.packages) {
			var shared = nativeShared.get(resolvedPackage.name),
				statik = nativeStatic.get(resolvedPackage.name);
			if (shared != null)
				libraryRequirements.push(shared);
			if (statik != null)
				libraryRequirements.push(statik);
		}
		libraryRequirements = libraryRequirements.concat(ffiNativeLibraries);
		var kind = target.isWasm() ? WasmModule : aheadOfTime ? CModule : HashLinkModule;
		if (intent == Check)
			kind = Diagnostics;
		// Emit per-package CompilationUnit artifacts for dependency packages in topological order (ADR 0005 Step 4),
		// wired according to their package dependency DAG and FFI interface dependencies.
		var unitArtifacts:Array<ArtifactId> = [];
		if (kind != Diagnostics) {
			var unitIds = new Map<String, ArtifactId>();
			for (resolvedPackage in unitPackages(project)) {
				var unitDeps:Array<ArtifactId> = [];
				for (depName in resolvedPackage.dependencies) {
					var depUnit = unitIds.get(depName);
					if (depUnit != null)
						unitDeps.push(depUnit);
				}
				var ownFfi = ffiByPackage.get(resolvedPackage.name);
				if (ownFfi != null)
					for (ffiId in ownFfi)
						unitDeps.push(ffiId);
				var ownGen = generatedByPackage.get(resolvedPackage.name);
				if (ownGen != null)
					for (genId in ownGen)
						unitDeps.push(genId);
				var unitId = new ArtifactId(resolvedPackage.name, CompilationUnit, target);
				artifacts.push(new Artifact(unitId, unitDeps, ["unit" => resolvedPackage.name]));
				unitIds.set(resolvedPackage.name, unitId);
				unitArtifacts.push(unitId);
			}
		}
		var moduleId = new ArtifactId(project.rootPackage.name, kind, target);
		artifacts.push(new Artifact(moduleId,
			libraryRequirements.concat(ffiArtifacts).concat(generatedArtifacts).concat(unitArtifacts),
			["entry" => project.manifest.entry == null ? "" : project.manifest.entry]));
		if (kind == CModule && consoleProgram) {
			var executable = new ArtifactId(project.rootPackage.name, Executable, target);
			artifacts.push(new Artifact(executable, [moduleId].concat(libraryRequirements)));
			return new BuildPlan([executable], artifacts);
		}
		return new BuildPlan([moduleId], artifacts);
	}

	/**
	 * The dependency packages a build compiles each as a compilation unit of its own, every module of it, in topological order. A
	 * package with shaders, and one that reads such a package, compile with the project instead: shader modules are generated for
	 * the whole project, into its build directory. A check types the same packages whole (`--check-package`), so it reports what
	 * the build would.
	 */
	public static function unitPackages(resolved:ResolvedProject):Array<project.ResolvedPackage> {
		var units:Array<project.ResolvedPackage> = [], withProject = new Map<String, Bool>();
		for (resolvedPackage in resolved.packages.packages) {
			if (resolvedPackage.name == resolved.rootPackage.name
				|| (resolvedPackage.sources.length == 0 && resolvedPackage.generators.length == 0))
				continue;
			if (ShaderInputs.packageRoots(resolvedPackage).length > 0
				|| resolvedPackage.dependencies.any(name -> withProject.exists(name))) {
				withProject.set(resolvedPackage.name, true);
				continue;
			}
			units.push(resolvedPackage);
		}
		return units;
	}

	static function relativePath(root:String, path:String):String {
		var normalizedRoot = Paths.addTrailingSlash(Paths.normalize(root)),
			normalizedPath = Paths.normalize(path);
		if (normalizedPath.startsWith(normalizedRoot))
			return normalizedPath.removePrefix(normalizedRoot);
		return normalizedPath;
	}
}
