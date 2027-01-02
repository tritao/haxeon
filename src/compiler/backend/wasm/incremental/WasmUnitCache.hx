package compiler.backend.wasm.incremental;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModuleSupport.WasmClosureTypes;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTargetCache;
import compiler.backend.wasm.WasmTargetCache.WasmBodyDigestMemo;
import compiler.backend.wasm.linear.WasmGcRoots.WasmSafepoint;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.query.StoredBackendUnits;
import compiler.core.WideDigest;
import compiler.backend.wasm.WasmEncoder;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmTypeIdPlan;
import runtime.ValueText;

/** The string literals of a backend that numbers them module-wide, in the order lowering first meets them. */
typedef WasmUnitLiterals = {
	/** Every literal interned so far, repeats included. */
	final log:Array<String>;

	/** Interns `value` as lowering does and answers its id. */
	final intern:(String) -> Int;

	/** The function a body passes a literal's id to, or -1 before the first literal. */
	final poolFunction:() -> Int;
}

/** What `WasmUnitCache.beginLowering` notes of the module before one function is lowered. */
typedef WasmUnitMark = {
	final functions:Int;
	final types:Int;
	final globals:Int;
	final data:Int;
	final literals:Int;
	final state:WasmUnitState;
}

/** A digest of what lowering has added to the module since the cache was made. */
typedef WasmUnitState = {
	final first:Int;
	final second:Int;
	final third:Int;
	final fourth:Int;
}

/** A literal a body passes to the pool by id. */
private typedef WasmUnitLiteral = {
	final id:Int;
	final value:String;
}

/** What a stored unit holds: the body and what its bytes assume of the module. */
private typedef WasmStoredBody = {
	final state:WasmUnitState;
	final literals:Array<WasmUnitLiteral>;
	final body:std.bytes.Bytes;
}

/** A reused body whose literals took other ids in this build, by the id the stored bytes pass. */
private typedef WasmUnitRenumbering = {
	final functionIndex:Int;
	final ids:Map<Int, Int>;
}

/** Tracks one freshly lowered Wasm function that had no module-level side effects and can be cached after final encoding. */
private typedef PendingWasmUnit = {
	final name:String;
	final functionIndex:Int;
	final fingerprint:BackendUnitFingerprint;
	final previous:Null<StoredBackendUnit>;
	final state:WasmUnitState;

	/** Every literal lowering interned, in order. */
	final literals:Array<String>;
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
 *
 * A body names by index whatever the module held when it was lowered, so a unit also records what lowering had added to the
 * module by then (`WasmUnitState`) and is reused only where that is the same. String literals are the exception: their ids
 * depend on every literal met before them, so a unit records the literals its function interned, a reuse interns them again
 * in the same order, and `finalize` passes the pool the ids of this build.
 */
class WasmUnitCache {
	public static inline final LINEAR_FORMAT = "wasm-linear-v7";
	public static inline final GC_FORMAT = "wasm-gc-v5";

	final store:StoredBackendUnits;
	final format:String;
	final checkReuse:Bool;
	final bodyDigests:Null<WasmBodyDigestMemo>;
	final envFirst:Int;
	final envSecond:Int;
	final envThird:Int;
	final envFourth:Int;
	final digest = new WideDigest();
	final bodyDigestScratch = new WideDigest();

	final nextUnits:Map<String, StoredBackendUnit> = [];
	final pending:Array<PendingWasmUnit> = [];
	final prepared:Map<Int, BackendUnitFingerprint> = [];

	/** The functions `module` holds as stored bytes, until `finalize`. */
	final reused:Array<Int> = [];

	/** How many functions were reused directly from `store` without running `WasmFunctionLower.lower`. */
	public var reusedFunctions(default, null) = 0;

	final module:WasmModule;
	final literals:Null<WasmUnitLiterals>;
	final renumbered:Array<WasmUnitRenumbering> = [];

	/** The sizes of `module` when the cache was made, and the digest of what has been added past them. */
	final baseFunctions:Int;

	final baseTypes:Int;
	final baseGlobals:Int;
	final baseData:Int;
	final baseElements:Int;
	final stateDigest = new WideDigest();
	var stateFunctions = -1;
	var stateTypes = -1;
	var stateGlobals = -1;
	var stateData = -1;
	var stateElements = -1;
	var state:Null<WasmUnitState>;

	public function new(store:StoredBackendUnits, format:String, options:BackendOptions, program:IrProgram,
			module:WasmModule, functions:Map<String, Int>, globals:Map<String, Int>, strings:Map<String, Int>,
			methods:Map<String, String>, tableSlots:Map<String, Int>, staticDataAddresses:Map<String, Int>,
			closureTypes:Map<Int, WasmClosureTypes>, extraInts:Array<Int>, ?extraStrings:Map<String, String>,
			?literals:WasmUnitLiterals, ?targetCache:WasmTargetCache) {
		this.module = module;
		this.literals = literals;
		baseFunctions = module.functions.length;
		baseTypes = module.types.length;
		baseGlobals = module.globals.length;
		baseData = module.data.length;
		baseElements = module.tableElements.length;
		this.store = store;
		this.format = format;
		this.checkReuse = options.checkReuse == true;
		bodyDigests = targetCache == null ? null : targetCache.bodyDigests;
		if (bodyDigests != null)
			bodyDigests.begin(checkReuse);

		digest.reset();
		digest.string(format);
		digest.string(ValueText.of(options.target));
		digest.bool(options.debugNames == true);
		digest.bool(options.developmentMetadata != false);
		digest.bool(options.wasmRuntimeNeutral == true);
		digest.bool(options.wasmLegacyExceptions == true);
		digest.bool(options.wasmGcAllocationCount == true);
		digest.bool(options.wasmHostStacks == true);
		WasmIrDigest.digestProgramTables(program, digest);
		var nonNullFields = targetCache == null
			? compiler.ir.analysis.IrNonNullFields.of(program) : targetCache.nonNullFields(program, checkReuse);
		digest.int(program.objects.length);
		for (obj in program.objects) {
			var names = nonNullFields.namesOf(obj.name);
			digest.int(names.length);
			for (name in names)
				digest.string(name);
		}
		for (fn in program.functions) {
			var symId = fn.symbol.symbolId();
			var proven = nonNullFields.argumentsOfId(symId);
			var nonNullReturn = nonNullFields.returnsNonNullId(symId);
			if (proven.length > 0 || nonNullReturn) {
				digest.string(fn.name);
				digest.bool(nonNullReturn);
				digest.int(proven.length);
				for (index in proven)
					digest.int(index);
			}
		}
		digest.int(-1);
		digest.int(program.staticFields.length);
		for (sf in program.staticFields)
			digest.bool(nonNullFields.isNonNullGlobalId(compiler.core.Symbol.SymbolTable.intern(sf.name)));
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
		digest.int(module.memoryMax == null ? -1 : module.memoryMax);
		// A body names a global by index. What the global starts as is not in it: the string arena's cursor starts where the
		// literals end.
		digest.int(module.globals.length);
		for (global in module.globals) {
			digest.bool(global.mutable);
			digestValueType(global.type, digest);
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

	/**
	 * Fingerprints ahead of lowering the functions of a backend that has no safepoints to add to them, on every worker
	 * thread: each is a digest of that function's own IR. `functionIndices[i]` is the index of `functions[i]`.
	 */
	public function prepareFingerprints(functions:Array<IrFunction>, functionIndices:Array<Int>):Void {
		var count = functions.length,
			memo = bodyDigests,
			misses:Array<Int> = [];
		for (index in 0...count) {
			var known = memo == null ? null : memo.find(functions[index]);
			if (known != null)
				prepared.set(functionIndices[index], digestFunctionWithBody(digest, functions[index],
					functionIndices[index], known, []));
			else
				misses.push(index);
		}
		var missCount = misses.length;
		if (missCount == 0)
			return;
		var threads = missCount >= PARALLEL_MIN_FUNCTIONS ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1) {
			for (index in misses) {
				var fn = functions[index],
					bodyFp = WasmIrDigest.bodyFingerprint(fn.encodedBody(), bodyDigestScratch);
				if (memo != null)
					bodyFp = memo.keep(fn, bodyFp);
				prepared.set(functionIndices[index], digestFunctionWithBody(digest, fn, functionIndices[index],
					bodyFp, []));
			}
			return;
		}
		var bodyResults:Array<Null<BackendUnitFingerprint>> = [for (_ in 0...missCount) null];
		compiler.core.Parallel.forEachWith(missCount, threads, () -> new WideDigest(), (i, worker) -> {
			bodyResults[i] = WasmIrDigest.bodyFingerprint(functions[misses[i]].encodedBody(), worker);
		}, 16);
		for (i in 0...missCount) {
			var index = misses[i],
				fn = functions[index],
				bodyFp = bodyResults[i];
			if (bodyFp != null) {
				if (memo != null)
					bodyFp = memo.keep(fn, bodyFp);
				prepared.set(functionIndices[index], digestFunctionWithBody(digest, fn, functionIndices[index],
					bodyFp, []));
			}
		}
	}

	/** Computes the 128-bit fingerprint for lowering `fn` at `functionIndex` with `rootPoints`. */
	public function fingerprint(fn:IrFunction, functionIndex:Int,
			rootPoints:Array<WasmSafepoint>):BackendUnitFingerprint {
		if (rootPoints.length == 0) {
			var known = prepared.get(functionIndex);
			if (known != null)
				return known;
		}
		var memo = bodyDigests,
			bodyFp = memo == null ? null : memo.find(fn);
		if (bodyFp == null) {
			bodyFp = WasmIrDigest.bodyFingerprint(fn.encodedBody(), bodyDigestScratch);
			if (memo != null)
				bodyFp = memo.keep(fn, bodyFp);
		}
		return digestFunctionWithBody(digest, fn, functionIndex, bodyFp, rootPoints);
	}

	function digestFunctionWithBody(digest:WideDigest, fn:IrFunction, functionIndex:Int,
			bodyFp:BackendUnitFingerprint, rootPoints:Array<WasmSafepoint>):BackendUnitFingerprint {
		digest.reset();
		digest.digest(envFirst, envSecond, envThird, envFourth);
		digest.string(fn.name);
		digest.int(functionIndex);
		digest.digest(bodyFp.first, bodyFp.second, bodyFp.third, bodyFp.fourth);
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

	/** Notes the module as it stands before a function is lowered or reused. */
	public function beginLowering():WasmUnitMark {
		var log = literals;
		return {
			functions: module.functions.length,
			types: module.types.length,
			globals: module.globals.length,
			data: module.data.length,
			literals: log == null ? 0 : log.log.length,
			state: currentState()
		};
	}

	function currentState():WasmUnitState {
		var fnCount = module.functions.length,
			typeCount = module.types.length,
			globalCount = module.globals.length,
			dataCount = module.data.length,
			elemCount = module.tableElements.length;
		var current = state;
		if (current != null && fnCount == stateFunctions && typeCount == stateTypes && globalCount == stateGlobals
			&& dataCount == stateData && elemCount == stateElements)
			return current;
		var d = stateDigest;
		d.reset();
		d.int(fnCount - baseFunctions);
		for (index in baseFunctions...fnCount) {
			var fn = module.functions[index];
			d.string(fn.name);
			digestFunctionType(fn.type, d);
		}
		var tables = new std.bytes.BytesBuffer();
		WasmEncoder.writeTypeGroups(tables, module.types.slice(baseTypes));
		WasmEncoder.writeGlobals(tables, module.globals.slice(baseGlobals));
		d.byteRange(tables.rawBytes(), 0, tables.length);
		d.int(dataCount - baseData);
		d.int(elemCount - baseElements);
		for (index in baseElements...elemCount)
			d.int(module.tableElements[index]);
		d.finish();
		var next:WasmUnitState = {
			first: d.first,
			second: d.second,
			third: d.third,
			fourth: d.fourth
		};
		state = next;
		stateFunctions = fnCount;
		stateTypes = typeCount;
		stateGlobals = globalCount;
		stateData = dataCount;
		stateElements = elemCount;
		return next;
	}

	/**
	 * Attempts to reuse a cached encoded body for `fn`, interning the literals it passes. Returns the cached `WasmFunction`
	 * when it can be installed directly (not in `--check-reuse` mode), or null when the caller must lower `fn`.
	 */
	public function tryReuse(fn:IrFunction, functionIndex:Int, type:WasmFunctionType, fp:BackendUnitFingerprint,
			mark:WasmUnitMark):Null<WasmFunction> {
		var cached = store.lookup(format, fn.name, fp);
		if (cached == null || checkReuse)
			return null;
		var stored = readStored(cached.bytes);
		if (!sameState(stored.state, mark.state))
			return null;
		if (stored.literals.length > 0) {
			var pool = literals;
			if (pool == null)
				throw new InternalError('Cached Wasm unit ${fn.name} has literals its backend does not pool');
			var ids:Map<Int, Int> = [], moved = false;
			for (literal in stored.literals) {
				var id = pool.intern(literal.value);
				ids.set(literal.id, id);
				if (id != literal.id)
					moved = true;
			}
			if (moved)
				renumbered.push({functionIndex: functionIndex, ids: ids});
		}
		nextUnits.set(fn.name, cached);
		reusedFunctions++;
		reused.push(functionIndex);
		return new WasmFunction(fn.name, type, null, null, stored.body);
	}

	/**
	 * Records a freshly lowered function if lowering caused zero lazy mutations to `module` since `mark` (so the function is
	 * safe to replay from `encodedBody` on future builds).
	 */
	public function noteLowered(fn:IrFunction, functionIndex:Int, fp:BackendUnitFingerprint, mark:WasmUnitMark):Void {
		if (module.functions.length != mark.functions
			|| module.types.length != mark.types
			|| module.globals.length != mark.globals
			|| module.data.length != mark.data)
			return;
		var previous = checkReuse ? store.lookup(format, fn.name, fp) : null,
			log = literals;
		pending.push({
			name: fn.name,
			functionIndex: functionIndex,
			fingerprint: fp,
			previous: previous,
			state: mark.state,
			literals: log == null ? [] : log.log.slice(mark.literals)
		});
	}

	static function sameState(a:WasmUnitState, b:WasmUnitState):Bool
		return a.first == b.first && a.second == b.second && a.third == b.third && a.fourth == b.fourth;

	/**
	 * The stored form of the body of `entry`, or null when its literals cannot be told apart from the other constants it
	 * passes the pool, which a later build could then not renumber.
	 */
	function storedBytes(entry:PendingWasmUnit, fn:WasmFunction, body:std.bytes.Bytes):Null<std.bytes.Bytes> {
		var passed:Array<WasmUnitLiteral> = [];
		var pool = literals;
		if (pool != null && entry.literals.length > 0) {
			var values:Map<Int, String> = [];
			for (value in entry.literals)
				values.set(pool.intern(value), value);
			var poolFunction = pool.poolFunction(),
				instructions = fn.encodedBody == null ? fn.body : WasmBodyDecoder.decode(fn.name, fn.type, body).body,
				found:Map<Int, Bool> = [];
			for (index in 1...instructions.length)
				if (callsPool(instructions[index], poolFunction))
					switch instructions[index - 1] {
						case I32Const(id):
							if (!values.exists(id))
								return null;
							found.set(id, true);
						default:
					}
			// Each literal in the order lowering met it, which a reuse repeats.
			for (value in entry.literals) {
				var id = pool.intern(value);
				if (!found.exists(id))
					return null;
				passed.push({id: id, value: value});
			}
		}
		var output = new std.bytes.BytesBuffer(body.length + 32);
		output.addInt32(entry.state.first);
		output.addInt32(entry.state.second);
		output.addInt32(entry.state.third);
		output.addInt32(entry.state.fourth);
		output.addInt32(passed.length);
		for (literal in passed) {
			var utf8 = std.bytes.Bytes.ofString(literal.value);
			output.addInt32(literal.id);
			output.addInt32(utf8.length);
			output.add(utf8);
		}
		output.add(body);
		return output.rawBytes().sub(0, output.length);
	}

	static function readStored(bytes:std.bytes.Bytes):WasmStoredBody {
		var state:WasmUnitState = {
			first: bytes.getInt32(0),
			second: bytes.getInt32(4),
			third: bytes.getInt32(8),
			fourth: bytes.getInt32(12)
		};
		var count = bytes.getInt32(16), at = 20, passed:Array<WasmUnitLiteral> = [];
		for (_ in 0...count) {
			var id = bytes.getInt32(at), length = bytes.getInt32(at + 4);
			passed.push({id: id, value: bytes.getString(at + 8, length)});
			at += 8 + length;
		}
		return {state: state, literals: passed, body: std.bytes.Bytes.view(bytes, at, bytes.length - at)};
	}

	static function callsPool(instruction:WasmInstruction, poolFunction:Int):Bool
		return switch instruction {
			case Call(index): index == poolFunction;
			default: false;
		};

	/** Passes the pool this build's ids, in place of those the stored body was written with. */
	static function renumber(body:Array<WasmInstruction>, poolFunction:Int, ids:Map<Int, Int>):Void {
		for (index in 1...body.length)
			if (callsPool(body[index], poolFunction))
				switch body[index - 1] {
					case I32Const(id):
						var next = ids.get(id);
						if (next != null)
							body[index - 1] = I32Const(next);
					default:
				}
	}

	function record(entry:PendingWasmUnit, fn:WasmFunction, body:std.bytes.Bytes):Void {
		var bytes = storedBytes(entry, fn, body);
		if (bytes == null)
			return;
		var previous = entry.previous;
		// A unit written under other ids holds the same code; only one written under these can be compared byte for byte.
		if (previous != null && sameIds(readStored(previous.bytes), readStored(bytes))
			&& readStored(previous.bytes).body.compare(body) != 0)
			throw new InternalError('--check-reuse: cached Wasm unit for ${entry.name} differs from fresh lowering');
		nextUnits.set(entry.name, StoredBackendUnits.makeUnit(entry.name, entry.fingerprint, bytes));
	}

	static function sameIds(a:WasmStoredBody, b:WasmStoredBody):Bool {
		if (!sameState(a.state, b.state) || a.literals.length != b.literals.length)
			return false;
		for (index in 0...a.literals.length)
			if (a.literals[index].id != b.literals[index].id)
				return false;
		return true;
	}

	static inline final PARALLEL_MIN_FUNCTIONS = 32;

	/**
	 * Finalizes all cacheable lowered functions after post-lowering passes (`WasmExceptionLowering`, `WasmFuelMetering`, GC
	 * allocation instrumentation) have run, validates `--check-reuse` matches, and records the updated units in `store`.
	 * When `decodeAll` is true (release whole-module passes), every reused function is read back into instructions; when
	 * false (development builds), only functions whose pooled string literal ids shifted are decoded, leaving untouched
	 * reused bodies pre-encoded straight through validation and module encoding.
	 */
	public function finalize(module:WasmModule, decodeAll:Bool = true):Void {
		var count = pending.length;
		var threads = count >= PARALLEL_MIN_FUNCTIONS ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1) {
			var scratch = new std.bytes.BytesBuffer();
			for (entry in pending) {
				var fn = module.functionAt(entry.functionIndex);
				record(entry, fn, WasmEncoder.encodeFunctionBody(fn, scratch));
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
				record(entry, fns[index], bytes);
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
		if (decodeAll)
			decodeReused(module);
		else
			decodeRenumbered(module);
	}

	function decodeRenumbered(module:WasmModule):Void {
		var pool = literals;
		if (pool == null || renumbered.length == 0)
			return;
		var poolFn = pool.poolFunction();
		for (entry in renumbered) {
			var fn = module.functionAt(entry.functionIndex), bytes = fn.encodedBody;
			if (bytes == null)
				continue;
			var decoded = WasmBodyDecoder.decode(fn.name, fn.type, bytes);
			renumber(decoded.body, poolFn, entry.ids);
			module.setFunction(entry.functionIndex, decoded);
		}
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
		var pool = literals;
		if (pool != null)
			for (entry in renumbered)
				renumber(module.functionAt(entry.functionIndex).body, pool.poolFunction(), entry.ids);
	}

	static function digestIntMap(map:Map<String, Int>, d:WideDigest):Void {
		var keys = [for (key in map.keys()) key];
		std.Comparison.sort(keys);
		d.int(keys.length);
		for (key in keys) {
			d.string(key);
			d.int(map.get(key) ?? 0);
		}
	}

	static function digestStringMap(map:Map<String, String>, d:WideDigest):Void {
		var keys = [for (key in map.keys()) key];
		std.Comparison.sort(keys);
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
		entries.sort((a, b) -> std.Comparison.compare(a.key, b.key));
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
