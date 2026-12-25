package compiler.modules;

import compiler.modules.CompilationUnitArtifact.CompilationUnitHeader;
import compiler.modules.CompilationUnitArtifact.CompilationUnitInterface;
import compiler.modules.CompilationUnitArtifact.NamedBlob;
import compiler.modules.CompilationUnitArtifact.UnitDependencyInterface;
import compiler.modules.CompilationUnitArtifact.UnitDigest;
import haxe.io.Path;
import portable.WideDigest;
import sys.FileSystem;
import sys.io.File;

private typedef PruneEntry = {
	final unitDir:String;
	final fileName:String;
	final path:String;
	final mtime:Float;
	final size:Int;
	final protected:Bool;
}

/**
 * Content-addressed on-disk cache for compilation unit artifacts (ADR 0005 §3).
 *
 * Artifacts are stored at `<cacheRoot>/<unitName>/<cacheKey>.hxcu` using atomic temp-file writes
 * and verified on read (magic, version, checksum, unit name, cache key, and interface digest).
 * Corrupt, truncated, stale, or version-mismatched files return `null` cleanly without throwing.
 */
class CompilationUnitCache {
	public static inline final FILE_EXTENSION = ".hxcu";

	/** The extension of the record beside a unit whose package compiled whole (`markChecked`). */
	static inline final CHECKED_EXTENSION = ".checked";
	public static inline final READONLY_ENV = "HAXEON_UNIT_CACHE_READONLY";

	/** What follows an artifact's name in that of the file it is written to first (`store`). */
	static inline final TEMPORARY_INFIX = ".hxcu.tmp.";

	/** No write takes this long: a temporary file older than this was left by a process that was killed. */
	static inline final ABANDONED_AFTER_SECONDS = 3600.0;

	static inline final KEY_DOMAIN = "HXCU-CACHE-KEY-V1";
	static inline final INTERFACE_DOMAIN = "HXCU-INTERFACE-DIGEST-V1";

	public final cacheRoot:String;
	public final readOnlyRoots:Array<String>;

	public function new(cacheRoot:String, ?readOnlyRoots:Array<String>) {
		this.cacheRoot = cacheRoot;
		this.readOnlyRoots = readOnlyRoots != null ? normalizeReadOnlyRoots(readOnlyRoots, cacheRoot)
			: defaultReadOnlyRoots(cacheRoot);
	}

	/**
	 * Default read-only fallback layers: `HAXEON_UNIT_CACHE_READONLY` followed by `<HAXEON_SDK>/unit-cache`
	 * when the SDK ships a prebuilt stdlib unit cache.
	 */
	public static function defaultReadOnlyRoots(?writableRoot:String):Array<String> {
		var roots = parseReadOnlyRoots(Sys.getEnv(READONLY_ENV), writableRoot);
		var sdk = Sys.getEnv("HAXEON_SDK");
		if (sdk != null && StringTools.trim(sdk) != "") {
			var sdkUnitCache = Path.join([Path.normalize(StringTools.trim(sdk)), "unit-cache"]);
			if (FileSystem.exists(sdkUnitCache) && FileSystem.isDirectory(sdkUnitCache))
				roots = normalizeReadOnlyRoots(roots.concat([sdkUnitCache]), writableRoot);
		}
		return roots;
	}

	/**
	 * Parses a platform path-list (`:` on Unix, `;` on Windows) of read-only fallback unit cache
	 * directories (e.g. from `HAXEON_UNIT_CACHE_READONLY`), trimming whitespace, deduplicating,
	 * and omitting empty entries or entries matching `writableRoot`.
	 */
	public static function parseReadOnlyRoots(raw:Null<String>, ?writableRoot:String):Array<String> {
		if (raw == null || StringTools.trim(raw) == "")
			return [];
		var separator = Sys.systemName() == "Windows" ? ";" : ":";
		return normalizeReadOnlyRoots(raw.split(separator), writableRoot);
	}

	static function normalizeReadOnlyRoots(roots:Array<String>, ?writableRoot:String):Array<String> {
		var result:Array<String> = [];
		var seen:Map<String, Bool> = [];
		if (writableRoot != null && writableRoot != "")
			seen.set(Path.normalize(writableRoot), true);
		for (entry in roots) {
			var trimmed = StringTools.trim(entry);
			if (trimmed == "")
				continue;
			var normalized = Path.normalize(trimmed);
			if (seen.exists(normalized))
				continue;
			seen.set(normalized, true);
			result.push(trimmed);
		}
		return result;
	}

	/**
	 * Computes the deterministic 128-bit digest of a unit's interface section alone (ADR 0005 §2.1, §3).
	 * Implementation payloads and link tables are excluded so implementation-only edits keep dependents'
	 * cache keys valid.
	 */
	public static function computeInterfaceDigest(unitInterface:CompilationUnitInterface):UnitDigest {
		var digest = new WideDigest();
		digest.string(INTERFACE_DOMAIN);

		var modules = CompilationUnitArtifact.sortModules(unitInterface.modules);
		digest.int(modules.length);
		for (mod in modules) {
			digest.string(mod.moduleName);
			feedDigest(digest, mod.outlineDigest);

			var decls = mod.declarationDigests;
			digest.int(decls.length);
			for (decl in decls) {
				digest.string(decl.name);
				feedDigest(digest, decl.digest);
			}

			var sigs = mod.signatures;
			digest.int(sigs.length);
			for (sig in sigs) {
				digest.string(sig.name);
				digest.string(sig.signature);
			}

			digest.bytes(mod.outlineBytes);
		}

		feedNamedBlobs(digest, unitInterface.genericDefinitions);
		feedNamedBlobs(digest, unitInterface.inlineBodies);
		feedNamedBlobs(digest, unitInterface.passSummaries);

		digest.finish();
		return UnitDigest.ofWideDigest(digest);
	}

	/**
	 * Computes the content-addressed cache key for a compilation unit (ADR 0005 §3) from:
	 * - the unit's name and source digest;
	 * - the compiler version;
	 * - the target profile and options keys;
	 * - the **interface** digests of the units it depends on (never their implementation digests).
	 */
	public static function computeKey(unitName:String, compilerVersion:String, targetProfileKey:String,
			optionsKey:String, sourceDigest:UnitDigest,
			dependencyInterfaces:Array<UnitDependencyInterface>):UnitDigest {
		var digest = new WideDigest();
		digest.string(KEY_DOMAIN);
		digest.string(unitName);
		digest.string(compilerVersion);
		digest.string(targetProfileKey);
		digest.string(optionsKey);
		feedDigest(digest, sourceDigest);

		var deps = CompilationUnitArtifact.sortDependencyInterfaces(dependencyInterfaces);
		digest.int(deps.length);
		for (dep in deps) {
			digest.string(dep.unitName);
			feedDigest(digest, dep.interfaceDigest);
		}

		digest.finish();
		return UnitDigest.ofWideDigest(digest);
	}

	/** A missing unit directory across both writable and read-only layers rules out every key before hashing sources. */
	public function hasUnitDirectory(unitName:String):Bool {
		var sanitized = sanitizeUnitName(unitName);
		var path = Path.join([cacheRoot, sanitized]);
		if (FileSystem.exists(path) && FileSystem.isDirectory(path))
			return true;
		for (roRoot in readOnlyRoots) {
			var roPath = Path.join([roRoot, sanitized]);
			if (FileSystem.exists(roPath) && FileSystem.isDirectory(roPath))
				return true;
		}
		return false;
	}

	/** Returns the on-disk path `<cacheRoot>/<unitName>/<cacheKey>.hxcu` in the writable cache. */
	public function artifactPath(unitName:String, cacheKey:UnitDigest):String
		return artifactPathIn(cacheRoot, unitName, cacheKey);

	static function artifactPathIn(root:String, unitName:String, cacheKey:UnitDigest):String
		return Path.join([root, sanitizeUnitName(unitName), cacheKey.toHex() + FILE_EXTENSION]);

	/** Returns true when a file currently exists in the writable or any read-only layer for `(unitName, cacheKey)`. */
	public function exists(unitName:String, cacheKey:UnitDigest):Bool
		return heldPath(unitName, cacheKey) != null;

	/** The file that holds `(unitName, cacheKey)`, in the writable cache or else in the first read-only layer that has it, or null. */
	public function heldPath(unitName:String, cacheKey:UnitDigest):Null<String> {
		for (root in [cacheRoot].concat(readOnlyRoots)) {
			var path = artifactPathIn(root, unitName, cacheKey);
			if (FileSystem.exists(path) && !FileSystem.isDirectory(path))
				return path;
		}
		return null;
	}

	/** The header of the unit `(unitName, cacheKey)`, read alone, or null when no layer holds it. */
	public function header(unitName:String, cacheKey:UnitDigest):Null<CompilationUnitHeader> {
		var path = heldPath(unitName, cacheKey);
		if (path == null)
			return null;
		var found = try CompilationUnitCodec.readHeader(path) catch (_:haxe.Exception) null;
		return found != null && found.unitName == unitName && found.cacheKey.equals(cacheKey) ? found : null;
	}

	/**
	 * Records that the package of the unit `(unitName, cacheKey)`, which the writable cache holds, compiled whole and gave no
	 * warning under `settings`. A program's build saves a unit of the same key without checking what it does not reach.
	 */
	public function markChecked(unitName:String, cacheKey:UnitDigest, settings:String):Void
		if (writtenSize(unitName, cacheKey) > 0)
			try
				File.saveContent(checkedPath(artifactPath(unitName, cacheKey)), settings)
			catch (_:haxe.Exception) {}

	/** Whether `markChecked` recorded `settings` for the unit where it is held. */
	public function isChecked(unitName:String, cacheKey:UnitDigest, settings:String):Bool {
		var path = heldPath(unitName, cacheKey);
		if (path == null)
			return false;
		var record = checkedPath(path);
		return try FileSystem.exists(record) && File.getContent(record) == settings catch (_:haxe.Exception) false;
	}

	static function checkedPath(artifactPath:String):String
		return artifactPath.substr(0, artifactPath.length - FILE_EXTENSION.length) + CHECKED_EXTENSION;

	/** The bytes the writable cache spends on `(unitName, cacheKey)`: 0 when it does not hold it. */
	public function writtenSize(unitName:String, cacheKey:UnitDigest):Int
		return try FileSystem.stat(artifactPath(unitName, cacheKey)).size catch (_:haxe.Exception) 0;

	/**
	 * Encodes and atomically stores `artifact` under `<cacheRoot>/<unitName>/<cacheKey>.hxcu`
	 * via a sibling temporary file and rename. Returns the final artifact path.
	 */
	public function store(artifact:CompilationUnitArtifact):String {
		var finalPath = artifactPath(artifact.header.unitName, artifact.header.cacheKey);
		var dir = Path.directory(finalPath);
		ensureDirectory(dir);

		var encoded = CompilationUnitCodec.encodeSegments(artifact);
		var tempPath = finalPath + '.tmp.${Std.random(1000000000)}.${Std.random(1000000000)}';
		try {
			var output = File.write(tempPath, true);
			try {
				encoded.writeTo(output);
			} catch (error:haxe.Exception) {
				output.close();
				throw error;
			}
			output.close();
			try {
				FileSystem.rename(tempPath, finalPath);
			} catch (_:haxe.Exception) {
				// On platforms where rename does not overwrite an existing destination (e.g. Windows),
				// replace explicitly and retry once.
				if (FileSystem.exists(finalPath) && !FileSystem.isDirectory(finalPath))
					FileSystem.deleteFile(finalPath);
				FileSystem.rename(tempPath, finalPath);
			}
			return finalPath;
		} catch (error:haxe.Exception) {
			try {
				if (FileSystem.exists(tempPath))
					FileSystem.deleteFile(tempPath);
			} catch (_:haxe.Exception) {}
			throw error;
		}
	}

	/**
	 * Loads and verifies the artifact for `(unitName, expectedKey)`, searching the local writable
	 * `cacheRoot` first and then any configured `readOnlyRoots` in order (ADR 0005 Step 5).
	 * Returns `null` cleanly when the artifact is missing, unreadable, truncated, corrupt,
	 * version-mismatched, or fails unit-name / cache-key / interface-digest verification.
	 */
	public function load(unitName:String, expectedKey:UnitDigest):Null<CompilationUnitArtifact> {
		var local = loadFromPath(artifactPath(unitName, expectedKey), unitName, expectedKey);
		if (local != null)
			return local;
		for (roRoot in readOnlyRoots) {
			var fallback = loadFromPath(artifactPathIn(roRoot, unitName, expectedKey), unitName, expectedKey);
			if (fallback != null)
				return fallback;
		}
		return null;
	}

	/**
	 * Loads and verifies a `.hxcu` artifact directly from `path` (checksum, magic, version, cache key,
	 * and interface digest), without needing to know its cache root. Returns `null` on any error.
	 */
	public static function loadFile(path:String):Null<CompilationUnitArtifact> {
		if (!FileSystem.exists(path) || FileSystem.isDirectory(path))
			return null;
		var bytes:Null<haxe.io.Bytes> = try File.getBytes(path) catch (_:haxe.Exception) null;
		if (bytes == null)
			return null;
		var artifact = CompilationUnitCodec.tryDecode(bytes);
		if (artifact == null)
			return null;
		var expectedKey = computeKey(artifact.header.unitName, artifact.header.compilerVersion,
			artifact.header.targetProfileKey, artifact.header.optionsKey, artifact.header.sourceDigest,
			artifact.header.dependencyInterfaces);
		if (!artifact.header.cacheKey.equals(expectedKey))
			return null;
		if (!artifact.header.interfaceDigest.equals(computeInterfaceDigest(artifact.unitInterface)))
			return null;
		return artifact;
	}

	static function loadFromPath(path:String, unitName:String, expectedKey:UnitDigest):Null<CompilationUnitArtifact> {
		if (!FileSystem.exists(path) || FileSystem.isDirectory(path))
			return null;
		var bytes:Null<haxe.io.Bytes> = try File.getBytes(path) catch (_:haxe.Exception) null;
		if (bytes == null)
			return null;
		var artifact = CompilationUnitCodec.tryDecode(bytes);
		if (artifact == null)
			return null;
		if (artifact.header.unitName != unitName)
			return null;
		if (!artifact.header.cacheKey.equals(expectedKey))
			return null;
		if (!artifact.header.interfaceDigest.equals(computeInterfaceDigest(artifact.unitInterface)))
			return null;
		return artifact;
	}

	/** Removes the cached artifact at `(unitName, cacheKey)` if present. Returns true if a file was deleted. */
	public function remove(unitName:String, cacheKey:UnitDigest):Bool {
		var path = artifactPath(unitName, cacheKey);
		if (!FileSystem.exists(path) || FileSystem.isDirectory(path))
			return false;
		return tryDeleteUnit(path);
	}

	/**
	 * Enforces bounded disk usage across `<cacheRoot>` by evicting the oldest `.hxcu` artifacts:
	 * 1. Per-unit cap: keeps at most `maxEntriesPerUnit` artifacts in each unit directory (oldest by
	 *    `mtime`, with ascending filename tie-break for determinism).
	 * 2. Global byte cap: evicts the oldest remaining artifacts across all units until total size is
	 *    at most `maxTotalBytes`.
	 *
	 * Artifacts matching `keepKeys` (by cache-key hex, `"<unitDir>/<keyHex>"`, filename, or full path)
	 * are never deleted: a build saves no more than fits the byte cap (`CompilationUnitSession.saveUnits`). Temporary files a
	 * killed process left are removed once they are old. Missing or concurrently-removed files are silently ignored so parallel builds
	 * never fail on eviction. Returns the number of `.hxcu` files removed.
	 */
	public function prune(maxEntriesPerUnit:Int = 4, maxTotalBytes:Int = 512 * 1024 * 1024,
			?keepKeys:Map<String, Bool>):Int {
		if (cacheRoot == "" || !FileSystem.exists(cacheRoot) || !FileSystem.isDirectory(cacheRoot))
			return 0;

		var unitDirs:Null<Array<String>> = try FileSystem.readDirectory(cacheRoot) catch (_:haxe.Exception) null;
		if (unitDirs == null)
			return 0;
		unitDirs.sort(Reflect.compare);

		var removed = 0;
		var remaining:Array<PruneEntry> = [];
		var totalBytes = 0.0;

		for (unitDir in unitDirs) {
			var dirPath = Path.join([cacheRoot, unitDir]);
			var isDir = try FileSystem.exists(dirPath)
				&& FileSystem.isDirectory(dirPath) catch (_:haxe.Exception) false;
			if (!isDir)
				continue;

			var files:Null<Array<String>> = try FileSystem.readDirectory(dirPath) catch (_:haxe.Exception) null;
			if (files == null)
				continue;
			var unitEntries:Array<PruneEntry> = [];
			for (fileName in files) {
				if (fileName.indexOf(TEMPORARY_INFIX) > 0) {
					var left = Path.join([dirPath, fileName]);
					var age = try Sys.time() - FileSystem.stat(left).mtime.getTime()
						/ 1000.0 catch (_:haxe.Exception) 0.0;
					if (age > ABANDONED_AFTER_SECONDS)
						tryDeleteFile(left);
					continue;
				}
				if (!StringTools.endsWith(fileName, FILE_EXTENSION))
					continue;
				var fullPath = Path.join([dirPath, fileName]);
				var stat:Null<sys.FileStat> = try {
					if (FileSystem.isDirectory(fullPath)) null else FileSystem.stat(fullPath);
				} catch (_:haxe.Exception) null;
				if (stat == null)
					continue;
				unitEntries.push({
					unitDir: unitDir,
					fileName: fileName,
					path: fullPath,
					mtime: stat.mtime.getTime(),
					size: stat.size,
					protected: isProtectedKey(keepKeys, unitDir, fileName, fullPath)
				});
			}

			if (unitEntries.length == 0)
				continue;

			unitEntries.sort(comparePruneEntries);

			var unitCount = unitEntries.length;
			for (entry in unitEntries) {
				if (maxEntriesPerUnit >= 0 && unitCount > maxEntriesPerUnit && !entry.protected) {
					if (tryDeleteUnit(entry.path))
						removed++;
					unitCount--;
					continue;
				}
				remaining.push(entry);
				totalBytes += entry.size;
			}
		}

		if (maxTotalBytes >= 0 && totalBytes > maxTotalBytes) {
			remaining.sort(comparePruneEntries);
			for (entry in remaining) {
				if (totalBytes <= maxTotalBytes)
					break;
				if (entry.protected)
					continue;
				if (tryDeleteUnit(entry.path))
					removed++;
				totalBytes -= entry.size;
			}
		}

		return removed;
	}

	static function isProtectedKey(keepKeys:Null<Map<String, Bool>>, unitDir:String, fileName:String,
			fullPath:String):Bool {
		if (keepKeys == null)
			return false;
		var keyHex = fileName.substr(0, fileName.length - FILE_EXTENSION.length);
		return keepKeys.exists(keyHex) || keepKeys.exists(unitDir + "/" + keyHex) || keepKeys.exists(fileName)
			|| keepKeys.exists(fullPath);
	}

	static function comparePruneEntries(left:PruneEntry, right:PruneEntry):Int {
		if (left.mtime != right.mtime)
			return left.mtime < right.mtime ? -1 : 1;
		var unitCmp = Reflect.compare(left.unitDir, right.unitDir);
		if (unitCmp != 0)
			return unitCmp;
		return Reflect.compare(left.fileName, right.fileName);
	}

	/** Deletes the unit in the file `path` and what is recorded of it. */
	static function tryDeleteUnit(path:String):Bool {
		tryDeleteFile(checkedPath(path));
		return tryDeleteFile(path);
	}

	static function tryDeleteFile(path:String):Bool {
		return try {
			if (!FileSystem.exists(path) || FileSystem.isDirectory(path))
				return false;
			FileSystem.deleteFile(path);
			true;
		} catch (_:haxe.Exception) false;
	}

	static function feedDigest(digest:WideDigest, value:UnitDigest):Void
		digest.digest(value.first, value.second, value.third, value.fourth);

	static function feedNamedBlobs(digest:WideDigest, blobs:Array<NamedBlob>):Void {
		var sorted = CompilationUnitArtifact.sortNamedBlobs(blobs);
		digest.int(sorted.length);
		for (blob in sorted) {
			digest.string(blob.name);
			digest.bytes(blob.bytes);
		}
	}

	static function sanitizeUnitName(unitName:String):String {
		if (unitName == "" || unitName == "." || unitName == "..")
			return "_unit";
		var buf = new StringBuf();
		for (i in 0...unitName.length) {
			var code = StringTools.fastCodeAt(unitName, i);
			var safe = (code >= 48 && code <= 57) // 0-9
				|| (code >= 65 && code <= 90) // A-Z
				|| (code >= 97 && code <= 122) // a-z
				|| code == 45 // -
				|| code == 46 // .
				|| code == 95; // _
			buf.addChar(safe ? code : 95);
		}
		var result = buf.toString();
		return result == "." || result == ".." ? "_unit" : result;
	}

	static function ensureDirectory(dir:String):Void {
		if (dir == "" || FileSystem.exists(dir))
			return;
		var parent = Path.directory(dir);
		if (parent != "" && parent != dir && !FileSystem.exists(parent))
			ensureDirectory(parent);
		if (!FileSystem.exists(dir))
			try FileSystem.createDirectory(dir) catch (_:haxe.Exception) {
				if (!FileSystem.exists(dir))
					FileSystem.createDirectory(dir);
			}
	}
}
