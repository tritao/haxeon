package compiler.service;

import compiler.backend.BackendTargets;
import compiler.core.DiskFiles;
import compiler.core.HostEnv;
import compiler.core.JsonText;
import compiler.core.Paths;
import compiler.core.WasmHostFfi;
import compiler.ffi.FfiRegistry.FfiConfiguration;
import compiler.modules.CodeIdentityTable;
import compiler.modules.CompilationUnitArtifact.CompilationUnitHeader;
import compiler.modules.CompilationUnitArtifact.UnitDigest;
import compiler.modules.CompilationUnitBuilder;
import compiler.modules.CompilationUnitCache;
import compiler.modules.CompilationUnitLoader;
import compiler.query.QueryStore.StoredQueries;
import compiler.query.QueryStoreFiles;
import compiler.query.QueryStoreIdentity;
import std.json.JsonValue;

private enum CacheSetting {
	Off;
	Auto;
	Directory(path:String);
}

/**
 * Discovers and validates a read-only disk build cache (`<project>/.haxeon/queries`, `--build-cache` / `HAXEON_BUILD_CACHE`)
 * or compilation unit cache (`<sdk>/unit-cache`, `--unit-cache` / `HAXEON_UNIT_CACHE` / `HAXEON_UNIT_CACHE_READONLY`)
 * so `LanguageService` can warm-boot a `Compiler` without typing stdlib or unchanged project modules from scratch.
 *
 * Reads are strictly lock-free and read-only (`QueryStoreFiles.readOnly` / `CompilationUnitCache.loadFile`), so
 * warm-booting never blocks or contends with concurrent `haxeon build` writes and never modifies or discards files on disk.
 */
class BuildCacheLoader {
	static inline final PROJECT_SEPARATOR = "\n--project--\n";
	static inline final STDLIB_UNIT_NAME = "stdlib";

	/**
	 * Searches candidate project build cache directories, then the compilation unit cache (`stdlib/*.hxcu`), for the most
	 * recently used compatible query store or stdlib unit, and returns its `StoredQueries` ready for
	 * `new Compiler(..., stored)`, or `null` when caching is disabled or no compatible store exists.
	 */
	public static function load(stdlib:String, defines:Array<String>, ?ffi:FfiConfiguration, ?buildCache:String,
			?unitCache:String, ?projectCacheDirectories:Array<String>):Null<StoredQueries> {
		var compilerVersion = CodeIdentityTable.compilerVersion(),
			target = targetFromDefines(defines),
			effectiveDefines = normalizeDefines(defines, target),
			ffiInterfaces = sortedFfiTexts(ffi == null ? null : [for (source in ffi.interfaceSources()) source.text]),
			ffiProjections = sortedFfiTexts(ffi == null ? null : [for (source in ffi.projectionSources()) source.text]);

		var buildSetting = resolveBuildCache(buildCache);
		var projectRoots:Array<String> = switch buildSetting {
			case Off: [];
			case Directory(path): [path];
			case Auto: projectCacheDirectories == null ? [] : projectCacheDirectories;
		};
		var seenRoots:Map<String, Bool> = [];
		for (root in projectRoots) {
			var found = loadFromRoot(root, seenRoots, compilerVersion, target, effectiveDefines, ffiInterfaces,
				ffiProjections);
			if (found != null)
				return found;
		}

		return loadFromUnitCache(unitCache, stdlib, compilerVersion, target, effectiveDefines);
	}

	static function resolveBuildCache(explicit:Null<String>):CacheSetting {
		var value = explicit != null ? explicit.trim()
			: firstNonEmptyEnv("HAXEON_BUILD_CACHE", "HAXEON_QUERY_STORE");
		if (value == null || value == "" || value == "on")
			return Auto;
		if (value == "off")
			return Off;
		return Directory(value);
	}

	static function resolveUnitCacheRoots(explicit:Null<String>, stdlib:String):Null<Array<String>> {
		var candidates:Array<String> = [];
		if (explicit != null) {
			var trimmed = explicit.trim();
			if (trimmed == "off")
				return null;
			if (trimmed != "" && trimmed != "on")
				candidates.push(trimmed);
		} else {
			var envUnit = firstNonEmptyEnv("HAXEON_UNIT_CACHE");
			if (envUnit == "off")
				return null;
			if (envUnit != null && envUnit != "on")
				candidates.push(envUnit);
		}
		for (roRoot in CompilationUnitCache.parseReadOnlyRoots(HostEnv.variable(CompilationUnitCache.READONLY_ENV)))
			candidates.push(roRoot);
		var sdkEnv = firstNonEmptyEnv("HAXEON_SDK");
		if (sdkEnv != null)
			candidates.push(Paths.join([Paths.normalize(sdkEnv), "unit-cache"]));
		if (stdlib != null && stdlib != "") {
			try {
				var sdkRoot = Paths.directory(DiskFiles.absolutePath(stdlib));
				candidates.push(sdkRoot.isEmpty() ? "/unit-cache" : Paths.join([sdkRoot, "unit-cache"]));
			} catch (_:Exception) {}
		}
		var result:Array<String> = [];
		var seen:Map<String, Bool> = [];
		for (root in candidates) {
			if (root == "")
				continue;
			try {
				var absRoot = DiskFiles.absolutePath(root);
				if (!DiskFiles.exists(absRoot) || !DiskFiles.isDirectory(absRoot))
					continue;
				var key = Paths.key(absRoot);
				if (seen.exists(key))
					continue;
				seen.set(key, true);
				result.push(absRoot);
			} catch (_:Exception) {}
		}
		return result;
	}

	static function loadFromUnitCache(explicit:Null<String>, stdlib:String, compilerVersion:String, target:String,
			effectiveDefines:Array<String>):Null<StoredQueries> {
		var roots = resolveUnitCacheRoots(explicit, stdlib);
		if (roots == null || roots.length == 0)
			return null;
		var stdDigest:Null<UnitDigest> = null;
		var digestComputed = false;
		for (root in roots) {
			var stdlibUnitDir = Paths.join([root, STDLIB_UNIT_NAME]);
			var files:Null<Array<String>> = try {
				DiskFiles.exists(stdlibUnitDir) && DiskFiles.isDirectory(stdlibUnitDir)
					? DiskFiles.readDirectory(stdlibUnitDir) : null;
			} catch (_:Exception) null;
			if (files == null)
				continue;
			var candidates:Array<{path:String, mtime:Float}> = [];
			for (entry in files) {
				if (!entry.endsWith(CompilationUnitCache.FILE_EXTENSION))
					continue;
				var fullPath = Paths.join([stdlibUnitDir, entry]);
				try {
					if (DiskFiles.isDirectory(fullPath))
						continue;
					candidates.push({path: fullPath, mtime: DiskFiles.modifiedSeconds(fullPath)});
				} catch (_:Exception) {}
			}
			if (candidates.length == 0)
				continue;
			candidates.sort((left, right) -> left.mtime > right.mtime ? -1 : left.mtime < right.mtime ? 1
				: std.Comparison.compare(left.path, right.path));
			if (!digestComputed) {
				digestComputed = true;
				stdDigest = try CompilationUnitBuilder.computeStdlibSourceDigest(stdlib) catch (_:Exception) null;
			}
			var expectedDigest = stdDigest;
			if (expectedDigest == null)
				return null;
			for (candidate in candidates) {
				var artifact = CompilationUnitCache.loadFile(candidate.path);
				if (artifact == null)
					continue;
				var header = artifact.header;
				if (header.unitName != STDLIB_UNIT_NAME || header.compilerVersion != compilerVersion)
					continue;
				if (!header.sourceDigest.equals(expectedDigest))
					continue;
				if (!isCompatibleUnit(header, target, effectiveDefines))
					continue;
				var stored = CompilationUnitLoader.toStoredQueries(artifact);
				if (stored == null)
					continue;
				return stored;
			}
		}
		return null;
	}

	static function isCompatibleUnit(header:CompilationUnitHeader, target:String,
			effectiveDefines:Array<String>):Bool {
		var profile = header.targetProfileKey.splitOnce(":");
		var storedTarget = profile == null ? header.targetProfileKey : profile.before;
		if (storedTarget == "" || BackendTargets.parse(storedTarget) != BackendTargets.parse(target))
			return false;
		var options = header.optionsKey.splitOnce("\n");
		var storedDefines:Array<String> = [];
		if (options != null) {
			var rest = options.after;
			if (rest != "")
				for (define in rest.split("\n"))
					if (define != "")
						storedDefines.push(define);
		}
		var effectiveStoredDefines = normalizeDefines(storedDefines.concat(BackendTargets.defines(storedTarget)),
			storedTarget);
		return sameStrings(effectiveStoredDefines, effectiveDefines);
	}

	static function firstNonEmptyEnv(primary:String, ?fallback:String):Null<String> {
		var value = HostEnv.variable(primary);
		if (value != null && value.trim() != "")
			return value.trim();
		if (fallback != null && fallback != "") {
			value = HostEnv.variable(fallback);
			if (value != null && value.trim() != "")
				return value.trim();
		}
		return null;
	}

	static function loadFromRoot(root:String, seenRoots:Map<String, Bool>, compilerVersion:String, target:String,
			effectiveDefines:Array<String>, ffiInterfaces:Array<String>,
			ffiProjections:Array<String>):Null<StoredQueries> {
		if (root == null || root == "")
			return null;
		var absRoot:String;
		try {
			absRoot = DiskFiles.absolutePath(root);
			if (!DiskFiles.exists(absRoot) || !DiskFiles.isDirectory(absRoot))
				return null;
		} catch (_:Exception) {
			return null;
		}
		var rootKey = Paths.key(absRoot);
		if (seenRoots.exists(rootKey))
			return null;
		seenRoots.set(rootKey, true);

		var candidates:Array<{dir:String, used:Float}> = [
			{dir: absRoot, used: QueryStoreFiles.lastUsedTime(absRoot)}
		];
		try {
			for (entry in DiskFiles.readDirectory(absRoot)) {
				var sub = Paths.join([absRoot, entry]);
				if (DiskFiles.isDirectory(sub))
					candidates.push({dir: sub, used: QueryStoreFiles.lastUsedTime(sub)});
			}
		} catch (_:Exception) {}
		// Prefer the most recently used store directory when a cache root holds multiple configurations.
		candidates.sort((left, right) -> left.used > right.used ? -1 : left.used < right.used ? 1
			: std.Comparison.compare(left.dir, right.dir));

		for (candidate in candidates) {
			var read = QueryStoreFiles.readOnly(candidate.dir);
			if (read.segments.length == 0)
				continue;
			var storedIdentity = QueryStoreIdentity.readIdentity(read.segments[0]);
			if (storedIdentity == null
				|| !isCompatible(storedIdentity, compilerVersion, target, effectiveDefines, ffiInterfaces,
				ffiProjections)) {
				QueryStoreFiles.unmapAll(read.segments);
				continue;
			}
			return new StoredQueries(storedIdentity, read.segments, false, false);
		}
		return null;
	}

	static function isCompatible(storedIdentity:String, compilerVersion:String, target:String,
			effectiveDefines:Array<String>, ffiInterfaces:Array<String>, ffiProjections:Array<String>):Bool {
		var identity = storedIdentity.splitOnce("\n");
		if (identity == null || identity.before != compilerVersion)
			return false;
		var project = identity.after.splitOnce(PROJECT_SEPARATOR);
		if (project == null)
			return false;
		var base = JsonText.read(project.before);
		if (base == null)
			return false;
		var storedTarget = JsonText.textOf(JsonText.field(base, "target"));
		if (storedTarget == null || BackendTargets.parse(storedTarget) != BackendTargets.parse(target))
			return false;
		var storedDefines = stringsOf(JsonText.field(base, "defines"));
		if (storedDefines == null)
			return false;
		var effectiveStoredDefines = normalizeDefines(storedDefines.concat(BackendTargets.defines(storedTarget)),
			storedTarget);
		if (!sameStrings(effectiveStoredDefines, effectiveDefines))
			return false;
		var storedInterfaces = extractUserFfiTexts(JsonText.field(base, "interfaces")),
			storedProjections = extractUserFfiTexts(JsonText.field(base, "projections"));
		if (storedInterfaces == null || storedProjections == null)
			return false;
		return sameStrings(storedInterfaces, ffiInterfaces) && sameStrings(storedProjections, ffiProjections);
	}

	/** The strings of the array `value`, or null when it is not an array of strings. */
	static function stringsOf(value:Null<JsonValue>):Null<Array<String>> {
		var items = value == null ? null : value.asList();
		if (items == null)
			return null;
		var result:Array<String> = [];
		for (item in items) {
			var text = item.asText();
			if (text == null)
				return null;
			result.push(text);
		}
		return result;
	}

	static function targetFromDefines(defines:Array<String>):String {
		for (define in defines)
			if (define.startsWith("target="))
				return define.removePrefix("target=");
		return "hl";
	}

	static function normalizeDefines(defines:Array<String>, target:String):Array<String> {
		var hasTarget = false;
		for (define in defines)
			if (define.startsWith("target=")) {
				hasTarget = true;
				break;
			}
		var all = hasTarget ? defines : defines.concat(BackendTargets.defines(target));
		var seen:Map<String, Bool> = [], result:Array<String> = [];
		for (define in all)
			if (!seen.exists(define)) {
				seen.set(define, true);
				result.push(define);
			}
		std.Comparison.sort(result);
		return result;
	}

	/** The texts of the FFI sources `value` lists, but the Wasm host's; none when left out, null when malformed. */
	static function extractUserFfiTexts(value:Null<JsonValue>):Null<Array<String>> {
		if (value == null)
			return [];
		var entries = value.asList();
		if (entries == null)
			return null;
		var texts:Array<String> = [];
		for (entry in entries) {
			var text = JsonText.textOf(JsonText.field(entry, "text"));
			if (text == null)
				return null;
			var path = JsonText.textOf(JsonText.field(entry, "path"));
			if (path != null && isWasmHostFfiPath(path))
				continue;
			texts.push(text);
		}
		std.Comparison.sort(texts);
		return texts;
	}

	static function isWasmHostFfiPath(path:String):Bool {
		var normalized = path.replace("\\", "/");
		if (normalized.endsWith("runtime/wasm/HaxeonHost.hxi")
			|| normalized.endsWith("runtime/wasm/HaxeonHost.hxmap"))
			return true;
		for (file in WasmHostFfi.hostInterfaceFiles())
			if (normalized.endsWith("runtime/wasm/" + file))
				return true;
		return false;
	}

	static function sortedFfiTexts(texts:Null<Array<String>>):Array<String> {
		if (texts == null || texts.length == 0)
			return [];
		var copy = texts.copy();
		std.Comparison.sort(copy);
		return copy;
	}

	static function sameStrings(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}
}
