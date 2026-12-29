package compiler.backend.wasm.incremental;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModuleSupport.WasmClosureTypes;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.gc.WasmGcRoots.WasmSafepoint;
import compiler.core.InternalError;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.query.StoredBackendUnits;
import compiler.core.WideDigest;
import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmTypeIdPlan;

/** Tracks one freshly lowered Wasm function that had no module-level side effects and can be cached after final encoding. */
private typedef PendingWasmUnit = {
	final name:String;
	final functionIndex:Int;
	final fingerprint:BackendUnitFingerprint;
	final previous:Null<StoredBackendUnit>;
}

/**
 * Fingerprints and reuses per-function encoded Wasm bodies (`WasmFunction.encodedBody`) against `StoredBackendUnits` for both
 * Linear32 and WasmGC module builders.
 *
 * A function is eligible for caching only when lowering it performed zero lazy module mutations (no new functions, types,
 * globals, or data segments appended during `WasmFunctionLower.lower`), and never when it is a typed dispatcher, which is
 * rewritten after lowering (`WasmModulePipeline.lowerFunctionWithCache`). After post-lowering passes (`WasmExceptionLowering`,
 * `WasmFuelMetering`, GC allocation counting) finish, each eligible function's final binary body (`WasmEncoder.encodeFunctionBody`)
 * is persisted under a 128-bit process-independent fingerprint. On a cache hit, the pre-encoded binary body is installed directly
 * into `WasmFunction.encodedBody`, skipping lowering, post-passes, validation, and body encoding.
 */
class WasmUnitCache {
	public static inline final LINEAR_FORMAT = "wasm-linear-v3";
	public static inline final GC_FORMAT = "wasm-gc-v2";

	final store:StoredBackendUnits;
	final format:String;
	final checkReuse:Bool;
	final envFirst:Int;
	final envSecond:Int;
	final envThird:Int;
	final envFourth:Int;
	final digest = new WideDigest();

	final nextUnits:Map<String, StoredBackendUnit> = [];
	final pending:Array<PendingWasmUnit> = [];

	/** The functions `module` holds as stored bytes, until `finalize`. */
	final reused:Array<Int> = [];

	/** How many functions were reused directly from `store` without running `WasmFunctionLower.lower`. */
	public var reusedFunctions(default, null) = 0;

	public function new(store:StoredBackendUnits, format:String, options:BackendOptions, program:IrProgram,
			module:WasmModule, functions:Map<String, Int>, globals:Map<String, Int>, strings:Map<String, Int>,
			methods:Map<String, String>, tableSlots:Map<String, Int>, staticDataAddresses:Map<String, Int>,
			closureTypes:Map<Int, WasmClosureTypes>, extraInts:Array<Int>, ?extraStrings:Map<String, String>) {
		this.store = store;
		this.format = format;
		this.checkReuse = options.checkReuse == true;

		digest.reset();
		digest.string(format);
		digest.string(Std.string(options.target));
		digest.bool(options.debugNames == true);
		digest.bool(options.developmentMetadata != false);
		digest.bool(options.wasmRuntimeNeutral == true);
		digest.bool(options.wasmLegacyExceptions == true);
		digest.bool(options.wasmGcAllocationCount == true);
		digest.bool(options.wasmHostStacks == true);
		digest.bytes(CanonicalIrCodec.encodeTables(program));
		var tables = new std.bytes.BytesBuffer();
		WasmEncoder.writeTypeGroups(tables, module.types);
		digest.byteRange(tables.rawBytes(), 0, tables.length);
		digest.int(module.imports.length);
		for (imported in module.imports) {
			digest.string(imported.module);
			digest.string(imported.name);
			digestFunctionType(imported.type, digest);
		}
		digest.bool(module.importMemory);
		digest.bool(module.sharedMemory);
		digest.int(module.memoryMin == null ? -1 : module.memoryMin);
		digest.int(module.memoryMax == null ? -1 : module.memoryMax);
		if (module.globals.length > 0) {
			tables.reset();
			WasmEncoder.writeGlobals(tables, module.globals);
			digest.byteRange(tables.rawBytes(), 0, tables.length);
		}
		digest.int(module.imports.length);
		digest.int(module.functions.length);
		digest.int(module.globals.length);
		digest.int(module.data.length);
		digest.int(module.classHashTable);
		digest.int(module.classSubtreeEnds);
		digestIntMap(functions, digest);
		// Include every declared function's signature in index order so callee signatures are fixed.
		digest.int(module.functions.length);
		for (fn in module.functions)
			digestFunctionType(fn.type, digest);
		digestIntMap(globals, digest);
		digestIntMap(strings, digest);
		digestStringMap(methods, digest);
		digestIntMap(tableSlots, digest);
		digestIntMap(staticDataAddresses, digest);
		digestClosureTypes(closureTypes, digest);
		digestRuntimeTypeIds(module.runtimeTypeIds, digest);
		digest.int(extraInts.length);
		for (value in extraInts)
			digest.int(value);
		if (extraStrings != null)
			digestStringMap(extraStrings, digest);
		digest.finish();
		envFirst = digest.first;
		envSecond = digest.second;
		envThird = digest.third;
		envFourth = digest.fourth;
	}

	/** Computes the 128-bit fingerprint for lowering `fn` at `functionIndex` with `rootPoints`. */
	public function fingerprint(fn:IrFunction, functionIndex:Int,
			rootPoints:Array<WasmSafepoint>):BackendUnitFingerprint {
		digest.reset();
		digest.digest(envFirst, envSecond, envThird, envFourth);
		digest.string(fn.name);
		digest.int(functionIndex);
		digest.bytes(IrBodyCodec.encode(fn));
		digest.int(rootPoints.length);
		for (point in rootPoints) {
			digest.int(point.block);
			digest.int(point.instruction);
			digest.int(point.liveReferences.length);
			for (ref in point.liveReferences)
				digest.int(ref);
		}
		digest.finish();
		return StoredBackendUnits.fingerprintOf(digest);
	}

	/**
	 * Attempts to reuse a cached encoded body for `fn`. Returns the cached `WasmFunction` when it can be installed directly
	 * (not in `--check-reuse` mode), or null when the caller must lower `fn`.
	 */
	public function tryReuse(fn:IrFunction, functionIndex:Int, type:WasmFunctionType,
			fp:BackendUnitFingerprint):Null<WasmFunction> {
		var cached = store.lookup(format, fn.name, fp);
		if (cached == null || checkReuse)
			return null;
		nextUnits.set(fn.name, cached);
		reusedFunctions++;
		reused.push(functionIndex);
		return new WasmFunction(fn.name, type, null, null, cached.bytes);
	}

	/**
	 * Records a freshly lowered function if lowering caused zero lazy mutations to `module` (so the function is pure and safe
	 * to replay from `encodedBody` on future builds).
	 */
	public function noteLowered(fn:IrFunction, functionIndex:Int, fp:BackendUnitFingerprint, module:WasmModule,
			beforeFunctions:Int, beforeTypes:Int, beforeGlobals:Int, beforeData:Int):Void {
		if (module.functions.length != beforeFunctions
			|| module.types.length != beforeTypes
			|| module.globals.length != beforeGlobals
			|| module.data.length != beforeData)
			return;
		var previous = checkReuse ? store.lookup(format, fn.name, fp) : null;
		pending.push({
			name: fn.name,
			functionIndex: functionIndex,
			fingerprint: fp,
			previous: previous
		});
	}

	static inline final PARALLEL_MIN_FUNCTIONS = 32;

	/**
	 * Finalizes all cacheable lowered functions after post-lowering passes (`WasmExceptionLowering`, `WasmFuelMetering`, GC
	 * allocation instrumentation) have run, validates `--check-reuse` matches, and records the updated units in `store`. The
	 * reused functions, which those passes had already run over, are then read back into instructions: the passes left are over
	 * the whole module, and must do to it what they do to one lowered from scratch.
	 */
	public function finalize(module:WasmModule):Void {
		var count = pending.length;
		var threads = count >= PARALLEL_MIN_FUNCTIONS ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1) {
			var scratch = new std.bytes.BytesBuffer();
			for (entry in pending) {
				var fn = module.functionAt(entry.functionIndex);
				var bytes = WasmEncoder.encodeFunctionBody(fn, scratch);
				if (entry.previous != null && entry.previous.bytes.compare(bytes) != 0)
					throw new InternalError('--check-reuse: cached Wasm unit for ${entry.name} differs from fresh lowering');
				nextUnits.set(entry.name, StoredBackendUnits.makeUnit(entry.name, entry.fingerprint, bytes));
			}
		} else {
			var pendingEntries = pending;
			var fns = [for (entry in pendingEntries) module.functionAt(entry.functionIndex)];
			var encoded:Array<Null<std.bytes.Bytes>> = [for (_ in 0...count) null];
			compiler.core.Parallel.forEachWith(count, threads, () -> new std.bytes.BytesBuffer(),
				(index, scratch) -> {
					encoded[index] = WasmEncoder.encodeFunctionBody(fns[index], scratch);
				}, 16);
			for (index in 0...count) {
				var entry = pendingEntries[index], bytes = encoded[index];
				if (bytes == null)
					throw new InternalError('Missing encoded Wasm unit for ${entry.name}');
				if (entry.previous != null && entry.previous.bytes.compare(bytes) != 0)
					throw new InternalError('--check-reuse: cached Wasm unit for ${entry.name} differs from fresh lowering');
				nextUnits.set(entry.name, StoredBackendUnits.makeUnit(entry.name, entry.fingerprint, bytes));
			}
		}
		store.recordUnits(format, nextUnits);
		if (checkReuse)
			for (entry in pending) {
				var fn = module.functionAt(entry.functionIndex),
					bytes = WasmEncoder.encodeFunctionBody(fn),
					decoded = WasmBodyDecoder.decode(fn.name, fn.type, bytes);
				if (WasmEncoder.encodeFunctionBody(decoded).compare(bytes) != 0)
					throw new InternalError('--check-reuse: Wasm unit ${entry.name} does not read back as it was written');
			}
		decodeReused(module);
	}

	function decodeReused(module:WasmModule):Void {
		var count = reused.length;
		if (count == 0)
			return;
		var threads = count >= PARALLEL_MIN_FUNCTIONS ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1,
			indices = reused,
			sources = [for (index in indices) module.functionAt(index)],
			decoded:Array<Null<WasmFunction>> = [for (_ in 0...count) null];
		compiler.core.Parallel.forEachWith(count, threads, () -> 0, (index, _) -> {
			var fn = sources[index], bytes = fn.encodedBody;
			if (bytes != null)
				decoded[index] = WasmBodyDecoder.decode(fn.name, fn.type, bytes);
		}, 16);
		for (index in 0...count) {
			var fn = decoded[index];
			if (fn != null)
				module.setFunction(indices[index], fn);
		}
	}

	static function digestIntMap(map:Map<String, Int>, d:WideDigest):Void {
		var keys = [for (key in map.keys()) key];
		keys.sort(Reflect.compare);
		d.int(keys.length);
		for (key in keys) {
			d.string(key);
			d.int(map.get(key) ?? 0);
		}
	}

	static function digestStringMap(map:Map<String, String>, d:WideDigest):Void {
		var keys = [for (key in map.keys()) key];
		keys.sort(Reflect.compare);
		d.int(keys.length);
		for (key in keys) {
			d.string(key);
			d.string(map.get(key) ?? "");
		}
	}

	static function digestClosureTypes(map:Map<Int, WasmClosureTypes>, d:WideDigest):Void {
		var entries = [
			for (id => entry in map)
				{key: compiler.ir.IrTypeIdentity.text(compiler.ir.IrTypeIds.type(id)), entry: entry}
		];
		entries.sort((a, b) -> Reflect.compare(a.key, b.key));
		d.int(entries.length);
		for (item in entries) {
			d.string(item.key);
			d.int(item.entry.staticType);
			d.int(item.entry.instanceType ?? -1);
		}
	}

	static function digestRuntimeTypeIds(plan:Null<WasmTypeIdPlan>, d:WideDigest):Void {
		if (plan == null) {
			d.int(0);
			return;
		}
		d.int(1);
		digestIntMap(plan.ids, d);
		d.int(plan.classHashes.length);
		for (hash in plan.classHashes)
			d.int(hash);
	}

	static function digestFunctionType(type:WasmFunctionType, d:WideDigest):Void {
		d.int(type.parameters.length);
		for (param in type.parameters)
			digestValueType(param, d);
		d.int(type.results.length);
		for (res in type.results)
			digestValueType(res, d);
	}

	static function digestValueType(type:WasmValueType, d:WideDigest):Void {
		switch type {
			case I32:
				d.int(1);
			case I64:
				d.int(2);
			case F32:
				d.int(3);
			case F64:
				d.int(4);
			case Ref(refType):
				d.int(5);
				d.bool(refType.nullable);
				digestHeapType(refType.heap, d);
		}
	}

	static function digestHeapType(heap:WasmHeapType, d:WideDigest):Void {
		switch heap {
			case Func:
				d.int(1);
			case Extern:
				d.int(2);
			case Any:
				d.int(3);
			case Eq:
				d.int(4);
			case I31:
				d.int(5);
			case Struct:
				d.int(6);
			case Array:
				d.int(7);
			case None:
				d.int(8);
			case NoFunc:
				d.int(9);
			case NoExtern:
				d.int(10);
			case Exn:
				d.int(11);
			case NoExn:
				d.int(12);
			case Type(index):
				d.int(13);
				d.int(index);
		}
	}
}
