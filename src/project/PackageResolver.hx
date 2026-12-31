package project;

import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.Target;
import platform.TargetLayout;
import project.FfiManifest.FfiImportManifest;
import project.FfiManifest.ResolvedFfiAudit;
import project.FfiManifest.ResolvedFfiImport;
import project.PackageLockfile.PackageLockEntry;
import project.ResolvedPackage.ResolvedGenerator;
import project.sources.AcquiredSource;
import project.sources.PackageSourceCodec;
import project.sources.SourceAcquirer;
import std.fs.Files;

/** Resolves a package graph independently of the source acquisition mechanism. */
class PackageResolver {
	final sourceAcquirer:SourceAcquirer;
	final batchCache:Bool;
	final parsedManifests:Map<String, PackageManifest> = [];
	final collectedSourcesByRoot:Map<String, Array<String>> = [];
	final fullPaths:Map<String, String> = [];
	final filePaths:Map<String, String> = [];
	final dirPaths:Map<String, String> = [];
	final hxiInterfaceNames:Map<String, String> = [];
	final hxiProjectionNames:Map<String, String> = [];

	public function new(sourceAcquirer:SourceAcquirer, batchCache:Bool = false) {
		this.sourceAcquirer = sourceAcquirer;
		this.batchCache = batchCache;
	}

	function parseManifest(path:String):PackageManifest {
		if (batchCache) {
			var cached = parsedManifests.get(path);
			if (cached != null)
				return cached;
		}
		var parsed = PackageManifest.parse(path, HostFiles.readText(path));
		if (batchCache)
			parsedManifests.set(path, parsed);
		return parsed;
	}

	function cachedFullPath(path:String):String {
		if (batchCache) {
			var cached = fullPaths.get(path);
			if (cached != null)
				return cached;
		}
		var resolved = HostFiles.fullPath(path);
		if (batchCache)
			fullPaths.set(path, resolved);
		return resolved;
	}

	function collectSourcesCached(sourceRoots:Array<String>):Array<String> {
		if (!batchCache)
			return collectSources(sourceRoots);
		var result:Array<String> = [];
		for (sourceRoot in sourceRoots) {
			var cached = collectedSourcesByRoot.get(sourceRoot);
			if (cached == null) {
				cached = [];
				collect(sourceRoot, cached);
				collectedSourcesByRoot.set(sourceRoot, cached);
			}
			for (path in cached)
				result.push(path);
		}
		std.Comparison.sort(result);
		return result;
	}

	function interfaceNameOf(path:String):String {
		if (batchCache) {
			var cached = hxiInterfaceNames.get(path);
			if (cached != null)
				return cached;
		}
		var name = compiler.ffi.hxi.HxiParser.interfaceOf(path, HostFiles.readText(path));
		if (batchCache)
			hxiInterfaceNames.set(path, name);
		return name;
	}

	function projectionNameOf(path:String):String {
		if (batchCache) {
			var cached = hxiProjectionNames.get(path);
			if (cached != null)
				return cached;
		}
		var name = compiler.ffi.hxi.HxiProjectionProfile.interfaceOf(path, HostFiles.readText(path));
		if (batchCache)
			hxiProjectionNames.set(path, name);
		return name;
	}

	/**
	 * The project of the manifest at `manifestPath`, or of `program`, a root manifest made in memory (`PackageManifest.program`):
	 * then `manifestPath` only places it, in the directory that must exist, and no file is read for it. `locked` follows
	 * `lockfile`, whose graph the result must match; a registry entry whose version is gone (an upgraded SDK no longer has it)
	 * or out of the manifest's range is picked again within the range, unless `strict` (`--locked`). When `requireNativeInputs`
	 * is `false` (used by `haxeon check`, `haxeon doc` and `haxeon workspace check`), or when resolving for a Wasm target and a
	 * package's `[native]` block does not declare support for that Wasm target, native build inputs under `[native]` are
	 * normalized without requiring them to exist on disk; Haxe sources, generators and FFI files are still validated.
	 */
	public function resolve(manifestPath:String, ?lockfile:PackageLockfile, locked:Bool = false, ?target:Target,
			?program:PackageManifest, strict:Bool = false, requireNativeInputs:Bool = true):ResolvedProject {
		if (locked && lockfile == null)
			throw new InternalError("haxeon.lock is required for --locked resolution");
		var absoluteManifest = program != null ? Paths.join([
			cachedFullPath(Paths.directory(manifestPath)),
			Paths.withoutDirectory(manifestPath)
		]) : canonicalExistingFile(manifestPath, 'Project file not found: $manifestPath'),
			projectRoot = Paths.directory(absoluteManifest),
			logicalProjectRoot = LogicalPath.naming(projectRoot, Paths.directory(LogicalPath.absolute(manifestPath))),
			rootManifest:PackageManifest = program != null ? program : parseManifest(absoluteManifest),
			requestedTarget:Target = target == null ? Target.parse(rootManifest.target) : target,
			visited = new Map<String, ResolvedPackage>(),
			active = new Map<String, Bool>(),
			nameToManifest = new Map<String, String>(),
			ordered:Array<ResolvedPackage> = [],
			lockEntries:Array<PackageLockEntry> = [],
			platform = requestedTarget.isWasm() ? "web" : Target.osName(requestedTarget.os),
			compatibilities:Map<String, PackageCompatibility> = [],
			repicked:Map<String, Bool> = [],
			workspaceMembers:Map<String, {
				root:String,
				path:String
			}> = new Map();
		for (workspacePath in rootManifest.workspace) {
			var workspaceRoot = resolveDirectory(projectRoot, workspacePath, "workspace member",
				rootManifest.packageName),
				workspaceManifestPath = PackageManifest.find(workspaceRoot);
			if (workspaceManifestPath == null)
				throw new InternalError('Workspace member "$workspacePath" has no ${PackageManifest.TOML_NAME} in $workspaceRoot');
			var workspaceManifest = parseManifest(workspaceManifestPath);
			if (workspaceManifest.packageName == rootManifest.packageName)
				throw new InternalError('Workspace member "$workspacePath" duplicates root package "${rootManifest.packageName}"');
			if (workspaceMembers.exists(workspaceManifest.packageName))
				throw new InternalError('Duplicate workspace package "${workspaceManifest.packageName}"');
			workspaceMembers.set(workspaceManifest.packageName, {
				root: workspaceRoot,
				path: Paths.normalize(workspacePath)
			});
		}

		// `logicalRoot` is the acquired root as the package that depends on it spells it (`ResolvedPackage.logicalRoot`).
		function resolvePackage(acquired:AcquiredSource, logicalRoot:String,
				requestedSource:project.sources.PackageSource, ?manifestOverride:String, ?manifestValue:PackageManifest,
				?prior:PackageLockEntry):ResolvedPackage {
			if (manifestValue == null)
				manifestValue = acquired.manifest;
			var resolvedRoot = Paths.normalize(cachedFullPath(acquired.root)),
				manifestFile = manifestOverride != null ? manifestOverride : acquired.manifestFile != null
					? acquired.manifestFile : PackageManifest.pathIn(resolvedRoot),
				resolvedManifest = manifestValue != null ? manifestFile : canonicalExistingFile(manifestFile,
					'Project file not found: $manifestFile');
			// A package is its manifest: a directory may hold several, each its own package.
			if (active.exists(resolvedManifest))
				throw new InternalError('Package dependency cycle reaches "$resolvedManifest"');
			var existing = visited.get(resolvedManifest);
			if (existing != null)
				return existing;
			var manifest = manifestValue != null ? manifestValue : parseManifest(resolvedManifest),
				priorManifest = nameToManifest.get(manifest.packageName);
			if (acquired.compatibility != null)
				compatibilities.set(manifest.packageName, acquired.compatibility);
			if (priorManifest != null && priorManifest != resolvedManifest)
				throw new InternalError('Duplicate package name "${manifest.packageName}" in $priorManifest and $resolvedManifest');
			nameToManifest.set(manifest.packageName, resolvedManifest);
			active.set(resolvedManifest, true);

			var sourceRoots = [
				for (sourceRoot in manifest.sourceRoots)
					resolveDirectory(resolvedRoot, sourceRoot, 'source root', manifest.packageName)
			],
				unscopedSourceRoots = [
					for (sourceRoot in manifest.unscopedSourceRoots)
						resolveDirectory(resolvedRoot, sourceRoot, 'unscoped source root', manifest.packageName)
				],
				sources = manifest.legacySources.length == 0 ? collectSourcesCached(sourceRoots)
					: resolveFiles(resolvedRoot, manifest.legacySources, manifest.packageName, "source"),
				nativeSources:Array<String> = [],
				includeDirs:Array<String> = [],
				nativeCMakeInputs:Array<String> = [],
				nativeCargoManifest:Null<String> = null,
				nativeCargoInputs:Array<String> = [],
				nativeHxonFile:Null<String> = null,
				nativeHxonInputs:Array<String> = [],
				ffiInterfaces:Array<String> = [],
				ffiProjections:Array<String> = [],
				ffiImports:Array<ResolvedFfiImport> = [],
				ffiAudits:Array<ResolvedFfiAudit> = [];
			var variantName = rootManifest.nativeVariants.get(manifest.packageName);
			if (variantName != null) {
				var libraries = manifest.native,
					variant = libraries == null ? null : libraries.variants.get(variantName);
				if (libraries == null || variant == null)
					throw new UsageError('nativeVariants asks for "$variantName" of package "${manifest.packageName}", which has '
						+ (libraries == null || !libraries.variants.keys().hasNext() ? "no native variants" : "only "
						+ [for (name in libraries.variants.keys()) '"$name"'].join(", ")));
				manifest = manifest.withNative(libraries.withVariant(variant));
			}
			var native = manifest.native;
			if (native != null) {
				var requirePackageNative = requireNativeInputs
					&& (!requestedTarget.isWasm() || native.supportsTarget(requestedTarget));
				nativeSources = requirePackageNative ? resolveFiles(resolvedRoot, native.sources, manifest.packageName,
					"native source") : resolveOptionalPaths(resolvedRoot, native.sources);
				includeDirs = requirePackageNative ? [
					for (includeDir in native.includeDirs)
						resolveDirectory(resolvedRoot, includeDir, "native include directory", manifest.packageName)
				] : resolveOptionalPaths(resolvedRoot, native.includeDirs);
				var cmake = native.cmake;
				if (cmake != null) {
					if (requirePackageNative)
						resolveDirectory(resolvedRoot, cmake.source, "native CMake source directory",
							manifest.packageName);
					nativeCMakeInputs = requirePackageNative ? [
						for (input in cmake.inputs)
							resolveInput(resolvedRoot, input, "native CMake input", manifest.packageName)
					] : resolveOptionalPaths(resolvedRoot, cmake.inputs);
				}
				var cargo = native.cargo;
				if (cargo != null) {
					nativeCargoManifest = requirePackageNative ? resolveFiles(resolvedRoot, [cargo.manifest],
						manifest.packageName, "native Cargo manifest")[0]
						: resolveOptionalPath(resolvedRoot, cargo.manifest);
					nativeCargoInputs = requirePackageNative ? [
						for (input in cargo.inputs)
							resolveInput(resolvedRoot, input, "native Cargo input", manifest.packageName)
					] : resolveOptionalPaths(resolvedRoot, cargo.inputs);
				}
				var hxon = native.hxon;
				if (hxon != null) {
					nativeHxonFile = requirePackageNative ? resolveFiles(resolvedRoot, [hxon.file],
						manifest.packageName, "native HXON file")[0]
						: resolveOptionalPath(resolvedRoot, hxon.file);
					nativeHxonInputs = requirePackageNative ? [
						for (input in hxon.inputs)
							resolveInput(resolvedRoot, input, "native HXON input", manifest.packageName)
					] : resolveOptionalPaths(resolvedRoot, hxon.inputs);
				}
			}
			var ffi = manifest.ffi;
			if (ffi != null) {
				ffiInterfaces = resolveFiles(resolvedRoot, ffi.interfacesFor(platform), manifest.packageName,
					"FFI interface");
				for (ffiPath in ffi.imports) {
					var ffiManifestPath = resolveFiles(resolvedRoot, [ffiPath], manifest.packageName,
						"FFI manifest")[0];
					ffiImports.push(FfiImportManifest.resolve(ffiManifestPath, resolvedRoot));
				}
				for (auditConfig in ffi.audits)
					ffiAudits.push(ResolvedFfiAudit.resolve(manifest.packageName, logicalRoot, resolvedManifest,
						auditConfig));
				ffiProjections = projectionsFor(manifest.packageName,
					resolveFiles(resolvedRoot, ffi.projections, manifest.packageName, "FFI projection"),
					ffiInterfaces,
					resolveFiles(resolvedRoot, [for (entry in ffi.interfaces) entry.path],
					manifest.packageName,
					"FFI interface"),
					[for (ffiImport in ffiImports) ffiImport.interfaceName()]);
			}
			ffiImports.sort((left, right) -> std.Comparison.compare(left.config.name, right.config.name));
			var generators:Array<ResolvedGenerator> = [];
			for (gen in manifest.generators) {
				var inputPath = resolveFiles(resolvedRoot, [gen.input], manifest.packageName, "generator input")[0];
				generators.push({config: gen, inputPath: inputPath});
			}
			generators.sort((left, right) -> std.Comparison.compare(left.config.name, right.config.name));

			var dependencyNames = [for (name in manifest.dependencies.keys()) name];
			std.Comparison.sort(dependencyNames);
			var resolvedDependencies:Array<String> = [], lockedDependencies:Array<PackageId> = [];
			for (dependencyName in dependencyNames) {
				var dependency = manifest.dependencies.get(dependencyName);
				if (dependency == null)
					throw new InternalError('Package "${manifest.packageName}" dependency "$dependencyName" is missing source metadata');
				var currentLockfile = lockfile,
					lockEntry = locked && currentLockfile != null ? currentLockfile.get(dependency.id.name) : null,
					prior = currentLockfile != null ? currentLockfile.get(dependency.id.name) : null,
					workspaceMember = workspaceMembers.get(dependency.id.name);
				if (locked && lockEntry == null)
					throw new InternalError('haxeon.lock has no entry for dependency "${dependency.id.name}"');
				var resolvedSource:project.sources.PackageSource,
					acquiredDependency:AcquiredSource,
					logicalOwner = logicalProjectRoot,
					requestedSource:project.sources.PackageSource;
				if (workspaceMember != null) {
					resolvedSource = project.sources.PackageSource.Workspace(workspaceMember.path);
					requestedSource = resolvedSource;
					if (locked && lockEntry != null && !PackageSourceCodec.equal(lockEntry.source, resolvedSource))
						throw new InternalError('haxeon.lock workspace source for "${dependency.id.name}" does not match the workspace');
					acquiredDependency = new AcquiredSource(workspaceMember.root, resolvedSource);
				} else {
					// The root project's [patch.REGISTRY] resolves a registry package from a directory instead, relative to the project.
					var patch = switch dependency.source {
						case project.sources.PackageSource.Registry(registry, name, _):
							var patches = rootManifest.patches.get(registry);
							patches == null ? null : patches.get(name);
						case _: null;
					},
						declared = patch != null ? project.sources.PackageSource.Path(patch) : dependency.source,
						owner = patch != null ? projectRoot : resolvedRoot;
					if (patch == null)
						logicalOwner = logicalRoot;
					if (locked && lockEntry != null && !PackageSourceCodec.equal(lockEntry.source, declared))
						throw new InternalError('haxeon.lock source for "${dependency.id.name}" disagrees with the manifest');
					var range = switch declared {
						case project.sources.PackageSource.Registry(_, _, range): range;
						case _: null;
					},
						lockedVersion = range == null || lockEntry == null ? null : switch lockEntry.resolvedSource() {
						case project.sources.PackageSource.Registry(_, _, version): version;
						case _: null;
					};
					// A live package keeps only a lockfile entry in range.
					if (range != null && prior != null && prior.resolvedRevision != null
						&& !PackageCompatibility.satisfiesVersionRange(range, prior.resolvedRevision))
						prior = null;
					// A registry entry whose version left the range is picked again, as one an upgrade removed is below.
					if (range != null && lockedVersion != null
						&& !PackageCompatibility.satisfiesVersionRange(range, lockedVersion)) {
						if (strict)
							throw new InternalError('haxeon.lock has "${dependency.id.name}" at a version outside "$range"');
						lockEntry = null;
						repicked.set(dependency.id.name, true);
					}
					resolvedSource = lockEntry == null ? declared : lockEntry.resolvedSource();
					requestedSource = declared;
					acquiredDependency = try sourceAcquirer.acquire(resolvedSource, owner,
						dependency.id) catch (missing:project.sources.RegistryIndex.MissingRelease) {
							if (strict || lockEntry == null)
								throw missing;
							repicked.set(dependency.id.name, true);
							sourceAcquirer.acquire(declared, owner, dependency.id);
						}
				}
				var resolved = resolvePackage(acquiredDependency,
					logicalRootOf(acquiredDependency, resolvedSource, logicalOwner), requestedSource, null, null,
					prior);
				if (resolved.name != dependencyName)
					throw new InternalError('Package "${manifest.packageName}" declares dependency "$dependencyName" but its manifest in ${resolved.root} names package "${resolved.name}"');
				lockedDependencies.push(resolved.id);
				if (dependency.platforms.length == 0 || dependency.platforms.contains(platform))
					resolvedDependencies.push(resolved.name);
			}
			active.remove(resolvedManifest);
			var resolvedPackage = new ResolvedPackage(manifest.packageName, resolvedRoot, manifest, resolvedManifest,
				sourceRoots,
				unscopedSourceRoots, sources,
				resolvedDependencies, nativeSources, includeDirs, nativeCMakeInputs, ffiInterfaces, ffiProjections,
				ffiImports, acquired.source, nativeCargoManifest, nativeCargoInputs, generators, ffiAudits,
				logicalRoot, nativeHxonFile, nativeHxonInputs);
			visited.set(resolvedManifest, resolvedPackage);
			ordered.push(resolvedPackage);
			// A live registry package keeps the lockfile's entry as it is: its version (in range) and the checksum a release wrote.
			var kept = (acquired.live && prior != null
				&& PackageSourceCodec.equal(prior.source, requestedSource)) ? prior : null;
			lockEntries.push(new PackageLockEntry(manifest.packageId, requestedSource,
				kept != null ? kept.resolvedRevision : acquired.resolvedRevision,
				kept != null ? kept.checksum : acquired.checksum,
				lockedDependencies));
			return resolvedPackage;
		}

		var rootPackage = resolvePackage(new AcquiredSource(projectRoot, project.sources.PackageSource.Path(".")),
			logicalProjectRoot, project.sources.PackageSource.Path("."), absoluteManifest, program);
		var workspaceNames = [for (name in workspaceMembers.keys()) name];
		std.Comparison.sort(workspaceNames);
		for (workspaceName in workspaceNames) {
			var member = workspaceMembers.get(workspaceName);
			if (member != null && !nameToManifest.exists(workspaceName)) {
				var source = project.sources.PackageSource.Workspace(member.path),
					acquired = new AcquiredSource(member.root, source);
				resolvePackage(acquired, logicalRootOf(acquired, source, logicalProjectRoot), source);
			}
		}
		var resolvedLockfile = new PackageLockfile(lockEntries);
		if (locked && lockfile != null)
			lockfile.validateGraph(resolvedLockfile, repicked);
		for (name in rootManifest.nativeVariants.keys())
			if (!nameToManifest.exists(name))
				throw new UsageError('nativeVariants names package "$name", which the project does not depend on');
		// Keep a single lock graph across platforms, but give each build only the packages it uses.
		var all = new ResolvedPackageGraph(ordered), included:Map<String, Bool> = [];
		function include(resolved:ResolvedPackage):Void {
			if (included.exists(resolved.name))
				return;
			included.set(resolved.name, true);
			resolved.manifest.compatibility.validate(resolved.name, requestedTarget);
			var compatibility = compatibilities.get(resolved.name);
			if (compatibility != null)
				compatibility.validate(resolved.name, requestedTarget);
			for (name in resolved.dependencies) {
				var dependency = all.get(name);
				if (dependency == null)
					throw new InternalError('Resolved package "$name" is missing from package graph');
				include(dependency);
			}
		}
		include(rootPackage);
		for (name in workspaceNames) {
			var member = all.get(name);
			if (member == null)
				throw new InternalError('Resolved workspace package "$name" is missing from package graph');
			include(member);
		}
		var used = selectNativeVariants([for (resolved in ordered) if (included.exists(resolved.name)) resolved],
			rootManifest,
			platform, requireNativeInputs);
		for (resolved in used)
			if (resolved.name == rootPackage.name)
				rootPackage = resolved;
		var workspaceBuildRoot = PackageManifest.enclosingBuildRoot(absoluteManifest);
		return new ResolvedProject(projectRoot, absoluteManifest, rootPackage.manifest, rootPackage,
			new ResolvedPackageGraph(used), resolvedLockfile, null,
			workspaceBuildRoot == null ? null : TargetLayout.generatorsBelow(workspaceBuildRoot));
	}

	/**
	 * `packages`, the ones a build uses, each with the variant of its native libraries that has what all of them use of it
	 * (`nativeFeatures`). A package that depends on another and does not say what it uses of it needs all of it, as does a
	 * project where no package says. A variant the root project named (`nativeVariants`) is kept.
	 */
	function selectNativeVariants(packages:Array<ResolvedPackage>, rootManifest:PackageManifest, platform:String,
			requireInputs:Bool):Array<ResolvedPackage>
		return [for (resolved in packages) {
			var libraries = resolved.manifest.native,
				chosen:Null<String> = null;
			if (libraries != null) {
				var needed:Array<String> = [], stated = false, whole = false;
				for (user in packages) {
					var features = user.manifest.nativeFeatures.get(resolved.name);
					if (features == null) {
						if (user.dependencies.indexOf(resolved.name) >= 0)
							whole = true;
						continue;
					}
					stated = true;
					for (feature in features) {
						if (libraries.features.indexOf(feature) < 0)
							throw new UsageError('Package "${user.name}" uses native feature "$feature" of package "${resolved.name}", which has '
								+ (libraries.features.length == 0 ? "none" : "only "
								+ [for (name in libraries.features) '"$name"'].join(", ")));
						if (needed.indexOf(feature) < 0)
							needed.push(feature);
					}
				}
				if (stated && !whole && !rootManifest.nativeVariants.exists(resolved.name))
					chosen = libraries.variantFor(needed, platform);
			}
			var variant = libraries == null || chosen == null ? null : libraries.variants.get(chosen);
			if (libraries == null || variant == null)
				resolved;
			else if (variant.cmake != null) {
				var variantCmake = variant.cmake;
				if (requireInputs)
					resolveDirectory(resolved.root, variantCmake.source, "native CMake source directory",
						resolved.name);
				resolved.withNative(libraries.withVariant(variant), requireInputs ? [
					for (input in variantCmake.inputs)
						resolveInput(resolved.root, input, "native CMake input", resolved.name)
				] : resolveOptionalPaths(resolved.root, variantCmake.inputs));
			} else if (variant.hxon != null) {
				var variantHxon = variant.hxon,
					hxonPath = Paths.normalize(Paths.join([resolved.root, variantHxon.file])),
					hxonFile = requireInputs ? canonicalExistingFile(hxonPath,
						'Native HXON file "${variantHxon.file}" of package "${resolved.name}" does not exist ($hxonPath)')
						: hxonPath,
					hxonInputs = requireInputs ? [
						for (input in variantHxon.inputs)
							resolveInput(resolved.root, input, "native HXON input", resolved.name)
					] : resolveOptionalPaths(resolved.root, variantHxon.inputs);
				resolved.withNative(libraries.withVariant(variant), [], hxonFile, hxonInputs);
			} else {
				resolved;
			}
		}];

	/** The root `acquired` has as a package at `logicalOwner` names it by `source`: a directory of the user's, else its own root. */
	static function logicalRootOf(acquired:AcquiredSource, source:project.sources.PackageSource,
			logicalOwner:String):String
		return switch source {
			case project.sources.PackageSource.Path(path) | project.sources.PackageSource.Workspace(path):
				var named = LogicalPath.resolve(logicalOwner, path);
				LogicalPath.naming(acquired.root, acquired.manifestFile == null ? named : Paths.directory(named));
			case _: acquired.root;
		};

	function canonicalExistingFile(path:String, message:String):String {
		var absolute = Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([
			Files.workingDirectory().toString(),
			path
		]));
		if (batchCache) {
			var cached = filePaths.get(absolute);
			if (cached != null)
				return cached;
		}
		if (!HostFiles.exists(absolute) || HostFiles.isDirectory(absolute))
			throw new InternalError(message);
		var resolved = cachedFullPath(absolute);
		if (batchCache)
			filePaths.set(absolute, resolved);
		return resolved;
	}

	function resolveDirectory(root:String, relative:String, kind:String, packageName:String):String {
		var path = Paths.normalize(Paths.isAbsolute(relative) ? relative : Paths.join([root, relative]));
		if (batchCache) {
			var cached = dirPaths.get(path);
			if (cached != null)
				return cached;
		}
		if (!HostFiles.exists(path) || !HostFiles.isDirectory(path))
			throw new InternalError(MissingPath.describe('Package "$packageName" $kind', path));
		var resolved = cachedFullPath(path);
		if (batchCache)
			dirPaths.set(path, resolved);
		return resolved;
	}

	/**
	 * The projections of the interfaces this build has (`interfaces`). A package lists each projection once, whatever targets
	 * its interface exists on, so a Wasm build leaves out the projection of a native-only interface; a projection of no
	 * interface the package declares for any target (`declared`) is a mistake, not a projection some other build uses.
	 * Interfaces imported from headers (`imported`, by name) exist on every build.
	 */
	function projectionsFor(packageName:String, projections:Array<String>, interfaces:Array<String>,
			declared:Array<String>, imported:Array<String>):Array<String> {
		inline function names(paths:Array<String>):Array<String>
			return [for (path in paths) interfaceNameOf(path)];
		var present = names(interfaces).concat(imported),
			known = names(declared).concat(imported),
			result:Array<String> = [];
		for (path in projections) {
			var projected = projectionNameOf(path);
			if (known.indexOf(projected) < 0)
				throw new UsageError('Package "$packageName" lists the projection $path of interface "$projected", '
					+ 'which none of its FFI interfaces declares');
			if (present.indexOf(projected) >= 0)
				result.push(path);
		}
		return result;
	}

	function resolveFiles(root:String, paths:Array<String>, packageName:String, kind:String):Array<String> {
		var result = [];
		for (relative in paths) {
			var path = Paths.normalize(Paths.isAbsolute(relative) ? relative : Paths.join([root, relative]));
			var cached = batchCache ? filePaths.get(path) : null;
			if (cached != null) {
				result.push(cached);
				continue;
			}
			if (!HostFiles.exists(path) || HostFiles.isDirectory(path))
				throw new InternalError(MissingPath.describe('Package "$packageName" $kind', path));
			var resolved = cachedFullPath(path);
			if (batchCache)
				filePaths.set(path, resolved);
			result.push(resolved);
		}
		std.Comparison.sort(result);
		return result;
	}

	function resolveInput(root:String, relative:String, kind:String, packageName:String):String {
		var path = Paths.normalize(Paths.isAbsolute(relative) ? relative : Paths.join([root, relative]));
		if (batchCache) {
			var cached = fullPaths.get(path);
			if (cached != null)
				return cached;
		}
		if (!HostFiles.exists(path))
			throw new InternalError(MissingPath.describe('Package "$packageName" $kind', path));
		return cachedFullPath(path);
	}

	function resolveOptionalPath(root:String, relative:String):String {
		var path = Paths.normalize(Paths.isAbsolute(relative) ? relative : Paths.join([root, relative]));
		if (batchCache) {
			var cached = fullPaths.get(path);
			if (cached != null)
				return cached;
		}
		return HostFiles.exists(path) ? cachedFullPath(path) : path;
	}

	function resolveOptionalPaths(root:String, paths:Array<String>):Array<String> {
		var result = [for (relative in paths) resolveOptionalPath(root, relative)];
		std.Comparison.sort(result);
		return result;
	}

	/** Every `.hx` file under `sourceRoots`, as full paths, sorted. */
	public static function collectSources(sourceRoots:Array<String>):Array<String> {
		var result:Array<String> = [];
		for (sourceRoot in sourceRoots)
			collect(sourceRoot, result);
		std.Comparison.sort(result);
		return result;
	}

	static function collect(directory:String, result:Array<String>):Void {
		var entries = HostFiles.readDirectory(directory);
		std.Comparison.sort(entries);
		for (entry in entries) {
			var path = Paths.join([directory, entry]);
			if (HostFiles.isDirectory(path))
				collect(path, result);
			else if (entry.endsWith(".hx"))
				result.push(HostFiles.fullPath(path));
		}
	}
}
