package compiler.backend.wasm.incremental;

import compiler.backend.Backend.BackendOptions;
import compiler.core.WideDigest;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.codec.IrFunctionTable;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.StoredBackendUnits;
import std.bytes.Bytes;

/**
 * Persisted build-level manifest for the Wasm backend (`wasm-manifest`, covering `wasm32` and `wasm-gc`): a 128-bit
 * process-independent structural digest of the IR declarations and `BackendOptions`, paired with the ordered `IrFunction`
 * identities and the LZ4-compressed emitted `.wasm` module bytes.
 *
 * On a settled restart where the structural digest and every `IrFunction` match, `WasmBackendSession` skips all Wasm
 * pre-lowering passes, module setup, per-function lowering, and binary encoding completely, returning the byte-identical
 * module directly without touching `StoredBackendUnits` or dirtying the query store.
 */
class WasmBuildManifest {
	public static inline final FORMAT = "wasm-manifest-v1";

	public final format:String;
	public final digest:BackendUnitFingerprint;

	/** Ordered functions of the `IrProgram` handed to `WasmBackendSession.assemble`. */
	public final sources:Array<IrFunction>;

	public final reusedFunctions:Int;

	var cachedBytes:Null<Bytes>;
	var payloadBytes:Null<Bytes>;
	var payloadCompressed:Bool;
	var uncompressedSize:Int;

	public function new(format:String, digest:BackendUnitFingerprint, sources:Array<IrFunction>, reusedFunctions:Int,
			?bytes:Bytes, ?payloadBytes:Bytes, payloadCompressed:Bool = false, uncompressedSize:Int = 0) {
		this.format = format;
		this.digest = digest;
		this.sources = sources;
		this.reusedFunctions = reusedFunctions;
		this.cachedBytes = bytes;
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

	/** Returns the emitted `.wasm` binary bytes, lazily decompressing the stored payload on first hit. */
	public function bytes():Bytes {
		var held = cachedBytes;
		if (held != null)
			return held;
		var packed = payloadBytes;
		if (packed == null)
			return Bytes.alloc(0);
		var raw = if (payloadCompressed) {
			#if wasm
			throw new compiler.core.InternalError("cannot decompress LZ4 Wasm build manifest on Wasm");
			#else
			std.compression.Lz4Block.decompress(packed, 0, packed.length, uncompressedSize);
			#end
		} else {
			packed;
		};
		cachedBytes = raw;
		return raw;
	}

	/**
	 * Computes the 128-bit process-independent structural digest of every non-body input `WasmBackendSession.assemble` reads.
	 * `auditsNoGc` is one: a module built without the audit of its `@:noGc` functions does not stand for one that passed it.
	 */
	public static function computeDigest(ir:IrProgram, options:BackendOptions, sourcesKey:String,
			auditsNoGc:Bool = false):BackendUnitFingerprint {
		var d = new WideDigest();
		d.string(FORMAT);
		d.string(Std.string(options.target));
		d.bool(options.debugNames == true);
		d.bool(options.developmentMetadata != false);
		d.bool(options.importMemory == true);
		d.bool(options.sharedMemory == true);
		d.int(options.memoryBase == null ? -1 : options.memoryBase);
		var contract = options.memoryContract;
		if (contract == null) {
			d.bool(false);
		} else {
			d.bool(true);
			d.string(contract.name);
			d.int(contract.version);
			d.string(contract.addressModel);
			d.int(contract.pageSize);
			d.int(contract.hostBase);
			d.int(contract.hostLimit);
			d.int(contract.guestBase);
			d.int(contract.guestLimit);
			d.int(contract.memorySize);
		}
		d.bool(options.wasmMemoryStats == true);
		d.bool(options.wasmGcAllocationCount == true);
		d.bool(options.wasmGcStress == true);
		d.bool(options.wasmRuntimeNeutral == true);
		d.bool(options.wasmLegacyExceptions == true);
		d.bool(options.wasmHostStacks == true);
		var exports = options.exports;
		if (exports == null) {
			d.int(-1);
		} else {
			d.int(exports.length);
			for (name in exports)
				d.string(name);
		}
		var linearRuntime = options.wasmLinearRuntime;
		if (linearRuntime == null) {
			d.bool(false);
		} else {
			d.bool(true);
			d.bytes(linearRuntime);
		}
		var stdlib = options.standardLibrary;
		if (stdlib == null) {
			d.bool(false);
		} else {
			d.bool(true);
			d.string(stdlib);
		}
		d.bool(options.sources != null);
		if (options.sources != null)
			d.string(sourcesKey);
		d.bool(auditsNoGc);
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

	public static function write(manifest:WasmBuildManifest, table:IrFunctionTable, output:QueryStoreWriter):Void {
		output.text(manifest.format);
		output.scalar(manifest.digest.first);
		output.scalar(manifest.digest.second);
		output.scalar(manifest.digest.third);
		output.scalar(manifest.digest.fourth);
		output.int(manifest.reusedFunctions);
		output.count(manifest.sources.length);
		for (fn in manifest.sources)
			output.int(table.numberOf(fn));
		var payload = manifest.encodedPayload();
		output.flag(payload.compressed);
		output.count(payload.uncompressedSize);
		output.bytes(payload.bytes);
	}

	public static function read(table:IrFunctionTable, input:QueryStoreReader):WasmBuildManifest {
		var format = input.text(),
			digest:BackendUnitFingerprint = {
				first: input.scalar(),
				second: input.scalar(),
				third: input.scalar(),
				fourth: input.scalar()
			},
			reusedFunctions = input.int(),
			sourceCount = input.count();
		var sources:Array<IrFunction> = [for (_ in 0...sourceCount) table.loadedAt(input.int())];
		var compressed = input.flag();
		var uncompressedSize = input.count();
		var payload = input.bytesInPlace();
		return new WasmBuildManifest(format, digest, sources, reusedFunctions, null, payload, compressed,
			uncompressedSize);
	}

	function encodedPayload():{bytes:Bytes, compressed:Bool, uncompressedSize:Int} {
		var held = payloadBytes;
		if (held != null)
			return {bytes: held, compressed: payloadCompressed, uncompressedSize: uncompressedSize};
		var raw = cachedBytes ?? Bytes.alloc(0);
		uncompressedSize = raw.length;
		#if !wasm
		var block = raw.length == 0 ? null : std.compression.Lz4Block.compress(raw, std.compression.Lz4Block.FAST);
		if (block != null && block.length < raw.length) {
			payloadBytes = block;
			payloadCompressed = true;
			return {bytes: block, compressed: true, uncompressedSize: uncompressedSize};
		}
		#end
		payloadBytes = raw;
		payloadCompressed = false;
		return {bytes: raw, compressed: false, uncompressedSize: uncompressedSize};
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
