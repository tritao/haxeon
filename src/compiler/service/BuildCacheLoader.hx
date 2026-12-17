package compiler.service;

import compiler.backend.BackendTargets;
import compiler.core.Paths;
import compiler.driver.QueryStoreFiles;
import compiler.ffi.FfiRegistry.FfiConfiguration;
import compiler.modules.CodeIdentityTable;
import compiler.query.QueryStore.StoredQueries;
import compiler.query.QueryStoreIdentity;
import haxe.Json;
import haxe.io.Path;
import sys.FileSystem;

private enum CacheSetting {
	Off;
	Auto;
	Directory(path:String);
}

/**
 * Discovers and validates a read-only disk build cache (`<project>/.haxeon/queries`, `--build-cache` / `HAXEON_BUILD_CACHE`)
 * or SDK base cache (`<sdk>/build-cache`, `--base-cache` / `HAXEON_BASE_CACHE`) so `LanguageService` can warm-boot a
 * `Compiler` without typing stdlib or unchanged project modules from scratch.
 *
 * Reads are strictly lock-free and read-only (`QueryStoreFiles.readOnly`), so warm-booting never blocks or contends with
 * concurrent `haxeon build` writes and never modifies or discards files on disk.
 */
@:nullSafety(Strict)
class BuildCacheLoader {
	static inline final PROJECT_SEPARATOR = "\n--project--\n";

	/**
	 * Searches candidate project build cache directories, then the SDK base cache, for the most recently used compatible query
	 * store, and returns its `StoredQueries` ready for `new Compiler(..., stored)`, or `null` when caching is disabled or no
	 * compatible store exists.
	 */
	public static function load(stdlib:String, defines:Array<String>, ?ffi:FfiConfiguration, ?buildCache:String,
			?baseCache:String, ?projectCacheDirectories:Array<String>):Null<StoredQueries> {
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
				ffiProjections, false);
			if (found != null)
				return found;
		}

		var baseRoot = resolveBaseCache(baseCache, stdlib);
		if (baseRoot != null) {
			var found = loadFromRoot(baseRoot, seenRoots, compilerVersion, target, effectiveDefines, ffiInterfaces,
				ffiProjections, true);
			if (found != null)
				return found;
		}
		return null;
	}

	static function resolveBuildCache(explicit:Null<String>):CacheSetting {
		var value = explicit != null ? StringTools.trim(explicit)
			: firstNonEmptyEnv("HAXEON_BUILD_CACHE", "HAXEON_QUERY_STORE");
		if (value == null || value == "" || value == "on")
			return Auto;
		if (value == "off")
			return Off;
		return Directory(value);
	}

	static function resolveBaseCache(explicit:Null<String>, stdlib:String):Null<String> {
		var value = explicit != null ? StringTools.trim(explicit)
			: firstNonEmptyEnv("HAXEON_BASE_CACHE", "HAXEON_QUERY_STORE_BASE");
		if (value != null && value != "")
			return value == "off" ? null : value;
		if (stdlib == null || stdlib == "")
			return null;
		try {
			var sdkRoot = Path.directory(FileSystem.absolutePath(stdlib));
			var sdkBuildCache = Path.join([sdkRoot, "build-cache"]);
			if (FileSystem.exists(sdkBuildCache) && FileSystem.isDirectory(sdkBuildCache))
				return sdkBuildCache;
			var legacyQueries = Path.join([sdkRoot, "queries"]);
			if (FileSystem.exists(legacyQueries) && FileSystem.isDirectory(legacyQueries))
				return legacyQueries;
		} catch (_:haxe.Exception) {}
		return null;
	}

	static function firstNonEmptyEnv(primary:String, fallback:String):Null<String> {
		var value = Sys.getEnv(primary);
		if (value != null && StringTools.trim(value) != "")
			return StringTools.trim(value);
		value = Sys.getEnv(fallback);
		if (value != null && StringTools.trim(value) != "")
			return StringTools.trim(value);
		return null;
	}

	static function loadFromRoot(root:String, seenRoots:Map<String, Bool>, compilerVersion:String, target:String,
			effectiveDefines:Array<String>, ffiInterfaces:Array<String>, ffiProjections:Array<String>,
			isBase:Bool):Null<StoredQueries> {
		if (root == null || root == "")
			return null;
		var absRoot:String;
		try {
			absRoot = FileSystem.absolutePath(root);
			if (!FileSystem.exists(absRoot) || !FileSystem.isDirectory(absRoot))
				return null;
		} catch (_:haxe.Exception) {
			return null;
		}
		var rootKey = Paths.key(absRoot) + (isBase ? ":base" : ":project");
		if (seenRoots.exists(rootKey))
			return null;
		seenRoots.set(rootKey, true);

		var candidates:Array<{dir:String, used:Float}> = [
			{dir: absRoot, used: QueryStoreFiles.lastUsedTime(absRoot)}
		];
		try {
			for (entry in FileSystem.readDirectory(absRoot)) {
				var sub = Path.join([absRoot, entry]);
				if (FileSystem.isDirectory(sub))
					candidates.push({dir: sub, used: QueryStoreFiles.lastUsedTime(sub)});
			}
		} catch (_:haxe.Exception) {}
		// Prefer the most recently used store directory when a cache root holds multiple configurations.
		candidates.sort((left, right) -> left.used > right.used ? -1 : left.used < right.used ? 1
			: Reflect.compare(left.dir, right.dir));

		for (candidate in candidates) {
			var read = QueryStoreFiles.readOnly(candidate.dir);
			if (read.segments.length == 0)
				continue;
			var storedIdentity = QueryStoreIdentity.readIdentity(read.segments[0]);
			if (storedIdentity == null)
				continue;
			if (!isCompatible(storedIdentity, compilerVersion, target, effectiveDefines, ffiInterfaces, ffiProjections,
				isBase))
				continue;
			return new StoredQueries(storedIdentity, read.segments, false, false);
		}
		return null;
	}

	static function isCompatible(storedIdentity:String, compilerVersion:String, target:String,
			effectiveDefines:Array<String>, ffiInterfaces:Array<String>, ffiProjections:Array<String>,
			isBase:Bool):Bool {
		var newline = storedIdentity.indexOf("\n");
		if (newline < 0)
			return false;
		if (storedIdentity.substr(0, newline) != compilerVersion)
			return false;
		var rest = storedIdentity.substr(newline + 1),
			projectSep = rest.indexOf(PROJECT_SEPARATOR);
		if (projectSep < 0)
			return false;
		var base:Dynamic;
		try {
			base = Json.parse(rest.substr(0, projectSep));
		} catch (_:haxe.Exception) {
			return false;
		}
		if (base == null)
			return false;
		var storedTarget:Null<String> = Reflect.field(base, "target");
		if (storedTarget == null || BackendTargets.parse(storedTarget) != BackendTargets.parse(target))
			return false;
		var rawDefines:Dynamic = Reflect.field(base, "defines");
		if (!(rawDefines is Array))
			return false;
		var storedDefines:Array<String> = [for (d in cast(rawDefines, Array<Dynamic>)) Std.string(d)];
		var effectiveStoredDefines = normalizeDefines(storedDefines.concat(BackendTargets.defines(storedTarget)),
			storedTarget);
		if (!sameStrings(effectiveStoredDefines, effectiveDefines))
			return false;
		var storedInterfaces = extractUserFfiTexts(Reflect.field(base, "interfaces")),
			storedProjections = extractUserFfiTexts(Reflect.field(base, "projections"));
		if (storedInterfaces == null || storedProjections == null)
			return false;
		if (isBase)
			return storedInterfaces.length == 0 && storedProjections.length == 0;
		return sameStrings(storedInterfaces, ffiInterfaces) && sameStrings(storedProjections, ffiProjections);
	}

	static function targetFromDefines(defines:Array<String>):String {
		for (define in defines)
			if (StringTools.startsWith(define, "target="))
				return define.substr("target=".length);
		return "hl";
	}

	static function normalizeDefines(defines:Array<String>, target:String):Array<String> {
		var hasTarget = false;
		for (define in defines)
			if (StringTools.startsWith(define, "target=")) {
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
		result.sort(Reflect.compare);
		return result;
	}

	static function extractUserFfiTexts(raw:Dynamic):Null<Array<String>> {
		if (raw == null)
			return [];
		if (!(raw is Array))
			return null;
		var texts:Array<String> = [];
		for (entry in cast(raw, Array<Dynamic>)) {
			if (entry == null)
				return null;
			var path:Null<String> = Reflect.field(entry, "path"),
				text:Null<String> = Reflect.field(entry, "text");
			if (text == null)
				return null;
			if (path != null && isWasmHostFfiPath(path))
				continue;
			texts.push(text);
		}
		texts.sort(Reflect.compare);
		return texts;
	}

	static function isWasmHostFfiPath(path:String):Bool {
		var normalized = StringTools.replace(path, "\\", "/");
		return StringTools.endsWith(normalized, "haxeon/wasm/HaxeonHost.hxi")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonCrypto.hxi")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonHost.hxmap")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonCrypto.hxmap");
	}

	static function sortedFfiTexts(texts:Null<Array<String>>):Array<String> {
		if (texts == null || texts.length == 0)
			return [];
		var copy = texts.copy();
		copy.sort(Reflect.compare);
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
