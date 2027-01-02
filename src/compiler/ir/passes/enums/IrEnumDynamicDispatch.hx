package compiler.ir.passes.enums;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrVerifier;
import compiler.ir.analysis.IrEnumEscapeReach;
import compiler.ir.passes.objects.IrObjectReflection;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageFacts;
import compiler.ir.reuse.IrStepKey.IrWalkKey;

/** An enum type a Dynamic operation needs helpers for, by its key. */
private typedef EnumDynamicRequest = {
	final keyId:SymbolId;
	final id:String;
	final type:IrType;
}

/**
 * Dispatch Dynamic enum operations by the concrete runtime enum descriptor. Per function (`IrFunctionPass`): a function's summary
 * says which Dynamic enum operations it has (`BOXES`, `CALLS_EQUAL`, `CALLS_REFLECT`, `CASTS`), and the rewrite of one
 * with an operation to replace reads whether it is reached (`UNREACHED`), whether any enum registers (`REGISTERED`) and whether
 * a helper it calls kept its content name (`RENAMED`), and asks for the unboxes and type tests it calls. The helpers are named
 * by the enum type. A box or view of an enum is already a call of its helper (`boxName`, `viewName`), which generated IR makes
 * before the helper exists: the stage reads its requests from those calls and makes the helpers they call.
 */
class IrEnumDynamicDispatch extends IrFunctionPass {
	public static inline final STAGE = "enum-dynamic-dispatch";

	/** The enum types each function boxes as `Dyn` and views as `Array<Dyn>` (`boxesOf`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final BOXES_OF =
		new compiler.ir.reuse.IrContributionKey<std.collections.ReadonlyArray<Int>>("ir-enum-dynamic-boxes",
		compiler.ir.IrTypeIds.sameList, writeBoxes, readBoxes);

	/** Read-only: no type values in a function. */

	/** The escape reach of the reflection decision, a session's step (`IrEnumEscapeReach.collectClosures`). */
	@:processWide("a step's declaration, only ever read")
	public static final OBSERVED = compiler.ir.analysis.IrEnumEscapeReach.closuresStep("enum-dispatch-reach");

	/** The reflective equality helpers something reaches, a session's walk (`IrTypeAwareWalk.referenced`). */
	@:processWide("a step's declaration, only ever read")
	public static final DROPPED =
		new IrWalkKey<compiler.core.Symbol.SymbolMap<Bool>>("enum-dispatch-dropped",
		compiler.ir.reuse.IrResultCodec.symbolSet(), true,
		edges -> !edges.referencesAny());

	public static inline final EQUAL = "$enum-dynamic-equal";
	public static inline final REFLECT = "$enum-dynamic-reflect";

	/** What the box helpers' names start with (`boxName`): reserved for them, as `IrSymbol.FLAG_ENUM_DYNAMIC_BOX` marks. */
	public static inline final BOX_PREFIX = "$enum-dynamic-box:";

	/** What the view helpers' names start with (`viewName`), as `IrSymbol.FLAG_ENUM_DYNAMIC_VIEW` marks. */
	public static inline final VIEW_PREFIX = "$enum-dynamic-view:";

	static inline final UNBOX_PREFIX = "$enum-dynamic-unbox:";

	// Summary bits.
	static inline final BOXES = 1;
	static inline final CALLS_EQUAL = 2;
	static inline final CALLS_REFLECT = 4;

	/** A cast from Dynamic to an enum, or a type test, which the rewrite may turn into a helper call. */
	static inline final CASTS = 16;

	/** What the rewrite replaces: a function with none of it is left alone, without reading a fact. */
	static inline final REWRITES = CALLS_EQUAL | CASTS;

	// Facts.
	static inline final UNREACHED = 0;
	static inline final REGISTERED = 1;

	/** Of an unbox helper's content name: 0 while the helper has it, `IrStageFacts.UNKNOWN` when another function took it. */
	static inline final RENAMED = 2;

	/** Of a type test or dispatcher, by its name: a print of what it is made of (`testCandidates`, `dispatcherInput`). */
	static inline final HELPER_INPUT = 0;

	// Helper kinds.
	static inline final UNBOX = 0;
	static inline final TEST_INSTANCE = 1;
	static inline final TEST_EXACT = 2;

	final reflectionProgram:Null<IrProgram>;
	final reflectableObjects:Null<Array<String>>;
	final unreached:Null<Map<String, Bool>>;
	final unreachedIds:Null<SymbolMap<Bool>>;
	final stageMemos:Null<compiler.ir.reuse.IrStageMemos>;
	var requests = new SymbolMap<IrType>();
	var equalities = new SymbolMap<String>();
	var reflectiveEqualities = new SymbolMap<String>();
	/** The program's functions by name, and the helper names the stage took besides: the names a helper may not take. */
	var functionNames:Null<IrFunctionIndex> = null;

	var taken = new SymbolMap<Bool>();
	/** The requests in the order of their keys. */
	var requested:Array<EnumDynamicRequest> = [];
	var boxNames = new SymbolMap<String>();
	var viewNames = new SymbolMap<String>();
	var unboxNames = new SymbolMap<String>();
	final unboxes = new SymbolMap<IrType>();
	final typeTests = new SymbolMap<{type:IrType, exact:Bool}>();
	var needsEqual = false;
	var needsReflect = false;

	/** The reflective equality helpers no root reaches, which the stage drops. */
	var dropped = new SymbolMap<Bool>();

	/**
	 * What the helpers of each enum type are named by (`helperName`), by the type's key: worked out from the type alone, so a
	 * session keeps it across builds (`IrStageMemos.typeEncodings`).
	 */
	var encodings = new SymbolMap<String>();

	/** All claimed box/view/unbox helper names, for O(1) membership checks in `occupiedBy`. */
	final claimedHelpers = new SymbolMap<Bool>();

	/** The unbox/box/view request state when `prepare` reused `enumDynamicDispatchCache`. */
	var preparedFromCache = false;
	var prepareCacheEntry:Null<compiler.ir.reuse.IrWarmRecords.IrEnumDynamicDispatchCache> = null;
	var currentRunNumber = 0;
	var currentRunSince = 0;
	var currentRunChanged:Null<std.collections.ReadonlyArray<Int>> = null;
	var finishRunNumber = 0;
	var finishRunSince = 0;
	var finishRunChanged:Null<std.collections.ReadonlyArray<Int>> = null;
	var lastFinishChanged:Null<Array<Int>> = null;
	var trackedOutput = false;

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, index:IrFunctionIndex,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		currentRunNumber = run.number;
		currentRunSince = run.since;
		currentRunChanged = run.changed;
		prepare(functions, summaries, index);
		currentRunChanged = null;
	}

	override public function finishReadsOnly():Bool
		return true;

	override public function finishTracksOutput():Bool
		return trackedOutput;

	override public function finishChanged():Null<Array<Int>>
		return lastFinishChanged;

	override public function finishRun(functions:Array<IrFunction>,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Array<IrFunction> {
		finishRunNumber = run.number;
		finishRunSince = run.since;
		finishRunChanged = run.changed;
		var result = finish(functions);
		finishRunChanged = null;
		return result;
	}
	/** The box and view helpers, in the order of `requested`. */
	var made:Array<IrFunction> = [];

	/**
	 * The helper that boxes a value of the enum `type` as `Dynamic`, which a conversion calls (`TEnumDynamicBox`). Named by the
	 * type alone, so the call names it before it exists and the stage reads the type back from the name (`helperType`).
	 */
	public static function boxName(type:IrType):String
		return BOX_PREFIX + encoded(type);

	/** The helper that views an array of the enum `type` as `Array<Dynamic>` (`TEnumDynamicView`), as `boxName` is named. */
	public static function viewName(type:IrType):String
		return VIEW_PREFIX + encoded(type);

	/** The enum type a box or view helper's name names, or null for any other symbol. */
	public static function helperType(symbol:IrSymbol):Null<IrType> {
		return switch symbol.request {
			case EnumDynamic(type, _): type;
			default: null;
		};
	}

	static function encoded(type:IrType):String
		return std.encoding.Base64.encode(compiler.ir.codec.IrTypeCodec.encode(type));

	/** The content name of a helper of `prefix` for `type`, whose key is `keyId`. Without `cache` it writes nothing. */
	function helperName(prefix:String, type:IrType, ?keyId:SymbolId, cache = true):String {
		var typeKey = keyId == null ? SymbolTable.intern(key(type)) : keyId, known = encodings.get(typeKey);
		if (known == null) {
			var session = cache ? stageMemos : null,
				made = session == null ? encoded(type) : session.typeEncoding(type, encoded);
			if (cache)
				encodings.set(typeKey, made);
			return prefix + made;
		}
		return prefix + known;
	}

	static function key(type:IrType):String
		return IrTypeIdentity.text(type);

	/** With `unreached` (the functions a plain build's walk did not reach), only the others register what they need and are rewritten; otherwise every function does. */
	final builder:Null<IrBodyBuilder>;

	public function new(?reflectionProgram:IrProgram, ?reflectableObjects:Array<String>, ?unreached:Map<String, Bool>,
			?stageMemos:compiler.ir.reuse.IrStageMemos, ?builder:IrBodyBuilder) {
		this.builder = builder;
		this.reflectionProgram = reflectionProgram;
		this.reflectableObjects = reflectableObjects;
		this.unreached = unreached;
		if (unreached == null)
			this.unreachedIds = null;
		else {
			var ids = new SymbolMap<Bool>();
			for (name in unreached.keys())
				ids.set(SymbolTable.intern(name), true);
			this.unreachedIds = ids;
		}
		this.stageMemos = stageMemos;
	}

	public static function rewrite(functions:Array<IrFunction>, ?reflectionProgram:IrProgram,
			?reflectableObjects:Array<String>, ?unreached:Map<String, Bool>):Array<IrFunction>
		return IrFunctionStages.apply("enum-dynamic-dispatch", new IrEnumDynamicDispatch(reflectionProgram,
			reflectableObjects, unreached), functions);

	inline function reached(fn:IrFunction):Bool {
		var skipped = unreachedIds;
		return skipped == null || !skipped.exists(fn.symbol.symbolId());
	}

	override public function skipsEmptySummary():Bool
		return true;

	override public function summarize(fn:IrFunction):Int {
		var flags = 0, body = fn.encodedBody();
		if (!body.mayContain(IrOpcode.Call) && !body.mayContain(IrOpcode.SafeCast))
			return flags;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call:
						var symbol = body.symbol(row), callTarget = symbol.name;
						if (symbol.hasFlag(IrSymbol.FLAG_ENUM_DYNAMIC_BOX | IrSymbol.FLAG_ENUM_DYNAMIC_VIEW))
							flags |= BOXES;
						else if (callTarget == "__dynamic_equal")
							flags |= CALLS_EQUAL;
						else if (symbol.request.match(EnumDynamicDispatcher(true)))
							flags |= CALLS_REFLECT;
						else if (isTypeTest(callTarget) && body.operandCount(row) == 2)
							flags |= CASTS;
					case IrOpcode.SafeCast if (castsToEnum(body, row)):
						flags |= CASTS;
					default:
				}
				row = body.nextRow(row);
			}
		}
		return flags;
	}

	static inline function isTypeTest(name:String):Bool
		return name == "__std_is_of_type" || name == "__std_is_exact_type";

	/** Whether `SafeCast` row `row` takes a `Dyn` to an enum, which its unbox helper does. */
	static function castsToEnum(body:IrBody, row:Int):Bool
		return IrVerifier.sameType(body.valueType(body.operand(row, 0)), Dyn)
			&& isEnum(body.valueType(body.output(row)));

	static final EMPTY_INTS:std.collections.ReadonlyArray<Int> = [];

	/**
	 * What `fn` boxes and views of enums, pairs of 1 for a box or 0 for a view and the enum's type id, each call checked
	 * against the signature it must have.
	 */
	static function boxesOf(fn:IrFunction):std.collections.ReadonlyArray<Int> {
		var body = fn.encodedBody();
		if (!body.mayContain(IrOpcode.Call))
			return EMPTY_INTS;
		var found:Null<Array<Int>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var type = body.opcode(row) == IrOpcode.Call ? helperType(body.symbol(row)) : null;
				if (type != null) {
					var box = body.symbol(row).hasFlag(IrSymbol.FLAG_ENUM_DYNAMIC_BOX),
						carried = box ? type : Array(Dyn),
						result = box ? Dyn : Array(Dyn);
					if (!isEnum(type) || body.operandCount(row) != 1
						|| !IrVerifier.sameType(body.valueType(body.operand(row, 0)), carried)
						|| !IrVerifier.sameType(body.valueType(body.output(row)), result))
						throw new InternalError(box
							? "Invalid enum Dynamic box signature" : "Invalid enum Dynamic view signature");
					var list = found;
					if (list == null)
						found = list = [];
					list.push(box ? 1 : 0);
					list.push(compiler.ir.IrTypeIds.id(type));
				}
				row = body.nextRow(row);
			}
		}
		return found == null ? EMPTY_INTS : found;
	}

	static function writeBoxes(found:std.collections.ReadonlyArray<Int>, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.count(found.length);
		var entry = 0;
		while (entry < found.length) {
			output.int(found[entry]);
			output.int(table.typeIndex(compiler.ir.IrTypeIds.type(found[entry + 1])));
			entry += 2;
		}
	}

	static function readBoxes(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):std.collections.ReadonlyArray<Int> {
		var found:Array<Int> = [], count = input.count();
		while (found.length < count) {
			found.push(input.int());
			found.push(compiler.ir.IrTypeIds.id(table.typeAt(input.int())));
		}
		return found;
	}

	function register(type:IrType):SymbolId {
		var id = SymbolTable.intern(key(type));
		requests.set(id, type);
		return id;
	}

	static inline final PREPARE_BITS = BOXES | CALLS_EQUAL | CALLS_REFLECT;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return preparedFromCache;

	static function sameNameSetExcept(prev:Null<Map<String, Bool>>, next:Null<Map<String, Bool>>,
			removed:Map<String, Bool>, added:Map<String, Bool>):Bool {
		if (prev == next)
			return true;
		if (prev == null || next == null)
			return false;
		for (name in prev.keys())
			if (!next.exists(name) && !removed.exists(name))
				return false;
		for (name in next.keys())
			if (!prev.exists(name) && !added.exists(name))
				return false;
		return true;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, index:IrFunctionIndex):Void {
		functionNames = index;
		preparedFromCache = false;
		prepareCacheEntry = null;
		var memos = stageMemos,
			program = reflectionProgram,
			usedReflection = program != null && IrObjectReflection.usedByProgram(program),
			cached = memos != null ? memos.enumDynamicDispatchCache.active(memos.checks) : null;
		if (cached != null && memos != null
			&& cached.hasReflection == (program != null)
			&& (!cached.hasReflection || cached.usedReflection == usedReflection)
			&& summaries.length == functions.length
			&& (!usedReflection || compiler.ir.IrDeclarationEquality.sameStringArrays(cached.reflectable,
			reflectableObjects))
			&& (program == null
			|| (compiler.ir.IrDeclarationEquality.sameObjects(cached.objectsIn, program.objects)
			&& compiler.ir.IrDeclarationEquality.sameInterfaces(cached.interfacesIn, program.interfaces)
			&& compiler.ir.IrDeclarationEquality.sameEnums(cached.enumsIn, program.enums)
			&& compiler.ir.IrDeclarationEquality.sameStaticFields(cached.staticsIn, program.staticFields)
			&& compiler.ir.IrDeclarationEquality.sameNatives(cached.nativesIn, program.natives)
			&& compiler.ir.IrDeclarationEquality.sameCNatives(cached.cNativesIn, program.cNatives)
			&& compiler.ir.IrDeclarationEquality.sameSymbolSet(cached.reachedNatives,
			program.reachedNatives)))) {
			var prevFns = cached.functionsIn,
				prevSums = cached.summariesIn,
				curLen = functions.length,
				prevLen = prevFns.length;
			var helperTargets = new SymbolMap<Bool>();
			for (name in cached.reflectiveEqualities)
				helperTargets.set(SymbolTable.intern(name), true);
			var hasReflectiveTargets = !helperTargets.isEmpty();
			var cacheMatched = false;
			if (curLen == prevLen && compiler.ir.IrDeclarationEquality.sameNameSet(cached.unreached, unreached)) {
				var ok = true, dirty:Null<Array<Int>> = null;
				var fastChanged = (currentRunSince != 0
					&& cached.preparedRun == currentRunSince) ? currentRunChanged : null;
				var scanCount = fastChanged != null ? fastChanged.length : curLen;
				for (pos in 0...scanCount) {
					var i = fastChanged != null ? fastChanged[pos] : pos;
					var fn = functions[i], prev = prevFns[i];
					if (fn != prev) {
						if (dirty != null && dirty.length >= 64) {
							ok = false;
							break;
						}
						if (fn.symbol.functionKey() != prev.symbol.functionKey()
							|| cached.sensitiveNames.exists(fn.symbol.symbolId())
							|| (switch fn.kind {
								case EnumEquality(_): true;
								default: false;
							})
								|| (summaries[i] & PREPARE_BITS) != (prevSums[i] & PREPARE_BITS)
								|| !compiler.ir.reuse.IrWalkTables.sameDeclaration(fn, prev)
								|| ((summaries[i] & BOXES != 0) && reached(fn)
								&& !compiler.ir.IrTypeIds.sameList(boxesOf(fn), boxesOf(prev)))
								|| (program != null && reached(fn) && !IrEnumEscapeReach.sameFunctionClosures(fn, prev))
								|| (hasReflectiveTargets
								&& !compiler.ir.analysis.IrTypeAwareWalk.sameTargetReferences(fn, prev, helperTargets)))
								{
							ok = false;
							break;
						}
						if (dirty == null)
							dirty = [];
						dirty.push(i);
					}
				}
				if (ok) {
					memos.enumDynamicDispatchCache.changeInPlace();
					if (dirty != null)
						for (idx in dirty) {
							prevFns[idx] = functions[idx];
							prevSums[idx] = summaries[idx];
						}
					cacheMatched = true;
				}
			} else if (curLen > prevLen ? curLen - prevLen <= 32 : prevLen - curLen <= 32) {
				var prefixLen = 0, minLen = curLen < prevLen ? curLen : prevLen;
				while (prefixLen < minLen
					&& functions[prefixLen].symbol.functionKey() == prevFns[prefixLen].symbol.functionKey())
					prefixLen++;
				var suffixLen = 0, maxSuffix = minLen - prefixLen;
				while (suffixLen < maxSuffix
					&& functions[curLen - 1 - suffixLen].symbol.functionKey() == prevFns[prevLen - 1 - suffixLen]
					.symbol.functionKey())
					suffixLen++;
				var midCur = curLen - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
				if (midCur <= 32 && midPrev <= 32) {
					var ok = true,
						dirtyCount = 0,
						removedNames:Map<String, Bool> = [],
						addedNames:Map<String, Bool> = [];
					inline function samePair(i:Int, old:Int):Bool {
						var fn = functions[i], prev = prevFns[old];
						if (fn == prev)
							return true;
						if (++dirtyCount > 64)
							return false;
						return !cached.sensitiveNames.exists(fn.symbol.symbolId())
							&& !(switch fn.kind {
								case EnumEquality(_): true;
								default: false;
							})
								&& (summaries[i] & PREPARE_BITS) == (prevSums[old] & PREPARE_BITS)
								&& compiler.ir.reuse.IrWalkTables.sameDeclaration(fn, prev)
								&& ((summaries[i] & BOXES == 0) || !reached(fn)
								|| compiler.ir.IrTypeIds.sameList(boxesOf(fn), boxesOf(prev)))
								&& (program == null || !reached(fn) || IrEnumEscapeReach.sameFunctionClosures(fn, prev))
								&& (!hasReflectiveTargets
								|| compiler.ir.analysis.IrTypeAwareWalk.sameTargetReferences(fn, prev, helperTargets));
					}
					inline function inertAdded(fn:IrFunction, sum:Int):Bool {
						var symId = fn.symbol.symbolId();
						if (cached.sensitiveNames.exists(symId) || cached.taken.exists(symId)
							|| (switch fn.kind {
								case EnumEquality(_): true;
								default: false;
							}))
								return false;
						if (!reached(fn))
							return true;
						return (sum & PREPARE_BITS) == 0
							&& (program == null || !IrEnumEscapeReach.hasFunctionClosures(fn))
							&& (!hasReflectiveTargets
							|| !compiler.ir.analysis.IrTypeAwareWalk.referencesAnyTarget(fn, helperTargets));
					}
					inline function inertRemoved(prev:IrFunction, sum:Int):Bool {
						var symId = prev.symbol.symbolId();
						if (cached.sensitiveNames.exists(symId) || cached.dropped.exists(symId)
							|| (switch prev.kind {
								case EnumEquality(_): true;
								default: false;
							}))
								return false;
						if (cached.unreached != null && cached.unreached.exists(prev.name))
							return true;
						return (sum & PREPARE_BITS) == 0
							&& (program == null || !IrEnumEscapeReach.hasFunctionClosures(prev))
							&& (!hasReflectiveTargets
							|| !compiler.ir.analysis.IrTypeAwareWalk.referencesAnyTarget(prev, helperTargets));
					}
					for (i in 0...prefixLen)
						if (!samePair(i, i)) {
							ok = false;
							break;
						}
					var shift = prevLen - curLen;
					if (ok)
						for (i in (curLen - suffixLen)...curLen)
							if (!samePair(i, i + shift)) {
								ok = false;
								break;
							}
					if (ok) {
						var midPrevByKey = new Map<Int, Int>(), matchedPrev = new Map<Int, Bool>();
						for (old in prefixLen...prefixLen + midPrev)
							midPrevByKey.set(prevFns[old].symbol.functionKey(), old);
						for (i in prefixLen...prefixLen + midCur) {
							var fn = functions[i], old = midPrevByKey.get(fn.symbol.functionKey());
							if (old != null) {
								matchedPrev.set(old, true);
								if (!samePair(i, old)) {
									ok = false;
									break;
								}
							} else {
								if (!inertAdded(fn, summaries[i])) {
									ok = false;
									break;
								}
								addedNames.set(fn.name, true);
							}
						}
						if (ok)
							for (old in prefixLen...prefixLen + midPrev)
								if (!matchedPrev.exists(old)) {
									var prev = prevFns[old];
									if (!inertRemoved(prev, prevSums[old])) {
										ok = false;
										break;
									}
									removedNames.set(prev.name, true);
								}
					}
					if (ok && sameNameSetExcept(cached.unreached, unreached, removedNames, addedNames)) {
						memos.enumDynamicDispatchCache.changeInPlace();
						if (midCur == 1 && midPrev == 0) {
							prevFns.insert(prefixLen, functions[prefixLen]);
							prevSums.insert(prefixLen, summaries[prefixLen]);
							for (i in 0...curLen)
								if (prevFns[i] != functions[i]) {
									prevFns[i] = functions[i];
									prevSums[i] = summaries[i];
								}
						} else if (midCur == 0 && midPrev == 1) {
							prevFns.splice(prefixLen, 1);
							prevSums.splice(prefixLen, 1);
							for (i in 0...curLen)
								if (prevFns[i] != functions[i]) {
									prevFns[i] = functions[i];
									prevSums[i] = summaries[i];
								}
						} else {
							cached.functionsIn = functions.copy();
							cached.summariesIn = summaries.copy();
						}
						cached.unreached = unreached == null ? null : unreached.copy();
						cacheMatched = true;
					}
				}
			}
			if (cacheMatched) {
				cached.preparedRun = currentRunNumber;
				requests = cached.requests.copy();
				var restoredRequested:Array<EnumDynamicRequest> = [];
				for (id in cached.requestedIds) {
					var keyId = SymbolTable.intern(id),
						t = requests.get(keyId);
					if (t != null) {
						var found:IrType = t;
						restoredRequested.push({keyId: keyId, id: id, type: found});
					}
				}
				requested = restoredRequested;
				equalities = cached.equalities.copy();
				reflectiveEqualities = cached.reflectiveEqualities.copy();
				boxNames = cached.boxNames.copy();
				viewNames = cached.viewNames.copy();
				unboxNames = cached.unboxNames.copy();
				for (name in boxNames)
					claimedHelpers.set(SymbolTable.intern(name), true);
				for (name in viewNames)
					claimedHelpers.set(SymbolTable.intern(name), true);
				for (name in unboxNames)
					claimedHelpers.set(SymbolTable.intern(name), true);
				taken = cached.taken.copy();
				needsEqual = cached.needsEqual;
				needsReflect = cached.needsReflect;
				dropped = cached.dropped.copy();
				encodings = cached.encodings.copy();
				made = cached.made;
				for (helper in made)
					memos.namedHelpers.holdSlot(memos.namedHelpers.slotOf(helper.name));
				preparedFromCache = true;
				prepareCacheEntry = cached;
				return;
			}
		}
		var boxes = new SymbolMap<Bool>(),
			views = new SymbolMap<Bool>(),
			sensitiveNames = new SymbolMap<Bool>();
		for (position in 0...functions.length) {
			var fn = functions[position], flags = summaries[position];
			switch fn.kind {
				case EnumEquality(reflective):
					sensitiveNames.set(fn.symbol.symbolId(), true);
					if (fn.arguments.length == 2 && isEnum(fn.arguments[0].type))
						(reflective
							? reflectiveEqualities : equalities).set(SymbolTable.intern(key(fn.arguments[0].type)),
							fn.name);
				default:
			}
			if (flags & PREPARE_BITS == 0 || !reached(fn))
				continue;
			if (flags & CALLS_EQUAL != 0)
				needsEqual = true;
			if (flags & CALLS_REFLECT != 0)
				needsReflect = true;
			if (flags & BOXES != 0) {
				var session = stageMemos,
					found = session == null ? boxesOf(fn) : BOXES_OF.of(session).made(fn, boxesOf),
					entry = 0;
				while (entry < found.length) {
					(found[entry] != 0
						? boxes : views).set(register(compiler.ir.IrTypeIds.type(found[entry + 1])), true);
					entry += 2;
				}
			}
		}
		// Only observable enum descriptors need reflective dispatch. Preserve the upstream
		// reachability decision while identifying equality helpers by their declared role.
		if (program != null) {
			var roots:Array<Int> = [];
			if (usedReflection) {
				var reflectable = reflectableObjects;
				if (reflectable != null) for (name in reflectable)
					roots.push(IrTypeIds.id(Obj(SymbolTable.intern(name))));
				for (object in program.objects)
					if (compiler.semantic.SemanticSignature.isAnonymousName(object.name))
						roots.push(IrTypeIds.id(Obj(SymbolTable.intern(object.name))));
			}
			for (native in program.natives) if (!IrArrayRuntimeNatives.isStorage(native.name)) {
				for (argument in native.arguments) IrEnumEscapeReach.addNativeRoot(roots, argument);
				IrEnumEscapeReach.addNativeRoot(roots, native.result);
			}
			for (native in program.cNatives) {
				for (argument in native.arguments) IrEnumEscapeReach.addNativeRoot(roots, argument);
				IrEnumEscapeReach.addNativeRoot(roots, native.result);
			}
			var observed = IrEnumEscapeReach.collectClosures(OBSERVED, program, roots, stageMemos);
			for (fn in functions) switch fn.kind {
				case EnumEquality(_) if (fn.arguments.length == 2):
					switch fn.arguments[0].type {
						case Enum(nameSym): var name = nameSym.name();
							var enumId = SymbolTable.known(name);
							if (!enumId.isNone() && observed.exists(enumId)) register(fn.arguments[0].type);
						default:
					}
				default:
			}
		}
		var reflectiveRoots:Array<String> = [];
		if (needsReflect) for (id in requests.keys()) {
			var helper = reflectiveEqualities.get(id);
			if (helper != null) reflectiveRoots.push(helper);
		}
		dropped = droppedReflectiveHelpers(functions, reflectiveRoots, stageMemos, program);
		for (fn in functions) switch fn.kind {
			case EnumEquality(true) if (fn.arguments.length == 2 && isEnum(fn.arguments[0].type) && reached(fn)
				&& !dropped.exists(fn.symbol.symbolId())): register(fn.arguments[0].type);
			default:
		}
		requested = [for (keyId => type in requests) {
			keyId: keyId, id: keyId.name(), type: type
		}];
		requested.sort((a, b) -> std.Comparison.compare(a.id, b.id));
		// Named by the enum type, not by its place among the requests: an enum that starts or stops being requested renames no
		// other helper, so the callers of the others keep their code. The box and view helpers keep the names their callers call.
		var named = [for (request in requested) {
			var keyId = request.keyId,
				type = request.type,
				box = reserve(helperName(BOX_PREFIX, type, keyId)),
				view = reserve(helperName(VIEW_PREFIX, type, keyId)),
				unboxName = claim(helperName(UNBOX_PREFIX, type, keyId));
			boxNames.set(keyId, box);
			viewNames.set(keyId, view);
			unboxNames.set(keyId, unboxName);
			claimedHelpers.set(SymbolTable.intern(box), true);
			claimedHelpers.set(SymbolTable.intern(view), true);
			claimedHelpers.set(SymbolTable.intern(unboxName), true);
			{
				request: request, box: box, view: view
			};
		}];
		for (helpers in named) {
			var keyId = helpers.request.keyId;
			if (boxes.exists(keyId)) {
				var name = helpers.box, type = helpers.request.type;
				made.push(namedHelper(name, () -> {
					var builder = new IrBuilder(), value = builder.argument("value", type);
					builder.returnValue(builder.toDyn(value));
					builder.finish(name, Dyn, EnumDynamicBox(type, false));
				}));
			}
			if (views.exists(keyId)) {
				var name = helpers.view, type = helpers.request.type;
				made.push(namedHelper(name, () -> {
					var builder = new IrBuilder(), array = builder.argument("array", Array(Dyn));
					builder.returnValue(array);
					builder.finish(name, Array(Dyn), EnumDynamicBox(type, true));
				}));
			}
		}
		if (memos != null && !memos.checks && summaries.length == functions.length) {
			var entry:compiler.ir.reuse.IrWarmRecords.IrEnumDynamicDispatchCache = {
				preparedRun: currentRunNumber,
				unreached: unreached == null ? null : unreached.copy(),
				hasReflection: program != null,
				usedReflection: usedReflection,
				reflectable: reflectableObjects == null ? null : reflectableObjects.copy(),
				objectsIn: program == null ? [] : program.objects.copy(),
				interfacesIn: program == null ? [] : program.interfaces.copy(),
				enumsIn: program == null ? [] : program.enums.copy(),
				staticsIn: program == null ? [] : program.staticFields.copy(),
				nativesIn: program == null ? [] : program.natives.copy(),
				cNativesIn: program == null ? [] : program.cNatives.copy(),
				reachedNatives: (program == null
					|| program.reachedNatives == null) ? null : program.reachedNatives.copy(),
				functionsIn: IrFunctionStages.copyWithHeadroom(functions),
				summariesIn: IrFunctionStages.copyWithHeadroom(summaries),
				sensitiveNames: sensitiveNames.copy(),
				requests: requests.copy(),
				requestedIds: [for (r in requested) r.id],
				equalities: equalities.copy(),
				reflectiveEqualities: reflectiveEqualities.copy(),
				boxNames: boxNames.copy(),
				viewNames: viewNames.copy(),
				unboxNames: unboxNames.copy(),
				taken: taken.copy(),
				needsEqual: needsEqual,
				needsReflect: needsReflect,
				dropped: dropped.copy(),
				encodings: encodings.copy(),
				made: made.copy(),
				finishBaselineIn: null,
				finishedRun: 0,
				finishTemplate: null,
				finishOutIndexOfIn: null,
				finishUnboxNames: null,
				finishTestNames: null,
				finishDerivedSlots: null,
				finishNamedKeys: null
			};
			memos.enumDynamicDispatchCache.set(entry);
			prepareCacheEntry = entry;
		}
	}

	/**
	 * The helper `name`, which `make` makes: a box, view or unbox helper is named by its kind and enum type, which is all it is made
	 * of, so in a session it is last build's (`IrNamedHelpers`).
	 */
	function namedHelper(name:String, make:() -> IrFunction):IrFunction {
		var session = stageMemos;
		return session == null ? make() : session.namedHelpers.take(name, make, builder);
	}

	override public function fact(kind:Int, key:String):Int
		return switch kind {
			case UNREACHED:
				var id = SymbolTable.known(key);
				if (id.isNone()) 0 else {
					var skipped = unreachedIds, notReached = skipped != null && skipped.exists(id);
					notReached || dropped.exists(id) ? 1 : 0;
				}
			case REGISTERED:
				requested.length > 0 ? 1 : 0;
			default:
				occupiedBy(key) ? IrStageFacts.UNKNOWN : 0;
		};

	/** Whether a function of the program, not the helper itself, has the helper's content name `name`. */
	function occupiedBy(name:String):Bool {
		var id = SymbolTable.known(name);
		if (!id.isNone() && claimedHelpers.exists(id))
			return false;
		return occupied(name);
	}

	/** The unbox helper of `type`: the registered one, else its content name. */
	function unboxNameOf(type:IrType, cache:Bool):String {
		var keyId = SymbolTable.intern(key(type)), name = unboxNames.get(keyId);
		return name != null ? name : helperName(UNBOX_PREFIX, type, keyId, cache);
	}

	override public function parallel():Bool
		return true;

	/** A worker's rewrite writes nothing of the stage: its requests are replayed, and their names kept, on the build's thread. */
	override public function parallelMemoized():Bool
		return true;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary & REWRITES == 0 || reader.read(UNREACHED, fn.name) == 1)
			return fn;
		var source = fn.encodedBody(), found = false;
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				if (change(source, row, reader) != KEEP)
					found = true;
				row = source.nextRow(row);
			}
		}
		if (!found)
			return fn;
		var workerBuilder = IrBodyBuilder.worker(),
			edit = IrBodyEdit.open(source, workerBuilder),
			body = edit.acquire(workerBuilder);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				switch change(body, row, reader) {
					case EQUAL_CALL:
						body.setOperation(row, IrOpcode.Call, IrSymbol.of(EQUAL).id);
					case UNBOX_CAST:
						var type = body.valueType(body.output(row)),
							name = helper(unboxNameOf(type, stageMemos != null && !reader.isRecording()),
								reader);
						reader.request(UNBOX, type);
						body.setOperation(row, IrOpcode.Call, name);
					case TEST_ROW | EXACT_TEST_ROW:
						// The test takes the value alone: its helper is the tested type's.
						var exact = body.symbol(row).name == "__std_is_exact_type", type = testedType(body, row);
						if (type == null)
							throw new InternalError("An enum type test lost its type");
						reader.request(exact ? TEST_EXACT : TEST_INSTANCE, type);
						body.beginRow();
						body.pushOperand(body.operand(row, 0));
						var made = body.endRow(IrOpcode.Call, body.output(row),
							IrSymbol.of(typeTestName(type, exact)).id,
							body.position(row));
						body.linkAfter(block, row, made);
						body.removeRow(block, row);
					default:
				}
				row = next;
			}
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	static inline final KEEP = 0;
	static inline final EQUAL_CALL = 1;
	static inline final UNBOX_CAST = 2;
	static inline final TEST_ROW = 3;
	static inline final EXACT_TEST_ROW = 4;

	/** What the rewrite makes of row `row`: one of the row kinds above. */
	function change(body:IrBody, row:Int, reader:IrFactReader):Int
		return switch body.opcode(row) {
			case IrOpcode.SafeCast if (castsToEnum(body, row)): UNBOX_CAST;
			case IrOpcode.Call:
				var name = body.symbol(row).name;
				if (name == "__dynamic_equal")
					reader.read(REGISTERED, "") == 1 ? EQUAL_CALL : KEEP;
				else if (isTypeTest(name) && body.operandCount(row) == 2) {
					var type = testedType(body, row);
					type == null || !isEnum(type) || reader.read(REGISTERED, "") != 1 ? KEEP : name
						== "__std_is_exact_type" ? EXACT_TEST_ROW : TEST_ROW;
				} else
					KEEP;
			default: KEEP;
		};

	/** The type a type test row tests, when its second operand is a type value of the function. */
	static function testedType(body:IrBody, row:Int):Null<IrType> {
		var defining = body.definingRow(body.operand(row, 1));
		return defining >= 0 && body.opcode(defining) == IrOpcode.TypeValue ? body.typeOperand(defining) : null;
	}

	/** The symbol id of unbox helper `name`, which a reached enum Dynamic cast must have. */
	function helper(name:Null<String>, reader:IrFactReader):Int {
		if (name == null)
			throw new InternalError("An enum Dynamic operation of a reached function has no registered helper");
		reader.read(RENAMED, name);
		return IrSymbol.of(name).id;
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		if (kind == UNBOX) {
			var keyId = SymbolTable.intern(key(type)), helper = unboxNames.get(keyId);
			if (helper == null) {
				helper = helperName(UNBOX_PREFIX, type, keyId);
				if (occupied(helper))
					throw new InternalError('A function of the program has the name of the enum unbox helper "$helper"');
				var helperId = SymbolTable.intern(helper);
				taken.set(helperId, true);
				unboxNames.set(keyId, helper);
				claimedHelpers.set(helperId, true);
			}
			unboxes.set(SymbolTable.intern(helper), type);
		} else {
			var exact = kind == TEST_EXACT;
			typeTests.set(SymbolTable.intern(typeTestName(type, exact)), {type: type, exact: exact});
		}
	}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		var usedUnboxes = [for (id => type in unboxes) {
			name: id.name(), type: type
		}];
		usedUnboxes.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		var tests = [for (id => test in typeTests) {
			name: id.name(), test: test
		}];
		tests.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		var session = stageMemos,
			cache = prepareCacheEntry,
			unboxKeyNames = [for (u in usedUnboxes) u.name],
			testKeyNames = [for (t in tests) t.name];
		lastFinishChanged = null;
		trackedOutput = false;
		if (preparedFromCache && cache != null && session != null && !session.checks) {
			var prevIn = cache.finishBaselineIn,
				template = cache.finishTemplate,
				outIndexOfIn = cache.finishOutIndexOfIn;
			if (prevIn != null && template != null && outIndexOfIn != null
				&& compiler.ir.IrDeclarationEquality.sameStringArrays(unboxKeyNames, cache.finishUnboxNames)
				&& compiler.ir.IrDeclarationEquality.sameStringArrays(testKeyNames, cache.finishTestNames)) {
				inline function holdHelpers():Void {
					var db = session.database;
					var namedSlots = cache.finishNamedKeys;
					if (namedSlots != null)
						for (slot in namedSlots)
							session.namedHelpers.holdSlot(slot);
					var derivedSlots = cache.finishDerivedSlots;
					if (derivedSlots != null && derivedSlots.length > 0) {
						var derivedKind = session.sharedStage("ir-derived", true).functions;
						for (slot in derivedSlots)
							derivedKind.hold(db, slot);
					}
					session.stageFacts.markStageLive(db, STAGE + ":helpers");
				}
				if (prevIn.length == functions.length) {
					var ok = true, dirty:Null<Array<Int>> = null;
					var fastChanged = (cache.finishedRun != 0
						&& cache.finishedRun == finishRunSince) ? finishRunChanged : null;
					var scanCount = fastChanged != null ? fastChanged.length : functions.length;
					for (pos in 0...scanCount) {
						var i = fastChanged != null ? fastChanged[pos] : pos;
						var fn = functions[i], prev = prevIn[i];
						if (fn != prev) {
							if (fn.symbol.functionKey() != prev.symbol.functionKey()) {
								ok = false;
								break;
							}
							if (dirty == null)
								dirty = [];
							dirty.push(i);
						}
					}
					if (ok) {
						holdHelpers();
						var outDirty:Array<Int> = [];
						if (dirty != null)
							for (idx in dirty) {
								var fn = functions[idx];
								prevIn[idx] = fn;
								var outPos = outIndexOfIn[idx];
								if (outPos >= 0) {
									template[outPos] = fn;
									outDirty.push(outPos);
								}
							}
						cache.finishedRun = finishRunNumber;
						lastFinishChanged = outDirty;
						trackedOutput = true;
						session.borrowedBaseline = template;
						return template;
					}
				} else if ((functions.length == prevIn.length + 1 || prevIn.length == functions.length + 1)
					&& template != functions) {
					var curLen = functions.length,
						prevLen = prevIn.length,
						prefixLen = 0,
						minLen = curLen < prevLen ? curLen : prevLen;
					while (prefixLen < minLen
						&& functions[prefixLen].symbol.functionKey() == prevIn[prefixLen].symbol.functionKey())
						prefixLen++;
					var suffixLen = 0, maxSuffix = minLen - prefixLen;
					while (suffixLen < maxSuffix
						&& functions[curLen - 1 - suffixLen].symbol.functionKey() == prevIn[prevLen - 1 - suffixLen]
						.symbol.functionKey())
						suffixLen++;
					var midCur = curLen - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
					if (midCur == 1 && midPrev == 0 && !dropped.exists(functions[prefixLen].symbol.symbolId())) {
						var insertOut = -1;
						for (k in prefixLen...prevLen)
							if (outIndexOfIn[k] >= 0) {
								insertOut = outIndexOfIn[k];
								break;
							}
						if (insertOut < 0) {
							var lastKeep = -1;
							var k = prefixLen - 1;
							while (k >= 0) {
								if (outIndexOfIn[k] >= 0) {
									lastKeep = outIndexOfIn[k];
									break;
								}
								k--;
							}
							insertOut = lastKeep + 1;
						}
						holdHelpers();
						var insertedFn = functions[prefixLen];
						prevIn.insert(prefixLen, insertedFn);
						outIndexOfIn.insert(prefixLen, insertOut);
						for (k in (prefixLen + 1)...outIndexOfIn.length)
							if (outIndexOfIn[k] >= 0)
								outIndexOfIn[k]++;
						template.insert(insertOut, insertedFn);
						for (i in 0...curLen) {
							var fn = functions[i];
							if (prevIn[i] != fn) {
								prevIn[i] = fn;
								var outPos = outIndexOfIn[i];
								if (outPos >= 0)
									template[outPos] = fn;
							}
						}
						cache.finishedRun = finishRunNumber;
						lastFinishChanged = null;
						trackedOutput = true;
						session.borrowedBaseline = template;
						return template;
					}
					if (midCur == 0 && midPrev == 1 && outIndexOfIn[prefixLen] >= 0) {
						var removeOut = outIndexOfIn[prefixLen];
						holdHelpers();
						prevIn.splice(prefixLen, 1);
						outIndexOfIn.splice(prefixLen, 1);
						for (k in prefixLen...outIndexOfIn.length)
							if (outIndexOfIn[k] >= 0)
								outIndexOfIn[k]--;
						template.splice(removeOut, 1);
						for (i in 0...curLen) {
							var fn = functions[i];
							if (prevIn[i] != fn) {
								prevIn[i] = fn;
								var outPos = outIndexOfIn[i];
								if (outPos >= 0)
									template[outPos] = fn;
							}
						}
						cache.finishedRun = finishRunNumber;
						lastFinishChanged = null;
						trackedOutput = true;
						session.borrowedBaseline = template;
						return template;
					}
				}
			}
		}
		var canCacheFinish = cache != null && session != null && !session.checks,
			baselineIn = canCacheFinish ? IrFunctionStages.copyWithHeadroom(functions) : null,
			outIndexOfIn:Null<Array<Int>> = canCacheFinish ? [] : null;
		var rewritten:Array<IrFunction> = [];
		if (outIndexOfIn != null) {
			outIndexOfIn.reserve(functions.length + 16);
			outIndexOfIn.resize(functions.length);
		}
		var hasDropped = !dropped.isEmpty();
		for (i in 0...functions.length) {
			var fn = functions[i];
			if (hasDropped && dropped.exists(fn.symbol.symbolId())) {
				if (outIndexOfIn != null)
					outIndexOfIn[i] = -1;
			} else {
				if (outIndexOfIn != null)
					outIndexOfIn[i] = rewritten.length;
				rewritten.push(fn);
			}
		}
		for (helper in made)
			rewritten.push(helper);
		for (used in usedUnboxes)
			rewritten.push(namedHelper(used.name, () -> unbox(used.name, used.type)));
		// The type tests and the dispatchers are made of the requested types: in a session, last build's while those print the same.
		var inputs = new SymbolMap<String>(),
			derived = session == null ? null : new compiler.ir.pipeline.IrDerivedHelpers(STAGE, session, builder);
		if (derived != null)
			derived.print = (_, name) -> {
				var id = SymbolTable.known(name);
				id.isNone() ? "" : inputs.get(id) ?? "";
			};
		var derivedStart = rewritten.length;
		var enumDecls:Null<SymbolMap<IrEnum>> = reflectionProgram == null
			? null : compiler.ir.IrProgramIndex.of(reflectionProgram)
			.enumsById();
		for (entry in tests) {
			var candidates = testCandidates(entry.test.type, requested, enumDecls);
			rewritten.push(derivedHelper(derived, inputs, entry.name, [for (type in candidates) key(type)].join("\n"),
				() -> typeTest(entry.name, entry.test.type, entry.test.exact, candidates)));
		}
		if (needsEqual && requested.length > 0)
			rewritten.push(derivedHelper(derived, inputs, EQUAL, dispatcherInput(requested, equalities),
				() -> dispatcher(EQUAL, false, requested, equalities)));
		if (needsReflect)
			rewritten.push(derivedHelper(derived, inputs, REFLECT, dispatcherInput(requested, reflectiveEqualities),
				() -> dispatcher(REFLECT, true, requested, reflectiveEqualities)));
		if (canCacheFinish && cache != null && session != null) {
			var namedSlots:Array<Int> = [];
			for (helper in made)
				namedSlots.push(session.namedHelpers.slotOf(helper.name));
			for (used in usedUnboxes)
				namedSlots.push(session.namedHelpers.slotOf(used.name));
			var derivedSlots:Array<Int> = [];
			if (rewritten.length > derivedStart) {
				var derivedQueries = session.sharedStage("ir-derived", true),
					derivedKind = derivedQueries.functions;
				for (i in derivedStart...rewritten.length) {
					var slot = derivedKind.slotOf(derivedQueries.sharedKey(STAGE, rewritten[i].symbol.functionKey()));
					if (slot >= 0)
						derivedSlots.push(slot);
				}
			}
			cache.finishBaselineIn = baselineIn;
			cache.finishedRun = finishRunNumber;
			// The stages after this one may edit the array they are given in place (`IrEntryPrune` stubs into it).
			cache.finishTemplate = IrFunctionStages.copyWithHeadroom(rewritten);
			cache.finishOutIndexOfIn = outIndexOfIn;
			cache.finishUnboxNames = unboxKeyNames;
			cache.finishTestNames = testKeyNames;
			cache.finishDerivedSlots = derivedSlots;
			cache.finishNamedKeys = namedSlots;
			trackedOutput = true;
		}
		return rewritten;
	}

	/**
	 * The typed reflective equality helpers neither the roots nor a function outside them reaches, which the stage drops
	 * (`IrTypeAwareWalk.referenced`, the session's walk `DROPPED` with `program`, the tables of the functions).
	 */
	static function droppedReflectiveHelpers(functions:Array<IrFunction>, roots:Array<String>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>, program:Null<IrProgram>):SymbolMap<Bool> {
		var helpers = new SymbolMap<IrFunction>();
		for (fn in functions) switch fn.kind {
			case EnumEquality(true): helpers.set(fn.symbol.symbolId(), fn);
			default:
		}
		var live = compiler.ir.analysis.IrTypeAwareWalk.referenced(DROPPED, program, functions, helpers, roots, true,
			stageMemos);
		var result = new SymbolMap<Bool>();
		for (fn in helpers) {
			var id = fn.symbol.symbolId();
			if (!live.exists(id))
				result.set(id, true);
		}
		return result;
	}

	static function isEnum(type:IrType):Bool return switch type {
		case Enum(_): true;
		default: false;
	};
	/** Whether a function of the program or a helper the stage named has `name`. */
	function occupied(name:String):Bool {
		var id = SymbolTable.known(name);
		if (!id.isNone() && taken.exists(id))
			return true;
		var index = functionNames;
		return index != null && index.exists(name);
	}

	/** `name`, a helper's name its callers call, taken for it: a function of the program that has it is an internal error. */
	function reserve(name:String):String {
		if (occupied(name))
			throw new InternalError('A function of the program has the name of the enum Dynamic helper "$name"');
		taken.set(SymbolTable.intern(name), true);
		return name;
	}

	/** `base`, or the first name after it that nothing has, taken for a helper. */
	function claim(base:String):String {
		var name = base, suffix = 0;
		while (occupied(name)) name = base + "_" + suffix++;
		taken.set(SymbolTable.intern(name), true);
		return name;
	}
	function typeTestName(type:IrType, exact:Bool):String
		return helperName("$enum-dynamic-test:" + (exact ? "exact:" : "instance:"), type, null, stageMemos != null);

	static function unbox(name:String, type:IrType):IrFunction {
		var builder = new IrBuilder(),
			input = builder.argument("value", Dyn),
			absent = builder.createBlock(),
			test = builder.createBlock(),
			matched = builder.createBlock(),
			invalid = builder.createBlock();
		builder.branch(builder.equal(input, builder.constNull(Dyn)), absent, test);
		builder.select(absent);
		builder.returnValue(builder.constNull(type));
		builder.select(test);
		builder.branch(builder.call("__std_is_exact_type", [input, builder.typeValue(type)], Bool), matched, invalid);
		builder.select(matched);
		builder.returnValue(builder.safeCast(input, type));
		builder.select(invalid);
		builder.throwValue(builder.toDyn(builder.constString("Invalid enum cast")));
		return builder.finish(name, type, EnumDynamicUnbox(type));
	}

	/**
	 * The helper `name` that `make` makes of what `input` prints; with `derived`, a session's, last build's while `input` is the
	 * same (`IrDerivedHelpers`).
	 */
	static function derivedHelper(derived:Null<compiler.ir.pipeline.IrDerivedHelpers>, inputs:SymbolMap<String>,
			name:String, input:String, make:() -> IrFunction):IrFunction {
		if (derived == null)
			return make();
		inputs.set(SymbolTable.intern(name), input);
		return derived.make(name, reader -> {
			reader.read(HELPER_INPUT, name);
			return make();
		});
	}

	static function enumDeclarationOf(name:String, enums:Null<SymbolMap<IrEnum>>):String {
		if (enums == null)
			return name;
		var id = SymbolTable.known(name);
		var entry = id.isNone() ? null : enums.get(id);
		return entry == null || entry.declaration == null ? name : entry.declaration;
	}

	/** The requested types a type test of `type` tries first: `type` itself, and each of its family when it declares one. */
	static function testCandidates(type:IrType, requested:Array<EnumDynamicRequest>,
			enums:Null<SymbolMap<IrEnum>>):Array<IrType> {
		var targetName = switch type {
			case Enum(valueSym): var value = valueSym.name();
				value;
			default: "";
		},
			declaration = enumDeclarationOf(targetName, enums), family = declaration == targetName;
		return [for (request in requested) {
			var candidate = request.type, candidateName = switch candidate {
				case Enum(valueSym): var value = valueSym.name();
					value;
				default: "";
			};
			if (IrVerifier.sameType(candidate, type)
				|| (family && enumDeclarationOf(candidateName, enums) == declaration)) candidate;
		}];
	}

	/** What a dispatcher is made of: each requested type, in order, with the equality helper it calls. */
	static function dispatcherInput(requested:Array<EnumDynamicRequest>, equalities:SymbolMap<String>):String
		return [for (request in requested) key(request.type) + "=" + (equalities.get(request.keyId) ?? "")].join("\n");

	static function typeTest(name:String, type:IrType, exact:Bool, candidates:Array<IrType>):IrFunction {
		var builder = new IrBuilder(), input = builder.argument("value", Dyn);
		for (candidate in candidates) {
			var matched = builder.createBlock(), next = builder.createBlock();
			builder.branch(builder.call(exact ? "__std_is_exact_type" : "__std_is_of_type", [
				input,
				builder.typeValue(candidate)
			], Bool), matched, next);
			builder.select(matched);
			builder.returnValue(builder.constBool(true));
			builder.select(next);
		}
		builder.returnValue(builder.call(exact ? "__std_is_exact_type" : "__std_is_of_type", [
			input,
			builder.typeValue(type)
		], Bool));
		return builder.finish(name, Bool, EnumDynamicTest(type, exact));
	}

	/** Enums have equality but no declared ordering. Never order their boxed addresses. */
	static function dispatcher(name:String, reflective:Bool, requested:Array<EnumDynamicRequest>,
			equalities:SymbolMap<String>):IrFunction {
		var builder = new IrBuilder(), left = builder.argument("left", Dyn), right = builder.argument("right", Dyn);
		for (request in requested) {
			var type = request.type,
				matched = builder.createBlock(),
				next = builder.createBlock(),
				same = builder.createBlock(),
				different = builder.createBlock(),
				equality = equalities.get(request.keyId);
			builder.branch(builder.call("__std_is_exact_type", [left, builder.typeValue(type)], Bool), matched, next);
			builder.select(matched);
			builder.branch(builder.call("__std_is_exact_type", [right, builder.typeValue(type)], Bool), same,
				different);
			builder.select(different);
			builder.returnValue(builder.constBool(false));
			builder.select(same);
			if (equality != null) builder.returnValue(builder.call(equality, [
				builder.safeCast(left, type),
				builder.safeCast(right, type)
			], Bool));
			else builder.throwValue(builder.toDyn(builder.constString("Enum value does not conform to Equatable")));
			builder.select(next);
		}
		builder.returnValue(builder.call("__dynamic_equal", [left, right], Bool));
		return builder.finish(name, Bool, EnumDynamicEquality(reflective));
	}
}
