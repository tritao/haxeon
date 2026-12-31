package compiler.driver;

import compiler.core.DiskFiles;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.compilation.SessionState;
import compiler.core.Parallel;
import compiler.core.Paths;
import compiler.core.WideDigest;
import compiler.modules.CompilationUnitArtifact;
import compiler.modules.CompilationUnitArtifact.CompilationUnitHeader;
import compiler.modules.CompilationUnitArtifact.UnitDependencyInterface;
import compiler.modules.CompilationUnitArtifact.UnitDigest;
import compiler.modules.CompilationUnitBuilder;
import compiler.modules.CompilationUnitBuilder.CompilationUnitSpec;
import compiler.modules.CompilationUnitBuilder.PackageUnitScan;
import compiler.modules.CompilationUnitCache;
import compiler.modules.CompilationUnitLoader;
import compiler.modules.ModuleState;
import compiler.modules.UnitSelector;
import std.memory.Collector;

/** One dependency package unit discovered from a `CompilerRequest`'s `--package-root` and `--dependency-root` flags. */
typedef DependencyPackageUnit = {
	final unitName:String;
	final roots:Array<String>;
	final packagePrefix:Null<String>;
	final sourceDigest:UnitDigest;
	final moduleNames:Array<String>;
	final dependencies:Array<String>;
	final moduleFilter:(ModuleState) -> Bool;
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
	 * Returns `null` on miss, header/key mismatch, or unreadable/corrupted cache files, and otherwise the compiler with the
	 * headers of the units it started from, for the save after its build (`UnitSaver.cached`).
	 */
	public static function seedCompiler(request:CompilerRequest, unitCacheDir:String, compilerVersion:String,
			report:(String) -> Void):Null<{
				compiler:Compiler,
				units:Array<CompilationUnitHeader>
			}> {
		try {
			var cache = new CompilationUnitCache(unitCacheDir);
			// Every package seed depends on a matching standard library artifact.
			if (!cache.hasUnitDirectory(STDLIB_UNIT_NAME))
				return null;
			var targetProfile = targetProfileKey(request);
			var baseOpts = stdlibOptionsKey(request);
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
				var directUnits = loadDirectUnitInputs(request, unitInputs, stdInterface, compilerVersion,
					targetProfile,
					baseOpts, rules);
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

			var stored = CompilationUnitLoader.seed(matched, request.options.shiftStoreIds);
			if (stored == null)
				return null;

			var created = new Compiler(request.stdlib, null, null, stored);
			return created.storeLoaded ? {compiler: created, units: [for (unit in matched) unit.header]} : null;
		} catch (error:Exception) {
			report("compilation unit cache ignored: " + '$error');
			return null;
		}
	}

	/**
	 * Captures and stores `.hxcu` artifacts for `"stdlib"` and every compiled dependency package unit, one after the other, so
	 * subsequent cold builds reuse all unchanged units without re-typing them. Returns what the cache then holds of `active`, for the
	 * session's next build to tell that there is nothing to save, or null when saving failed. The units of one build stay within
	 * `maxTotalBytes`: once one does not fit, neither it nor those after it are saved, which later builds then type as ever.
	 */
	public static function saveUnits(request:CompilerRequest, active:SessionState, unitCacheDir:String,
			compilerVersion:String, seeded:Array<CompilationUnitHeader>, ?report:(String) -> Void,
			maxTotalBytes:Int = DEFAULT_MAX_TOTAL_BYTES):Null<SavedUnits> {
		try {
			var cache = new CompilationUnitCache(unitCacheDir),
				saver = new UnitSaver(cache, active, seeded, maxTotalBytes);
			var targetProfile = targetProfileKey(request);
			var rules = scopedNullSafety(request);

			var interfaceDigests:Map<String, UnitDigest> = [];
			var keepKeys:Map<String, Bool> = [];
			var saved:Array<{name:String, key:UnitDigest}> = [];

			var packages = discoverDependencyPackages(request);

			// 1. Standard library unit.
			var stdFilter = CompilationUnitBuilder.stdlibFilter();
			var stdScan = CompilationUnitBuilder.scanStdlib(request.stdlib, active.modules, rules.length > 0);
			var stdOpts = unitOptionsKey(stdlibOptionsKey(request), rules, stdScan.moduleNames);
			var stdUnit = saver.ensure({
				unitName: STDLIB_UNIT_NAME,
				compilerVersion: compilerVersion,
				targetProfileKey: targetProfile,
				optionsKey: stdOpts,
				dependencyInterfaces: [],
				sourceDigest: stdScan.sourceDigest,
				moduleFilter: stdFilter,
				dependsOn: _ -> false,
				compares: comparedModules(null, packages)
			});
			interfaceDigests.set(STDLIB_UNIT_NAME, stdUnit.interfaceDigest);
			keepKeys.set(stdUnit.cacheKey.toHex(), true);
			if (!saver.full)
				saved.push({name: STDLIB_UNIT_NAME, key: stdUnit.cacheKey});

			// 2. Dependency package units in deterministic topological order.
			var baseOpts = stdlibOptionsKey(request);
			var ffiScope = buildFfiScope(request, packages);
			var stdInterface = stdUnit.interfaceDigest;
			for (pkg in packages) {
				if (saver.full)
					break;
				if (!hasCompiledModules(active, pkg.moduleFilter))
					continue;
				var depInterfaces = buildDependencyInterfaces(stdInterface, pkg.dependencies, interfaceDigests);
				if (depInterfaces == null)
					continue;
				var resolvedDeps:Array<UnitDependencyInterface> = depInterfaces;
				var unitOpts = unitOptionsKey(baseOpts, rules, packageModulePaths(pkg), ffiScope.forUnit(pkg));
				var related = dependencyModules(pkg, packages);
				var unit = saver.ensure({
					unitName: pkg.unitName,
					compilerVersion: compilerVersion,
					targetProfileKey: targetProfile,
					optionsKey: unitOpts,
					dependencyInterfaces: resolvedDeps,
					sourceDigest: pkg.sourceDigest,
					moduleFilter: pkg.moduleFilter,
					dependsOn: related,
					compares: comparedModules(pkg, packages)
				});
				interfaceDigests.set(pkg.unitName, unit.interfaceDigest);
				keepKeys.set(unit.cacheKey.toHex(), true);
				if (!saver.full)
					saved.push({name: pkg.unitName, key: unit.cacheKey});
			}

			// 3. Enforce bounded disk cache size while protecting all keys used or saved in this build.
			cache.prune(DEFAULT_MAX_ENTRIES_PER_UNIT, maxTotalBytes, keepKeys);
			return new SavedUnits(active, unitCacheDir, saved);
		} catch (error:Exception) {
			unsaved(report, error);
			return null;
		}
	}

	/** A failed save costs later builds the reuse and this one nothing, so it is reported and does not fail the build. */
	static function unsaved(report:Null<(String) -> Void>, error:Exception):Void
		if (report != null)
			report("compilation units not saved: " + '$error');

	/**
	 * Answers a `--compile-unit` request from the cache, writing its stamp, when it holds the unit and an earlier compile of its
	 * package found nothing to report under the same warning settings (`markChecked`): the unit's key covers all else such a
	 * compile reads. A build in a new directory asks for every library's unit, and compiling each again to find it saved cost more
	 * than the program. Only the headers of the units before it are read.
	 */
	public static function answerUnit(request:CompilerRequest, unitCacheDir:String, compilerVersion:String,
			unitName:String):Bool {
		if (request.options.checkReuse || unitName == STDLIB_UNIT_NAME)
			return false;
		try {
			var cache = new CompilationUnitCache(unitCacheDir),
				targetProfile = targetProfileKey(request),
				baseOpts = stdlibOptionsKey(request),
				rules = scopedNullSafety(request),
				stdScan = CompilationUnitBuilder.scanStdlib(request.stdlib, null, rules.length > 0),
				library = cache.header(STDLIB_UNIT_NAME,
					CompilationUnitCache.computeKey(STDLIB_UNIT_NAME, compilerVersion, targetProfile,
					unitOptionsKey(baseOpts, rules, stdScan.moduleNames), stdScan.sourceDigest, []));
			if (library == null)
				return false;
			var packages = discoverDependencyPackages(request),
				ffiScope = buildFfiScope(request, packages),
				interfaceDigests:Map<String, UnitDigest> = [STDLIB_UNIT_NAME => library.interfaceDigest];
			for (pkg in packages) {
				var dependencies = buildDependencyInterfaces(library.interfaceDigest, pkg.dependencies,
					interfaceDigests);
				if (dependencies == null)
					continue;
				var key = CompilationUnitCache.computeKey(pkg.unitName, compilerVersion, targetProfile,
					unitOptionsKey(baseOpts, rules, packageModulePaths(pkg), ffiScope.forUnit(pkg)), pkg.sourceDigest,
					dependencies);
				if (pkg.unitName == unitName) {
					if (!cache.isChecked(unitName, key, checkSettings(request)))
						return false;
					writeUnitStamp(request.unitStamp, cache.heldPath(unitName, key));
					return true;
				}
				var header = cache.header(pkg.unitName, key);
				if (header != null)
					interfaceDigests.set(pkg.unitName, header.interfaceDigest);
			}
		} catch (_:Exception) {}
		return false;
	}

	/** Records that the compile that saved `header` reported nothing (`answerUnit`). */
	public static function markChecked(request:CompilerRequest, unitCacheDir:String, header:CompilationUnitHeader):Void
		new CompilationUnitCache(unitCacheDir).markChecked(header.unitName, header.cacheKey, checkSettings(request));

	/**
	 * What of a request says which warnings a compile reports, none of which is in a unit's key: the warning rules, and the
	 * files a package that lists its sources has typed (`--check-root=`).
	 */
	static function checkSettings(request:CompilerRequest):String
		return [for (rule in request.options.warnings) rule.argument()].concat(request.checkRoots).join("\n");

	/**
	 * Captures and stores a single compilation unit (`--compile-unit=<unitName>`, ADR 0005 Step 4)
	 * into `unitCacheDir` without emitting a backend binary. Also ensures `"stdlib"` is cached so
	 * subsequent dependent unit builds can seed from it.
	 */
	public static function saveSingleUnit(request:CompilerRequest, active:SessionState, unitCacheDir:String,
			compilerVersion:String, unitName:String,
			seeded:Array<CompilationUnitHeader>, ?report:(String) -> Void):Null<CompilationUnitHeader> {
		try {
			var cache = new CompilationUnitCache(unitCacheDir),
				saver = new UnitSaver(cache, active, seeded, DEFAULT_MAX_TOTAL_BYTES);
			var targetProfile = targetProfileKey(request);
			var pkgOpts = packageOptionsKey(request);
			var rules = scopedNullSafety(request);
			var keepKeys:Map<String, Bool> = [];

			var packages = discoverDependencyPackages(request);

			// 1. Ensure standard library unit is available in the cache.
			var stdFilter = CompilationUnitBuilder.stdlibFilter();
			var stdScan = CompilationUnitBuilder.scanStdlib(request.stdlib, active.modules, rules.length > 0);
			var stdOpts = unitOptionsKey(stdlibOptionsKey(request), rules, stdScan.moduleNames);
			var stdUnit = saver.ensure({
				unitName: STDLIB_UNIT_NAME,
				compilerVersion: compilerVersion,
				targetProfileKey: targetProfile,
				optionsKey: stdOpts,
				dependencyInterfaces: [],
				sourceDigest: stdScan.sourceDigest,
				moduleFilter: stdFilter,
				dependsOn: _ -> false,
				compares: comparedModules(null, packages)
			});
			var stdInterface = stdUnit.interfaceDigest;
			keepKeys.set(stdUnit.cacheKey.toHex(), true);

			if (unitName == STDLIB_UNIT_NAME) {
				cache.prune(DEFAULT_MAX_ENTRIES_PER_UNIT, DEFAULT_MAX_TOTAL_BYTES, keepKeys);
				writeUnitStamp(request.unitStamp, cache.heldPath(stdUnit.unitName, stdUnit.cacheKey));
				return stdUnit;
			}

			// 2. Resolve dependency package interfaces in topological order up to `unitName`.
			var baseOpts = stdlibOptionsKey(request);
			var ffiScope = buildFfiScope(request, packages);
			var interfaceDigests:Map<String, UnitDigest> = [STDLIB_UNIT_NAME => stdInterface];
			var target:Null<CompilationUnitHeader> = null;
			for (pkg in packages) {
				var depInterfaces = buildDependencyInterfaces(stdInterface, pkg.dependencies, interfaceDigests);
				if (depInterfaces == null)
					continue;
				var resolvedDeps:Array<UnitDependencyInterface> = depInterfaces;
				var unitOpts = unitOptionsKey(baseOpts, rules, packageModulePaths(pkg), ffiScope.forUnit(pkg));
				var related = dependencyModules(pkg, packages);
				var spec:CompilationUnitSpec = {
					unitName: pkg.unitName,
					compilerVersion: compilerVersion,
					targetProfileKey: targetProfile,
					optionsKey: unitOpts,
					dependencyInterfaces: resolvedDeps,
					sourceDigest: pkg.sourceDigest,
					moduleFilter: pkg.moduleFilter,
					dependsOn: related,
					compares: comparedModules(pkg, packages)
				};
				var unit = pkg.unitName == unitName || hasCompiledModules(active, pkg.moduleFilter)
					? saver.ensure(spec) : saver.cached(spec);
				if (unit != null) {
					interfaceDigests.set(pkg.unitName, unit.interfaceDigest);
					keepKeys.set(unit.cacheKey.toHex(), true);
					if (pkg.unitName == unitName)
						target = unit;
				}
			}

			// 3. Fallback when `unitName` was supplied via `--root=` rather than `--dependency-root=`.
			if (target == null) {
				var prefixFilter = CompilationUnitBuilder.packagePrefixFilter(unitName);
				var matchesPrefix = hasCompiledModules(active, prefixFilter);
				// Never dump all unrelated non-stdlib modules into a named unit's `.hxcu` when dependency roots
				// were supplied but none matched `unitName`.
				if (!matchesPrefix && request.dependencyRoots.length > 0) {
					cache.prune(DEFAULT_MAX_ENTRIES_PER_UNIT, DEFAULT_MAX_TOTAL_BYTES, keepKeys);
					writeUnitStamp(request.unitStamp, null);
					return null;
				}
				var filter = matchesPrefix ? prefixFilter
					: (mod:ModuleState) -> !mod.source.isStandardLibrarySource;
				var stdOnly:Array<UnitDependencyInterface> = [
					{unitName: STDLIB_UNIT_NAME, interfaceDigest: stdInterface}
				];
				target = saver.capture({
					unitName: unitName,
					compilerVersion: compilerVersion,
					targetProfileKey: targetProfile,
					optionsKey: unitOptionsKey(pkgOpts, rules,
						[for (name => mod in active.modules) if (filter(mod)) name]),
					dependencyInterfaces: stdOnly,
					moduleFilter: filter
				});
				keepKeys.set(target.cacheKey.toHex(), true);
			}

			cache.prune(DEFAULT_MAX_ENTRIES_PER_UNIT, DEFAULT_MAX_TOTAL_BYTES, keepKeys);
			writeUnitStamp(request.unitStamp, cache.heldPath(target.unitName, target.cacheKey));
			return target;
		} catch (error:Exception) {
			unsaved(report, error);
			writeUnitStamp(request.unitStamp, null);
			return null;
		}
	}

	/**
	 * Loads pre-resolved `.hxcu` artifacts from `--unit-input=` entries (either direct `.hxcu` files or
	 * `--unit-stamp` files containing the `.hxcu` path). Returns `null` if any entry is missing, stale,
	 * or mismatches `(compilerVersion, targetProfile, optionsKey)` so the caller falls back cleanly. An entry's options key holds
	 * the null-safety `rules` that may reach its modules (`unitOptionsKey`): those of its package as the request names it, or of
	 * the modules it holds for a unit the request names no package for. Units compiled at different times may not fit together, as
	 * when a dependency's was made again since: each must be made over the interfaces of the others here.
	 */
	static function loadDirectUnitInputs(request:CompilerRequest, inputs:Array<String>, stdInterface:UnitDigest,
			compilerVersion:String, targetProfile:String, baseOptionsKey:String,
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
		var interfaces:Map<String, UnitDigest> = [STDLIB_UNIT_NAME => stdInterface];
		for (artifact in loaded)
			interfaces.set(artifact.header.unitName, artifact.header.interfaceDigest);
		for (artifact in loaded)
			for (dependency in artifact.header.dependencyInterfaces) {
				var held = interfaces.get(dependency.unitName);
				if (held == null || !held.equals(dependency.interfaceDigest))
					return null;
			}
		return loaded;
	}

	static function resolveUnitInputPath(entry:String):Null<String> {
		var trimmed = entry.trim();
		if (trimmed == "" || !DiskFiles.exists(trimmed) || DiskFiles.isDirectory(trimmed))
			return null;
		if (trimmed.endsWith(CompilationUnitCache.FILE_EXTENSION))
			return trimmed;
		var content:Null<String> = try DiskFiles.readText(trimmed) catch (_:Exception) null;
		if (content == null)
			return null;
		for (line in content.split("\n")) {
			var candidate = line.trim();
			if (candidate != "" && candidate.endsWith(CompilationUnitCache.FILE_EXTENSION))
				return candidate;
		}
		return null;
	}

	/**
	 * Writes the output of a `--compile-unit` build: where its unit is, or an empty line when the cache holds none, which a
	 * `--unit-input` passes over (`resolveUnitInputPath`) and the program is then typed from source.
	 */
	static function writeUnitStamp(stampPath:Null<String>, artifactPath:Null<String>):Void {
		if (stampPath == null || stampPath == "")
			return;
		try {
			var dir = Paths.directory(stampPath);
			if (dir != "" && !DiskFiles.exists(dir))
				DiskFiles.createDirectory(dir);
			DiskFiles.writeText(stampPath, (artifactPath ?? "") + "\n");
		} catch (_:Exception) {}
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
			if (pkgRoot.packageName == STDLIB_UNIT_NAME)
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
		std.Comparison.sort(unitNames);

		var tasks:Array<{name:String, roots:Array<String>, packagePrefix:Null<String>}> = [];
		for (name in unitNames) {
			var entry = rawUnits.get(name);
			if (entry != null)
				tasks.push({name: name, roots: entry.roots, packagePrefix: entry.packagePrefix});
		}

		var scans:Array<Null<PackageUnitScan>> = [for (_ in 0...tasks.length) null];
		var resolvedThreads = threads != null ? threads : (tasks.length >= 2
			? Parallel.defaultThreads() : 1);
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
		std.Comparison.sort(names);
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
		std.Comparison.sort(ready);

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
						std.Comparison.sort(ready);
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
			std.Comparison.sort(acyclicDeps);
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

	/** Whether a module is one of the standard library or of a package `pkg` depends on, itself or through another. */
	static function dependencyModules(pkg:DependencyPackageUnit,
			all:Array<DependencyPackageUnit>):(ModuleState) -> Bool {
		var byName:Map<String, DependencyPackageUnit> = [for (other in all) other.unitName => other];
		var reached:Map<String, Bool> = [pkg.unitName => true], queue = pkg.dependencies.copy();
		var filters = [CompilationUnitBuilder.stdlibFilter()];
		while (queue.length > 0) {
			var name = queue.pop();
			if (name == null || reached.exists(name))
				continue;
			reached.set(name, true);
			var dependency = byName.get(name);
			if (dependency == null)
				continue;
			filters.push(dependency.moduleFilter);
			for (next in dependency.dependencies)
				queue.push(next);
		}
		return CompilationUnitBuilder.combineFilters(filters);
	}

	/**
	 * Of which modules outside it the unit of `pkg` (null for the standard library's) keeps the prints (`UnitSelection.compared`).
	 * A module's prints are in its own unit; another needs them only when that one is not loaded, as after an edit that left its
	 * interface as it was. One unit that is loaded then is enough, so a package's are kept by those that depend on it and on
	 * nothing else that does, and the project's own modules' by the units nothing depends on. No unit loads without the
	 * standard library's.
	 */
	static function comparedModules(pkg:Null<DependencyPackageUnit>,
			packages:Array<DependencyPackageUnit>):(ModuleState) -> Bool {
		var byName:Map<String, DependencyPackageUnit> = [for (other in packages) other.unitName => other];
		var filters:Array<(ModuleState) -> Bool> = [], through:Map<String, Bool> = [];
		function follow(name:String):Void {
			var dependency = byName.get(name);
			if (dependency != null)
				for (next in dependency.dependencies)
					if (!through.exists(next)) {
						through.set(next, true);
						follow(next);
					}
		}
		if (pkg != null) {
			for (name in pkg.dependencies)
				follow(name);
			for (name in pkg.dependencies) {
				var dependency = byName.get(name);
				if (dependency != null && !through.exists(name))
					filters.push(dependency.moduleFilter);
			}
		}
		var last = pkg == null ? packages.length == 0
			: !packages.any(other -> other.dependencies.indexOf(pkg.unitName) >= 0);
		if (last) {
			var packaged = CompilationUnitBuilder.combineFilters([CompilationUnitBuilder.stdlibFilter()]
				.concat([for (other in packages) other.moduleFilter]));
			filters.push(module -> !packaged(module));
		}
		return CompilationUnitBuilder.combineFilters(filters);
	}

	static function hasCompiledModules(active:SessionState, filter:(ModuleState) -> Bool):Bool {
		for (_ => mod in active.modules)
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
			if (pkg.name == STDLIB_UNIT_NAME)
				continue;
			var rootKey = normalizedPathKey(pkg.root);
			if (isInsideRoot(key, rootKey) && rootKey.byteLength() > bestLen) {
				bestLen = rootKey.byteLength();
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
		var prefix = rootKey.endsWith("/") ? rootKey : rootKey + "/";
		return pathKey.startsWith(prefix);
	}

	static function inferUnscopedUnitName(depRoot:String, moduleNames:Array<String>,
			existing:Map<String, {roots:Array<String>, packagePrefix:Null<String>}>):String {
		var commonTop:Null<String> = null;
		var shared = true;
		for (modName in moduleNames) {
			var parts = modName.splitOnce(".");
			if (parts == null || parts.before.isEmpty()) {
				shared = false;
				break;
			}
			var top = parts.before;
			if (commonTop == null)
				commonTop = top;
			else if (commonTop != top) {
				shared = false;
				break;
			}
		}
		if (shared && commonTop != null && commonTop != STDLIB_UNIT_NAME && !existing.exists(commonTop))
			return commonTop;
		var trimmed = depRoot;
		while (trimmed.byteLength() > 1 && (trimmed.endsWith("/") || trimmed.endsWith("\\")))
			trimmed = trimmed.removeSuffix(trimmed.endsWith("/") ? "/" : "\\");
		var base = Paths.withoutDirectory(trimmed);
		return "dep_" + (base == "" ? "root" : base);
	}

	static function normalizedPathKey(path:String):String {
		try {
			var full = DiskFiles.fullPath(path);
			if (full != null)
				return Paths.key(full);
		} catch (_:Exception) {}
		return Paths.key(Paths.normalize(path));
	}

	static function targetProfileKey(request:CompilerRequest):String {
		var mcKey = "";
		var mc = request.memoryContract;
		if (mc != null) {
			if (DiskFiles.exists(mc) && !DiskFiles.isDirectory(mc))
				mcKey = ":mc=" + Paths.withoutDirectory(mc) + ":" + UnitDigest.ofBytes(DiskFiles.readBytes(mc)).toHex();
			else
				mcKey = ":mc=" + Paths.withoutDirectory(mc);
		}
		return request.target + ":" + request.buildMode + (request.live ? ":live" : ":plain")
			+ (request.importMemory ? ":im" : "") + (request.sharedMemory == true ? ":sm" : "")
			+ ":mb=" + request.memoryBase + mcKey
			+ (request.wasmMemoryStats ? ":wms" : "") + (request.wasmGcAllocationCount ? ":wgac" : "")
			+ (request.wasmGcStress ? ":wgs" : "") + (request.wasmRuntimeNeutral ? ":wrn" : "");
	}

	static function stdlibOptionsKey(request:CompilerRequest):String {
		var sortedDefines = request.defines.copy();
		std.Comparison.sort(sortedDefines);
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
	 * files, which `request.ffiOwners` does not name and no known package root or `<build>/ffi/<pkg>/` directory holds).
	 */
	static function buildFfiScope(request:CompilerRequest, packages:Array<DependencyPackageUnit>):{
		globalKey:String,
		forUnit:(DependencyPackageUnit) -> String
	} {
		if (request.ffiInterfaces.length == 0 && request.ffiProjections.length == 0)
			return {globalKey: "", forUnit: _ -> ""};

		// What owns a file is a package (`--source-package`), whose name need not be that of its unit, which is its scoped root's; a
		// root in no such package goes by its unit's name.
		var allOwners:Map<String, Bool> = [];
		var packageByName:Map<String, DependencyPackageUnit> = [];
		var ownerRoots = [for (srcPkg in request.options.sourcePackages)
			{owner: srcPkg.name, rootKey: normalizedPathKey(srcPkg.root)}];
		ownerRoots.sort((a, b) -> b.rootKey.byteLength() - a.rootKey.byteLength());
		for (entry in ownerRoots)
			allOwners.set(entry.owner, true);
		var unitOwners:Map<String, Array<String>> = [], ownRoots:Array<{owner:String, rootKey:String}> = [];
		for (pkg in packages) {
			packageByName.set(pkg.unitName, pkg);
			var owners:Array<String> = [];
			for (root in pkg.roots) {
				var rootKey = normalizedPathKey(root);
				var holder = ownerRoots.find(entry -> isInsideRoot(rootKey, entry.rootKey));
				var owner = holder == null ? pkg.unitName : holder.owner;
				if (holder == null)
					ownRoots.push({owner: owner, rootKey: rootKey});
				if (owners.indexOf(owner) < 0)
					owners.push(owner);
				allOwners.set(owner, true);
			}
			unitOwners.set(pkg.unitName, owners);
		}
		ownerRoots = ownerRoots.concat(ownRoots);
		ownerRoots.sort((a, b) -> b.rootKey.byteLength() - a.rootKey.byteLength());
		var declared:Map<String, Array<String>> = [];
		for (entry in request.ffiOwners ?? []) {
			var pathKey = normalizedPathKey(entry.path), owners = declared.get(pathKey);
			if (owners == null)
				declared.set(pathKey, [entry.packageName]);
			else
				owners.push(entry.packageName);
		}

		function ownerOf(path:String):Null<String> {
			var norm = normalizedPathKey(path);
			for (entry in ownerRoots)
				if (isInsideRoot(norm, entry.rootKey))
					return entry.owner;
			var parent = Paths.directory(norm);
			var owner = Paths.withoutDirectory(parent);
			var grandParent = Paths.withoutDirectory(Paths.directory(parent));
			if (grandParent == "ffi" && allOwners.exists(owner))
				return owner;
			return null;
		}
		function ownersOf(path:String):Array<String> {
			var named = declared.get(normalizedPathKey(path));
			if (named != null)
				return named;
			var owner = ownerOf(path);
			return owner == null ? [] : [owner];
		}

		var ifaceEntries = [for (p in request.ffiInterfaces) {path: p, owners: ownersOf(p)}];
		var projEntries = [for (p in request.ffiProjections) {path: p, owners: ownersOf(p)}];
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
				var closure:Map<String, Bool> = [], owning:Map<String, Bool> = [];
				reach(pkg.unitName, closure);
				for (name in closure.keys())
					for (owner in unitOwners.get(name) ?? [])
						owning.set(owner, true);
				var ifaces:Array<String> = [];
				for (entry in ifaceEntries)
					if (entry.owners.length == 0 || entry.owners.any(owner -> owning.exists(owner)))
						ifaces.push(entry.path);
				var projs:Array<String> = [];
				for (entry in projEntries)
					if (entry.owners.length == 0 || entry.owners.any(owner -> owning.exists(owner)))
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
		std.Comparison.sort(interfaces);
		digest.int(interfaces.length);
		for (path in interfaces) {
			digest.string(Paths.withoutDirectory(path));
			if (DiskFiles.exists(path) && !DiskFiles.isDirectory(path))
				digest.bytes(DiskFiles.readBytes(path));
		}
		var projections = rawProjections.copy();
		std.Comparison.sort(projections);
		digest.int(projections.length);
		for (path in projections) {
			digest.string(Paths.withoutDirectory(path));
			if (DiskFiles.exists(path) && !DiskFiles.isDirectory(path))
				digest.bytes(DiskFiles.readBytes(path));
		}
		digest.finish();
		return UnitDigest.ofWideDigest(digest);
	}

	static function computeFfiDigest(request:CompilerRequest):UnitDigest
		return computeFfiDigestPaths(request.ffiInterfaces, request.ffiProjections);
}

/**
 * Writes the units of one save, one after the other: of each it keeps only the header, so that a save holds one unit's contents
 * at a time however many units a program has. It collects as it goes (`collect`), as the written units' garbage would otherwise
 * grow the heap to the collector's trigger, a multiple of the whole session.
 */
private class UnitSaver {
	final cache:CompilationUnitCache;
	final active:SessionState;

	/** The headers of the units the session's compiler started from, by key: checked when they were loaded. */
	final seeded:Map<String, CompilationUnitHeader>;

	/** Made for the first unit the cache does not hold: most saves find all. */
	var selector:Null<UnitSelector> = null;

	/** The part of the heap that written units may leave as garbage. */
	static inline final GARBAGE_HEAP_FRACTION = 0.25;

	/** The process's allocated bytes when the save captured its first unit, or at its last collection; negative before that. */
	var collectedAt = -1.0;

	/** What the units of this build may take of the cache, and what they take so far. */
	final maxBytes:Int;

	var bytes = 0.0;

	/** Whether a unit did not fit: it was dropped, and no other is captured. */
	public var full(default, null) = false;

	public function new(cache:CompilationUnitCache, active:SessionState, seeded:Array<CompilationUnitHeader>,
			maxBytes:Int) {
		this.maxBytes = maxBytes;
		this.cache = cache;
		this.active = active;
		this.seeded = [for (header in seeded) header.cacheKey.toHex() => header];
	}

	/** The header of the unit `spec` describes, which the cache holds once this returns unless it is `full`. */
	public function ensure(spec:CompilationUnitSpec):CompilationUnitHeader
		return cached(spec) ?? capture(spec);

	public function cached(spec:CompilationUnitSpec):Null<CompilationUnitHeader> {
		var digest = spec.sourceDigest;
		if (digest == null)
			return null;
		var known = seeded.get(CompilationUnitCache.computeKey(spec.unitName, spec.compilerVersion,
			spec.targetProfileKey, spec.optionsKey, digest, spec.dependencyInterfaces).toHex());
		// Another process may have pruned it since.
		if (known != null && cache.exists(known.unitName, known.cacheKey))
			return counted(known);
		var held = CompilationUnitLoader.load(cache, spec.unitName, spec.compilerVersion, spec.targetProfileKey,
			spec.optionsKey, digest, spec.dependencyInterfaces);
		return held == null ? null : counted(held.header);
	}

	public function capture(spec:CompilationUnitSpec):CompilationUnitHeader {
		collect();
		var shared = selector;
		if (shared == null)
			selector = shared = new UnitSelector(active);
		return counted(CompilationUnitBuilder.captureAndStore(cache, active, spec, shared).header);
	}

	/** Adds the unit to those of the build, or drops it when they would not fit the cache together. */
	function counted(header:CompilationUnitHeader):CompilationUnitHeader {
		var size = cache.writtenSize(header.unitName, header.cacheKey);
		if (bytes + size > maxBytes) {
			full = true;
			cache.remove(header.unitName, header.cacheKey);
		} else
			bytes += size;
		return header;
	}

	/**
	 * Collects once the units written have left enough garbage. Not before the first: what the build left is collected by the
	 * boundary or the request that follows the save, and a mark here, with the whole session alive, costs more than any of them.
	 */
	function collect():Void {
		var allocated = Collector.allocatedBytes().toFloat();
		if (collectedAt < 0) {
			collectedAt = allocated;
			return;
		}
		if (allocated - collectedAt < Collector.heapBytes().toFloat() * GARBAGE_HEAP_FRACTION)
			return;
		Collector.collect();
		collectedAt = allocated;
	}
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

	public function new(active:SessionState, directory:String, units:Array<{name:String, key:UnitDigest}>) {
		this.directory = directory;
		this.units = units;
		modules = packageModules(active);
	}

	/** Whether `directory` still holds the units of `active`, whose library modules are those they were saved from. */
	public function hold(active:SessionState, directory:String):Bool {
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

	static function packageModules(active:SessionState):{count:Int, newest:Int} {
		var count = 0, newest = 0;
		for (_ => module in active.modules)
			if (module.packageCode) {
				count++;
				if (module.revision > newest)
					newest = module.revision;
			}
		return {count: count, newest: newest};
	}
}
