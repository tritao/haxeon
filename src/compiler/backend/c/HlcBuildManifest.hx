package compiler.backend.c;

import compiler.backend.c.HlcModule.HlcFile;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.IrFunction;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.StoredBackendUnits;
import compiler.query.WideDigest;
import haxe.io.Bytes;
import haxe.io.BytesInput;
import haxe.io.BytesOutput;

/**
 * Persisted build-level manifest for the HLC backend (`hlc-manifest`): a 128-bit process-independent structural digest of the
 * IR declarations, options, source anchors, and lifetime groups, paired with the ordered `IrFunction` identities and the
 * LZ4-compressed emitted C files.
 *
 * On a settled restart where the structural digest and every `IrFunction` match, `HlcBackendSession` skips HashLink assembly,
 * `HlcModule.collect`, `settleNames`, per-function lowering, and C file emission completely, returning the byte-identical C
 * files directly without touching `StoredBackendUnits` or dirtying the query store.
 */
@:nullSafety(Strict)
class HlcBuildManifest {
	public static inline final FORMAT = "hlc-manifest-v2";

	public final format:String;
	public final digest:BackendUnitFingerprint;

	/** Ordered functions of the `IrProgram` handed to `HlcBackendSession.assemble`. */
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
		var raw = payloadCompressed ? portable.Lz4.decompress(packed, 0, packed.length, uncompressedSize) : packed;
		var decoded = decodeFiles(raw);
		cachedFiles = decoded;
		return decoded;
	}

	/** Computes the 128-bit process-independent structural digest of every non-body input `HlcBackendSession.assemble` reads. */
	public static function computeDigest(ir:IrProgram, inlineAllocation:Bool, sourcesKey:String,
			lifetimeGroups:Map<String, String>):BackendUnitFingerprint {
		var d = new WideDigest();
		d.string(FORMAT);
		d.bool(inlineAllocation);
		d.string(sourcesKey);
		digestStringMap(d, lifetimeGroups);
		d.bytes(CanonicalIrCodec.encodeTables(ir));
		digestOptionalStringMap(d, ir.classIds.parents);
		digestOptionalSubtrees(d, ir.classIds.subtrees);
		digestStringMap(d, ir.positionalFingerprints);
		digestSymbolSet(d, ir.prunedFunctions);
		digestSymbolSet(d, ir.stubbedFunctions);
		digestFlagMap(d, ir.uninitializedGlobals);
		digestOptionalSymbolSet(d, ir.reachedNatives);
		digestOptionalFlagMap(d, ir.createdClasses);
		d.int(ir.functions.length);
		for (fn in ir.functions)
			d.string(fn.name);
		d.finish();
		return StoredBackendUnits.fingerprintOf(d);
	}

	public static function write(manifest:HlcBuildManifest, table:IrFunctionTable, output:QueryStoreWriter):Void {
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

	public static function read(table:IrFunctionTable, input:QueryStoreReader):HlcBuildManifest {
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
		return new HlcBuildManifest(format, digest, sources, moduleFunctions, moduleNatives, reusedFunctions, null,
			payload, compressed, uncompressedSize);
	}

	function encodedPayload():{bytes:Bytes, compressed:Bool, uncompressedSize:Int} {
		var held = payloadBytes;
		if (held != null)
			return {bytes: held, compressed: payloadCompressed, uncompressedSize: uncompressedSize};
		var raw = encodeFiles(cachedFiles ?? []);
		uncompressedSize = raw.length;
		var block = raw.length == 0 ? null : portable.Lz4.compress(raw, portable.Lz4.FAST);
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
		var out = new BytesOutput();
		out.bigEndian = false;
		out.writeInt32(files.length);
		for (file in files) {
			var pathBytes = Bytes.ofString(file.path);
			out.writeInt32(pathBytes.length);
			out.writeBytes(pathBytes, 0, pathBytes.length);
			var contentBytes = Bytes.ofString(file.content);
			out.writeInt32(contentBytes.length);
			out.writeBytes(contentBytes, 0, contentBytes.length);
		}
		return out.getBytes();
	}

	static function decodeFiles(bytes:Bytes):Array<HlcFile> {
		if (bytes.length == 0)
			return [];
		var input = new BytesInput(bytes);
		input.bigEndian = false;
		var count = input.readInt32();
		var result:Array<HlcFile> = [];
		for (_ in 0...count) {
			var pathLength = input.readInt32();
			var path = input.readString(pathLength);
			var contentLength = input.readInt32();
			var content = input.readString(contentLength);
			result.push({path: path, content: content});
		}
		return result;
	}

	static function digestStringMap(d:WideDigest, values:Map<String, String>):Void {
		var keys = [for (key in values.keys()) key];
		keys.sort(Reflect.compare);
		d.int(keys.length);
		for (key in keys) {
			d.string(key);
			d.string(values.get(key) ?? "");
		}
	}

	static function digestOptionalStringMap(d:WideDigest, values:Null<Map<String, String>>):Void {
		d.bool(values != null);
		if (values != null)
			digestStringMap(d, values);
	}

	static function digestFlagMap(d:WideDigest, values:Map<String, Bool>):Void {
		var keys = [for (key in values.keys()) if (values.get(key) == true) key];
		keys.sort(Reflect.compare);
		d.int(keys.length);
		for (key in keys)
			d.string(key);
	}

	static function digestOptionalFlagMap(d:WideDigest, values:Null<Map<String, Bool>>):Void {
		d.bool(values != null);
		if (values != null)
			digestFlagMap(d, values);
	}

	static function digestSymbolSet(d:WideDigest, values:compiler.core.Symbol.SymbolMap<Bool>):Void {
		var keys = [for (key in values.keys()) if (values.get(key) == true) key.name()];
		keys.sort(Reflect.compare);
		d.int(keys.length);
		for (key in keys)
			d.string(key);
	}

	static function digestOptionalSymbolSet(d:WideDigest, values:Null<compiler.core.Symbol.SymbolMap<Bool>>):Void {
		d.bool(values != null);
		if (values != null)
			digestSymbolSet(d, values);
	}

	static function digestOptionalSubtrees(d:WideDigest, values:Null<Map<String, {final first:Int;
	final end:Int;
	}>>):Void {
		d.bool(values != null);
		if (values == null)
			return;
		var keys = [for (key in values.keys()) key];
		keys.sort(Reflect.compare);
		d.int(keys.length);
		for (key in keys) {
			var range = values.get(key);
			d.string(key);
			d.int(range == null ? 0 : range.first);
			d.int(range == null ? 0 : range.end);
		}
	}
}
