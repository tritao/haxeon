package compiler.modules;

import compiler.core.WideDigest;
import compiler.modules.UnitSelector.RequiredFunctions;
import std.bytes.Bytes;
import std.text.StringBuilder;

/**
 * A 128-bit content digest (matching `WideDigest`'s four 32-bit lanes) used for source digests,
 * unit interface digests, and content-addressed compilation-unit cache keys (ADR 0005 §2–§3).
 */
class UnitDigest {
	static inline final HEX_CHARS = "0123456789abcdef";

	public final first:Int;
	public final second:Int;
	public final third:Int;
	public final fourth:Int;

	public function new(first:Int, second:Int, third:Int, fourth:Int) {
		this.first = first;
		this.second = second;
		this.third = third;
		this.fourth = fourth;
	}

	/** Captures a finished `WideDigest` as an immutable `UnitDigest`. */
	public static inline function ofWideDigest(digest:WideDigest):UnitDigest
		return new UnitDigest(digest.first, digest.second, digest.third, digest.fourth);

	/** Computes a 128-bit digest of `bytes`. */
	public static function ofBytes(bytes:Bytes):UnitDigest {
		var digest = new WideDigest();
		digest.bytes(bytes);
		digest.finish();
		return ofWideDigest(digest);
	}

	/** Computes a 128-bit digest of `text`. */
	public static function ofString(text:String):UnitDigest {
		var digest = new WideDigest();
		digest.string(text);
		digest.finish();
		return ofWideDigest(digest);
	}

	/** Parses a 32-character lowercase or uppercase hexadecimal digest string, or returns null when invalid. */
	public static function fromHex(hex:String):Null<UnitDigest> {
		if (hex.byteLength() != 32)
			return null;
		var first = parseHex32(hex, 0);
		if (first == null)
			return null;
		var second = parseHex32(hex, 8);
		if (second == null)
			return null;
		var third = parseHex32(hex, 16);
		if (third == null)
			return null;
		var fourth = parseHex32(hex, 24);
		if (fourth == null)
			return null;
		return new UnitDigest(first, second, third, fourth);
	}

	/** Lowercase 32-character hexadecimal representation suitable for content-addressed filenames. */
	public function toHex():String {
		var buf = new StringBuilder();
		appendHex32(buf, first);
		appendHex32(buf, second);
		appendHex32(buf, third);
		appendHex32(buf, fourth);
		return buf.toString();
	}

	public inline function equals(other:UnitDigest):Bool
		return first == other.first && second == other.second && third == other.third && fourth == other.fourth;

	/** Deterministic total order across 128-bit digests (unsigned lane comparison). */
	public static function compare(left:UnitDigest, right:UnitDigest):Int {
		var cmp = compareUnsigned32(left.first, right.first);
		if (cmp != 0)
			return cmp;
		cmp = compareUnsigned32(left.second, right.second);
		if (cmp != 0)
			return cmp;
		cmp = compareUnsigned32(left.third, right.third);
		if (cmp != 0)
			return cmp;
		return compareUnsigned32(left.fourth, right.fourth);
	}

	static inline function compareUnsigned32(a:Int, b:Int):Int {
		if (a == b)
			return 0;
		var aHigh = (a >>> 16) & 0xFFFF;
		var bHigh = (b >>> 16) & 0xFFFF;
		if (aHigh != bHigh)
			return aHigh < bHigh ? -1 : 1;
		var aLow = a & 0xFFFF;
		var bLow = b & 0xFFFF;
		return aLow < bLow ? -1 : 1;
	}

	static function appendHex32(buf:StringBuilder, value:Int):Void {
		var shift = 28;
		while (shift >= 0) {
			buf.appendChar(HEX_CHARS.utf8Bytes().get((value >>> shift) & 0xF));
			shift -= 4;
		}
	}

	static function parseHex32(hex:String, offset:Int):Null<Int> {
		var value = 0;
		for (i in 0...8) {
			var code = hex.utf8Bytes().get(offset + i);
			var nibble:Int;
			if (code >= 48 && code <= 57)
				nibble = code - 48;
			else if (code >= 97 && code <= 102)
				nibble = code - 87;
			else if (code >= 65 && code <= 70)
				nibble = code - 55;
			else
				return null;
			value = (value << 4) | nibble;
		}
		return value;
	}
}

/** A dependency unit's name and its interface digest (never its implementation digest). */
typedef UnitDependencyInterface = {
	final unitName:String;
	final interfaceDigest:UnitDigest;
}

/** A named 128-bit digest entry (e.g. declaration digest within an exported module). */
typedef NamedDigest = {
	final name:String;
	final digest:UnitDigest;
}

/** A named exported signature entry. */
typedef ExportedSignature = {
	final name:String;
	final signature:String;
}

/** A named opaque binary payload (generic definitions, inline bodies, pass summaries, IR, or lowered code). */
typedef NamedBlob = {
	final name:String;
	final bytes:Bytes;
}

/** Exported interface of one module belonging to a compilation unit. */
typedef ExportedModuleInterface = {
	final moduleName:String;
	final outlineDigest:UnitDigest;
	final declarationDigests:Array<NamedDigest>;
	final signatures:Array<ExportedSignature>;
	final outlineBytes:Bytes;
}

/** A `(type, operation)` provider entry declared by a compilation unit (ADR 0003 §13, ADR 0005 §2.3). */
typedef ProviderEntry = {
	final typeName:String;
	final operation:String;
}

/** Classification of a reachability root exported by a compilation unit (ADR 0005 §2.3). */
enum abstract RootKind(Int) to Int {
	var Keep = 0;
	var Expose = 1;
	var StaticInitializer = 2;
	var NativeCallback = 3;

	public static function fromInt(tag:Int):Null<RootKind>
		return switch tag {
			case 0: Keep;
			case 1: Expose;
			case 2: StaticInitializer;
			case 3: NativeCallback;
			case _: null;
		};
}

/** A reachability root entry in the tables section. */
typedef RootEntry = {
	final kind:RootKind;
	final symbol:String;
}

/** A native function required by a compilation unit. */
typedef RequiredNativeEntry = {
	final name:String;
	final library:String;
	final symbol:String;
}

/**
 * Header of a persistent compilation unit artifact (ADR 0005 §2–§3).
 * Carries provenance inputs, dependency interface digests, the unit's own interface digest,
 * and the derived content-addressed cache key.
 */
class CompilationUnitHeader {
	public final unitName:String;
	public final compilerVersion:String;
	public final targetProfileKey:String;
	public final optionsKey:String;
	public final sourceDigest:UnitDigest;
	public final dependencyInterfaces:Array<UnitDependencyInterface>;
	public final interfaceDigest:UnitDigest;
	public final cacheKey:UnitDigest;

	public function new(unitName:String, compilerVersion:String, targetProfileKey:String, optionsKey:String,
			sourceDigest:UnitDigest, dependencyInterfaces:Array<UnitDependencyInterface>, interfaceDigest:UnitDigest,
			cacheKey:UnitDigest) {
		this.unitName = unitName;
		this.compilerVersion = compilerVersion;
		this.targetProfileKey = targetProfileKey;
		this.optionsKey = optionsKey;
		this.sourceDigest = sourceDigest;
		this.dependencyInterfaces = CompilationUnitArtifact.sortDependencyInterfaces(dependencyInterfaces);
		this.interfaceDigest = interfaceDigest;
		this.cacheKey = cacheKey;
	}

	public function equals(other:CompilationUnitHeader):Bool {
		if (unitName != other.unitName || compilerVersion != other.compilerVersion
			|| targetProfileKey != other.targetProfileKey || optionsKey != other.optionsKey
			|| !sourceDigest.equals(other.sourceDigest) || !interfaceDigest.equals(other.interfaceDigest)
			|| !cacheKey.equals(other.cacheKey))
			return false;
		if (dependencyInterfaces.length != other.dependencyInterfaces.length)
			return false;
		for (i in 0...dependencyInterfaces.length) {
			var left = dependencyInterfaces[i], right = other.dependencyInterfaces[i];
			if (left.unitName != right.unitName || !left.interfaceDigest.equals(right.interfaceDigest))
				return false;
		}
		return true;
	}
}

/**
 * Interface section of a compilation unit artifact (ADR 0005 §2.1): exported module outlines,
 * declaration digests, signatures, generic definitions, inlineable bodies, and pass summaries.
 * Has its own deterministic `interfaceDigest` so implementation-only edits preserve dependents' cache keys.
 */
class CompilationUnitInterface {
	public final modules:Array<ExportedModuleInterface>;
	public final genericDefinitions:Array<NamedBlob>;
	public final inlineBodies:Array<NamedBlob>;
	public final passSummaries:Array<NamedBlob>;

	public function new(modules:Array<ExportedModuleInterface>, genericDefinitions:Array<NamedBlob>,
			inlineBodies:Array<NamedBlob>, passSummaries:Array<NamedBlob>) {
		this.modules = CompilationUnitArtifact.sortModules(modules);
		this.genericDefinitions = CompilationUnitArtifact.sortNamedBlobs(genericDefinitions);
		this.inlineBodies = CompilationUnitArtifact.sortNamedBlobs(inlineBodies);
		this.passSummaries = CompilationUnitArtifact.sortNamedBlobs(passSummaries);
	}

	public function equals(other:CompilationUnitInterface):Bool {
		if (modules.length != other.modules.length)
			return false;
		for (i in 0...modules.length)
			if (!CompilationUnitArtifact.sameModuleInterface(modules[i], other.modules[i]))
				return false;
		return CompilationUnitArtifact.sameNamedBlobs(genericDefinitions, other.genericDefinitions)
			&& CompilationUnitArtifact.sameNamedBlobs(inlineBodies, other.inlineBodies)
			&& CompilationUnitArtifact.sameNamedBlobs(passSummaries, other.passSummaries);
	}
}

/**
 * Implementation section of a compilation unit artifact (ADR 0005 §2.2):
 * relocatable IR payloads and lowered backend unit payloads keyed by module/function name.
 */
class CompilationUnitImplementation {
	/** During capture the query segment can go straight to disk. Only a reader needs contiguous bytes. */
	@:allow(compiler.modules.CompilationUnitCodec)
	var segment:Null<{name:String, bytes:std.bytes.SegmentedBytes}>;
	final payloads:Array<NamedBlob>;

	public var irPayloads(get, never):Array<NamedBlob>;

	public final loweredPayloads:Array<NamedBlob>;

	public function new(irPayloads:Array<NamedBlob>, loweredPayloads:Array<NamedBlob>) {
		payloads = CompilationUnitArtifact.sortNamedBlobs(irPayloads);
		this.loweredPayloads = CompilationUnitArtifact.sortNamedBlobs(loweredPayloads);
	}

	public static function fromSegment(name:String, bytes:std.bytes.SegmentedBytes):CompilationUnitImplementation {
		var result = new CompilationUnitImplementation([], []);
		result.segment = {name: name, bytes: bytes};
		return result;
	}

	function get_irPayloads():Array<NamedBlob> {
		var held = segment;
		if (held != null) {
			payloads.push({name: held.name, bytes: held.bytes.toBytes()});
			segment = null;
		}
		return payloads;
	}

	public function equals(other:CompilationUnitImplementation):Bool
		return CompilationUnitArtifact.sameNamedBlobs(irPayloads, other.irPayloads)
			&& CompilationUnitArtifact.sameNamedBlobs(loweredPayloads, other.loweredPayloads);
}

/**
 * Tables section of a compilation unit artifact (ADR 0005 §2.3):
 * providers `(type, operation)`, reachability roots, required natives, used runtime modules, and the functions
 * of other units its code uses.
 */
class CompilationUnitTables {
	public final providers:Array<ProviderEntry>;
	public final roots:Array<RootEntry>;
	public final requiredNatives:Array<RequiredNativeEntry>;
	public final runtimeModules:Array<String>;

	/** What the unit's code uses of modules it does not hold (`UnitSelection.required`). */
	public final requiredFunctions:Array<RequiredFunctions>;

	public function new(providers:Array<ProviderEntry>, roots:Array<RootEntry>,
			requiredNatives:Array<RequiredNativeEntry>, runtimeModules:Array<String>,
			requiredFunctions:Array<RequiredFunctions>) {
		this.providers = CompilationUnitArtifact.sortProviders(providers);
		this.roots = CompilationUnitArtifact.sortRoots(roots);
		this.requiredNatives = CompilationUnitArtifact.sortRequiredNatives(requiredNatives);
		this.runtimeModules = CompilationUnitArtifact.sortStrings(runtimeModules);
		this.requiredFunctions = CompilationUnitArtifact.sortRequiredFunctions(requiredFunctions);
	}

	public function equals(other:CompilationUnitTables):Bool {
		if (providers.length != other.providers.length || roots.length != other.roots.length
			|| requiredNatives.length != other.requiredNatives.length
			|| runtimeModules.length != other.runtimeModules.length
			|| requiredFunctions.length != other.requiredFunctions.length)
			return false;
		for (i in 0...providers.length)
			if (providers[i].typeName != other.providers[i].typeName
				|| providers[i].operation != other.providers[i].operation)
				return false;
		for (i in 0...roots.length)
			if (roots[i].kind != other.roots[i].kind || roots[i].symbol != other.roots[i].symbol)
				return false;
		for (i in 0...requiredNatives.length)
			if (requiredNatives[i].name != other.requiredNatives[i].name
				|| requiredNatives[i].library != other.requiredNatives[i].library
				|| requiredNatives[i].symbol != other.requiredNatives[i].symbol)
				return false;
		for (i in 0...runtimeModules.length)
			if (runtimeModules[i] != other.runtimeModules[i])
				return false;
		for (i in 0...requiredFunctions.length) {
			var functions = requiredFunctions[i].functions, others = other.requiredFunctions[i].functions;
			if (requiredFunctions[i].module != other.requiredFunctions[i].module || functions.length != others.length)
				return false;
			for (j in 0...functions.length)
				if (functions[j] != others[j])
					return false;
		}
		return true;
	}
}

/**
 * A versioned, deterministic compilation unit artifact (ADR 0005 §2–§3).
 * All collections are canonically sorted on construction so equal logical inputs always produce
 * identical digests and byte-identical binary encodings.
 */
class CompilationUnitArtifact {
	/** Wire-format magic `"HXCU"` in little-endian 32-bit word form. */
	public static inline final MAGIC = 0x55435848;

	/** Current wire-format version for compilation unit artifacts. */
	public static inline final FORMAT_VERSION = 2;

	public final header:CompilationUnitHeader;
	public final unitInterface:CompilationUnitInterface;
	public final implementation:CompilationUnitImplementation;
	public final tables:CompilationUnitTables;

	public function new(header:CompilationUnitHeader, unitInterface:CompilationUnitInterface,
			implementation:CompilationUnitImplementation, tables:CompilationUnitTables) {
		this.header = header;
		this.unitInterface = unitInterface;
		this.implementation = implementation;
		this.tables = tables;
	}

	/**
	 * Constructs a complete artifact, automatically computing `interfaceDigest` from `unitInterface`
	 * and `cacheKey` from the header inputs and dependency interface digests.
	 */
	public static function create(unitName:String, compilerVersion:String, targetProfileKey:String, optionsKey:String,
			sourceDigest:UnitDigest, dependencyInterfaces:Array<UnitDependencyInterface>,
			unitInterface:CompilationUnitInterface, implementation:CompilationUnitImplementation,
			tables:CompilationUnitTables):CompilationUnitArtifact {
		var interfaceDigest = CompilationUnitCache.computeInterfaceDigest(unitInterface);
		var cacheKey = CompilationUnitCache.computeKey(unitName, compilerVersion, targetProfileKey, optionsKey,
			sourceDigest, dependencyInterfaces);
		var header = new CompilationUnitHeader(unitName, compilerVersion, targetProfileKey, optionsKey, sourceDigest,
			dependencyInterfaces, interfaceDigest, cacheKey);
		return new CompilationUnitArtifact(header, unitInterface, implementation, tables);
	}

	public function equals(other:CompilationUnitArtifact):Bool
		return header.equals(other.header) && unitInterface.equals(other.unitInterface)
			&& implementation.equals(other.implementation) && tables.equals(other.tables);

	public static function sortDependencyInterfaces(items:Array<UnitDependencyInterface>):Array<UnitDependencyInterface> {
		var sorted = items.copy();
		sorted.sort((left, right) -> {
			var cmp = std.Comparison.compare(left.unitName, right.unitName);
			return cmp != 0 ? cmp : UnitDigest.compare(left.interfaceDigest, right.interfaceDigest);
		});
		return sorted;
	}

	public static function sortModules(items:Array<ExportedModuleInterface>):Array<ExportedModuleInterface> {
		var sorted:Array<ExportedModuleInterface> = [
			for (item in items)
				{
					moduleName: item.moduleName,
					outlineDigest: item.outlineDigest,
					declarationDigests: sortNamedDigests(item.declarationDigests),
					signatures: sortSignatures(item.signatures),
					outlineBytes: item.outlineBytes
				}
		];
		sorted.sort((left, right) -> std.Comparison.compare(left.moduleName, right.moduleName));
		return sorted;
	}

	public static function sortNamedDigests(items:Array<NamedDigest>):Array<NamedDigest> {
		var sorted = items.copy();
		sorted.sort((left, right) -> {
			var cmp = std.Comparison.compare(left.name, right.name);
			return cmp != 0 ? cmp : UnitDigest.compare(left.digest, right.digest);
		});
		return sorted;
	}

	public static function sortSignatures(items:Array<ExportedSignature>):Array<ExportedSignature> {
		var sorted = items.copy();
		sorted.sort((left, right) -> {
			var cmp = std.Comparison.compare(left.name, right.name);
			return cmp != 0 ? cmp : std.Comparison.compare(left.signature, right.signature);
		});
		return sorted;
	}

	public static function sortRequiredFunctions(items:Array<RequiredFunctions>):Array<RequiredFunctions> {
		var sorted:Array<RequiredFunctions> = [
			for (item in items) {module: item.module, functions: sortStrings(item.functions)}
		];
		sorted.sort((left, right) -> std.Comparison.compare(left.module, right.module));
		return sorted;
	}

	public static function sortNamedBlobs(items:Array<NamedBlob>):Array<NamedBlob> {
		var sorted = items.copy();
		sorted.sort((left, right) -> {
			var cmp = std.Comparison.compare(left.name, right.name);
			return cmp != 0 ? cmp : left.bytes.compare(right.bytes);
		});
		return sorted;
	}

	public static function sortProviders(items:Array<ProviderEntry>):Array<ProviderEntry> {
		var sorted = items.copy();
		sorted.sort((left, right) -> {
			var cmp = std.Comparison.compare(left.typeName, right.typeName);
			return cmp != 0 ? cmp : std.Comparison.compare(left.operation, right.operation);
		});
		return sorted;
	}

	public static function sortRoots(items:Array<RootEntry>):Array<RootEntry> {
		var sorted = items.copy();
		sorted.sort((left, right) -> {
			var leftKind:Int = left.kind;
			var rightKind:Int = right.kind;
			var cmp = leftKind < rightKind ? -1 : leftKind > rightKind ? 1 : 0;
			return cmp != 0 ? cmp : std.Comparison.compare(left.symbol, right.symbol);
		});
		return sorted;
	}

	public static function sortRequiredNatives(items:Array<RequiredNativeEntry>):Array<RequiredNativeEntry> {
		var sorted = items.copy();
		sorted.sort((left, right) -> {
			var cmp = std.Comparison.compare(left.name, right.name);
			if (cmp != 0)
				return cmp;
			cmp = std.Comparison.compare(left.library, right.library);
			return cmp != 0 ? cmp : std.Comparison.compare(left.symbol, right.symbol);
		});
		return sorted;
	}

	public static function sortStrings(items:Array<String>):Array<String> {
		var sorted = items.copy();
		std.Comparison.sort(sorted);
		return sorted;
	}

	public static function sameBytes(left:Bytes, right:Bytes):Bool
		return left.length == right.length && left.compare(right) == 0;

	public static function sameNamedBlobs(left:Array<NamedBlob>, right:Array<NamedBlob>):Bool {
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i].name != right[i].name || !sameBytes(left[i].bytes, right[i].bytes))
				return false;
		return true;
	}

	public static function sameModuleInterface(left:ExportedModuleInterface, right:ExportedModuleInterface):Bool {
		if (left.moduleName != right.moduleName || !left.outlineDigest.equals(right.outlineDigest)
			|| !sameBytes(left.outlineBytes, right.outlineBytes)
			|| left.declarationDigests.length != right.declarationDigests.length
			|| left.signatures.length != right.signatures.length)
			return false;
		for (i in 0...left.declarationDigests.length) {
			var ld = left.declarationDigests[i], rd = right.declarationDigests[i];
			if (ld.name != rd.name || !ld.digest.equals(rd.digest))
				return false;
		}
		for (i in 0...left.signatures.length) {
			var ls = left.signatures[i], rs = right.signatures[i];
			if (ls.name != rs.name || ls.signature != rs.signature)
				return false;
		}
		return true;
	}
}
