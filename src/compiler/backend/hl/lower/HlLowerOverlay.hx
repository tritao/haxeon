package compiler.backend.hl.lower;

import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.incremental.HlRequestKeys;
import compiler.backend.hl.incremental.HlSymbolRequest;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRuntimeHeader;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.ir.Ir.IrScalarStorage;
import compiler.core.Symbol.SymbolId;
import compiler.ir.Ir.IrType;
import compiler.ir.IrTypeIds;

/**
 * Per-worker append-only flat buffers holding the chronological symbol logs of all functions lowered on that worker.
 * Each function owns a contiguous slice `[opStart, opEnd)` (and corresponding starts in `ints`, `floats`, `strings`,
 * `globalTypes`), avoiding any per-function array or wrapper allocations during Phase 1.
 */
@:nullSafety(Strict)
class HlWorkerLog {
	public static inline final INT = 0;
	public static inline final FLOAT = 1;
	public static inline final STRING = 2;
	public static inline final TYPE = 3;
	public static inline final REF = 4;
	public static inline final RUNTIME_HEADER = 5;
	public static inline final NARROW_STORAGE = 6;
	public static inline final GLOBAL = 7;
	public static inline final STRING_LITERAL = 8;
	public static inline final ENUM_VALUE = 9;

	public final ops:Array<Int> = [];
	public final ints:Array<Int> = [];
	public final floats:Array<Float> = [];
	public final strings:Array<String> = [];
	public final globalTypes:Array<IrType> = [];

	public function new() {}
}

/**
 * Per-worker append-only flat buffer recording `HlLoweringView` fact reads `(kind, name)` during parallel relocatable
 * lowering so Phase 3 can replay them into `HlLoweringView` in deterministic program order.
 */
@:nullSafety(Strict)
class HlWorkerFactLog {
	public final kinds:Array<Int> = [];
	public final symbols:Array<SymbolId> = [];

	/** Start offset in `kinds` / `symbols` for the function currently being lowered. */
	public var start(default, null) = 0;

	public function new() {}

	public inline function beginFunction():Void
		start = kinds.length;

	public inline function hasPending():Bool
		return kinds.length > start;

	public inline function record(kind:Int, symbol:SymbolId):Void {
		kinds.push(kind);
		symbols.push(symbol);
	}
}

/**
 * Per-worker append-only flat buffer recording the `HlSymbolRequest`s made during parallel relocatable lowering (a function's
 * repeated type requests once: `typesLogged`).
 * Indices returned by `HlLowerOverlay` may be temporary local indices (`>= base*`) and are remapped during Phase 3
 * replay (`HlLowerMerger.replayRequests`) after the function's symbol log is merged into `HlSymbolTable`.
 */
@:nullSafety(Strict)
class HlWorkerRequestLog {
	public static inline final CONST_INT = 0;
	public static inline final CONST_FLOAT = 1;
	public static inline final CONST_STRING = 2;
	public static inline final TYPE_OF = 3;
	public static inline final REF_TO = 4;
	public static inline final RUNTIME_HEADER = 5;
	public static inline final NARROW_STORAGE = 6;
	public static inline final GLOBAL_SLOT = 7;
	public static inline final GLOBAL_BY_NAME = 8;
	public static inline final STRING_LITERAL = 9;
	public static inline final ENUM_VALUE = 10;
	public static inline final FUNCTION_REF = 11;
	public static inline final FIELD_SLOT = 12;
	public static inline final METHOD_SLOT = 13;
	public static inline final INTERFACE_TYPE = 14;
	public static inline final METHOD_SLOT_KNOWN = 15;

	public final ops:Array<Int> = [];
	public final ints:Array<Int> = [];
	public final floats:Array<Float> = [];
	public final strings:Array<String> = [];
	public final types:Array<IrType> = [];
	public final layouts:Array<IrScalarStorage> = [];

	/** Start offsets for the function currently being lowered. */
	public var opStart(default, null) = 0;

	public var intStart(default, null) = 0;
	public var floatStart(default, null) = 0;
	public var strStart(default, null) = 0;
	public var typeStart(default, null) = 0;
	public var layoutStart(default, null) = 0;

	/**
	 * Per type id, the function that last logged its `TYPE_OF`, and its `REF_TO`, as `functionStamp` numbers it (0: none). Lowering
	 * asks for a type's index at every register of the type, and the replay keeps only a function's first request of each
	 * (`HlRequestKeys.recordKey`), so the log keeps only that one. The tables are this worker's and last its lowering.
	 */
	final typesLogged:Array<Int> = [];

	final referencesLogged:Array<Int> = [];
	var functionStamp = 1;

	public function new() {}

	public inline function beginFunction():Void {
		opStart = ops.length;
		intStart = ints.length;
		floatStart = floats.length;
		strStart = strings.length;
		typeStart = types.length;
		layoutStart = layouts.length;
		functionStamp++;
	}

	/** Whether the function being lowered has not logged `typeId` in `logged` yet, marking it logged. */
	function firstInFunction(logged:Array<Int>, typeId:Int):Bool {
		while (logged.length <= typeId)
			logged.push(0);
		if (logged[typeId] == functionStamp)
			return false;
		logged[typeId] = functionStamp;
		return true;
	}

	public inline function recordConstInt(value:Int, index:Int):Void {
		ops.push(CONST_INT);
		ints.push(value);
		ints.push(index);
	}

	public inline function recordConstFloat(value:Float, index:Int):Void {
		ops.push(CONST_FLOAT);
		floats.push(value);
		ints.push(index);
	}

	public inline function recordConstString(value:String, index:Int):Void {
		ops.push(CONST_STRING);
		strings.push(value);
		ints.push(index);
	}

	public inline function recordType(typeId:Int, index:Int):Void
		if (firstInFunction(typesLogged, typeId)) {
			ops.push(TYPE_OF);
			ints.push(typeId);
			ints.push(index);
		}

	public inline function recordRefTo(typeId:Int, index:Int):Void
		if (firstInFunction(referencesLogged, typeId)) {
			ops.push(REF_TO);
			ints.push(typeId);
			ints.push(index);
		}

	public inline function recordRuntimeHeader(kind:HlRuntimeHeader, index:Int):Void {
		ops.push(RUNTIME_HEADER);
		ints.push(switch kind {
			case BytesHeader: 0;
			case ArrayHeader: 1;
			case StringHeader: 2;
		});
		ints.push(index);
	}

	public inline function recordNativeStorage(type:IrType, layout:IrScalarStorage, index:Null<Int>):Void {
		ops.push(NARROW_STORAGE);
		types.push(type);
		layouts.push(layout);
		ints.push(index == null ? -1 : index);
	}

	public inline function recordGlobalSlot(name:String, type:IrType, index:Int):Void {
		ops.push(GLOBAL_SLOT);
		strings.push(name);
		types.push(type);
		ints.push(index);
	}

	public inline function recordGlobalByName(name:String, index:Int):Void {
		ops.push(GLOBAL_BY_NAME);
		strings.push(name);
		ints.push(index);
	}

	public inline function recordStringLiteral(value:String, index:Int):Void {
		ops.push(STRING_LITERAL);
		strings.push(value);
		ints.push(index);
	}

	public inline function recordEnumValue(enumName:String, constructor:Int, index:Int):Void {
		ops.push(ENUM_VALUE);
		strings.push(enumName);
		ints.push(constructor);
		ints.push(index);
	}

	public inline function recordFunctionRef(name:String, index:Int):Void {
		ops.push(FUNCTION_REF);
		strings.push(name);
		ints.push(index);
	}

	public inline function recordFieldSlot(owner:String, name:String, index:Int):Void {
		ops.push(FIELD_SLOT);
		strings.push(owner);
		strings.push(name);
		ints.push(index);
	}

	public inline function recordMethodSlot(typeName:String, name:String, slot:Int):Void {
		ops.push(METHOD_SLOT);
		strings.push(typeName);
		strings.push(name);
		ints.push(slot);
	}

	public inline function recordInterfaceType(name:String, index:Int):Void {
		ops.push(INTERFACE_TYPE);
		strings.push(name);
		ints.push(index);
	}

	public inline function recordMethodSlotKnown(typeName:String, name:String, answer:Int):Void {
		ops.push(METHOD_SLOT_KNOWN);
		strings.push(typeName);
		strings.push(name);
		ints.push(answer);
	}
}

/**
 * Per-worker read-only overlay over `HlSymbolTable` for Phase 1 of parallel lowering.
 * Reads `base` without mutating it; assigns temporary local indices `>= base*` to newly-requested symbols and appends
 * them in chronological order to `log` for Phase 2 replay and in-place remapping.
 */
@:nullSafety(Strict)
class HlLowerOverlay {
	static inline final LINEAR_LIMIT = 16;

	public final log = new HlWorkerLog();

	final base:HlSymbolTable;
	final baseInts:Int;
	final baseFloats:Int;
	final baseStrings:Int;
	final baseTypes:Int;
	final baseGlobals:Int;
	final baseHasStringConstants:Bool;

	/** Worker-wide read-only caches of `base` lookups: -1 = unknown, -2 = absent from base, >= 0 = base index. */
	final baseTypeCache:Array<Int> = [];

	final baseRefCache:Array<Int> = [];
	var baseHeader0 = -1;
	var baseHeader1 = -1;
	var baseHeader2 = -1;
	final baseNarrowCache:Array<Int> = [-1, -1, -1, -1, -1, -1, -1];

	/** Per-function local symbol tables (linear scan up to LINEAR_LIMIT, overflow Map only for large functions). */
	final localIntValues:Array<Int> = [];

	var localIntMap:Null<Map<Int, Int>> = null;

	final localFloatKeys:Array<String> = [];
	var localFloatMap:Null<Map<String, Int>> = null;

	final localStringValues:Array<String> = [];
	var localStringMap:Null<Map<String, Int>> = null;

	final localTypeIds:Array<Int> = [];
	final localTypeKeys:Array<String> = [];
	final localTypeSlots:Array<Int> = [];
	var localTypeMap:Null<Map<Int, Int>> = null;
	var localTypeKeyMap:Null<Map<String, Int>> = null;

	final localRefIds:Array<Int> = [];
	final localRefKeys:Array<String> = [];
	final localRefSlots:Array<Int> = [];
	var localRefMap:Null<Map<Int, Int>> = null;
	var localRefKeyMap:Null<Map<String, Int>> = null;

	var localHeader0 = -1;
	var localHeader1 = -1;
	var localHeader2 = -1;
	final localNarrowSlots:Array<Int> = [-1, -1, -1, -1, -1, -1, -1];
	var hasLocalNarrow = false;
	var localTypeCount = 0;

	final localGlobalNames:Array<String> = [];
	var localGlobalMap:Null<Map<String, Int>> = null;
	final localStringConstValues:Array<String> = [];
	final localStringConstSlots:Array<Int> = [];
	var localStringConstMap:Null<Map<String, Int>> = null;
	var localGlobalCount = 0;

	/** Start offsets in `log` for the function currently being lowered. */
	public var opStart(default, null) = 0;

	public var intStart(default, null) = 0;
	public var floatStart(default, null) = 0;
	public var strStart(default, null) = 0;
	public var globalTypeStart(default, null) = 0;

	public function new(base:HlSymbolTable) {
		this.base = base;
		baseInts = base.ints.length;
		baseFloats = base.floats.length;
		baseStrings = base.stringCount;
		baseTypes = base.types.length;
		baseGlobals = base.globalCount;
		baseHasStringConstants = base.stringConstantCount > 0;
	}

	/** Resets per-function local tables and marks the start offsets in `log` for the next function. */
	public function beginFunction():Void {
		if (log.ops.length > opStart) {
			if (localIntValues.length > 0) {
				localIntValues.truncate(0);
				if (localIntMap != null) {
					localIntMap.clear();
					localIntMap = null;
				}
			}
			if (localFloatKeys.length > 0) {
				localFloatKeys.truncate(0);
				if (localFloatMap != null) {
					localFloatMap.clear();
					localFloatMap = null;
				}
			}
			if (localStringValues.length > 0) {
				localStringValues.truncate(0);
				if (localStringMap != null) {
					localStringMap.clear();
					localStringMap = null;
				}
			}
			if (localTypeCount > 0) {
				localTypeCount = 0;
				if (localTypeIds.length > 0) {
					localTypeIds.truncate(0);
					localTypeKeys.truncate(0);
					localTypeSlots.truncate(0);
					if (localTypeMap != null) {
						localTypeMap.clear();
						localTypeMap = null;
					}
					if (localTypeKeyMap != null) {
						localTypeKeyMap.clear();
						localTypeKeyMap = null;
					}
				}
				if (localRefIds.length > 0) {
					localRefIds.truncate(0);
					localRefKeys.truncate(0);
					localRefSlots.truncate(0);
					if (localRefMap != null) {
						localRefMap.clear();
						localRefMap = null;
					}
					if (localRefKeyMap != null) {
						localRefKeyMap.clear();
						localRefKeyMap = null;
					}
				}
				localHeader0 = -1;
				localHeader1 = -1;
				localHeader2 = -1;
				if (hasLocalNarrow) {
					for (i in 0...7)
						localNarrowSlots[i] = -1;
					hasLocalNarrow = false;
				}
			}
			if (localGlobalCount > 0) {
				localGlobalCount = 0;
				if (localGlobalNames.length > 0) {
					localGlobalNames.truncate(0);
					localGlobalSlots.truncate(0);
					if (localGlobalMap != null) {
						localGlobalMap.clear();
						localGlobalMap = null;
					}
				}
				if (localStringConstValues.length > 0) {
					localStringConstValues.truncate(0);
					localStringConstSlots.truncate(0);
					if (localStringConstMap != null) {
						localStringConstMap.clear();
						localStringConstMap = null;
					}
				}
			}
		}
		opStart = log.ops.length;
		intStart = log.ints.length;
		floatStart = log.floats.length;
		strStart = log.strings.length;
		globalTypeStart = log.globalTypes.length;
	}

	/** Whether the function just lowered requested any symbols absent from `base`. */
	public inline function hasPending():Bool
		return log.ops.length > opStart;

	public function internInt(value:Int):Int {
		var known = base.findInt(value);
		if (known != null)
			return known;
		var map = localIntMap;
		if (map != null) {
			var local = map.get(value);
			if (local != null)
				return baseInts + local;
		} else {
			for (i in 0...localIntValues.length)
				if (localIntValues[i] == value)
					return baseInts + i;
		}
		var slot = localIntValues.length;
		localIntValues.push(value);
		if (map != null)
			map.set(value, slot);
		else if (localIntValues.length == LINEAR_LIMIT) {
			map = [];
			for (i in 0...localIntValues.length)
				map.set(localIntValues[i], i);
			localIntMap = map;
		}
		log.ops.push(HlWorkerLog.INT);
		log.ints.push(value);
		return baseInts + slot;
	}

	public function internFloat(value:Float):Int {
		var key = HlSymbolTable.floatKey(value);
		var known = base.findFloatKey(key);
		if (known != null)
			return known;
		var map = localFloatMap;
		if (map != null) {
			var local = map.get(key);
			if (local != null)
				return baseFloats + local;
		} else {
			for (i in 0...localFloatKeys.length)
				if (localFloatKeys[i] == key)
					return baseFloats + i;
		}
		var slot = localFloatKeys.length;
		localFloatKeys.push(key);
		if (map != null)
			map.set(key, slot);
		else if (localFloatKeys.length == LINEAR_LIMIT) {
			map = [];
			for (i in 0...localFloatKeys.length)
				map.set(localFloatKeys[i], i);
			localFloatMap = map;
		}
		log.ops.push(HlWorkerLog.FLOAT);
		log.floats.push(value);
		return baseFloats + slot;
	}

	public function internString(value:String):Int {
		var known = base.findString(value);
		if (known != null)
			return known;
		var map = localStringMap;
		if (map != null) {
			var local = map.get(value);
			if (local != null)
				return baseStrings + local;
		} else {
			for (i in 0...localStringValues.length)
				if (localStringValues[i] == value)
					return baseStrings + i;
		}
		var slot = localStringValues.length;
		localStringValues.push(value);
		if (map != null)
			map.set(value, slot);
		else if (localStringValues.length == LINEAR_LIMIT) {
			map = [];
			for (i in 0...localStringValues.length)
				map.set(localStringValues[i], i);
			localStringMap = map;
		}
		log.ops.push(HlWorkerLog.STRING);
		log.strings.push(value);
		return baseStrings + slot;
	}

	public function internTypeId(id:Int):Int {
		var cached = base.findTypeIdCached(id);
		if (cached >= 0)
			return cached;
		var workerCached = id < baseTypeCache.length ? baseTypeCache[id] : -1;
		if (workerCached >= 0)
			return workerCached;
		var key:Null<String> = null;
		if (workerCached == -1) {
			key = HlSymbolTable.typeKey(IrTypeIds.type(id));
			var found = base.findTypeKey(key);
			while (baseTypeCache.length <= id)
				baseTypeCache.push(-1);
			if (found != null) {
				baseTypeCache[id] = found;
				return found;
			}
			baseTypeCache[id] = -2;
		}
		var map = localTypeMap;
		if (map != null) {
			var local = map.get(id);
			if (local != null)
				return baseTypes + local;
		} else {
			for (i in 0...localTypeIds.length)
				if (localTypeIds[i] == id)
					return baseTypes + localTypeSlots[i];
		}
		// Distinct IR type ids can share an HL type key (e.g. two Virtual or Structure types both lower to dyn);
		// reuse the same local overlay slot so register allocation matches sequential lowering byte-for-byte.
		if (key == null)
			key = HlSymbolTable.typeKey(IrTypeIds.type(id));
		var existingSlot = -1;
		var keyMap = localTypeKeyMap;
		if (keyMap != null) {
			var foundSlot = keyMap.get(key);
			if (foundSlot != null)
				existingSlot = foundSlot;
		} else {
			for (i in 0...localTypeKeys.length)
				if (localTypeKeys[i] == key) {
					existingSlot = localTypeSlots[i];
					break;
				}
		}
		var slot = existingSlot >= 0 ? existingSlot : localTypeCount++;
		localTypeIds.push(id);
		localTypeKeys.push(key);
		localTypeSlots.push(slot);
		if (map != null)
			map.set(id, slot);
		else if (localTypeIds.length == LINEAR_LIMIT) {
			map = [];
			for (i in 0...localTypeIds.length)
				map.set(localTypeIds[i], localTypeSlots[i]);
			localTypeMap = map;
		}
		if (keyMap != null) {
			if (existingSlot < 0)
				keyMap.set(key, slot);
		} else if (localTypeKeys.length == LINEAR_LIMIT) {
			keyMap = [];
			for (i in 0...localTypeKeys.length)
				if (!keyMap.exists(localTypeKeys[i]))
					keyMap.set(localTypeKeys[i], localTypeSlots[i]);
			localTypeKeyMap = keyMap;
		}
		if (existingSlot < 0) {
			log.ops.push(HlWorkerLog.TYPE);
			log.ints.push(id);
		}
		return baseTypes + slot;
	}

	public function internReferenceId(id:Int):Int {
		var workerCached = id < baseRefCache.length ? baseRefCache[id] : -1;
		if (workerCached >= 0)
			return workerCached;
		var key:Null<String> = null;
		if (workerCached == -1) {
			key = "ref:" + HlSymbolTable.typeKey(IrTypeIds.type(id));
			var found = base.findTypeKey(key);
			while (baseRefCache.length <= id)
				baseRefCache.push(-1);
			if (found != null) {
				baseRefCache[id] = found;
				return found;
			}
			baseRefCache[id] = -2;
		}
		var map = localRefMap;
		if (map != null) {
			var local = map.get(id);
			if (local != null)
				return baseTypes + local;
		} else {
			for (i in 0...localRefIds.length)
				if (localRefIds[i] == id)
					return baseTypes + localRefSlots[i];
		}
		if (key == null)
			key = "ref:" + HlSymbolTable.typeKey(IrTypeIds.type(id));
		var existingSlot = -1;
		var keyMap = localRefKeyMap;
		if (keyMap != null) {
			var foundSlot = keyMap.get(key);
			if (foundSlot != null)
				existingSlot = foundSlot;
		} else {
			for (i in 0...localRefKeys.length)
				if (localRefKeys[i] == key) {
					existingSlot = localRefSlots[i];
					break;
				}
		}
		var slot = existingSlot >= 0 ? existingSlot : localTypeCount++;
		localRefIds.push(id);
		localRefKeys.push(key);
		localRefSlots.push(slot);
		if (map != null)
			map.set(id, slot);
		else if (localRefIds.length == LINEAR_LIMIT) {
			map = [];
			for (i in 0...localRefIds.length)
				map.set(localRefIds[i], localRefSlots[i]);
			localRefMap = map;
		}
		if (keyMap != null) {
			if (existingSlot < 0)
				keyMap.set(key, slot);
		} else if (localRefKeys.length == LINEAR_LIMIT) {
			keyMap = [];
			for (i in 0...localRefKeys.length)
				if (!keyMap.exists(localRefKeys[i]))
					keyMap.set(localRefKeys[i], localRefSlots[i]);
			localRefKeyMap = keyMap;
		}
		if (existingSlot < 0) {
			log.ops.push(HlWorkerLog.REF);
			log.ints.push(id);
		}
		return baseTypes + slot;
	}

	public function internRuntimeHeader(kind:HlRuntimeHeader):Int {
		var code = switch kind {
			case BytesHeader: 0;
			case ArrayHeader: 1;
			case StringHeader: 2;
		};
		var workerCached = switch code {
			case 0: baseHeader0;
			case 1: baseHeader1;
			default: baseHeader2;
		};
		if (workerCached >= 0)
			return workerCached;
		if (workerCached == -1) {
			var found = base.findTypeKey(HlSymbolTable.runtimeHeaderKey(kind));
			if (found != null) {
				switch code {
					case 0: baseHeader0 = found;
					case 1: baseHeader1 = found;
					default: baseHeader2 = found;
				}
				return found;
			}
			switch code {
				case 0: baseHeader0 = -2;
				case 1: baseHeader1 = -2;
				default: baseHeader2 = -2;
			}
		}
		var local = switch code {
			case 0: localHeader0;
			case 1: localHeader1;
			default: localHeader2;
		};
		if (local >= 0)
			return baseTypes + local;
		var slot = localTypeCount++;
		switch code {
			case 0: localHeader0 = slot;
			case 1: localHeader1 = slot;
			default: localHeader2 = slot;
		}
		log.ops.push(HlWorkerLog.RUNTIME_HEADER);
		log.ints.push(code);
		return baseTypes + slot;
	}

	public function internNarrowStorage(type:IrType, layout:Null<IrScalarStorage>):Null<Int> {
		var code = HlSymbolTable.narrowStorageCode(type, layout);
		if (code < 0)
			return null;
		var workerCached = baseNarrowCache[code];
		if (workerCached >= 0)
			return workerCached;
		if (workerCached == -1) {
			var found = base.findTypeKey(HlSymbolTable.narrowStorageKeyOf(code));
			if (found != null) {
				baseNarrowCache[code] = found;
				return found;
			}
			baseNarrowCache[code] = -2;
		}
		var local = localNarrowSlots[code];
		if (local >= 0)
			return baseTypes + local;
		var slot = localTypeCount++;
		localNarrowSlots[code] = slot;
		hasLocalNarrow = true;
		log.ops.push(HlWorkerLog.NARROW_STORAGE);
		log.ints.push(code);
		return baseTypes + slot;
	}

	public function internGlobal(name:String, type:IrType):Int {
		var existing = lookupGlobal(name);
		if (existing >= 0)
			return existing;
		var slot = addLocalGlobal(name);
		log.ops.push(HlWorkerLog.GLOBAL);
		log.strings.push(name);
		log.globalTypes.push(type);
		return baseGlobals + slot;
	}

	public function internStringConstant(value:String):Int {
		if (baseHasStringConstants) {
			var known = base.findGlobal(HlSymbolTable.STRING_CONSTANT_PREFIX + value);
			if (known != null)
				return known;
		}
		var map = localStringConstMap;
		if (map != null) {
			var local = map.get(value);
			if (local != null)
				return baseGlobals + local;
		} else {
			for (i in 0...localStringConstValues.length)
				if (localStringConstValues[i] == value)
					return baseGlobals + localStringConstSlots[i];
		}
		var slot = localGlobalCount++;
		localStringConstValues.push(value);
		localStringConstSlots.push(slot);
		if (map != null)
			map.set(value, slot);
		else if (localStringConstValues.length == LINEAR_LIMIT) {
			map = [];
			for (i in 0...localStringConstValues.length)
				map.set(localStringConstValues[i], localStringConstSlots[i]);
			localStringConstMap = map;
		}
		log.ops.push(HlWorkerLog.STRING_LITERAL);
		log.strings.push(value);
		return baseGlobals + slot;
	}

	public function internEnumConstant(enumName:String, constructor:Int):Int {
		var name = HlSymbolTable.ENUM_CONSTANT_PREFIX + enumName + ":" + constructor;
		var existing = lookupGlobal(name);
		if (existing >= 0)
			return existing;
		var slot = addLocalGlobal(name);
		log.ops.push(HlWorkerLog.ENUM_VALUE);
		log.strings.push(enumName);
		log.ints.push(constructor);
		return baseGlobals + slot;
	}

	final localGlobalSlots:Array<Int> = [];

	function lookupGlobal(name:String):Int {
		var known = base.findGlobal(name);
		if (known != null)
			return known;
		var map = localGlobalMap;
		if (map != null) {
			var local = map.get(name);
			if (local != null)
				return baseGlobals + local;
			return -1;
		}
		for (i in 0...localGlobalNames.length)
			if (localGlobalNames[i] == name)
				return baseGlobals + localGlobalSlots[i];
		return -1;
	}

	function addLocalGlobal(name:String):Int {
		var slot = localGlobalCount++;
		localGlobalNames.push(name);
		localGlobalSlots.push(slot);
		var map = localGlobalMap;
		if (map != null)
			map.set(name, slot);
		else if (localGlobalNames.length == LINEAR_LIMIT) {
			map = [];
			for (i in 0...localGlobalNames.length)
				map.set(localGlobalNames[i], localGlobalSlots[i]);
			localGlobalMap = map;
		}
		return slot;
	}
}

/**
 * Phase 2 sequential merger: replays each function's slice of `HlWorkerLog` into the main `HlSymbolTable` in program
 * order and remaps the function's temporary local indices 100% in-place with zero per-function allocations.
 */
@:nullSafety(Strict)
class HlLowerMerger {
	final symbols:HlSymbolTable;
	final baseInts:Int;
	final baseFloats:Int;
	final baseStrings:Int;
	final baseTypes:Int;
	final baseGlobals:Int;

	final remapInts:Array<Int> = [];
	final remapFloats:Array<Int> = [];
	final remapStrings:Array<Int> = [];
	final remapTypes:Array<Int> = [];
	final remapGlobals:Array<Int> = [];

	public function new(symbols:HlSymbolTable, baseInts:Int, baseFloats:Int, baseStrings:Int, baseTypes:Int,
			baseGlobals:Int) {
		this.symbols = symbols;
		this.baseInts = baseInts;
		this.baseFloats = baseFloats;
		this.baseStrings = baseStrings;
		this.baseTypes = baseTypes;
		this.baseGlobals = baseGlobals;
	}

	/** Replays `log[opStart..opEnd)` against `symbols` and remaps `fn`'s temporary local indices in-place. */
	public function merge(fn:HlFunction, log:HlWorkerLog, opStart:Int, opEnd:Int, intStart:Int, floatStart:Int,
			strStart:Int, globalTypeStart:Int):Void {
		remapInts.truncate(0);
		remapFloats.truncate(0);
		remapStrings.truncate(0);
		remapTypes.truncate(0);
		remapGlobals.truncate(0);
		var ops = log.ops,
			ints = log.ints,
			floats = log.floats,
			strings = log.strings,
			globalTypes = log.globalTypes,
			iInt = intStart,
			iFloat = floatStart,
			iStr = strStart,
			iGlobalType = globalTypeStart;
		for (i in opStart...opEnd) {
			switch ops[i] {
				case HlWorkerLog.INT:
					remapInts.push(symbols.internInt(ints[iInt++]));
				case HlWorkerLog.FLOAT:
					remapFloats.push(symbols.internFloat(floats[iFloat++]));
				case HlWorkerLog.STRING:
					remapStrings.push(symbols.internString(strings[iStr++]));
				case HlWorkerLog.TYPE:
					remapTypes.push(symbols.internTypeId(ints[iInt++]));
				case HlWorkerLog.REF:
					remapTypes.push(symbols.internReferenceId(ints[iInt++]));
				case HlWorkerLog.RUNTIME_HEADER:
					var kind:HlRuntimeHeader = switch ints[iInt++] {
						case 0: BytesHeader;
						case 1: ArrayHeader;
						default: StringHeader;
					};
					remapTypes.push(symbols.internRuntimeHeader(kind));
				case HlWorkerLog.NARROW_STORAGE:
					remapTypes.push(symbols.internNarrowStorageCode(ints[iInt++]));
				case HlWorkerLog.GLOBAL:
					remapGlobals.push(symbols.internGlobal(strings[iStr++], globalTypes[iGlobalType++]));
				case HlWorkerLog.STRING_LITERAL:
					remapGlobals.push(symbols.internStringConstant(strings[iStr++]));
				case HlWorkerLog.ENUM_VALUE:
					remapGlobals.push(symbols.internEnumConstant(strings[iStr++], ints[iInt++]));
				default:
			}
		}

		// In-place remap of body instructions.
		var body = fn.body, count = body.length;
		if (count > 0) {
			var hasInts = remapInts.length > 0,
				hasFloats = remapFloats.length > 0,
				hasStrings = remapStrings.length > 0,
				hasTypes = remapTypes.length > 0,
				hasGlobals = remapGlobals.length > 0;
			if (hasInts || hasFloats || hasStrings || hasTypes || hasGlobals)
				HlBody.remapTableRefs(body, false, (kind, v) -> switch kind {
					case HlBody.REF_INT if (hasInts && v >= baseInts): remapInts[v - baseInts];
					case HlBody.REF_FLOAT if (hasFloats && v >= baseFloats): remapFloats[v - baseFloats];
					case HlBody.REF_STRING if (hasStrings && v >= baseStrings): remapStrings[v - baseStrings];
					case HlBody.REF_TYPE if (hasTypes && v >= baseTypes): remapTypes[v - baseTypes];
					case HlBody.REF_GLOBAL if (hasGlobals && v >= baseGlobals): remapGlobals[v - baseGlobals];
					default: v;
				});
		}

		// In-place remap of register types and function type.
		if (remapTypes.length > 0) {
			var registers = fn.registers;
			for (r in 0...registers.length) {
				var t = registers[r];
				if (t >= baseTypes)
					registers[r] = remapTypes[t - baseTypes];
			}
			if (fn.type >= baseTypes)
				fn.setType(remapTypes[fn.type - baseTypes]);
		}

		// In-place remap of debug assignment names.
		if (remapStrings.length > 0 && fn.debugAssignments.length > 0) {
			for (i in 0...fn.debugAssignments.length) {
				var assignment = fn.debugAssignments[i];
				var name = assignment.name;
				if (name >= baseStrings)
					assignment.name = remapStrings[name - baseStrings];
			}
		}
	}

	/**
	 * Replays a function's `HlWorkerRequestLog` slice into `requestKeys`, remapping any temporary local symbol indices
	 * (`>= base*`) using the remap tables left by the immediately preceding `merge` call (when `hasSymLog` is true).
	 */
	public function replayRequests(reqLog:HlWorkerRequestLog, opStart:Int, opEnd:Int, intStart:Int, floatStart:Int,
			strStart:Int, typeStart:Int, layoutStart:Int, hasSymLog:Bool, requestKeys:HlRequestKeys,
			keys:Array<Int>, answers:Array<Int>):Void {
		var ops = reqLog.ops,
			ints = reqLog.ints,
			floats = reqLog.floats,
			strings = reqLog.strings,
			types = reqLog.types,
			layouts = reqLog.layouts,
			iInt = intStart,
			iFloat = floatStart,
			iStr = strStart,
			iType = typeStart,
			iLayout = layoutStart;
		for (i in opStart...opEnd) {
			switch ops[i] {
				case HlWorkerRequestLog.CONST_INT:
					var value = ints[iInt++], idx = ints[iInt++];
					if (hasSymLog && idx >= baseInts)
						idx = remapInts[idx - baseInts];
					requestKeys.recordConstInt(value, idx, keys, answers);
				case HlWorkerRequestLog.CONST_FLOAT:
					var value = floats[iFloat++], idx = ints[iInt++];
					if (hasSymLog && idx >= baseFloats)
						idx = remapFloats[idx - baseFloats];
					requestKeys.recordConstFloat(value, idx, keys, answers);
				case HlWorkerRequestLog.CONST_STRING:
					var value = strings[iStr++], idx = ints[iInt++];
					if (hasSymLog && idx >= baseStrings)
						idx = remapStrings[idx - baseStrings];
					requestKeys.recordConstString(value, idx, keys, answers);
				case HlWorkerRequestLog.TYPE_OF:
					var typeId = ints[iInt++], idx = ints[iInt++];
					if (hasSymLog && idx >= baseTypes)
						idx = remapTypes[idx - baseTypes];
					requestKeys.recordType(typeId, idx, keys, answers);
				case HlWorkerRequestLog.REF_TO:
					var typeId = ints[iInt++], idx = ints[iInt++];
					if (hasSymLog && idx >= baseTypes)
						idx = remapTypes[idx - baseTypes];
					requestKeys.recordRefTo(typeId, idx, keys, answers);
				case HlWorkerRequestLog.RUNTIME_HEADER:
					var kind:HlRuntimeHeader = switch ints[iInt++] {
						case 0: BytesHeader;
						case 1: ArrayHeader;
						default: StringHeader;
					},
						idx = ints[iInt++];
					if (hasSymLog && idx >= baseTypes)
						idx = remapTypes[idx - baseTypes];
					requestKeys.record(RuntimeHeader(kind, idx), keys, answers);
				case HlWorkerRequestLog.NARROW_STORAGE:
					var type = types[iType++], layout = layouts[iLayout++], raw = ints[iInt++];
					var idx:Null<Int> = raw < 0
						? null : (hasSymLog && raw >= baseTypes ? remapTypes[raw - baseTypes] : raw);
					requestKeys.record(NativeStorage(type, layout, idx), keys, answers);
				case HlWorkerRequestLog.GLOBAL_SLOT:
					var name = strings[iStr++], type = types[iType++], idx = ints[iInt++];
					if (hasSymLog && idx >= baseGlobals)
						idx = remapGlobals[idx - baseGlobals];
					requestKeys.record(GlobalSlot(name, type, idx), keys, answers);
				case HlWorkerRequestLog.GLOBAL_BY_NAME:
					var name = strings[iStr++], idx = ints[iInt++];
					requestKeys.recordGlobalByName(name, idx, keys, answers);
				case HlWorkerRequestLog.STRING_LITERAL:
					var value = strings[iStr++], idx = ints[iInt++];
					if (hasSymLog && idx >= baseGlobals)
						idx = remapGlobals[idx - baseGlobals];
					requestKeys.recordStringLiteral(value, idx, keys, answers);
				case HlWorkerRequestLog.ENUM_VALUE:
					var enumName = strings[iStr++], constructor = ints[iInt++], idx = ints[iInt++];
					if (hasSymLog && idx >= baseGlobals)
						idx = remapGlobals[idx - baseGlobals];
					requestKeys.recordEnumValue(enumName, constructor, idx, keys, answers);
				case HlWorkerRequestLog.FUNCTION_REF:
					var name = strings[iStr++], idx = ints[iInt++];
					requestKeys.recordFunctionRef(name, idx, keys, answers);
				case HlWorkerRequestLog.FIELD_SLOT:
					var owner = strings[iStr++], name = strings[iStr++], idx = ints[iInt++];
					requestKeys.recordFieldSlot(owner, name, idx, keys, answers);
				case HlWorkerRequestLog.METHOD_SLOT:
					var typeName = strings[iStr++], name = strings[iStr++], slot = ints[iInt++];
					requestKeys.recordMethodSlot(typeName, name, slot, keys, answers);
				case HlWorkerRequestLog.INTERFACE_TYPE:
					var name = strings[iStr++], idx = ints[iInt++];
					requestKeys.recordInterfaceType(name, idx, keys, answers);
				case HlWorkerRequestLog.METHOD_SLOT_KNOWN:
					var typeName = strings[iStr++], name = strings[iStr++], answer = ints[iInt++];
					requestKeys.recordMethodSlotKnown(typeName, name, answer, keys, answers);
				default:
			}
		}
	}
}
