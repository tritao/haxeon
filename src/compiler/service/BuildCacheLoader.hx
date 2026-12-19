package compiler.service;

import compiler.backend.BackendTargets;
import compiler.core.Paths;
import compiler.driver.QueryStoreFiles;
import compiler.ffi.FfiRegistry.FfiConfiguration;
import compiler.modules.CodeIdentityTable;
import compiler.modules.CompilationUnitArtifact.CompilationUnitHeader;
import compiler.modules.CompilationUnitArtifact.UnitDigest;
import compiler.modules.CompilationUnitBuilder;
import compiler.modules.CompilationUnitCache;
import compiler.modules.CompilationUnitLoader;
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
		var value = explicit != null ? StringTools.trim(explicit)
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
			var trimmed = StringTools.trim(explicit);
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
		for (roRoot in CompilationUnitCache.parseReadOnlyRoots(Sys.getEnv(CompilationUnitCache.READONLY_ENV)))
			candidates.push(roRoot);
		var sdkEnv = firstNonEmptyEnv("HAXEON_SDK");
		if (sdkEnv != null)
			candidates.push(Path.join([Path.normalize(sdkEnv), "unit-cache"]));
		if (stdlib != null && stdlib != "") {
			try {
				var sdkRoot = Path.directory(FileSystem.absolutePath(stdlib));
				candidates.push(Path.join([sdkRoot, "unit-cache"]));
			} catch (_:haxe.Exception) {}
		}
		var result:Array<String> = [];
		var seen:Map<String, Bool> = [];
		for (root in candidates) {
			if (root == "")
				continue;
			try {
				var absRoot = FileSystem.absolutePath(root);
				if (!FileSystem.exists(absRoot) || !FileSystem.isDirectory(absRoot))
					continue;
				var key = Paths.key(absRoot);
				if (seen.exists(key))
					continue;
				seen.set(key, true);
				result.push(absRoot);
			} catch (_:haxe.Exception) {}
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
			var stdlibUnitDir = Path.join([root, STDLIB_UNIT_NAME]);
			var files:Null<Array<String>> = try {
				FileSystem.exists(stdlibUnitDir) && FileSystem.isDirectory(stdlibUnitDir)
					? FileSystem.readDirectory(stdlibUnitDir) : null;
			} catch (_:haxe.Exception) null;
			if (files == null)
				continue;
			var candidates:Array<{path:String, mtime:Float}> = [];
			for (entry in files) {
				if (!StringTools.endsWith(entry, CompilationUnitCache.FILE_EXTENSION))
					continue;
				var fullPath = Path.join([stdlibUnitDir, entry]);
				try {
					if (FileSystem.isDirectory(fullPath))
						continue;
					candidates.push({path: fullPath, mtime: FileSystem.stat(fullPath).mtime.getTime()});
				} catch (_:haxe.Exception) {}
			}
			if (candidates.length == 0)
				continue;
			candidates.sort((left, right) -> left.mtime > right.mtime ? -1 : left.mtime < right.mtime ? 1
				: Reflect.compare(left.path, right.path));
			if (!digestComputed) {
				digestComputed = true;
				stdDigest = try CompilationUnitBuilder.computeStdlibSourceDigest(stdlib) catch (_:haxe.Exception) null;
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
				var segment = CompilationUnitLoader.extractSegmentBytes(artifact);
				if (segment == null)
					continue;
				var identity = CompilationUnitBuilder.storeIdentityFor(header.unitName, header.compilerVersion,
					header.targetProfileKey, header.optionsKey);
				return new StoredQueries(identity, [segment], false, false);
			}
		}
		return null;
	}

	static function isCompatibleUnit(header:CompilationUnitHeader, target:String,
			effectiveDefines:Array<String>):Bool {
		var colon = header.targetProfileKey.indexOf(":");
		var storedTarget = colon < 0 ? header.targetProfileKey : header.targetProfileKey.substr(0, colon);
		if (storedTarget == "" || BackendTargets.parse(storedTarget) != BackendTargets.parse(target))
			return false;
		var newline = header.optionsKey.indexOf("\n");
		var storedDefines:Array<String> = [];
		if (newline >= 0) {
			var rest = header.optionsKey.substr(newline + 1);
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
		var value = Sys.getEnv(primary);
		if (value != null && StringTools.trim(value) != "")
			return StringTools.trim(value);
		if (fallback != null && fallback != "") {
			value = Sys.getEnv(fallback);
			if (value != null && StringTools.trim(value) != "")
				return StringTools.trim(value);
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
			absRoot = FileSystem.absolutePath(root);
			if (!FileSystem.exists(absRoot) || !FileSystem.isDirectory(absRoot))
				return null;
		} catch (_:haxe.Exception) {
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
			if (!isCompatible(storedIdentity, compilerVersion, target, effectiveDefines, ffiInterfaces, ffiProjections))
				continue;
			return new StoredQueries(storedIdentity, read.segments, false, false);
		}
		return null;
	}

	static function isCompatible(storedIdentity:String, compilerVersion:String, target:String,
			effectiveDefines:Array<String>, ffiInterfaces:Array<String>, ffiProjections:Array<String>):Bool {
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
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonLz4.hxi")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonBlake3.hxi")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonChaCha20.hxi")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonDeflate.hxi")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonHost.hxmap")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonCrypto.hxmap")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonLz4.hxmap")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonBlake3.hxmap")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonChaCha20.hxmap")
			|| StringTools.endsWith(normalized, "haxeon/wasm/HaxeonDeflate.hxmap");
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
