package compiler.backend.c;

import compiler.core.WideDigest;
import compiler.ir.Ir.IrClassIdState;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.codec.IrFunctionTable;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.StoredBackendUnits;
import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;

/**
 * Persisted build-level manifest for the HLC backend (`hlc-manifest`): a 128-bit process-independent structural digest of the
 * IR declarations, options, source anchors, and lifetime groups, paired with the ordered `IrFunction` identities and the
 * LZ4-compressed emitted C files.
 *
 * On a settled restart where the structural digest and every `IrFunction` match, `CBackendSession` skips HashLink assembly,
 * `CModule.collect`, `settleNames`, per-function lowering, and C file emission completely, returning the byte-identical C
 * files directly without touching `StoredBackendUnits` or dirtying the query store.
 */
class CBuildManifest {
	public static inline final FORMAT = "hlc-manifest-v7";

	public final format:String;
	public final digest:BackendUnitFingerprint;

	/** Ordered functions of the `IrProgram` handed to `CBackendSession.assemble`. */
	public final sources:Array<IrFunction>;

	public final moduleFunctions:Int;
	public final moduleNatives:Int;
	public final reusedFunctions:Int;

	var cachedFiles:Null<Array<HlcFile>>;
	var payloadBytes:Null<Bytes>;
	var payloadCompressed:Bool;
	var uncompressedSize:Int;

	public function new(format:String, digest:BackendUnitFingerprint, sources:Array<IrFunction>, moduleFunctions:Int,
			moduleNatives:Int, reusedFunctions:Int, ?files:Array<HlcFile>, ?payloadBytes:Bytes,
			payloadCompressed:Bool = false, uncompressedSize:Int = 0) {
		this.format = format;
		this.digest = digest;
		this.sources = sources;
		this.moduleFunctions = moduleFunctions;
		this.moduleNatives = moduleNatives;
		this.reusedFunctions = reusedFunctions;
		this.cachedFiles = files;
		this.payloadBytes = payloadBytes;
		this.payloadCompressed = payloadCompressed;
		this.uncompressedSize = uncompressedSize;
	}

	/** Whether this manifest matches the current build's structural digest and every function in `functions`. */
	public function matches(expectedDigest:BackendUnitFingerprint, functions:Array<IrFunction>):Bool {
		if (format != FORMAT || !StoredBackendUnits.sameFingerprint(digest, expectedDigest))
			return false;
		if (sources.length != functions.length)
			return false;
		for (index in 0...functions.length) {
			var previous = sources[index], current = functions[index];
			if (previous != current && !IrFunctionStateEquality.same(previous, current))
				return false;
		}
		return true;
	}

	/** Returns the emitted C files, lazily decompressing the stored payload on first hit. */
	public function files():Array<HlcFile> {
		var held = cachedFiles;
		if (held != null)
			return held;
		var packed = payloadBytes;
		if (packed == null)
			return [];
		var raw = payloadCompressed
			? std.compression.Lz4Block.decompress(packed, 0, packed.length, uncompressedSize) : packed;
		var decoded = decodeFiles(raw);
		cachedFiles = decoded;
		return decoded;
	}

	/** Computes the 128-bit process-independent structural digest of every non-body input `CBackendSession.assemble` reads. */
	public static function computeDigest(ir:IrProgram, inlineAllocation:Bool, debugLocals:Bool,
			sourcesKey:String,
			lifetimeGroups:Map<String, String>):BackendUnitFingerprint {
		var d = new WideDigest(), scratchKeys:Array<String> = [];
		d.string(FORMAT);
		d.bool(inlineAllocation);
		d.bool(debugLocals);
		d.string(sourcesKey);
		digestStringMap(d, lifetimeGroups, scratchKeys);
		d.string(ir.entryPoint);
		CUnitCache.digestWalkTables(ir, d);
		digestClassIds(d, ir.classIds, scratchKeys);
		digestOptionalStringMap(d, ir.classIds.parents, scratchKeys);
		digestOptionalSubtrees(d, ir.classIds.subtrees, scratchKeys);
		digestStringMap(d, ir.positionalFingerprints, scratchKeys);
		digestSymbolSet(d, ir.prunedFunctions, scratchKeys);
		digestSymbolSet(d, ir.stubbedFunctions, scratchKeys);
		digestFlagMap(d, ir.uninitializedGlobals, scratchKeys);
		digestOptionalSymbolSet(d, ir.reachedNatives, scratchKeys);
		digestOptionalFlagMap(d, ir.createdClasses, scratchKeys);
		d.int(ir.functions.length);
		for (fn in ir.functions)
			d.string(fn.name);
		d.finish();
		return StoredBackendUnits.fingerprintOf(d);
	}

	public static function write(manifest:CBuildManifest, table:IrFunctionTable, output:QueryStoreWriter):Void {
		output.text(manifest.format);
		output.scalar(manifest.digest.first);
		output.scalar(manifest.digest.second);
		output.scalar(manifest.digest.third);
		output.scalar(manifest.digest.fourth);
		output.int(manifest.moduleFunctions);
		output.int(manifest.moduleNatives);
		output.int(manifest.reusedFunctions);
		output.count(manifest.sources.length);
		for (fn in manifest.sources)
			output.int(table.numberOf(fn));
		var payload = manifest.encodedPayload();
		output.flag(payload.compressed);
		output.count(payload.uncompressedSize);
		output.bytes(payload.bytes);
	}

	public static function read(table:IrFunctionTable, input:QueryStoreReader):CBuildManifest {
		var format = input.text(),
			digest:BackendUnitFingerprint = {
				first: input.scalar(),
				second: input.scalar(),
				third: input.scalar(),
				fourth: input.scalar()
			},
			moduleFunctions = input.int(),
			moduleNatives = input.int(),
			reusedFunctions = input.int(),
			sourceCount = input.count();
		var sources:Array<IrFunction> = [for (_ in 0...sourceCount) table.loadedAt(input.int())];
		var compressed = input.flag();
		var uncompressedSize = input.count();
		var payload = input.bytesInPlace();
		return new CBuildManifest(format, digest, sources, moduleFunctions, moduleNatives, reusedFunctions, null,
			payload, compressed, uncompressedSize);
	}

	function encodedPayload():{bytes:Bytes, compressed:Bool, uncompressedSize:Int} {
		var held = payloadBytes;
		if (held != null)
			return {bytes: held, compressed: payloadCompressed, uncompressedSize: uncompressedSize};
		var raw = encodeFiles(cachedFiles ?? []);
		uncompressedSize = raw.length;
		var block = raw.length == 0 ? null : std.compression.Lz4Block.compress(raw, std.compression.Lz4Block.FAST);
		if (block != null && block.length < raw.length) {
			payloadBytes = block;
			payloadCompressed = true;
			return {bytes: block, compressed: true, uncompressedSize: uncompressedSize};
		}
		payloadBytes = raw;
		payloadCompressed = false;
		return {bytes: raw, compressed: false, uncompressedSize: uncompressedSize};
	}

	static function encodeFiles(files:Array<HlcFile>):Bytes {
		var out = new BytesWriter();
		out.writeInt32(files.length);
		for (file in files) {
			var pathBytes = Bytes.ofString(file.path);
			out.writeInt32(pathBytes.length);
			out.writeBytes(pathBytes, 0, pathBytes.length);
			var contentBytes = file.held();
			out.writeInt32(contentBytes.length);
			out.writeBytes(contentBytes, 0, contentBytes.length);
		}
		return out.toBytes();
	}

	static function decodeFiles(bytes:Bytes):Array<HlcFile> {
		if (bytes.length == 0)
			return [];
		var input = new BytesReader(bytes);
		var count = input.readInt32();
		var result:Array<HlcFile> = [];
		for (_ in 0...count) {
			var pathLength = input.readInt32();
			var path = input.readString(pathLength);
			var contentLength = input.readInt32();
			result.push(HlcFile.ofBytes(path, input.readBytes(contentLength)));
		}
		return result;
	}

	static function digestClassIds(d:WideDigest, state:IrClassIdState, keys:Array<String>):Void {
		keys.truncate(0);
		for (name in state.ids.keys())
			keys.push(name);
		std.Comparison.sort(keys);
		d.int(keys.length);
		for (name in keys) {
			d.string(name);
			d.int(state.ids.get(name) ?? 0);
		}
		d.int(state.next);
		d.bool(state.ofProgram);
	}

	static function digestStringMap(d:WideDigest, values:Map<String, String>, keys:Array<String>):Void {
		keys.truncate(0);
		for (key in values.keys())
			keys.push(key);
		std.Comparison.sort(keys);
		d.int(keys.length);
		for (key in keys) {
			d.string(key);
			d.string(values.get(key) ?? "");
		}
	}

	static function digestOptionalStringMap(d:WideDigest, values:Null<Map<String, String>>,
			keys:Array<String>):Void {
		d.bool(values != null);
		if (values != null)
			digestStringMap(d, values, keys);
	}

	static function digestFlagMap(d:WideDigest, values:Map<String, Bool>, keys:Array<String>):Void {
		keys.truncate(0);
		for (key in values.keys())
			if (values.get(key) == true)
				keys.push(key);
		std.Comparison.sort(keys);
		d.int(keys.length);
		for (key in keys)
			d.string(key);
	}

	static function digestOptionalFlagMap(d:WideDigest, values:Null<Map<String, Bool>>, keys:Array<String>):Void {
		d.bool(values != null);
		if (values != null)
			digestFlagMap(d, values, keys);
	}

	static function digestSymbolSet(d:WideDigest, values:compiler.core.Symbol.SymbolMap<Bool>,
			keys:Array<String>):Void {
		keys.truncate(0);
		for (key in values.keys())
			if (values.get(key) == true)
				keys.push(key.name());
		std.Comparison.sort(keys);
		d.int(keys.length);
		for (key in keys)
			d.string(key);
	}

	static function digestOptionalSymbolSet(d:WideDigest, values:Null<compiler.core.Symbol.SymbolMap<Bool>>,
			keys:Array<String>):Void {
		d.bool(values != null);
		if (values != null)
			digestSymbolSet(d, values, keys);
	}

	static function digestOptionalSubtrees(d:WideDigest, values:Null<Map<String, {final first:Int;
	final end:Int;
	}>>, keys:Array<String>):Void {
		d.bool(values != null);
		if (values == null)
			return;
		keys.truncate(0);
		for (key in values.keys())
			keys.push(key);
		std.Comparison.sort(keys);
		d.int(keys.length);
		for (key in keys) {
			var range = values.get(key);
			d.string(key);
			d.int(range == null ? 0 : range.first);
			d.int(range == null ? 0 : range.end);
		}
	}
}
