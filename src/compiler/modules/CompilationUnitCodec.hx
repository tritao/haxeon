package compiler.modules;

import compiler.modules.CompilationUnitArtifact.CompilationUnitHeader;
import compiler.modules.CompilationUnitArtifact.CompilationUnitImplementation;
import compiler.modules.CompilationUnitArtifact.CompilationUnitInterface;
import compiler.modules.CompilationUnitArtifact.CompilationUnitTables;
import compiler.modules.CompilationUnitArtifact.ExportedModuleInterface;
import compiler.modules.CompilationUnitArtifact.ExportedSignature;
import compiler.modules.CompilationUnitArtifact.NamedBlob;
import compiler.modules.CompilationUnitArtifact.NamedDigest;
import compiler.modules.CompilationUnitArtifact.ProviderEntry;
import compiler.modules.CompilationUnitArtifact.RequiredNativeEntry;
import compiler.modules.CompilationUnitArtifact.RootEntry;
import compiler.modules.CompilationUnitArtifact.RootKind;
import compiler.modules.CompilationUnitArtifact.UnitDependencyInterface;
import compiler.modules.CompilationUnitArtifact.UnitDigest;
import compiler.modules.UnitSelector.RequiredFunctions;
import compiler.query.QueryStore.SegmentChecksum;
import haxe.io.Bytes;
import portable.io.ByteSink;
import portable.io.SegmentedBytes;

/** Thrown by `CompilationUnitCodec.decode` when an artifact's bytes are malformed, truncated, or fail verification. */
class CompilationUnitCodecError extends haxe.Exception {}

private typedef SectionSpan = {
	final offset:Int;
	final length:Int;
}

private typedef ValidatedFrame = {
	final sections:Array<SectionSpan>;
}

/**
 * Deterministic binary encoder and decoder for `CompilationUnitArtifact` (ADR 0005 §2).
 *
 * Wire layout:
 * 1. Prologue (`PROLOGUE_SIZE` = 24 bytes):
 *    - `MAGIC` (`"HXCU"`, little-endian `0x55435848`)
 *    - `VERSION` (`CompilationUnitArtifact.FORMAT_VERSION`)
 *    - `checksumFirst`, `checksumSecond`: `SegmentChecksum` of all bytes after the prologue
 *    - `payloadLength`: byte length after the prologue
 *    - `sectionCount`: `4` (Header, Interface, Implementation, Tables)
 * 2. Section directory (`sectionCount * 8` bytes): `(offset, length)` pairs in little-endian `Int32`.
 * 3. Section bodies: Header, Interface, Implementation, Tables.
 *
 * All collections are canonically sorted on encode so equal logical artifacts always produce byte-identical output.
 */
class CompilationUnitCodec {
	public static inline final MAGIC = CompilationUnitArtifact.MAGIC;
	public static inline final VERSION = CompilationUnitArtifact.FORMAT_VERSION;
	public static inline final PROLOGUE_SIZE = 24;
	public static inline final SECTION_HEADER = 0;
	public static inline final SECTION_INTERFACE = 1;
	public static inline final SECTION_IMPLEMENTATION = 2;
	public static inline final SECTION_TABLES = 3;
	public static inline final SECTION_COUNT = 4;

	/** Encodes `artifact` into deterministic binary wire format with a `SegmentChecksum` prologue. */
	public static function encode(artifact:CompilationUnitArtifact):Bytes
		return encodeSegments(artifact).flatten();

	/** Borrow the artifact's blobs until the synchronous file write or flatten completes. */
	@:allow(compiler.modules.CompilationUnitCache)
	static function encodeSegments(artifact:CompilationUnitArtifact):SegmentedBytes {
		var sections = [
			encodeHeaderSection(artifact.header),
			encodeInterfaceSection(artifact.unitInterface),
			encodeImplementationSection(artifact.implementation),
			encodeTablesSection(artifact.tables)
		];
		var header = Bytes.alloc(PROLOGUE_SIZE + SECTION_COUNT * 8);
		var dirPos = PROLOGUE_SIZE, bodyPos = header.length;
		for (section in sections) {
			header.setInt32(dirPos, bodyPos);
			header.setInt32(dirPos + 4, section.length);
			dirPos += 8;
			bodyPos += section.length;
		}
		header.setInt32(0, MAGIC);
		header.setInt32(4, VERSION);
		header.setInt32(16, bodyPos - PROLOGUE_SIZE);
		header.setInt32(20, SECTION_COUNT);

		var sum = new SegmentChecksum();
		sum.add(header, PROLOGUE_SIZE, header.length - PROLOGUE_SIZE);
		for (section in sections)
			for (i in 0...section.segmentCount)
				sum.add(section.segmentBytes(i), 0, section.segmentLength(i));
		var checksum = sum.finish();
		header.setInt32(8, checksum.first);
		header.setInt32(12, checksum.second);

		var result = new ByteSink();
		result.write(header);
		for (section in sections)
			result.appendSegments(section);
		return result.finish();
	}

	/**
	 * Decodes `bytes` into a `CompilationUnitArtifact`, validating magic, version, length, checksum,
	 * and section boundaries. Throws `CompilationUnitCodecError` on any violation.
	 */
	public static function decode(bytes:Bytes):CompilationUnitArtifact {
		var frame = validateFrame(bytes);
		var header = decodeHeaderSection(bytes, frame.sections[SECTION_HEADER]);
		var unitInterface = decodeInterfaceSection(bytes, frame.sections[SECTION_INTERFACE]);
		var implementation = decodeImplementationSection(bytes, frame.sections[SECTION_IMPLEMENTATION]);
		var tables = decodeTablesSection(bytes, frame.sections[SECTION_TABLES]);
		return new CompilationUnitArtifact(header, unitInterface, implementation, tables);
	}

	/** Decodes `bytes` into a `CompilationUnitArtifact`, returning null cleanly on any format or integrity error. */
	public static function tryDecode(bytes:Bytes):Null<CompilationUnitArtifact>
		return try decode(bytes) catch (_:CompilationUnitCodecError) null;

	/** Validates the artifact frame and decodes only its header section, or returns null on error. */
	public static function decodeHeader(bytes:Bytes):Null<CompilationUnitHeader>
		return try {
			var frame = validateFrame(bytes);
			decodeHeaderSection(bytes, frame.sections[SECTION_HEADER]);
		} catch (_:CompilationUnitCodecError) null;

	/**
	 * The header of the artifact in the file `path`, which alone is read: null when the file holds none. The checksum covers what is
	 * not read, so it is not checked.
	 */
	public static function readHeader(path:String):Null<CompilationUnitHeader> {
		var input = sys.io.File.read(path, true);
		try {
			var start = input.read(PROLOGUE_SIZE + SECTION_COUNT * 8), at = PROLOGUE_SIZE + SECTION_HEADER * 8;
			if (start.getInt32(0) != MAGIC || start.getInt32(4) != VERSION || start.getInt32(20) != SECTION_COUNT)
				throw new CompilationUnitCodecError("not a compilation unit artifact of this version");
			var offset = start.getInt32(at), length = start.getInt32(at + 4);
			if (offset < start.length || length < 0 || length > start.getInt32(16))
				throw new CompilationUnitCodecError("compilation unit artifact section is out of bounds");
			input.seek(offset, sys.io.FileSeek.SeekBegin);
			var header = decodeHeaderSection(input.read(length), {offset: 0, length: length});
			input.close();
			return header;
		} catch (_:haxe.Exception) {
			input.close();
			return null;
		}
	}

	/** Validates the artifact frame and decodes only its interface section, or returns null on error. */
	public static function decodeInterface(bytes:Bytes):Null<CompilationUnitInterface>
		return try {
			var frame = validateFrame(bytes);
			decodeInterfaceSection(bytes, frame.sections[SECTION_INTERFACE]);
		} catch (_:CompilationUnitCodecError) null;

	static function validateFrame(bytes:Bytes):ValidatedFrame {
		if (bytes.length < PROLOGUE_SIZE)
			throw new CompilationUnitCodecError("compilation unit artifact is truncated in prologue");
		if (bytes.getInt32(0) != MAGIC)
			throw new CompilationUnitCodecError("compilation unit artifact has invalid magic");
		if (bytes.getInt32(4) != VERSION)
			throw new CompilationUnitCodecError("compilation unit artifact has unsupported version");

		var expectedFirst = bytes.getInt32(8);
		var expectedSecond = bytes.getInt32(12);
		var payloadLength = bytes.getInt32(16);
		var sectionCount = bytes.getInt32(20);

		if (payloadLength < 0 || bytes.length - PROLOGUE_SIZE != payloadLength)
			throw new CompilationUnitCodecError("compilation unit artifact length does not match header");
		if (sectionCount != SECTION_COUNT)
			throw new CompilationUnitCodecError("compilation unit artifact has unexpected section count");

		var actualChecksum = SegmentChecksum.of(bytes, PROLOGUE_SIZE);
		if (actualChecksum.first != expectedFirst || actualChecksum.second != expectedSecond)
			throw new CompilationUnitCodecError("compilation unit artifact checksum mismatch");

		var directorySize = SECTION_COUNT * 8;
		if (payloadLength < directorySize)
			throw new CompilationUnitCodecError("compilation unit artifact is truncated in section directory");

		var minBodyOffset = PROLOGUE_SIZE + directorySize;
		var sections:Array<SectionSpan> = [];
		var dirPos = PROLOGUE_SIZE;
		for (_ in 0...SECTION_COUNT) {
			var offset = bytes.getInt32(dirPos);
			var length = bytes.getInt32(dirPos + 4);
			dirPos += 8;
			if (offset < minBodyOffset || length < 0 || offset > bytes.length || length > bytes.length - offset)
				throw new CompilationUnitCodecError("compilation unit artifact section is out of bounds");
			sections.push({offset: offset, length: length});
		}
		return {sections: sections};
	}

	static function encodeHeaderSection(header:CompilationUnitHeader):SegmentedBytes {
		var sink = new ByteSink();
		sink.writeLengthPrefixedString(header.unitName);
		sink.writeLengthPrefixedString(header.compilerVersion);
		sink.writeLengthPrefixedString(header.targetProfileKey);
		sink.writeLengthPrefixedString(header.optionsKey);
		writeDigest(sink, header.sourceDigest);
		var deps = CompilationUnitArtifact.sortDependencyInterfaces(header.dependencyInterfaces);
		sink.writeInt32(deps.length);
		for (dep in deps) {
			sink.writeLengthPrefixedString(dep.unitName);
			writeDigest(sink, dep.interfaceDigest);
		}
		writeDigest(sink, header.interfaceDigest);
		writeDigest(sink, header.cacheKey);
		return sink.finish();
	}

	static function decodeHeaderSection(bytes:Bytes, span:SectionSpan):CompilationUnitHeader {
		var reader = new SectionReader(bytes, span.offset, span.length);
		var unitName = reader.readText();
		var compilerVersion = reader.readText();
		var targetProfileKey = reader.readText();
		var optionsKey = reader.readText();
		var sourceDigest = reader.readDigest();
		var depCount = reader.readCount();
		var deps:Array<UnitDependencyInterface> = [for (_ in 0...depCount) {
			var depName = reader.readText();
			var depDigest = reader.readDigest();
			{
				unitName: depName, interfaceDigest: depDigest
			};
		}];
		var interfaceDigest = reader.readDigest();
		var cacheKey = reader.readDigest();
		reader.ensureEnd("header");
		return new CompilationUnitHeader(unitName, compilerVersion, targetProfileKey, optionsKey, sourceDigest, deps,
			interfaceDigest, cacheKey);
	}

	static function encodeInterfaceSection(unitInterface:CompilationUnitInterface):SegmentedBytes {
		var sink = new ByteSink();
		var modules = CompilationUnitArtifact.sortModules(unitInterface.modules);
		sink.writeInt32(modules.length);
		for (mod in modules) {
			sink.writeLengthPrefixedString(mod.moduleName);
			writeDigest(sink, mod.outlineDigest);
			var digests = mod.declarationDigests;
			sink.writeInt32(digests.length);
			for (entry in digests) {
				sink.writeLengthPrefixedString(entry.name);
				writeDigest(sink, entry.digest);
			}
			var signatures = mod.signatures;
			sink.writeInt32(signatures.length);
			for (sig in signatures) {
				sink.writeLengthPrefixedString(sig.name);
				sink.writeLengthPrefixedString(sig.signature);
			}
			writeBlob(sink, mod.outlineBytes);
		}
		writeNamedBlobs(sink, unitInterface.genericDefinitions);
		writeNamedBlobs(sink, unitInterface.inlineBodies);
		writeNamedBlobs(sink, unitInterface.passSummaries);
		return sink.finish();
	}

	static function decodeInterfaceSection(bytes:Bytes, span:SectionSpan):CompilationUnitInterface {
		var reader = new SectionReader(bytes, span.offset, span.length);
		var moduleCount = reader.readCount();
		var modules:Array<ExportedModuleInterface> = [for (_ in 0...moduleCount) {
			var moduleName = reader.readText();
			var outlineDigest = reader.readDigest();
			var digestCount = reader.readCount();
			var declarationDigests:Array<NamedDigest> = [for (_ in 0...digestCount) {
				var name = reader.readText();
				var digest = reader.readDigest();
				{
					name: name, digest: digest
				};
			}];
			var sigCount = reader.readCount();
			var signatures:Array<ExportedSignature> = [for (_ in 0...sigCount) {
				var name = reader.readText();
				var signature = reader.readText();
				{
					name: name, signature: signature
				};
			}];
			var outlineBytes = reader.readBlob();
			{
				moduleName: moduleName,
				outlineDigest: outlineDigest,
				declarationDigests: declarationDigests,
				signatures: signatures,
				outlineBytes: outlineBytes
			};
		}];
		var genericDefinitions = readNamedBlobs(reader);
		var inlineBodies = readNamedBlobs(reader);
		var passSummaries = readNamedBlobs(reader);
		reader.ensureEnd("interface");
		return new CompilationUnitInterface(modules, genericDefinitions, inlineBodies, passSummaries);
	}

	static function encodeImplementationSection(implementation:CompilationUnitImplementation):SegmentedBytes {
		var sink = new ByteSink();
		var segment = implementation.segment;
		if (segment == null)
			writeNamedBlobs(sink, implementation.irPayloads);
		else {
			sink.writeInt32(1);
			sink.writeLengthPrefixedString(segment.name);
			sink.writeInt32(segment.bytes.length);
			sink.appendSegments(segment.bytes);
		}
		writeNamedBlobs(sink, implementation.loweredPayloads);
		return sink.finish();
	}

	static function decodeImplementationSection(bytes:Bytes, span:SectionSpan):CompilationUnitImplementation {
		var reader = new SectionReader(bytes, span.offset, span.length);
		var irPayloads = readNamedBlobs(reader);
		var loweredPayloads = readNamedBlobs(reader);
		reader.ensureEnd("implementation");
		return new CompilationUnitImplementation(irPayloads, loweredPayloads);
	}

	static function encodeTablesSection(tables:CompilationUnitTables):SegmentedBytes {
		var sink = new ByteSink();
		var providers = CompilationUnitArtifact.sortProviders(tables.providers);
		sink.writeInt32(providers.length);
		for (provider in providers) {
			sink.writeLengthPrefixedString(provider.typeName);
			sink.writeLengthPrefixedString(provider.operation);
		}
		var roots = CompilationUnitArtifact.sortRoots(tables.roots);
		sink.writeInt32(roots.length);
		for (root in roots) {
			sink.writeInt32(root.kind);
			sink.writeLengthPrefixedString(root.symbol);
		}
		var natives = CompilationUnitArtifact.sortRequiredNatives(tables.requiredNatives);
		sink.writeInt32(natives.length);
		for (entry in natives) {
			sink.writeLengthPrefixedString(entry.name);
			sink.writeLengthPrefixedString(entry.library);
			sink.writeLengthPrefixedString(entry.symbol);
		}
		var runtimeModules = CompilationUnitArtifact.sortStrings(tables.runtimeModules);
		sink.writeInt32(runtimeModules.length);
		for (modName in runtimeModules)
			sink.writeLengthPrefixedString(modName);
		var required = CompilationUnitArtifact.sortRequiredFunctions(tables.requiredFunctions);
		sink.writeInt32(required.length);
		for (needed in required) {
			sink.writeLengthPrefixedString(needed.module);
			sink.writeInt32(needed.functions.length);
			for (name in needed.functions)
				sink.writeLengthPrefixedString(name);
		}
		return sink.finish();
	}

	static function decodeTablesSection(bytes:Bytes, span:SectionSpan):CompilationUnitTables {
		var reader = new SectionReader(bytes, span.offset, span.length);
		var providerCount = reader.readCount();
		var providers:Array<ProviderEntry> = [for (_ in 0...providerCount) {
			var typeName = reader.readText();
			var operation = reader.readText();
			{
				typeName: typeName, operation: operation
			};
		}];
		var rootCount = reader.readCount();
		var roots:Array<RootEntry> = [for (_ in 0...rootCount) {
			var kind:RootKind = switch reader.readInt32() {
				case 0: RootKind.Keep;
				case 1: RootKind.Expose;
				case 2: RootKind.StaticInitializer;
				case 3: RootKind.NativeCallback;
				case _: throw new CompilationUnitCodecError("compilation unit artifact has invalid root kind");
			};
			var symbol = reader.readText();
			{
				kind: kind, symbol: symbol
			};
		}];
		var nativeCount = reader.readCount();
		var natives:Array<RequiredNativeEntry> = [for (_ in 0...nativeCount) {
			var name = reader.readText();
			var library = reader.readText();
			var symbol = reader.readText();
			{
				name: name, library: library, symbol: symbol
			};
		}];
		var runtimeCount = reader.readCount();
		var runtimeModules:Array<String> = [for (_ in 0...runtimeCount) reader.readText()];
		var requiredCount = reader.readCount();
		var required:Array<RequiredFunctions> = [for (_ in 0...requiredCount) {
			var module = reader.readText(), count = reader.readCount();
			{
				module: module, functions: [for (_ in 0...count) reader.readText()]
			};
		}];
		reader.ensureEnd("tables");
		return new CompilationUnitTables(providers, roots, natives, runtimeModules, required);
	}

	static function writeDigest(sink:ByteSink, digest:UnitDigest):Void {
		sink.writeInt32(digest.first);
		sink.writeInt32(digest.second);
		sink.writeInt32(digest.third);
		sink.writeInt32(digest.fourth);
	}

	static function writeBlob(sink:ByteSink, value:Bytes):Void {
		sink.writeInt32(value.length);
		if (value.length > 0)
			sink.appendShared(value);
	}

	static function writeNamedBlobs(sink:ByteSink, blobs:Array<NamedBlob>):Void {
		var sorted = CompilationUnitArtifact.sortNamedBlobs(blobs);
		sink.writeInt32(sorted.length);
		for (blob in sorted) {
			sink.writeLengthPrefixedString(blob.name);
			writeBlob(sink, blob.bytes);
		}
	}

	static function readNamedBlobs(reader:SectionReader):Array<NamedBlob> {
		var count = reader.readCount();
		return [for (_ in 0...count) {
			var name = reader.readText();
			var payload = reader.readBlob();
			{
				name: name, bytes: payload
			};
		}];
	}
}

/** Bounds-checked little-endian binary reader over one section of a compilation unit artifact. */
private class SectionReader {
	final bytes:Bytes;
	final end:Int;
	var pos:Int;

	public function new(bytes:Bytes, start:Int, length:Int) {
		this.bytes = bytes;
		this.pos = start;
		this.end = start + length;
	}

	public function readInt32():Int {
		if (end - pos < 4)
			throw new CompilationUnitCodecError("unexpected end of compilation unit section");
		var value = bytes.getInt32(pos);
		pos += 4;
		return value;
	}

	public function readCount():Int {
		var count = readInt32();
		if (count < 0)
			throw new CompilationUnitCodecError("negative count in compilation unit section");
		return count;
	}

	public function readDigest():UnitDigest {
		var first = readInt32();
		var second = readInt32();
		var third = readInt32();
		var fourth = readInt32();
		return new UnitDigest(first, second, third, fourth);
	}

	public function readText():String {
		var len = readCount();
		if (end - pos < len)
			throw new CompilationUnitCodecError("string exceeds compilation unit section bounds");
		var value = len == 0 ? "" : bytes.getString(pos, len);
		pos += len;
		return value;
	}

	public function readBlob():Bytes {
		var len = readCount();
		if (end - pos < len)
			throw new CompilationUnitCodecError("blob exceeds compilation unit section bounds");
		var value = len == 0 ? Bytes.alloc(0) : bytes.sub(pos, len);
		pos += len;
		return value;
	}

	public function ensureEnd(sectionName:String):Void {
		if (pos != end)
			throw new CompilationUnitCodecError('trailing bytes in compilation unit $sectionName section');
	}
}
