package build.native;

import build.Artifact;
import build.Artifact.ArtifactKind;
import build.BuildEnvironment.BuildProfile;
import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionFlags;
import build.execution.ExecutionAction.ActionKind;
import build.native.NativeHxonModel.NativeHxonTarget;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.TextDigest;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import platform.Target;
import platform.Target.TargetAbi;
import platform.Target.TargetOs;
import platform.UserCache;
import project.ResolvedPackage;
import project.ResolvedProject;
import project.Sdk;
import std.process.Environment;

/** Exported build outputs and public flags of one `native.hxon` target, consumable by dependent packages. */
typedef NativeHxonTargetExport = {
	final packageName:String;
	final targetName:String;
	final kind:String;
	final linkFile:String;
	final runtimeFile:Null<String>;
	final publicIncludes:Array<String>;
	final publicDefines:Array<String>;
	final sysLibs:Array<String>;
	final usesCxx:Bool;
	final staticSymbols:Null<String>;
	final actionIds:Array<ActionId>;
}

/** Exported `native.hxon` targets produced when lowering one Haxeon package. */
typedef NativeHxonPackageExport = {
	final packageName:String;
	final rootTargetName:String;
	final targets:Map<String, NativeHxonTargetExport>;
}

/** One statically linked `native.hxon` library lowered for a console AOT executable. */
typedef NativeHxonStaticEntry = {
	final library:String;
	final targetName:String;
	final archivePath:String;
	final sysLibs:Array<String>;
	final usesCxx:Bool;
	final staticSymbols:Null<String>;
	final actionId:ActionId;
}

/**
 * Lowers a package's `native.hxon` build graph into Ninja execution actions (with shared native caching,
 * cross-package export resolution, static AOT target lowering, and in-process publishing via `NativeFileOps`).
 */
class NativeHxonProvider {
	public static function lowerPackage(resolvedPackage:ResolvedPackage, artifacts:Array<Artifact>,
			context:LoweringContext, ?packageExports:Map<String, NativeHxonPackageExport>):{
				actions:Array<ExecutionAction>,
				artifactActions:Map<String, Array<ActionId>>,
				export:NativeHxonPackageExport
			} {
		var native = resolvedPackage.manifest.native,
			hxon = native == null ? null : native.hxon;
		if (hxon == null)
			throw new InternalError('Package "${resolvedPackage.name}" has no native.hxon provider');
		var environment = context.environment,
			target = environment.target,
			home = context.compilerHome,
			layout = context.layout,
			zigActive = ZigToolchain.isRequestedByEnv();
		if (target.os == TargetOs.Windows && target.abi == TargetAbi.Msvc && !zigActive && HostSystem.isWindows())
			MsvcEnvironment.ensure(target.arch);
		var compilerKind = NativeHxonModel.detectCompilerKind(environment, zigActive),
			hxonPath = resolvedPackage.nativeHxonFile != null ? resolvedPackage.nativeHxonFile
				: Paths.normalize(Paths.join([resolvedPackage.root, hxon.file])),
			model = NativeHxonModel.load(hxonPath, environment, compilerKind),
			closure = model.orderedClosure(hxon.target),
			rootTarget = model.target(hxon.target);
		if (rootTarget == null)
			throw new UsageError('$hxonPath has no target "${hxon.target}"');
		var external = resolveExternalDeps(resolvedPackage, closure, packageExports, context.project),
			packageRoot = layout.packageRoot(resolvedPackage.name),
			ccache = NativeCompilerCache.executable(home),
			ninjaExe = NinjaToolchain.require(home),
			publishedDir = target.isAndroid() ? Paths.join([
				environment.buildRoot,
				layout.targetDirectory(),
				"jniLibs",
				layout.androidAbi()
			]) : packageRoot,
			cacheRoot = !target.isAndroid() ? cacheDirectory(home, context) : null,
			cached = cacheRoot != null,
			treeIdentity = cached ? treeKey(resolvedPackage.name, hxonPath, hxon.target, target, environment.profile,
				compilerKind, ccache, external.fingerprint) : resolvedPackage.name,
			buildDir = cacheRoot != null ? Paths.join([cacheRoot, layout.targetDirectory(), treeIdentity, "build"])
				: Paths.join([packageRoot, "hxon-build"]),
			stageDir = cacheRoot != null ? Paths.join([cacheRoot, layout.targetDirectory(), treeIdentity, "out"])
				: publishedDir,
			lockFile = cacheRoot != null ? Paths.join([cacheRoot, layout.targetDirectory(), treeIdentity + ".lock"])
				: null,
			ninjaFile = Paths.join([buildDir, "build.ninja"]);
		HostFiles.createDirectory(buildDir);
		HostFiles.createDirectory(stageDir);
		HostFiles.createDirectory(publishedDir);
		var generated = NativeHxonNinja.generate(model, closure, rootTarget, hxon.library, hxon.libraries,
			resolvedPackage.name, stageDir, buildDir, environment, home, zigActive, ccache, external.byTarget);
		NinjaWriter.writeIfChanged(ninjaFile, generated.content);
		var buildActionId = new ActionId('native-hxon-build:$treeIdentity:${target.toString()}'),
			inputs = [ninjaFile].concat(model.hxonFiles).concat(generated.sourceFiles)
				.concat(resolvedPackage.nativeHxonInputs)
				.concat(external.inputFiles),
			actionEnv = NativeCompilerCache.environment(ccache, [environment.projectRoot, model.sourceRoot]),
			ninjaArgs = ["-C", buildDir].concat(generated.outputs),
			flags = new ActionFlags().delegated().local().jobserver(NinjaToolchain.supportsJobserver(ninjaExe))
				.lock(lockFile),
			buildAction = ExecutionAction.create(buildActionId, external.actionDeps, inputs, generated.outputs,
				'Build native.hxon ${hxon.target} (${resolvedPackage.name}) -> ${generated.outputs.join(", ")}',
				Process(ninjaExe, ninjaArgs, resolvedPackage.root, actionEnv), flags),
			actions:Array<ExecutionAction> = [buildAction],
			finalActionId = buildActionId;
		if (cached) {
			var publishedOutputs = [
				for (built in generated.outputs)
					Paths.join([publishedDir, Paths.withoutDirectory(built)])
			],
				publishId = publishAction(resolvedPackage.name, context),
				pairs = [
					for (i in 0...generated.outputs.length)
						{from: generated.outputs[i], to: publishedOutputs[i]}
				],
				publishAction = ExecutionAction.create(publishId, [buildActionId], generated.outputs, publishedOutputs,
					'Publish native.hxon ${resolvedPackage.name} -> $publishedDir',
					InProcess(["native-hxon-publish", stageDir, publishedDir], () -> publishFiles(publishedDir, pairs)),
					new ActionFlags().delegated().local().lock(lockFile));
			actions.push(publishAction);
			finalActionId = publishId;
		}
		var artifactActions:Map<String, Array<ActionId>> = [];
		for (artifact in artifacts)
			if (artifact.id.packageId == resolvedPackage.name && artifact.id.kind == ArtifactKind.NativeSharedLibrary)
				artifactActions.set(artifact.id.key(), [finalActionId]);
		var exportedTargets = buildPackageExports(resolvedPackage.name, model, closure, generated, external.byTarget,
			[finalActionId]);
		return {
			actions: actions,
			artifactActions: artifactActions,
			export: {
				packageName: resolvedPackage.name,
				rootTargetName: rootTarget.name,
				targets: exportedTargets
			}
		};
	}

	/**
	 * Lowers a `native.hxon` package's `staticTargets` for direct linking into a console AOT executable without CMake.
	 */
	public static function lowerStaticForAot(resolvedPackage:ResolvedPackage, staticRoot:String,
			context:LoweringContext, ?packageExports:Map<String, NativeHxonPackageExport>):{
				actions:Array<ExecutionAction>,
				entries:Array<NativeHxonStaticEntry>
			} {
		var native = resolvedPackage.manifest.native,
			hxon = native == null ? null : native.hxon;
		if (hxon == null || !hxon.staticTargets.keys().hasNext())
			throw new InternalError('Package "${resolvedPackage.name}" has no native.hxon staticTargets');
		var environment = context.environment,
			target = environment.target,
			home = context.compilerHome,
			zigActive = ZigToolchain.isRequestedByEnv(),
			msvc = target.os == TargetOs.Windows && target.abi == TargetAbi.Msvc && !zigActive;
		if (msvc && HostSystem.isWindows())
			MsvcEnvironment.ensure(target.arch);
		var compilerKind = NativeHxonModel.detectCompilerKind(environment, zigActive),
			hxonPath = resolvedPackage.nativeHxonFile != null ? resolvedPackage.nativeHxonFile
				: Paths.normalize(Paths.join([resolvedPackage.root, hxon.file])),
			model = NativeHxonModel.load(hxonPath, environment, compilerKind),
			ccache = NativeCompilerCache.executable(home),
			ninjaExe = NinjaToolchain.require(home),
			gcFlags = msvc ? ["/Gy", "/Gw"] : ["-ffunction-sections", "-fdata-sections"],
			actions:Array<ExecutionAction> = [],
			entries:Array<NativeHxonStaticEntry> = [],
			libraryNames = [for (name in hxon.staticTargets.keys()) name];
		std.Comparison.sort(libraryNames);
		for (libraryName in libraryNames) {
			var targetName = hxon.staticTargets.get(libraryName);
			if (targetName == null)
				continue;
			var closure = model.orderedClosure(targetName),
				rootTarget = model.target(targetName);
			if (rootTarget == null)
				throw new UsageError('$hxonPath has no static target "$targetName"');
			if (rootTarget.kind != "static")
				throw new UsageError('$hxonPath: staticTargets.$libraryName -> "$targetName" must have kind = "static" (found "${rootTarget.kind}")');
			var external = resolveExternalDeps(resolvedPackage, closure, packageExports, context.project),
				pkgDir = Paths.join([staticRoot, resolvedPackage.name, targetName]),
				buildDir = Paths.join([pkgDir, "build"]),
				outDir = Paths.join([pkgDir, "out"]),
				ninjaFile = Paths.join([buildDir, "build.ninja"]);
			HostFiles.createDirectory(buildDir);
			HostFiles.createDirectory(outDir);
			var generated = NativeHxonNinja.generate(model, closure, rootTarget, null, [], resolvedPackage.name,
				outDir, buildDir, environment, home, zigActive, ccache, external.byTarget, gcFlags);
			NinjaWriter.writeIfChanged(ninjaFile, generated.content);
			var archivePath = generated.targetOutputs.get(rootTarget.name);
			if (archivePath == null)
				throw new InternalError('Static native.hxon target "$targetName" produced no archive path');
			var actionId = new ActionId('native-hxon-static:${resolvedPackage.name}:$targetName:${target.toString()}'),
				inputs = [ninjaFile].concat(model.hxonFiles).concat(generated.sourceFiles)
					.concat(resolvedPackage.nativeHxonInputs)
					.concat(external.inputFiles),
				actionEnv = NativeCompilerCache.environment(ccache, [environment.projectRoot, model.sourceRoot]),
				flags = new ActionFlags().delegated().local().jobserver(NinjaToolchain.supportsJobserver(ninjaExe)),
				action = ExecutionAction.create(actionId, external.actionDeps, inputs, [archivePath],
					'Build static native.hxon $targetName (${resolvedPackage.name}) -> $archivePath',
					Process(ninjaExe, ["-C", buildDir, archivePath], resolvedPackage.root, actionEnv), flags);
			actions.push(action);
			var combinedSysLibs:Array<String> = [],
				usesCxx = generated.targetUsesCxx.get(rootTarget.name) == true;
			for (node in closure) {
				if (generated.targetUsesCxx.get(node.name) == true)
					usesCxx = true;
				for (lib in node.sysLibs)
					if (combinedSysLibs.indexOf(lib) < 0)
						combinedSysLibs.push(lib);
				var deps = external.byTarget.get(node.name);
				if (deps != null)
					for (dep in deps) {
						if (dep.usesCxx)
							usesCxx = true;
						for (lib in dep.sysLibs)
							if (combinedSysLibs.indexOf(lib) < 0)
								combinedSysLibs.push(lib);
					}
			}
			entries.push({
				library: libraryName,
				targetName: targetName,
				archivePath: archivePath,
				sysLibs: combinedSysLibs,
				usesCxx: usesCxx,
				staticSymbols: rootTarget.staticSymbols,
				actionId: actionId
			});
		}
		return {actions: actions, entries: entries};
	}

	static function resolveExternalDeps(resolvedPackage:ResolvedPackage, closure:Array<NativeHxonTarget>,
			packageExports:Null<Map<String, NativeHxonPackageExport>>, project:Null<ResolvedProject>):{
				byTarget:Map<String, Array<NativeHxonTargetExport>>,
				actionDeps:Array<ActionId>,
				inputFiles:Array<String>,
				fingerprint:String
			} {
		var byTarget = new Map<String, Array<NativeHxonTargetExport>>(),
			actionDeps:Array<ActionId> = [],
			seenActions = new Map<String, Bool>(),
			inputFiles:Array<String> = [],
			fingerprintParts:Array<String> = [];
		function isDependency(depPkg:String):Bool {
			if (project == null)
				return true;
			var visited = new Map<String, Bool>();
			function walk(pkg:ResolvedPackage):Bool {
				for (childName in pkg.dependencies) {
					if (childName == depPkg)
						return true;
					if (visited.exists(childName))
						continue;
					visited.set(childName, true);
					var child = project.packages.get(childName);
					if (child != null && walk(child))
						return true;
				}
				return false;
			}
			return walk(resolvedPackage);
		}
		for (node in closure) {
			if (node.packageDeps.length == 0)
				continue;
			var resolvedList:Array<NativeHxonTargetExport> = [];
			for (spec in node.packageDeps) {
				var split = spec.splitOnce(":"),
					depPkg = split == null ? spec : split.before,
					depTarget = split == null ? null : split.after;
				if (depPkg == "" || (depTarget != null && depTarget == ""))
					throw new UsageError('Package "${resolvedPackage.name}" has invalid package_deps entry "$spec"');
				if (!isDependency(depPkg))
					throw new UsageError('Package "${resolvedPackage.name}" declares native package_deps "$spec", but "$depPkg" is not in its package dependencies');
				var pkgExport = packageExports == null ? null : packageExports.get(depPkg);
				if (pkgExport == null)
					throw new UsageError('Package "${resolvedPackage.name}" declares native package_deps "$spec", but "$depPkg" has no lowered native.hxon targets');
				var wanted = depTarget ?? pkgExport.rootTargetName,
					targetExport = pkgExport.targets.get(wanted);
				if (targetExport == null)
					throw new UsageError('Package "${resolvedPackage.name}" declares native package_deps "$spec", but "$depPkg" did not export target "$wanted"');
				resolvedList.push(targetExport);
				fingerprintParts.push('$spec=${targetExport.linkFile}');
				for (actionId in targetExport.actionIds)
					if (!seenActions.exists(actionId.key())) {
						seenActions.set(actionId.key(), true);
						actionDeps.push(actionId);
					}
				if (inputFiles.indexOf(targetExport.linkFile) < 0)
					inputFiles.push(targetExport.linkFile);
				if (targetExport.runtimeFile != null && inputFiles.indexOf(targetExport.runtimeFile) < 0)
					inputFiles.push(targetExport.runtimeFile);
			}
			byTarget.set(node.name, resolvedList);
		}
		std.Comparison.sort(fingerprintParts);
		return {
			byTarget: byTarget,
			actionDeps: actionDeps,
			inputFiles: inputFiles,
			fingerprint: fingerprintParts.join(";")
		};
	}

	static function buildPackageExports(packageName:String, model:NativeHxonModel, closure:Array<NativeHxonTarget>,
			generated:NativeHxonNinja.GeneratedNativeNinja, externalByTarget:Map<String, Array<NativeHxonTargetExport>>,
			actionIds:Array<ActionId>):Map<String, NativeHxonTargetExport> {
		var result = new Map<String, NativeHxonTargetExport>();
		for (node in closure) {
			var artifactPath = generated.targetOutputs.get(node.name);
			if (artifactPath == null)
				continue;
			var publicIncludes = [for (inc in node.publicIncludes) NativeHxonNinja.resolvePath(model.sourceRoot, inc)],
				publicDefines = node.publicDefines.copy(),
				sysLibs = node.sysLibs.copy(),
				usesCxx = generated.targetUsesCxx.get(node.name) == true;
			for (dep in model.orderedClosure(node.name))
				if (dep.name != node.name) {
					for (inc in dep.publicIncludes) {
						var abs = NativeHxonNinja.resolvePath(model.sourceRoot, inc);
						if (publicIncludes.indexOf(abs) < 0)
							publicIncludes.push(abs);
					}
					for (def in dep.publicDefines)
						if (publicDefines.indexOf(def) < 0)
							publicDefines.push(def);
					if (dep.kind == "static")
						for (lib in dep.sysLibs)
							if (sysLibs.indexOf(lib) < 0)
								sysLibs.push(lib);
				}
			var extDeps = externalByTarget.get(node.name);
			if (extDeps != null)
				for (ext in extDeps) {
					for (inc in ext.publicIncludes)
						if (publicIncludes.indexOf(inc) < 0)
							publicIncludes.push(inc);
					for (def in ext.publicDefines)
						if (publicDefines.indexOf(def) < 0)
							publicDefines.push(def);
					if (ext.kind == "static") {
						if (ext.usesCxx)
							usesCxx = true;
						for (lib in ext.sysLibs)
							if (sysLibs.indexOf(lib) < 0)
								sysLibs.push(lib);
					}
				}
			var linkFile = generated.targetImportLibs.get(node.name) ?? artifactPath,
				entry:NativeHxonTargetExport = {
					packageName: packageName,
					targetName: node.name,
					kind: node.kind,
					linkFile: linkFile,
					runtimeFile: node.kind == "shared" ? artifactPath : null,
					publicIncludes: publicIncludes,
					publicDefines: publicDefines,
					sysLibs: sysLibs,
					usesCxx: usesCxx,
					staticSymbols: node.staticSymbols,
					actionIds: actionIds
				};
			result.set(node.name, entry);
			if (node.id != null)
				result.set(node.id, entry);
		}
		return result;
	}

	static function cacheDirectory(home:String, context:LoweringContext):Null<String> {
		if (context.sharedNative || context.environment.instrument != null)
			return null;
		var configured = Environment.variable("HAXEON_NATIVE_CACHE");
		if (configured == "off" || configured == "0")
			return null;
		if (context.nativeCache != null)
			return context.nativeCache;
		if (configured != null && configured != "")
			return Paths.normalize(configured);
		var source = Sdk.source(home);
		return Paths.normalize(source != null ? Paths.join([source, "out", "native-cache"])
			: UserCache.directory("native"));
	}

	static function treeKey(packageName:String, hxonPath:String, targetName:String, target:Target,
			profile:BuildProfile, compilerKind:String, ccache:Null<String>, depsFingerprint:String = ""):String {
		var canonicalPath = HostFiles.exists(hxonPath) ? Paths.normalize(HostFiles.fullPath(hxonPath)) : hxonPath;
		var digest = TextDigest.sha256([
			packageName,
			canonicalPath,
			targetName,
			target.toString(),
			profile,
			compilerKind,
			ccache == null ? "" : "ccache",
			depsFingerprint
		].join("\n")),
			hash = digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(10));
		return 'hxon-$packageName-$hash';
	}

	/** Action ID used when publishing a cached `native.hxon` package's outputs into the project's `native/` dir. */
	public static function publishAction(name:String, context:LoweringContext):ActionId
		return new ActionId('native-hxon-publish:$name:${context.environment.target.toString()}');

	static function publishFiles(publishedDir:String, pairs:Array<{from:String, to:String}>):Bool {
		var changed = false,
			names:Array<String> = [];
		for (pair in pairs) {
			if (!HostFiles.exists(pair.from))
				throw new InternalError('Native HXON build did not produce ${pair.from}');
			if (NativeFileOps.replaceFileIfChanged(pair.from, pair.to))
				changed = true;
			names.push(Paths.withoutDirectory(pair.to));
		}
		if (NativeFileOps.recordPublished(publishedDir, names))
			changed = true;
		return changed;
	}
}
