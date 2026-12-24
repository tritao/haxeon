package compiler.modules;

import compiler.modules.CompilationUnitArtifact.ExportedModuleInterface;
import compiler.modules.CompilationUnitArtifact.UnitDependencyInterface;
import compiler.modules.CompilationUnitArtifact.UnitDigest;
import compiler.modules.UnitSelector.RequiredFunctions;
import compiler.query.QueryStore.StoredQueries;
import haxe.io.Bytes;
import portable.WideDigest;

/** Decoded summary of a module's exported outline from `ExportedModuleInterface.outlineBytes`. */
typedef ExportedOutlineSummary = {
	final dependencies:Array<String>;
	final resolutionReads:Array<Int>;
	final classes:Array<String>;
	final resolvableClasses:Array<String>;
	final resolvableEnums:Array<String>;
	final entryPoint:String;
	final offeredKey:String;
}

/** A validated compilation unit artifact paired with the `StoredQueries` payload that seeds a fresh `Compiler`. */
typedef LoadedCompilationUnit = {
	final artifact:CompilationUnitArtifact;
	final stored:StoredQueries;
}

/**
 * Loads and validates cached `CompilationUnitArtifact` entries from `CompilationUnitCache` and
 * materializes them as `StoredQueries` for fresh `Compiler` sessions (ADR 0005 Migration Step 2).
 *
 * On any cache miss, key mismatch, version mismatch, or corrupted/incomplete payload, every method
 * returns `null` cleanly so the caller falls back to compiling from source.
 */
class CompilationUnitLoader {
	/**
	 * The `StoredQueries` that start a fresh `Compiler` from the validated `units`, whose segments load together: each holds its
	 * own package's modules, and the build makes what their code uses and none of them holds. Null for none.
	 */
	public static function seed(units:Array<CompilationUnitArtifact>, shifted:Bool = false):Null<StoredQueries> {
		var segments:Array<Bytes> = [], required:Array<RequiredFunctions> = [];
		for (unit in units) {
			var segment = extractSegmentBytes(unit);
			if (segment == null)
				continue;
			segments.push(segment);
			for (needed in unit.tables.requiredFunctions)
				required.push(needed);
		}
		return segments.length == 0 ? null
			: new StoredQueries(CompilationUnitBuilder.STORE_IDENTITY_PREFIX, segments, shifted, true, required);
	}

	/**
	 * Looks up and validates the cached artifact for `(unitName, compilerVersion, targetProfileKey,
	 * optionsKey, sourceDigest, dependencyInterfaces)` in `cache`.
	 * Returns `null` on cache miss, key/header mismatch, integrity failure, or missing unit segment.
	 */
	public static function load(cache:CompilationUnitCache, unitName:String, compilerVersion:String,
			targetProfileKey:String, optionsKey:String, sourceDigest:UnitDigest,
			dependencyInterfaces:Array<UnitDependencyInterface>):Null<CompilationUnitArtifact> {
		var expectedKey = CompilationUnitCache.computeKey(unitName, compilerVersion, targetProfileKey, optionsKey,
			sourceDigest, dependencyInterfaces);
		var artifact = cache.load(unitName, expectedKey);
		if (artifact == null)
			return null;
		if (!matchesHeader(artifact, unitName, compilerVersion, targetProfileKey, optionsKey, sourceDigest,
			dependencyInterfaces, expectedKey))
			return null;
		if (extractSegmentBytes(artifact) == null)
			return null;
		return artifact;
	}

	/**
	 * Extracts the self-contained `StoredQueries` payload from a validated `CompilationUnitArtifact`
	 * so a fresh `Compiler` can restore the unit's outlines, typed module records, and IR directly
	 * without re-parsing or re-typing the unit's modules.
	 */
	public static function toStoredQueries(artifact:CompilationUnitArtifact,
			shifted:Bool = false):Null<StoredQueries> {
		var segmentBytes = extractSegmentBytes(artifact);
		if (segmentBytes == null)
			return null;
		var header = artifact.header;
		var identity = CompilationUnitBuilder.storeIdentityFor(header.unitName, header.compilerVersion,
			header.targetProfileKey, header.optionsKey);
		return new StoredQueries(identity, [segmentBytes], shifted, false, artifact.tables.requiredFunctions);
	}

	/**
	 * Looks up, validates, and converts a cached compilation unit into a `LoadedCompilationUnit`
	 * ready to seed a fresh `Compiler` session. Returns `null` on miss or validation failure.
	 */
	public static function loadStoredQueries(cache:CompilationUnitCache, unitName:String, compilerVersion:String,
			targetProfileKey:String, optionsKey:String, sourceDigest:UnitDigest,
			dependencyInterfaces:Array<UnitDependencyInterface>,
			shifted:Bool = false):Null<LoadedCompilationUnit> {
		var artifact = load(cache, unitName, compilerVersion, targetProfileKey, optionsKey, sourceDigest,
			dependencyInterfaces);
		if (artifact == null)
			return null;
		var stored = toStoredQueries(artifact, shifted);
		if (stored == null)
			return null;
		return {artifact: artifact, stored: stored};
	}

	/** Decodes the persisted outline summary stored in `exported.outlineBytes`, or returns `null`. */
	public static function decodeOutlineSummary(exported:ExportedModuleInterface):Null<ExportedOutlineSummary> {
		var bytes = exported.outlineBytes;
		if (bytes.length == 0)
			return null;
		var pos = 0;
		var end = bytes.length;
		function readInt():Null<Int> {
			if (end - pos < 4)
				return null;
			var value = bytes.getInt32(pos);
			pos += 4;
			return value;
		}
		function readText():Null<String> {
			var len = readInt();
			if (len == null || len < 0 || end - pos < len)
				return null;
			var value = len == 0 ? "" : bytes.getString(pos, len);
			pos += len;
			return value;
		}
		function readStrings():Null<Array<String>> {
			var count = readInt();
			if (count == null || count < 0)
				return null;
			var out:Array<String> = [];
			for (_ in 0...count) {
				var s = readText();
				if (s == null)
					return null;
				out.push(s);
			}
			return out;
		}
		var dependencies = readStrings();
		if (dependencies == null)
			return null;
		var readCount = readInt();
		if (readCount == null || readCount < 0)
			return null;
		var resolutionReads:Array<Int> = [];
		for (_ in 0...readCount) {
			var r = readInt();
			if (r == null)
				return null;
			resolutionReads.push(r);
		}
		var classes = readStrings();
		var resolvableClasses = readStrings();
		var resolvableEnums = readStrings();
		var entryPoint = readText();
		if (classes == null || resolvableClasses == null || resolvableEnums == null || entryPoint == null)
			return null;
		var offeredKey = readText();
		if (offeredKey == null || end - pos != 8)
			return null;
		return {
			dependencies: dependencies,
			resolutionReads: resolutionReads,
			classes: classes,
			resolvableClasses: resolvableClasses,
			resolvableEnums: resolvableEnums,
			entryPoint: entryPoint,
			offeredKey: offeredKey
		};
	}

	public static function extractSegmentBytes(artifact:CompilationUnitArtifact):Null<Bytes> {
		for (blob in artifact.implementation.irPayloads)
			if (blob.name == CompilationUnitBuilder.QUERY_SEGMENT_BLOB && blob.bytes.length > 0)
				return blob.bytes;
		return null;
	}

	static function matchesHeader(artifact:CompilationUnitArtifact, unitName:String, compilerVersion:String,
			targetProfileKey:String, optionsKey:String, sourceDigest:UnitDigest,
			dependencyInterfaces:Array<UnitDependencyInterface>, expectedKey:UnitDigest):Bool {
		var header = artifact.header;
		if (header.unitName != unitName || header.compilerVersion != compilerVersion
			|| header.targetProfileKey != targetProfileKey || header.optionsKey != optionsKey
			|| !header.sourceDigest.equals(sourceDigest) || !header.cacheKey.equals(expectedKey))
			return false;
		var expectedDeps = CompilationUnitArtifact.sortDependencyInterfaces(dependencyInterfaces);
		if (header.dependencyInterfaces.length != expectedDeps.length)
			return false;
		for (i in 0...expectedDeps.length) {
			var left = header.dependencyInterfaces[i];
			var right = expectedDeps[i];
			if (left.unitName != right.unitName || !left.interfaceDigest.equals(right.interfaceDigest))
				return false;
		}
		return true;
	}
}
