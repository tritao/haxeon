package compiler.driver;

import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.core.Parallel;
import compiler.core.Paths;
import compiler.modules.CompilationUnitArtifact;
import compiler.modules.CompilationUnitArtifact.UnitDependencyInterface;
import compiler.modules.CompilationUnitArtifact.UnitDigest;
import compiler.modules.CompilationUnitBuilder;
import compiler.modules.CompilationUnitBuilder.PackageUnitScan;
import compiler.modules.CompilationUnitCache;
import compiler.modules.CompilationUnitLoader;
import compiler.modules.ModuleState;
import compiler.query.WideDigest;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/** One dependency package unit discovered from a `CompilerRequest`'s `--package-root` and `--dependency-root` flags. */
typedef DependencyPackageUnit = {
	final unitName:String;
	final roots:Array<String>;
	final packagePrefix:Null<String>;
	final sourceDigest:UnitDigest;
	final moduleNames:Array<String>;
	final dependencies:Array<String>;
	final moduleFilter:ModuleState->Bool;
}

/**
 * Coordinates content-addressed compilation unit caching (`--unit-cache=<dir>`, ADR 0005 Migration Steps 2–3)
 * for `"stdlib"` and dependency package units across fresh `CompilerSession`s.
 */
class CompilationUnitSession {
	public static inline final DEFAULT_MAX_ENTRIES_PER_UNIT = 4;
	public static inline final DEFAULT_MAX_TOTAL_BYTES = 512 * 1024 * 1024;

	static inline final STDLIB_UNIT_NAME = "stdlib";
	static inline final FFI_DIGEST_DOMAIN = "HXCU-FFI-V1";

	/**
	 * Seeds a fresh `Compiler` from all matching validated `.hxcu` artifacts in `unitCacheDir`
	 * (`"stdlib"` plus each matching dependency package unit in topological order).
	 * Returns `null` on miss, header/key mismatch, or unreadable/corrupted cache files.
	 */
	public static function seedCompiler(request:CompilerRequest, unitCacheDir:String, compilerVersion:String,
			report:String->Void):Null<Compiler> {
		try {
			var cache = new CompilationUnitCache(unitCacheDir);
			// Every package seed depends on a matching standard library artifact.
			if (!cache.hasUnitDirectory(STDLIB_UNIT_NAME))
				return null;
			var targetProfile = targetProfileKey(request);
			var baseOpts = stdlibOptionsKey(request);
			var pkgOpts = packageOptionsKey(request);
			var rules = scopedNullSafety(request);

			var stdScan = CompilationUnitBuilder.scanStdlib(request.stdlib, null, rules.length > 0);
			var stdArtifact = CompilationUnitLoader.load(cache, STDLIB_UNIT_NAME, compilerVersion, targetProfile,
				unitOptionsKey(baseOpts, rules, stdScan.moduleNames), stdScan.sourceDigest, []);
			if (stdArtifact == null)
				return null;

			var matched:Array<CompilationUnitArtifact> = [stdArtifact];
			var stdInterface = stdArtifact.header.interfaceDigest;
			var interfaceDigests:Map<String, UnitDigest> = [STDLIB_UNIT_NAME => stdInterface];
			var unitInputs = request.unitInputs;
			var loadedDirect = false;
			if (unitInputs != null && unitInputs.length > 0) {
				var directUnits = loadDirectUnitInputs(request, unitInputs, compilerVersion, targetProfile, baseOpts,
					rules);
				if (directUnits != null) {
					for (unit in directUnits)
						if (!interfaceDigests.exists(unit.header.unitName)) {
							matched.push(unit);
							interfaceDigests.set(unit.header.unitName, unit.header.interfaceDigest);
						}
					loadedDirect = true;
				}
			}
			if (!loadedDirect) {
				var packages = discoverDependencyPackages(request);
				var ffiScope = buildFfiScope(request, packages);
				for (pkg in packages) {
					var depInterfaces = buildDependencyInterfaces(stdInterface, pkg.dependencies, interfaceDigests);
					if (depInterfaces == null)
						continue;
					var pkgArtifact = CompilationUnitLoader.load(cache, pkg.unitName, compilerVersion, targetProfile,
						unitOptionsKey(baseOpts, rules, packageModulePaths(pkg), ffiScope.forUnit(pkg)),
						pkg.sourceDigest, depInterfaces);
					if (pkgArtifact != null) {
						matched.push(pkgArtifact);
						interfaceDigests.set(pkg.unitName, pkgArtifact.header.interfaceDigest);
					}
				}
			}

			var stored = CompilationUnitLoader.loadMultiUnitSeed(cache, matched, compilerVersion, targetProfile,
				pkgOpts, request.options.shiftStoreIds);
			if (stored == null)
				return null;

			var created = new Compiler(request.stdlib, null, null, stored);
			return created.storeLoaded ? created : null;
		} catch (error:haxe.Exception) {
			report("compilation unit cache ignored: " + Std.string(error));
			return null;
		}
	}

	/**
	 * Captures and stores `.hxcu` artifacts for `"stdlib"`, every compiled dependency package unit,
	 * and (when 2+ units are present) their composite multi-unit seed bundle so subsequent cold builds
	 * reuse all unchanged units without re-parsing or re-typing. Returns what the cache then holds of `active`, for the
	 * session's next build to tell that there is nothing to save, or null when saving failed.
	 */
	public static function saveUnits(request:CompilerRequest, active:Compiler, unitCacheDir:String,
			compilerVersion:String):Null<SavedUnits> {
		try {
			var cache = new CompilationUnitCache(unitCacheDir);
			var targetProfile = targetProfileKey(request);
			var pkgOpts = packageOptionsKey(request);
			var rules = scopedNullSafety(request);

			var unitArtifacts:Array<CompilationUnitArtifact> = [];
			var unitFilters:Array<ModuleState->Bool> = [];
			var pendingStores:Array<CompilationUnitArtifact> = [];
			var interfaceDigests:Map<String, UnitDigest> = [];
			var keepKeys:Map<String, Bool> = [];
			var saved:Array<{name:String, key:UnitDigest}> = [];

			// 1. Standard library unit.
			var stdFilter = CompilationUnitBuilder.stdlibFilter();
			var stdScan = CompilationUnitBuilder.scanStdlib(request.stdlib, active.state.modules, rules.length > 0);
			var stdOpts = unitOptionsKey(stdlibOptionsKey(request), rules, stdScan.moduleNames);
			var stdArtifact = CompilationUnitLoader.load(cache, STDLIB_UNIT_NAME, compilerVersion, targetProfile,
				stdOpts, stdScan.sourceDigest, []);
			if (stdArtifact == null) {
				stdArtifact = CompilationUnitBuilder.capture(active.state, {
					unitName: STDLIB_UNIT_NAME,
					compilerVersion: compilerVersion,
					targetProfileKey: targetProfile,
					optionsKey: stdOpts,
					dependencyInterfaces: [],
					sourceDigest: stdScan.sourceDigest,
					moduleFilter: stdFilter
				});
				pendingStores.push(stdArtifact);
			}
			unitArtifacts.push(stdArtifact);
			unitFilters.push(stdFilter);
			interfaceDigests.set(STDLIB_UNIT_NAME, stdArtifact.header.interfaceDigest);
			keepKeys.set(stdArtifact.header.cacheKey.toHex(), true);
			saved.push({name: STDLIB_UNIT_NAME, key: stdArtifact.header.cacheKey});

			// 2. Dependency package units in deterministic topological order.
			var baseOpts = stdlibOptionsKey(request);
			var packages = discoverDependencyPackages(request);
			var ffiScope = buildFfiScope(request, packages);
			var stdInterface = stdArtifact.header.interfaceDigest;
			for (pkg in packages) {
				if (!hasCompiledModules(active, pkg.moduleFilter))
					continue;
				var depInterfaces = buildDependencyInterfaces(stdInterface, pkg.dependencies, interfaceDigests);
				if (depInterfaces == null)
					continue;
				var resolvedDeps:Array<UnitDependencyInterface> = depInterfaces;
				var unitOpts = unitOptionsKey(baseOpts, rules, packageModulePaths(pkg), ffiScope.forUnit(pkg));
				var pkgArtifact = CompilationUnitLoader.load(cache, pkg.unitName, compilerVersion, targetProfile,
					unitOpts, pkg.sourceDigest, resolvedDeps);
				if (pkgArtifact == null) {
					pkgArtifact = CompilationUnitBuilder.capture(active.state, {
						unitName: pkg.unitName,
						compilerVersion: compilerVersion,
						targetProfileKey: targetProfile,
						optionsKey: unitOpts,
						dependencyInterfaces: resolvedDeps,
						sourceDigest: pkg.sourceDigest,
						moduleFilter: pkg.moduleFilter
					});
					pendingStores.push(pkgArtifact);
				}
				unitArtifacts.push(pkgArtifact);
				unitFilters.push(pkg.moduleFilter);
				interfaceDigests.set(pkg.unitName, pkgArtifact.header.interfaceDigest);
				keepKeys.set(pkgArtifact.header.cacheKey.toHex(), true);
				saved.push({name: pkg.unitName, key: pkgArtifact.header.cacheKey});
			}

			// 3. Composite multi-unit bundle seed for restoring all matched units together in one load.
			if (unitArtifacts.length >= 2) {
				var bundleDigest = CompilationUnitLoader.computeBundleSourceDigest(unitArtifacts);
				var bundleDeps:Array<UnitDependencyInterface> = [
					for (unit in unitArtifacts)
						{unitName: unit.header.unitName, interfaceDigest: unit.header.interfaceDigest}
				];
				var bundleKey = CompilationUnitCache.computeKey(CompilationUnitLoader.BUNDLE_UNIT_NAME,
					compilerVersion, targetProfile, pkgOpts, bundleDigest, bundleDeps);
				keepKeys.set(bundleKey.toHex(), true);
				saved.push({name: CompilationUnitLoader.BUNDLE_UNIT_NAME, key: bundleKey});
				if (!cache.exists(CompilationUnitLoader.BUNDLE_UNIT_NAME, bundleKey)) {
					pendingStores.push(CompilationUnitBuilder.capture(active.state, {
						unitName: CompilationUnitLoader.BUNDLE_UNIT_NAME,
						compilerVersion: compilerVersion,
						targetProfileKey: targetProfile,
						optionsKey: pkgOpts,
						dependencyInterfaces: bundleDeps,
						sourceDigest: bundleDigest,
						moduleFilter: CompilationUnitBuilder.combineFilters(unitFilters)
					}));
				}
			}

			// 4. Encode and write all newly-captured units (in parallel when 2+ units and HAXEON_UNIT_THREADS > 1).
			storeArtifactsParallel(cache, pendingStores);

			// 5. Enforce bounded disk cache size while protecting all keys used or saved in this build.
			cache.prune(DEFAULT_MAX_ENTRIES_PER_UNIT, DEFAULT_MAX_TOTAL_BYTES, keepKeys);
			return new SavedUnits(active, unitCacheDir, saved);
		} catch (_:haxe.Exception) {
			return null;
		}
	}

	/**
	 * Captures and stores a single compilation unit (`--compile-unit=<unitName>`, ADR 0005 Step 4)
	 * into `unitCacheDir` without emitting a backend binary. Also ensures `"stdlib"` is cached so
	 * subsequent dependent unit builds can seed from it.
	 */
	public static function saveSingleUnit(request:CompilerRequest, active:Compiler, unitCacheDir:String,
			compilerVersion:String, unitName:String):Null<CompilationUnitArtifact> {
		try {
			var cache = new CompilationUnitCache(unitCacheDir);
			var targetProfile = targetProfileKey(request);
			var pkgOpts = packageOptionsKey(request);
			var rules = scopedNullSafety(request);
			var pendingStores:Array<CompilationUnitArtifact> = [];
			var keepKeys:Map<String, Bool> = [];

			// 1. Ensure standard library unit is available in the cache.
			var stdFilter = CompilationUnitBuilder.stdlibFilter();
			var stdScan = CompilationUnitBuilder.scanStdlib(request.stdlib, active.state.modules, rules.length > 0);
			var stdOpts = unitOptionsKey(stdlibOptionsKey(request), rules, stdScan.moduleNames);
			var stdArtifact = CompilationUnitLoader.load(cache, STDLIB_UNIT_NAME, compilerVersion, targetProfile,
				stdOpts, stdScan.sourceDigest, []);
			if (stdArtifact == null) {
				stdArtifact = CompilationUnitBuilder.capture(active.state, {
					unitName: STDLIB_UNIT_NAME,
					compilerVersion: compilerVersion,
					targetProfileKey: targetProfile,
					optionsKey: stdOpts,
					dependencyInterfaces: [],
					sourceDigest: stdScan.sourceDigest,
					moduleFilter: stdFilter
				});
				pendingStores.push(stdArtifact);
			}
			var stdInterface = stdArtifact.header.interfaceDigest;
			keepKeys.set(stdArtifact.header.cacheKey.toHex(), true);

			if (unitName == STDLIB_UNIT_NAME) {
				storeArtifactsParallel(cache, pendingStores);
				cache.prune(DEFAULT_MAX_ENTRIES_PER_UNIT, DEFAULT_MAX_TOTAL_BYTES, keepKeys);
				writeUnitStamp(request.unitStamp, cache.artifactPath(stdArtifact.header.unitName,
					stdArtifact.header.cacheKey));
				return stdArtifact;
			}

			// 2. Resolve dependency package interfaces in topological order up to `unitName`.
			var baseOpts = stdlibOptionsKey(request);
			var packages = discoverDependencyPackages(request);
			var ffiScope = buildFfiScope(request, packages);
			var interfaceDigests:Map<String, UnitDigest> = [STDLIB_UNIT_NAME => stdInterface];
			var targetArtifact:Null<CompilationUnitArtifact> = null;
			for (pkg in packages) {
				var depInterfaces = buildDependencyInterfaces(stdInterface, pkg.dependencies, interfaceDigests);
				if (depInterfaces == null)
					continue;
				var resolvedDeps:Array<UnitDependencyInterface> = depInterfaces;
				var unitOpts = unitOptionsKey(baseOpts, rules, packageModulePaths(pkg), ffiScope.forUnit(pkg));
				var pkgArtifact = CompilationUnitLoader.load(cache, pkg.unitName, compilerVersion, targetProfile,
					unitOpts, pkg.sourceDigest, resolvedDeps);
				if (pkgArtifact == null && (pkg.unitName == unitName || hasCompiledModules(active, pkg.moduleFilter))) {
					pkgArtifact = CompilationUnitBuilder.capture(active.state, {
						unitName: pkg.unitName,
						compilerVersion: compilerVersion,
						targetProfileKey: targetProfile,
						optionsKey: unitOpts,
						dependencyInterfaces: resolvedDeps,
						sourceDigest: pkg.sourceDigest,
						moduleFilter: pkg.moduleFilter
					});
					pendingStores.push(pkgArtifact);
				}
				if (pkgArtifact != null) {
					interfaceDigests.set(pkg.unitName, pkgArtifact.header.interfaceDigest);
					keepKeys.set(pkgArtifact.header.cacheKey.toHex(), true);
					if (pkg.unitName == unitName)
						targetArtifact = pkgArtifact;
				}
			}

			// 3. Fallback when `unitName` was supplied via `--root=` rather than `--dependency-root=`.
			if (targetArtifact == null) {
				var prefixFilter = CompilationUnitBuilder.packagePrefixFilter(unitName);
				var matchesPrefix = hasCompiledModules(active, prefixFilter);
				// Never dump all unrelated non-stdlib modules into a named unit's `.hxcu` when dependency roots
				// were supplied but none matched `unitName`.
				if (!matchesPrefix && request.dependencyRoots.length > 0) {
					storeArtifactsParallel(cache, pendingStores);
					cache.prune(DEFAULT_MAX_ENTRIES_PER_UNIT, DEFAULT_MAX_TOTAL_BYTES, keepKeys);
					return null;
				}
				var filter = matchesPrefix ? prefixFilter
					: (mod:ModuleState) -> !mod.source.isStandardLibrarySource;
				var stdOnly:Array<UnitDependencyInterface> = [
					{unitName: STDLIB_UNIT_NAME, interfaceDigest: stdInterface}
				];
				var captured = CompilationUnitBuilder.capture(active.state, {
					unitName: unitName,
					compilerVersion: compilerVersion,
					targetProfileKey: targetProfile,
					optionsKey: unitOptionsKey(pkgOpts, rules,
						[for (name => mod in active.modules) if (filter(mod)) name]),
					dependencyInterfaces: stdOnly,
					moduleFilter: filter
				});
				pendingStores.push(captured);
				keepKeys.set(captured.header.cacheKey.toHex(), true);
				targetArtifact = captured;
			}

			storeArtifactsParallel(cache, pendingStores);
			cache.prune(DEFAULT_MAX_ENTRIES_PER_UNIT, DEFAULT_MAX_TOTAL_BYTES, keepKeys);
			writeUnitStamp(request.unitStamp, cache.artifactPath(targetArtifact.header.unitName,
				targetArtifact.header.cacheKey));
			return targetArtifact;
		} catch (_:haxe.Exception) {
			return null;
		}
	}

	/**
	 * Loads pre-resolved `.hxcu` artifacts from `--unit-input=` entries (either direct `.hxcu` files or
	 * `--unit-stamp` files containing the `.hxcu` path). Returns `null` if any entry is missing, stale,
	 * or mismatches `(compilerVersion, targetProfile, optionsKey)` so the caller falls back cleanly. An entry's options key holds
	 * the null-safety `rules` that may reach its modules (`unitOptionsKey`): those of its package as the request names it, or of
	 * the modules it holds for a unit the request names no package for.
	 */
	static function loadDirectUnitInputs(request:CompilerRequest, inputs:Array<String>, compilerVersion:String,
			targetProfile:String, baseOptionsKey:String,
			rules:Array<NullSafetyRule>):Null<Array<CompilationUnitArtifact>> {
		var packages = discoverDependencyPackages(request);
		var ffiScope = buildFfiScope(request, packages);
		var packageByName:Map<String, DependencyPackageUnit> = [];
		for (pkg in packages)
			packageByName.set(pkg.unitName, pkg);
		var loaded:Array<CompilationUnitArtifact> = [];
		for (entry in inputs) {
			var hxcuPath = resolveUnitInputPath(entry);
			if (hxcuPath == null)
				return null;
			var artifact = CompilationUnitCache.loadFile(hxcuPath);
			if (artifact == null)
				return null;
			var pkg = packageByName.get(artifact.header.unitName);
			var paths = pkg != null
				? packageModulePaths(pkg) : [for (module in artifact.unitInterface.modules) module.moduleName];
			var ffiKey = pkg != null ? ffiScope.forUnit(pkg) : ffiScope.globalKey;
			if (artifact.header.compilerVersion != compilerVersion
				|| artifact.header.targetProfileKey != targetProfile
				|| artifact.header.optionsKey != unitOptionsKey(baseOptionsKey, rules, paths, ffiKey))
				return null;
			if (CompilationUnitLoader.extractSegmentBytes(artifact) == null)
				return null;
			loaded.push(artifact);
		}
		return loaded;
	}

	static function resolveUnitInputPath(entry:String):Null<String> {
		var trimmed = StringTools.trim(entry);
		if (trimmed == "" || !FileSystem.exists(trimmed) || FileSystem.isDirectory(trimmed))
			return null;
		if (StringTools.endsWith(trimmed, CompilationUnitCache.FILE_EXTENSION))
			return trimmed;
		var content:Null<String> = try File.getContent(trimmed) catch (_:haxe.Exception) null;
		if (content == null)
			return null;
		for (line in content.split("\n")) {
			var candidate = StringTools.trim(line);
			if (candidate != "" && StringTools.endsWith(candidate, CompilationUnitCache.FILE_EXTENSION))
				return candidate;
		}
		return null;
	}

	static function writeUnitStamp(stampPath:Null<String>, artifactPath:String):Void {
		if (stampPath == null || stampPath == "")
			return;
		try {
			var dir = Path.directory(stampPath);
			if (dir != "" && !FileSystem.exists(dir))
				FileSystem.createDirectory(dir);
			File.saveContent(stampPath, artifactPath + "\n");
		} catch (_:haxe.Exception) {}
	}

	static function storeArtifactsParallel(cache:CompilationUnitCache,
			artifacts:Array<CompilationUnitArtifact>):Void {
		if (artifacts.length == 0)
			return;
		var threads = artifacts.length >= 2 ? Parallel.configuredThreads("HAXEON_UNIT_THREADS") : 1;
		if (artifacts.length >= 2 && threads > 1) {
			Parallel.forEachWith(artifacts.length, threads, () -> cache, (index, c) -> {
				c.store(artifacts[index]);
			}, 1);
		} else {
			for (artifact in artifacts)
				cache.store(artifact);
		}
	}

	/**
	 * Discovers all dependency package units from `request.packageRoots` and `request.dependencyRoots`,
	 * computes each unit's deterministic `sourceDigest` and inter-package dependencies (scanning
	 * independent package roots in parallel when 2+ units are present), and returns them in
	 * deterministic topological order (dependencies before dependents, alphabetical tie-breaking).
	 */
	public static function discoverDependencyPackages(request:CompilerRequest,
			?threads:Int):Array<DependencyPackageUnit> {
		if (request.dependencyRoots.length == 0)
			return [];
		var depRootSet:Map<String, Bool> = [];
		for (depRoot in request.dependencyRoots)
			depRootSet.set(normalizedPathKey(depRoot), true);

		var coveredDepRoots:Map<String, Bool> = [];
		var rawUnits:Map<String, {roots:Array<String>, packagePrefix:Null<String>}> = [];

		// 1. Scoped dependency packages from `--package-root=NAME=PATH` whose path is in `--dependency-root`.
		for (pkgRoot in request.packageRoots) {
			var key = normalizedPathKey(pkgRoot.path);
			if (!depRootSet.exists(key))
				continue;
			if (pkgRoot.packageName == STDLIB_UNIT_NAME
				|| pkgRoot.packageName == CompilationUnitLoader.BUNDLE_UNIT_NAME)
				continue;
			coveredDepRoots.set(key, true);
			var existing = rawUnits.get(pkgRoot.packageName);
			if (existing == null) {
				rawUnits.set(pkgRoot.packageName, {roots: [pkgRoot.path], packagePrefix: pkgRoot.packageName});
			} else if (existing.roots.indexOf(pkgRoot.path) < 0) {
				existing.roots.push(pkgRoot.path);
			}
		}

		// 2. Unscoped dependency roots (in `--dependency-root` but not listed in `--package-root`).
		for (depRoot in request.dependencyRoots) {
			var key = normalizedPathKey(depRoot);
			if (coveredDepRoots.exists(key))
				continue;
			coveredDepRoots.set(key, true);
			var initialScan = CompilationUnitBuilder.scanPackageUnit([depRoot], null, null);
			if (initialScan.moduleNames.length == 0)
				continue;
			var matchedPackage = matchSourcePackage(depRoot, request.options.sourcePackages);
			var inferredName = matchedPackage != null ? matchedPackage : inferUnscopedUnitName(depRoot,
				initialScan.moduleNames, rawUnits);
			var existing = rawUnits.get(inferredName);
			if (existing == null) {
				rawUnits.set(inferredName, {roots: [depRoot], packagePrefix: null});
			} else if (existing.roots.indexOf(depRoot) < 0) {
				existing.roots.push(depRoot);
			}
		}

		var unitNames = [for (name in rawUnits.keys()) name];
		if (unitNames.length == 0)
			return [];
		unitNames.sort(Reflect.compare);

		var tasks:Array<{name:String, roots:Array<String>, packagePrefix:Null<String>}> = [];
		for (name in unitNames) {
			var entry = rawUnits.get(name);
			if (entry != null)
				tasks.push({name: name, roots: entry.roots, packagePrefix: entry.packagePrefix});
		}

		var scans:Array<Null<PackageUnitScan>> = [for (_ in 0...tasks.length) null];
		var resolvedThreads = threads != null ? threads : (tasks.length >= 2
			? Parallel.configuredThreads("HAXEON_UNIT_THREADS") : 1);
		if (tasks.length >= 2 && resolvedThreads > 1) {
			Parallel.forEachWith(tasks.length, resolvedThreads, () -> {
				var candidates:Map<String, Bool> = [];
				for (name in unitNames)
					candidates.set(name, true);
				candidates;
			}, (index, candidates) -> {
				var task = tasks[index];
				scans[index] = CompilationUnitBuilder.scanPackageUnit(task.roots, task.packagePrefix, candidates);
			}, 1);
		} else {
			var candidates:Map<String, Bool> = [for (name in unitNames) name => true];
			for (index in 0...tasks.length) {
				var task = tasks[index];
				scans[index] = CompilationUnitBuilder.scanPackageUnit(task.roots, task.packagePrefix, candidates);
			}
		}

		var byName:Map<String, DependencyPackageUnit> = [];
		for (index in 0...tasks.length) {
			var task = tasks[index];
			var scan = scans[index];
			if (scan == null || scan.moduleNames.length == 0)
				continue;
			var name = task.name;
			var deps = [for (dep in scan.dependencies) if (dep != name) dep];
			var prefix = task.packagePrefix;
			// A scoped root's file that declares no package is no module of the prefix (`ModulePath.inPackageRoot`): the unit
			// holds the modules its roots hold, by the names they have, and what else its package's name prefixes.
			var filter = prefix != null ? CompilationUnitBuilder.combineFilters([
				CompilationUnitBuilder.packagePrefixFilter(prefix),
				CompilationUnitBuilder.moduleNamesFilter(scan.moduleNames)
			]) : CompilationUnitBuilder.moduleNamesFilter(scan.moduleNames);
			byName.set(name, {
				unitName: name,
				roots: task.roots,
				packagePrefix: prefix,
				sourceDigest: scan.sourceDigest,
				moduleNames: scan.moduleNames,
				dependencies: deps,
				moduleFilter: filter
			});
		}

		return topologicalSort(byName);
	}

	/** Kahn's topological sort with deterministic alphabetical tie-breaking; breaks cycles deterministically. */
	static function topologicalSort(byName:Map<String, DependencyPackageUnit>):Array<DependencyPackageUnit> {
		var names = [for (name in byName.keys()) name];
		names.sort(Reflect.compare);
		if (names.length <= 1) {
			var single:Array<DependencyPackageUnit> = [];
			for (name in names) {
				var unit = byName.get(name);
				if (unit != null)
					single.push(unit);
			}
			return single;
		}

		var inDegree:Map<String, Int> = [];
		var dependents:Map<String, Array<String>> = [];
		for (name in names) {
			inDegree.set(name, 0);
			dependents.set(name, []);
		}
		for (name in names) {
			var unit = byName.get(name);
			if (unit == null)
				continue;
			for (dep in unit.dependencies) {
				if (!byName.exists(dep))
					continue;
				var deg = inDegree.get(name) ?? 0;
				inDegree.set(name, deg + 1);
				var list = dependents.get(dep);
				if (list != null)
					list.push(name);
			}
		}

		var ready:Array<String> = [for (name in names) if ((inDegree.get(name) ?? 0) == 0) name];
		ready.sort(Reflect.compare);

		var orderedNames:Array<String> = [];
		var emitted:Map<String, Bool> = [];
		while (ready.length > 0) {
			var current = ready.shift();
			if (current == null || emitted.exists(current))
				continue;
			emitted.set(current, true);
			orderedNames.push(current);
			var children = dependents.get(current);
			if (children != null) {
				for (child in children) {
					var remaining = (inDegree.get(child) ?? 1) - 1;
					inDegree.set(child, remaining);
					if (remaining == 0 && !emitted.exists(child)) {
						ready.push(child);
						ready.sort(Reflect.compare);
					}
				}
			}
		}

		// Deterministic fallback for any remaining cyclic packages.
		if (orderedNames.length < names.length) {
			for (name in names)
				if (!emitted.exists(name)) {
					emitted.set(name, true);
					orderedNames.push(name);
				}
		}

		// Restrict each unit's recorded dependencies to those strictly preceding it in the topological order.
		var rank:Map<String, Int> = [];
		for (i in 0...orderedNames.length)
			rank.set(orderedNames[i], i);

		var result:Array<DependencyPackageUnit> = [];
		for (name in orderedNames) {
			var unit = byName.get(name);
			if (unit == null)
				continue;
			var myRank = rank.get(name) ?? 0;
			var acyclicDeps = [
				for (dep in unit.dependencies)
					if (rank.exists(dep) && (rank.get(dep) ?? myRank) < myRank) dep
			];
			acyclicDeps.sort(Reflect.compare);
			result.push({
				unitName: unit.unitName,
				roots: unit.roots,
				packagePrefix: unit.packagePrefix,
				sourceDigest: unit.sourceDigest,
				moduleNames: unit.moduleNames,
				dependencies: acyclicDeps,
				moduleFilter: unit.moduleFilter
			});
		}
		return result;
	}

	static function buildDependencyInterfaces(stdlibInterface:UnitDigest, dependencies:Array<String>,
			interfaceDigests:Map<String, UnitDigest>):Null<Array<UnitDependencyInterface>> {
		var result:Array<UnitDependencyInterface> = [
			{unitName: STDLIB_UNIT_NAME, interfaceDigest: stdlibInterface}
		];
		for (dep in dependencies) {
			var depDigest = interfaceDigests.get(dep);
			if (depDigest == null)
				return null;
			var resolvedDigest:UnitDigest = depDigest;
			result.push({unitName: dep, interfaceDigest: resolvedDigest});
		}
		return result;
	}

	static function hasCompiledModules(active:Compiler, filter:ModuleState->Bool):Bool {
		for (_ => mod in active.state.modules)
			if (filter(mod))
				return true;
		return false;
	}

	static function matchSourcePackage(depRoot:String,
			sourcePackages:Array<compiler.SourcePackages.SourcePackage>):Null<String> {
		var key = normalizedPathKey(depRoot);
		var bestName:Null<String> = null;
		var bestLen = -1;
		for (pkg in sourcePackages) {
			if (pkg.name == STDLIB_UNIT_NAME || pkg.name == CompilationUnitLoader.BUNDLE_UNIT_NAME)
				continue;
			var rootKey = normalizedPathKey(pkg.root);
			if (isInsideRoot(key, rootKey) && rootKey.length > bestLen) {
				bestLen = rootKey.length;
				bestName = pkg.name;
			}
		}
		return bestName;
	}

	static function isInsideRoot(pathKey:String, rootKey:String):Bool {
		if (rootKey == "" || pathKey == "")
			return false;
		if (pathKey == rootKey)
			return true;
		var prefix = StringTools.endsWith(rootKey, "/") ? rootKey : rootKey + "/";
		return StringTools.startsWith(pathKey, prefix);
	}

	static function inferUnscopedUnitName(depRoot:String, moduleNames:Array<String>,
			existing:Map<String, {roots:Array<String>, packagePrefix:Null<String>}>):String {
		var commonTop:Null<String> = null;
		var shared = true;
		for (modName in moduleNames) {
			var dot = modName.indexOf(".");
			if (dot <= 0) {
				shared = false;
				break;
			}
			var top = modName.substr(0, dot);
			if (commonTop == null)
				commonTop = top;
			else if (commonTop != top) {
				shared = false;
				break;
			}
		}
		if (shared && commonTop != null && commonTop != STDLIB_UNIT_NAME
			&& commonTop != CompilationUnitLoader.BUNDLE_UNIT_NAME && !existing.exists(commonTop))
			return commonTop;
		var trimmed = depRoot;
		while (trimmed.length > 1 && (StringTools.endsWith(trimmed, "/") || StringTools.endsWith(trimmed, "\\")))
			trimmed = trimmed.substr(0, trimmed.length - 1);
		var base = Path.withoutDirectory(trimmed);
		return "dep_" + (base == "" ? "root" : base);
	}

	static function normalizedPathKey(path:String):String {
		try {
			var full = FileSystem.fullPath(path);
			if (full != null)
				return Paths.key(full);
		} catch (_:haxe.Exception) {}
		return Paths.key(Path.normalize(path));
	}

	static function targetProfileKey(request:CompilerRequest):String {
		var mcKey = "";
		var mc = request.memoryContract;
		if (mc != null) {
			if (FileSystem.exists(mc) && !FileSystem.isDirectory(mc))
				mcKey = ":mc=" + Path.withoutDirectory(mc) + ":" + UnitDigest.ofBytes(File.getBytes(mc)).toHex();
			else
				mcKey = ":mc=" + Path.withoutDirectory(mc);
		}
		return request.target + ":" + request.buildMode + (request.live ? ":live" : ":plain")
			+ (request.importMemory ? ":im" : "") + (request.sharedMemory == true ? ":sm" : "")
			+ ":mb=" + request.memoryBase + mcKey
			+ (request.wasmMemoryStats ? ":wms" : "") + (request.wasmGcAllocationCount ? ":wgac" : "")
			+ (request.wasmGcStress ? ":wgs" : "") + (request.wasmRuntimeNeutral ? ":wrn" : "");
	}

	static function stdlibOptionsKey(request:CompilerRequest):String {
		var sortedDefines = request.defines.copy();
		sortedDefines.sort(Reflect.compare);
		return request.options.baseKey() + "\n" + sortedDefines.join("\n");
	}

	static function packageOptionsKey(request:CompilerRequest):String {
		var base = stdlibOptionsKey(request);
		if (request.ffiInterfaces.length == 0 && request.ffiProjections.length == 0)
			return base;
		return base + "\nffi:" + computeFfiDigest(request).toHex();
	}

	/** The null-safety rules of `request` that name a path, which `CompileOptions.baseKey` leaves out (`unitOptionsKey`). */
	static function scopedNullSafety(request:CompilerRequest):Array<NullSafetyRule>
		return [for (rule in request.options.nullSafety) if (rule.path != "") rule];

	/**
	 * The options key of a unit whose modules are at `modulePaths`: `baseKey` (`stdlibOptionsKey`, `packageOptionsKey`) and the
	 * `rules` that may reach those modules (`NullSafetyRule.mayReachModule`), in order. A unit holds its modules as typed, with what
	 * null safety found in them, which the rules that reach them decide; `baseKey` leaves out the rules that name a path, which
	 * most units are out of reach of, so a package's rules keep no other unit from being reused. A unit compile and a whole
	 * program's compile give a unit the same key when the same rules reach it, though the program's compile has every package's.
	 */
	static function unitOptionsKey(baseKey:String, rules:Array<NullSafetyRule>, modulePaths:Array<String>,
			?ffiDigest:String):String {
		var reaching:Array<String> = [];
		for (rule in rules)
			for (path in modulePaths)
				if (rule.mayReachModule(path)) {
					reaching.push(rule.argument());
					break;
				}
		var result = ffiDigest == null || ffiDigest == "" ? baseKey : baseKey + "\nffi:" + ffiDigest;
		return reaching.length == 0 ? result : result + "\nnull-safety:" + reaching.join(" ");
	}

	/** The paths of `pkg`'s modules, and its package (which every module of a package unit is in), for `unitOptionsKey`. */
	static function packageModulePaths(pkg:DependencyPackageUnit):Array<String> {
		var prefix = pkg.packagePrefix;
		return prefix == null ? pkg.moduleNames : pkg.moduleNames.concat([prefix]);
	}

	/**
	 * Partitions `request.ffiInterfaces` and `request.ffiProjections` by owning package so each unit's cache key
	 * hashes only the FFI files belonging to itself or its transitive dependencies (plus any unowned/external FFI
	 * files not inside any known package root or `<build>/ffi/<pkg>/` directory).
	 */
	static function buildFfiScope(request:CompilerRequest, packages:Array<DependencyPackageUnit>):{
		globalKey:String,
		forUnit:DependencyPackageUnit->String
	} {
		if (request.ffiInterfaces.length == 0 && request.ffiProjections.length == 0)
			return {globalKey: "", forUnit: _ -> ""};

		var allOwners:Map<String, Bool> = [];
		var packageByName:Map<String, DependencyPackageUnit> = [];
		var ownerRoots:Array<{owner:String, rootKey:String}> = [];
		for (pkg in packages) {
			allOwners.set(pkg.unitName, true);
			packageByName.set(pkg.unitName, pkg);
			for (root in pkg.roots)
				ownerRoots.push({owner: pkg.unitName, rootKey: normalizedPathKey(root)});
		}
		for (srcPkg in request.options.sourcePackages) {
			allOwners.set(srcPkg.name, true);
			ownerRoots.push({owner: srcPkg.name, rootKey: normalizedPathKey(srcPkg.root)});
		}
		ownerRoots.sort((a, b) -> b.rootKey.length - a.rootKey.length);

		function ownerOf(path:String):Null<String> {
			var norm = normalizedPathKey(path);
			for (entry in ownerRoots)
				if (isInsideRoot(norm, entry.rootKey))
					return entry.owner;
			var parent = Path.directory(norm);
			var owner = Path.withoutDirectory(parent);
			var grandParent = Path.withoutDirectory(Path.directory(parent));
			if (grandParent == "ffi" && allOwners.exists(owner))
				return owner;
			return null;
		}

		var ifaceEntries = [for (p in request.ffiInterfaces) {path: p, owner: ownerOf(p)}];
		var projEntries = [for (p in request.ffiProjections) {path: p, owner: ownerOf(p)}];
		var globalKey = computeFfiDigestPaths(request.ffiInterfaces, request.ffiProjections).toHex();
		var unitKeys:Map<String, String> = [];

		function reach(pkgName:String, seen:Map<String, Bool>):Void {
			if (seen.exists(pkgName))
				return;
			seen.set(pkgName, true);
			var dep = packageByName.get(pkgName);
			if (dep != null)
				for (child in dep.dependencies)
					reach(child, seen);
		}

		return {globalKey: globalKey,
			forUnit: (pkg: DependencyPackageUnit) -> {
				var cached = unitKeys.get(pkg.unitName);
				if (cached != null)
					return cached;
				var closure:Map<String, Bool> = [];
				reach(pkg.unitName, closure);
				var ifaces:Array<String> = [];
				for (entry in ifaceEntries)
					if (entry.owner == null || closure.exists(entry.owner))
						ifaces.push(entry.path);
				var projs:Array<String> = [];
				for (entry in projEntries)
					if (entry.owner == null || closure.exists(entry.owner))
						projs.push(entry.path);
				var key = ifaces.length == 0 && projs.length == 0 ? ""
					: computeFfiDigestPaths(ifaces, projs).toHex();
				unitKeys.set(pkg.unitName, key);
				return key;
			}
		};
	}

	static function computeFfiDigestPaths(rawInterfaces:Array<String>, rawProjections:Array<String>):UnitDigest {
		var digest = new WideDigest();
		digest.string(FFI_DIGEST_DOMAIN);
		var interfaces = rawInterfaces.copy();
		interfaces.sort(Reflect.compare);
		digest.int(interfaces.length);
		for (path in interfaces) {
			digest.string(Path.withoutDirectory(path));
			if (FileSystem.exists(path) && !FileSystem.isDirectory(path))
				digest.bytes(File.getBytes(path));
		}
		var projections = rawProjections.copy();
		projections.sort(Reflect.compare);
		digest.int(projections.length);
		for (path in projections) {
			digest.string(Path.withoutDirectory(path));
			if (FileSystem.exists(path) && !FileSystem.isDirectory(path))
				digest.bytes(File.getBytes(path));
		}
		digest.finish();
		return UnitDigest.ofWideDigest(digest);
	}

	static function computeFfiDigest(request:CompilerRequest):UnitDigest
		return computeFfiDigestPaths(request.ffiInterfaces, request.ffiProjections);
}

/**
 * What a session last saved its compilation units from (`CompilationUnitSession.saveUnits`). A save reads and digests every
 * library source to find the units' keys, which an edit of the project's own code leaves as they were.
 */
class SavedUnits {
	final directory:String;
	final units:Array<{name:String, key:UnitDigest}>;

	/**
	 * The library modules the units were made from: how many, and the newest `ModuleState.revision` among them. A revision is
	 * never given twice, so a module that joins or changes brings a newer one, and one that leaves lowers the count.
	 */
	final modules:{count:Int, newest:Int};

	public function new(active:Compiler, directory:String, units:Array<{name:String, key:UnitDigest}>) {
		this.directory = directory;
		this.units = units;
		modules = packageModules(active);
	}

	/** Whether `directory` still holds the units of `active`, whose library modules are those they were saved from. */
	public function hold(active:Compiler, directory:String):Bool {
		var current = packageModules(active);
		if (directory != this.directory || current.count != modules.count || current.newest != modules.newest)
			return false;
		// Another process may have pruned or removed them.
		var cache = new CompilationUnitCache(directory);
		for (unit in units)
			if (!cache.exists(unit.name, unit.key))
				return false;
		return true;
	}

	static function packageModules(active:Compiler):{count:Int, newest:Int} {
		var count = 0, newest = 0;
		for (_ => module in active.state.modules)
			if (module.packageCode) {
				count++;
				if (module.revision > newest)
					newest = module.revision;
			}
		return {count: count, newest: newest};
	}
}
