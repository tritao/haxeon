package compiler.ir.passes.cleanup;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.RuntimeNativeFlags;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrValueId;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.pipeline.IrFunctionStages.IrStageChanges;
import compiler.ir.reuse.IrStageMemos;
import std.Int64;

/**
 * Solved whole-program schema, range tables, per-function scan flags, and sparse rewritten outputs
 * held inside `IrIntFieldRangesCache` when the build had at least one `Mod`- or `Div`-containing function.
 */
class IrIntFieldRangesSolved {
	public var candidateCount:Int;
	public final objectsIn:Array<IrObject>;
	public final staticFieldsIn:Array<IrStaticField>;
	public final hasReflectiveNative:Bool;
	public final hasReflectiveDecl:Bool;
	public var allInstanceFieldsInvalidated:Bool;

	// Schema tables.
	public final objectIndices:SymbolMap<Int>;
	public final bases:Array<Int>;
	public final fieldNameLookup:Array<SymbolMap<Int>>;
	public final slotsByFieldName:SymbolMap<Array<Int>>;
	public final globalIndices:SymbolMap<Int>;
	public final initialFieldTrackable:Array<Bool>;
	public final initialGlobalTrackable:Array<Bool>;

	// Trackable masks immediately after escaped-write invalidation (before `solveFields`).
	public final postEscapeFieldTrackable:Array<Bool>;
	public final postEscapeGlobalTrackable:Array<Bool>;

	// Solved whole-program ranges (after `solveFields`).
	public final fieldMin:Array<Int>;
	public final fieldMax:Array<Int>;
	public final fieldTrackable:Array<Bool>;
	public final globalMin:Array<Int>;
	public final globalMax:Array<Int>;
	public final globalTrackable:Array<Bool>;

	// Per-function compact scan flags (aligned with `IrIntFieldRangesCache.functionsIn`).
	public final fnFlags:Array<Int>;
	public final escapeFields:Map<Int, Array<SymbolId>>;

	// Sparse rewritten outputs (index in `functionsIn` -> settled `IrFunction` and `ir-settled` slot).
	public final rewrittenIndices:Array<Int>;
	public final rewrittenMap:Map<Int, IrFunction>;
	public final rewrittenSlots:Map<Int, Int>;

	public function new(candidateCount:Int, objectsIn:Array<IrObject>, staticFieldsIn:Array<IrStaticField>,
			hasReflectiveNative:Bool, hasReflectiveDecl:Bool, allInstanceFieldsInvalidated:Bool,
			objectIndices:SymbolMap<Int>, bases:Array<Int>, fieldNameLookup:Array<SymbolMap<Int>>,
			slotsByFieldName:SymbolMap<Array<Int>>, globalIndices:SymbolMap<Int>,
			initialFieldTrackable:Array<Bool>, initialGlobalTrackable:Array<Bool>,
			postEscapeFieldTrackable:Array<Bool>, postEscapeGlobalTrackable:Array<Bool>, fieldMin:Array<Int>,
			fieldMax:Array<Int>, fieldTrackable:Array<Bool>, globalMin:Array<Int>, globalMax:Array<Int>,
			globalTrackable:Array<Bool>, fnFlags:Array<Int>, escapeFields:Map<Int, Array<SymbolId>>,
			rewrittenIndices:Array<Int>, rewrittenMap:Map<Int, IrFunction>, rewrittenSlots:Map<Int, Int>) {
		this.candidateCount = candidateCount;
		this.objectsIn = objectsIn;
		this.staticFieldsIn = staticFieldsIn;
		this.hasReflectiveNative = hasReflectiveNative;
		this.hasReflectiveDecl = hasReflectiveDecl;
		this.allInstanceFieldsInvalidated = allInstanceFieldsInvalidated;
		this.objectIndices = objectIndices;
		this.bases = bases;
		this.fieldNameLookup = fieldNameLookup;
		this.slotsByFieldName = slotsByFieldName;
		this.globalIndices = globalIndices;
		this.initialFieldTrackable = initialFieldTrackable;
		this.initialGlobalTrackable = initialGlobalTrackable;
		this.postEscapeFieldTrackable = postEscapeFieldTrackable;
		this.postEscapeGlobalTrackable = postEscapeGlobalTrackable;
		this.fieldMin = fieldMin;
		this.fieldMax = fieldMax;
		this.fieldTrackable = fieldTrackable;
		this.globalMin = globalMin;
		this.globalMax = globalMax;
		this.globalTrackable = globalTrackable;
		this.fnFlags = fnFlags;
		this.escapeFields = escapeFields;
		this.rewrittenIndices = rewrittenIndices;
		this.rewrittenMap = rewrittenMap;
		this.rewrittenSlots = rewrittenSlots;
	}
}

/**
 * Transactional warm cache for `IrIntFieldRanges` (`post-inline-int-ranges`), held in `IrStageMemos.intFieldRangesCache`.
 * Keeps the schema tables, solved `I32` field/global ranges, per-function escape/writer classification flags, and sparse
 * rewritten function outputs so warm body/line/call edits run in `O(|dirty| + |rewritten|)` and signature/structural edits
 * reuse unchanged function scans and outputs without decoding packed bodies.
 */
class IrIntFieldRangesCache {
	/** Producer run number (`IrStageChanges.producer`) of `functionsIn`; 0 when none. */
	public var received:Int;

	/** Synthetic run number produced by this stage for downstream stages (`memos.nextRun()`), or 0. */
	public var sent:Int;

	/** Un-rewritten input functions from the previous build. */
	public var functionsIn:Array<IrFunction>;

	/** Solved state when the previous build had `candidateCount > 0`, or null when `candidateCount == 0` exited early. */
	public var solved:Null<IrIntFieldRangesSolved>;

	public function new(received:Int, sent:Int, functionsIn:Array<IrFunction>,
			solved:Null<IrIntFieldRangesSolved>) {
		this.received = received;
		this.sent = sent;
		this.functionsIn = functionsIn;
		this.solved = solved;
	}
}

private typedef DependentWriter = {
	final body:IrBody;
	final readFields:Null<Array<Int>>;
	final readGlobals:Null<Array<Int>>;
	var lastEpoch:Int;
}

/**
 * Sound bounded `I32` interval analysis over the final IR program that rewrites
 * `IrOpcode.Mod(a, b)` to `IrOpcode.UnsignedMod(a, b)` and `I32` `IrOpcode.Div(a, b)`
 * to `IrOpcode.UnsignedDiv(a, b)` whenever `a >= 0` and `b > 0` are provably guaranteed
 * without 32-bit signed overflow.
 *
 * Tracks `I32` instance fields on ordinary managed classes (`nativeLayout == null && !isValue`)
 * and `I32` static fields, seeded with their zero-initialization range `[0, 0]`. Any field
 * reachable by a non-class `FieldSet`, `StructureSet`, or reflective write is invalidated
 * to `TOP` (`[INT32_MIN, INT32_MAX]`).
 */
class IrIntFieldRanges {
	static inline final STAGE_NAME = "post-inline-int-ranges";
	static inline final I32_MIN = -2147483648;
	static inline final I32_MAX = 2147483647;
	static inline final MAX_FIELD_ITERATIONS = 8;
	static inline final MAX_LOCAL_ITERATIONS = 6;
	static inline final MAX_BASE_DEPTH = 256;

	// Per-function scan flags stored in `IrIntFieldRangesSolved.fnFlags`.
	static inline final FLAG_SCANNED = 1 << 0;
	static inline final FLAG_SCANNED_CALLS = 1 << 1;
	static inline final FLAG_SCANNED_GLOBALS = 1 << 2;
	static inline final FLAG_INVALIDATES_ALL = 1 << 3;
	static inline final FLAG_HAS_ESCAPE = 1 << 4;
	static inline final FLAG_HAS_OBJ_FIELD_SET = 1 << 5;
	static inline final FLAG_HAS_I32_FIELD_SET = 1 << 6;
	static inline final FLAG_HAS_I32_GLOBAL_SET = 1 << 7;
	static inline final FLAG_ACTIVE_WRITER = 1 << 8;

	static final MIN64 = Int64.ofInt(I32_MIN);
	static final MAX64 = Int64.ofInt(I32_MAX);

	final objectIndices:SymbolMap<Int>;
	final bases:Array<Int>;
	final fieldNameLookup:Array<SymbolMap<Int>>;
	final slotsByFieldName:SymbolMap<Array<Int>>;
	final initialFieldTrackable:Array<Bool>;
	final fieldMin:Array<Int>;
	final fieldMax:Array<Int>;
	final fieldTrackable:Array<Bool>;

	final globalIndices:SymbolMap<Int>;
	final initialGlobalTrackable:Array<Bool>;
	final globalMin:Array<Int>;
	final globalMax:Array<Int>;
	final globalTrackable:Array<Bool>;

	var allInstanceFieldsInvalidated = false;
	var solveEpoch = 1;
	var lastScannedEscapes:Null<Array<SymbolId>> = null;

	var valMin:Array<Int> = [];
	var valMax:Array<Int> = [];
	var valHas:Array<Bool> = [];
	var valIsI32:Array<Bool> = [];

	function new(objectIndices:SymbolMap<Int>, bases:Array<Int>, fieldNameLookup:Array<SymbolMap<Int>>,
			slotsByFieldName:SymbolMap<Array<Int>>, initialFieldTrackable:Array<Bool>, fieldMin:Array<Int>,
			fieldMax:Array<Int>, fieldTrackable:Array<Bool>, globalIndices:SymbolMap<Int>,
			initialGlobalTrackable:Array<Bool>, globalMin:Array<Int>, globalMax:Array<Int>,
			globalTrackable:Array<Bool>) {
		this.objectIndices = objectIndices;
		this.bases = bases;
		this.fieldNameLookup = fieldNameLookup;
		this.slotsByFieldName = slotsByFieldName;
		this.initialFieldTrackable = initialFieldTrackable;
		this.fieldMin = fieldMin;
		this.fieldMax = fieldMax;
		this.fieldTrackable = fieldTrackable;
		this.globalIndices = globalIndices;
		this.initialGlobalTrackable = initialGlobalTrackable;
		this.globalMin = globalMin;
		this.globalMax = globalMax;
		this.globalTrackable = globalTrackable;
	}

	static function fromProgram(program:IrProgram):IrIntFieldRanges {
		var objects = program.objects;
		var objectIndices = new SymbolMap<Int>();
		var bases:Array<Int> = [];
		bases.reserve(objects.length);
		for (i in 0...objects.length) {
			objectIndices.set(SymbolTable.intern(objects[i].name), i);
			bases.push(-1);
		}
		for (i in 0...objects.length) {
			var base = objects[i].base;
			if (base != null) {
				var baseIdx = objectIndices.get(SymbolTable.intern(base));
				if (baseIdx != null)
					bases[i] = baseIdx;
			}
		}
		var fieldNameLookup:Array<SymbolMap<Int>> = [];
		fieldNameLookup.reserve(objects.length);
		var slotsByFieldName = new SymbolMap<Array<Int>>();
		var initialFieldTrackable:Array<Bool> = [];
		var fieldMin:Array<Int> = [];
		var fieldMax:Array<Int> = [];
		var fieldTrackable:Array<Bool> = [];
		for (i in 0...objects.length) {
			var obj = objects[i];
			var objTrackable = obj.nativeLayout == null && !obj.isValue;
			var nameMap = new SymbolMap<Int>();
			fieldNameLookup.push(nameMap);
			for (field in obj.fields) {
				var slot = fieldMin.length;
				var fId = SymbolTable.intern(field.name);
				nameMap.set(fId, slot);
				var byName = slotsByFieldName.get(fId);
				if (byName == null) {
					byName = [];
					slotsByFieldName.set(fId, byName);
				}
				byName.push(slot);
				var trackable = objTrackable && field.nativeLayout == null && field.type.match(I32);
				initialFieldTrackable.push(trackable);
				fieldTrackable.push(trackable);
				if (trackable) {
					fieldMin.push(0);
					fieldMax.push(0);
				} else {
					fieldMin.push(I32_MIN);
					fieldMax.push(I32_MAX);
				}
			}
		}
		var statics = program.staticFields;
		var globalIndices = new SymbolMap<Int>();
		var initialGlobalTrackable:Array<Bool> = [];
		var globalMin:Array<Int> = [];
		var globalMax:Array<Int> = [];
		var globalTrackable:Array<Bool> = [];
		initialGlobalTrackable.reserve(statics.length);
		globalMin.reserve(statics.length);
		globalMax.reserve(statics.length);
		globalTrackable.reserve(statics.length);
		for (i in 0...statics.length) {
			var sf = statics[i];
			globalIndices.set(SymbolTable.intern(sf.name), i);
			var trackable = sf.type.match(I32);
			initialGlobalTrackable.push(trackable);
			globalTrackable.push(trackable);
			if (trackable) {
				globalMin.push(0);
				globalMax.push(0);
			} else {
				globalMin.push(I32_MIN);
				globalMax.push(I32_MAX);
			}
		}
		return new IrIntFieldRanges(objectIndices, bases, fieldNameLookup, slotsByFieldName, initialFieldTrackable,
			fieldMin, fieldMax, fieldTrackable, globalIndices, initialGlobalTrackable, globalMin, globalMax,
			globalTrackable);
	}

	/** Reuses the schema tables of `solved` with fresh range arrays seeded to `[0, 0]` / `TOP`. */
	static function fromCachedSchema(solved:IrIntFieldRangesSolved):IrIntFieldRanges {
		var initF = solved.initialFieldTrackable;
		var initG = solved.initialGlobalTrackable;
		var fLen = initF.length, gLen = initG.length;
		var fieldMin:Array<Int> = [], fieldMax:Array<Int> = [], fieldTrackable:Array<Bool> = [];
		fieldMin.reserve(fLen);
		fieldMax.reserve(fLen);
		fieldTrackable.reserve(fLen);
		for (i in 0...fLen) {
			var t = initF[i];
			fieldTrackable.push(t);
			if (t) {
				fieldMin.push(0);
				fieldMax.push(0);
			} else {
				fieldMin.push(I32_MIN);
				fieldMax.push(I32_MAX);
			}
		}
		var globalMin:Array<Int> = [], globalMax:Array<Int> = [], globalTrackable:Array<Bool> = [];
		globalMin.reserve(gLen);
		globalMax.reserve(gLen);
		globalTrackable.reserve(gLen);
		for (i in 0...gLen) {
			var t = initG[i];
			globalTrackable.push(t);
			if (t) {
				globalMin.push(0);
				globalMax.push(0);
			} else {
				globalMin.push(I32_MIN);
				globalMax.push(I32_MAX);
			}
		}
		return new IrIntFieldRanges(solved.objectIndices, solved.bases, solved.fieldNameLookup,
			solved.slotsByFieldName, initF, fieldMin, fieldMax, fieldTrackable, solved.globalIndices, initG,
			globalMin, globalMax, globalTrackable);
	}

	/** Wraps `solved`'s already-solved ranges for read-only dirty-function rewriting. */
	static function fromSolvedCache(solved:IrIntFieldRangesSolved):IrIntFieldRanges {
		var a = new IrIntFieldRanges(solved.objectIndices, solved.bases, solved.fieldNameLookup,
			solved.slotsByFieldName, solved.initialFieldTrackable, solved.fieldMin, solved.fieldMax,
			solved.fieldTrackable, solved.globalIndices, solved.initialGlobalTrackable, solved.globalMin,
			solved.globalMax, solved.globalTrackable);
		a.allInstanceFieldsInvalidated = solved.allInstanceFieldsInvalidated;
		return a;
	}

	static inline function hasCandidateOp(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.Mod) || fn.mayContain(IrOpcode.Div);

	/** Runs whole-program `I32` range analysis and rewrites provably non-negative `Mod`/`Div` rows to unsigned ops. */
	public static function run(program:IrProgram, ?scratch:IrPassScratch, ?rewrittenIndices:Array<Int>):Int {
		var functions = program.functions;
		var hasAnyCandidate = false;
		for (fn in functions) {
			if (hasCandidateOp(fn)) {
				hasAnyCandidate = true;
				break;
			}
		}
		if (!hasAnyCandidate)
			return 0;

		var analysis = fromProgram(program);
		var checkCalls = hasReflectiveNativeDecl(program) || hasReflectiveFunctionDecl(functions);
		var fnFlags:Array<Int> = [];
		fnFlags.resize(functions.length, 0);
		var escapeFields = new Map<Int, Array<SymbolId>>();
		analysis.scanEscapesAndWriters(functions, checkCalls, null, null, null, false, false, false, fnFlags,
			escapeFields);
		var postEscapeF = analysis.fieldTrackable.copy();
		var postEscapeG = analysis.globalTrackable.copy();
		analysis.solveFields(functions, fnFlags, postEscapeF, postEscapeG);
		var rewritten = analysis.rewriteCold(program, scratch, rewrittenIndices);
		logStats(analysis, rewritten);
		return rewritten;
	}

	/**
	 * Pipeline stage entry point (`post-inline-int-ranges`) with session memoization and `IrStageChanges` propagation.
	 * Warm edits that do not change escaped writes or trackable `I32` field/global writers run in `O(|dirty| + |rewritten|)`
	 * without decoding any unchanged functions; signature and structural edits reuse unchanged function scan flags and outputs.
	 */
	public static function runStage(program:IrProgram, scratch:IrPassScratch, memos:Null<IrStageMemos>,
			changes:Null<IrStageChanges>):Int {
		if (memos == null)
			return run(program, scratch);

		var functions = program.functions;
		var count = functions.length;
		var received = changes == null ? 0 : changes.producer;
		var checks = memos.checks;
		var cache = memos.intFieldRangesCache.active(checks);
		var prevSolved = cache == null ? null : cache.solved;

		// Fast path 1: previous build had zero `Mod`/`Div` functions (`prevSolved == null`).
		if (cache != null && prevSolved == null && changes != null && changes.previous != 0
			&& changes.previous == cache.received && changes.current != null && changes.prefix == count) {
			var dirty = changes.current;
			var anyNewCandidate = false;
			for (idx in dirty) {
				if (hasCandidateOp(functions[idx])) {
					anyNewCandidate = true;
					break;
				}
			}
			if (!anyNewCandidate) {
				var prevPos = changes.previousPositions;
				if (prevPos == null && count == cache.functionsIn.length) {
					memos.intFieldRangesCache.changeInPlace();
					for (idx in dirty)
						cache.functionsIn[idx] = functions[idx];
					var runNumber = memos.nextRun();
					changes.producedKeepingImpact(runNumber, cache.sent, cache.sent != 0 ? dirty : null, count);
					cache.received = received;
					cache.sent = runNumber;
					memos.visits.add(STAGE_NAME, count, dirty.length, 0);
					return 0;
				} else if (prevPos != null) {
					memos.intFieldRangesCache.changeInPlace();
					spliceFunctionsIn(cache, functions, prevPos, dirty);
					var runNumber = memos.nextRun();
					changes.producedStructural(runNumber, cache.sent, cache.sent != 0 ? dirty : null,
						cache.sent != 0 ? prevPos : null, count);
					cache.received = received;
					cache.sent = runNumber;
					memos.visits.add(STAGE_NAME, count, dirty.length, 0);
					return 0;
				}
			}
		}

		// Fast path 2: warm same-layout edit when previous build solved ranges (`prevSolved != null`).
		var sameObjects = prevSolved != null && sameObjectFieldSchema(prevSolved.objectsIn, program.objects);
		var sameStatics = prevSolved != null
			&& sameStaticFieldSchema(prevSolved.staticFieldsIn, program.staticFields);
		var sameLayoutDirty:Null<Array<Int>> = (cache != null && changes != null && changes.previous != 0
			&& changes.previous == cache.received && changes.previousPositions == null
			&& changes.prefix == count && count == cache.functionsIn.length) ? changes.current : null;
		var isSameLayout = sameLayoutDirty != null;

		if (cache != null && prevSolved != null && changes != null && sameLayoutDirty != null
			&& sameObjects && sameStatics
			&& hasReflectiveNativeDecl(program) == prevSolved.hasReflectiveNative) {
			var dirty = sameLayoutDirty;
			var keysMatch = true;
			for (idx in dirty) {
				if (functions[idx].symbol.functionKey() != cache.functionsIn[idx].symbol.functionKey()) {
					keysMatch = false;
					break;
				}
			}
			if (keysMatch) {
				var oldAffected = false;
				var allInv = prevSolved.allInstanceFieldsInvalidated;
				for (idx in dirty) {
					var newFn = functions[idx], oldFn = cache.functionsIn[idx];
					if (newFn == oldFn)
						continue;
					var oldFlags = prevSolved.fnFlags[idx];
					if (allInv) {
						if ((oldFlags & (FLAG_INVALIDATES_ALL | FLAG_ACTIVE_WRITER)) != 0) {
							oldAffected = true;
							break;
						}
					} else {
						if ((oldFlags & (FLAG_HAS_ESCAPE | FLAG_INVALIDATES_ALL | FLAG_ACTIVE_WRITER)) != 0) {
							oldAffected = true;
							break;
						}
					}
				}
				if (!oldAffected) {
					var analysis = fromSolvedCache(prevSolved);
					var postEscapeF = prevSolved.postEscapeFieldTrackable;
					var postEscapeG = prevSolved.postEscapeGlobalTrackable;
					var dirtyFlags:Array<Int> = [];
					dirtyFlags.resize(dirty.length, 0);
					var dirtyEscapes:Array<Null<Array<SymbolId>>> = [];
					dirtyEscapes.resize(dirty.length, null);
					var newAffected = false;
					for (pos in 0...dirty.length) {
						var idx = dirty[pos];
						var newFn = functions[idx], oldFn = cache.functionsIn[idx];
						if (newFn == oldFn) {
							dirtyFlags[pos] = prevSolved.fnFlags[idx];
							dirtyEscapes[pos] = prevSolved.escapeFields.get(idx);
							continue;
						}
						var f = analysis.scanOneFunction(newFn, prevSolved.hasReflectiveDecl, allInv, postEscapeF,
							postEscapeG);
						var escapes = analysis.lastScannedEscapes;
						dirtyFlags[pos] = f;
						dirtyEscapes[pos] = escapes;
						if (allInv) {
							if ((f & FLAG_ACTIVE_WRITER) != 0) {
								newAffected = true;
								break;
							}
						} else {
							if ((f & (FLAG_INVALIDATES_ALL | FLAG_ACTIVE_WRITER)) != 0) {
								newAffected = true;
								break;
							}
							if (escapes != null && analysis.escapesAnyTrackable(escapes, postEscapeF)) {
								newAffected = true;
								break;
							}
						}
					}
					if (!newAffected) {
						// Solved whole-program ranges are 100% identical to the previous build.
						memos.intFieldRangesCache.changeInPlace();
						var dirtyLookup:Null<Map<Int, Bool>> = dirty.length > 4 ? new Map<Int, Bool>():null;
						if (dirtyLookup != null)
							for (idx in dirty)
								dirtyLookup.set(idx, true);

						// Restore cached rewritten outputs for unchanged rewritten indices and hold their slots.
						var settledKind = memos.sharedStage("ir-settled", true).functions;
						var db = memos.database;
						for (r in prevSolved.rewrittenIndices) {
							var isDirty = dirtyLookup != null ? dirtyLookup.exists(r) : dirty.contains(r);
							if (isDirty)
								continue;
							var cachedOut = prevSolved.rewrittenMap.get(r);
							if (cachedOut != null) {
								functions[r] = cachedOut;
								var slot = prevSolved.rewrittenSlots.get(r);
								if (slot != null)
									settledKind.hold(db, slot);
							}
						}

						// Update cached inputs/flags and rewrite only dirty functions containing `Mod`/`Div`.
						var total = 0;
						var builder = scratch.bodyBuilder;
						for (pos in 0...dirty.length) {
							var idx = dirty[pos];
							var newFn = functions[idx], oldFn = cache.functionsIn[idx];
							if (newFn != oldFn) {
								if (hasCandidateOp(oldFn))
									prevSolved.candidateCount--;
								if (hasCandidateOp(newFn))
									prevSolved.candidateCount++;
								cache.functionsIn[idx] = newFn;
								prevSolved.fnFlags[idx] = dirtyFlags[pos];
								var esc = dirtyEscapes[pos];
								if (esc != null)
									prevSolved.escapeFields.set(idx, esc);
								else
									prevSolved.escapeFields.remove(idx);
							}
							if (prevSolved.candidateCount > 0 && hasCandidateOp(newFn)) {
								var rw = analysis.rewriteOne(newFn, scratch, memos, builder);
								if (rw != null) {
									functions[idx] = rw.kept;
									if (!prevSolved.rewrittenMap.exists(idx))
										prevSolved.rewrittenIndices.push(idx);
									prevSolved.rewrittenMap.set(idx, rw.kept);
									prevSolved.rewrittenSlots.set(idx, rw.slot);
									total += rw.count;
								} else if (prevSolved.rewrittenMap.exists(idx)) {
									prevSolved.rewrittenMap.remove(idx);
									prevSolved.rewrittenSlots.remove(idx);
									prevSolved.rewrittenIndices.remove(idx);
								}
							} else if (prevSolved.rewrittenMap.exists(idx)) {
								prevSolved.rewrittenMap.remove(idx);
								prevSolved.rewrittenSlots.remove(idx);
								prevSolved.rewrittenIndices.remove(idx);
							}
						}

						var runNumber = memos.nextRun();
						changes.producedKeepingImpact(runNumber, cache.sent, cache.sent != 0 ? dirty : null, count);
						cache.received = received;
						cache.sent = runNumber;
						memos.visits.add(STAGE_NAME, count, dirty.length, 0);
						logStats(analysis, total);
						return total;
					}
				}
			}
		}

		// General path (cold build, signature edit, structural edit, or dirty edit affecting ranges/escapes).
		var candidateCount = 0;
		for (fn in functions)
			if (hasCandidateOp(fn))
				candidateCount++;

		var runNumber = memos.nextRun();
		if (candidateCount == 0) {
			if (changes != null) {
				if (!checks && cache != null && cache.sent != 0)
					publishDiff(changes, runNumber, cache, functions);
				else
					changes.produced(runNumber, 0, null, count);
			}
			if (!checks)
				memos.intFieldRangesCache.set(new IrIntFieldRangesCache(received, runNumber,
					IrFunctionStages.copyWithHeadroom(functions), null));
			return 0;
		}

		var analysis = (prevSolved != null && sameObjects && sameStatics)
			? fromCachedSchema(prevSolved) : fromProgram(program);
		var hasRefNative = hasReflectiveNativeDecl(program);
		var hasRefDecl = hasRefNative || hasReflectiveFunctionDecl(functions);

		// Snapshot un-rewritten inputs BEFORE rewriting mutates `program.functions` in place.
		var functionsInCopy = checks ? null : IrFunctionStages.copyWithHeadroom(functions);

		var prevByVersion:Null<Map<Int, Int>> = null;
		if (cache != null && prevSolved != null && !isSameLayout) {
			prevByVersion = new Map<Int, Int>();
			var prevFns = cache.functionsIn;
			for (j in 0...prevFns.length)
				prevByVersion.set(prevFns[j].version, j);
		}

		var fnFlags:Array<Int> = [];
		fnFlags.resize(count, 0);
		var escapeFields = new Map<Int, Array<SymbolId>>();
		analysis.scanEscapesAndWriters(functions, hasRefDecl, prevSolved != null ? cache : null, prevSolved,
			prevByVersion, isSameLayout, sameObjects, sameStatics, fnFlags, escapeFields);

		var postEscapeF = analysis.fieldTrackable.copy();
		var postEscapeG = analysis.globalTrackable.copy();
		analysis.solveFields(functions, fnFlags, postEscapeF, postEscapeG);

		var sameRanges = prevSolved != null && sameObjects && sameStatics && analysis.sameRangesAs(prevSolved);

		var newRewrittenIndices:Array<Int> = [];
		var newRewrittenMap = new Map<Int, IrFunction>();
		var newRewrittenSlots = new Map<Int, Int>();
		var total = analysis.rewriteWithSession(program, scratch, memos,
			sameRanges ? cache : null, sameRanges ? prevSolved : null, prevByVersion, isSameLayout,
			newRewrittenIndices, newRewrittenMap, newRewrittenSlots);

		if (changes != null) {
			if (!checks && cache != null && cache.sent != 0)
				publishDiff(changes, runNumber, cache, functions);
			else
				changes.produced(runNumber, 0, null, count);
		}

		if (!checks && functionsInCopy != null) {
			var nextSolved = new IrIntFieldRangesSolved(candidateCount, program.objects.copy(),
				program.staticFields.copy(), hasRefNative, hasRefDecl, analysis.allInstanceFieldsInvalidated,
				analysis.objectIndices, analysis.bases, analysis.fieldNameLookup, analysis.slotsByFieldName,
				analysis.globalIndices, analysis.initialFieldTrackable, analysis.initialGlobalTrackable,
				postEscapeF, postEscapeG, analysis.fieldMin, analysis.fieldMax, analysis.fieldTrackable,
				analysis.globalMin, analysis.globalMax, analysis.globalTrackable, fnFlags, escapeFields,
				newRewrittenIndices, newRewrittenMap, newRewrittenSlots);
			memos.intFieldRangesCache.set(new IrIntFieldRangesCache(received, runNumber, functionsInCopy, nextSolved));
		}

		logStats(analysis, total);
		return total;
	}

	static function logStats(analysis:IrIntFieldRanges, rewritten:Int):Void {
		var statsEnv = HostEnv.variable("HAXEON_IR_INT_RANGES_STATS");
		if (statsEnv != null && !statsEnv.isEmpty() && statsEnv != "0") {
			var trackedFields = 0;
			for (t in analysis.fieldTrackable)
				if (t) trackedFields++;
			ErrorStream.write('IR_INT_RANGES rewritten=$rewritten trackedFields=$trackedFields totalFields=${analysis.fieldTrackable.length}\n');
		}
	}

	static function spliceFunctionsIn(cache:IrIntFieldRangesCache, functions:Array<IrFunction>,
			prevPos:Array<Int>, dirty:Array<Int>):Void {
		var prev = cache.functionsIn, curLen = functions.length, prevLen = prev.length;
		if (curLen == prevLen + 1 || prevLen == curLen + 1) {
			var prefixLen = 0, minLen = curLen < prevLen ? curLen : prevLen;
			while (prefixLen < minLen && prevPos[prefixLen] == prefixLen)
				prefixLen++;
			var suffixLen = 0, maxSuffix = minLen - prefixLen;
			while (suffixLen < maxSuffix && prevPos[curLen - 1 - suffixLen] == prevLen - 1 - suffixLen)
				suffixLen++;
			var midCur = curLen - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
			if (midCur == 1 && midPrev == 0) {
				prev.insert(prefixLen, functions[prefixLen]);
				for (idx in dirty)
					prev[idx] = functions[idx];
				return;
			} else if (midCur == 0 && midPrev == 1) {
				prev.splice(prefixLen, 1);
				for (idx in dirty)
					prev[idx] = functions[idx];
				return;
			}
		}
		cache.functionsIn = IrFunctionStages.copyWithHeadroom(functions);
	}

	static function publishDiff(changes:IrStageChanges, producer:Int, prevCache:IrIntFieldRangesCache,
			curOut:Array<IrFunction>):Void {
		var prevIn = prevCache.functionsIn;
		var prevSolved = prevCache.solved;
		var prevRw = prevSolved == null ? null : prevSolved.rewrittenMap;
		var prevLen = prevIn.length;
		var curLen = curOut.length;
		var prevSent = prevCache.sent;
		if (curLen == prevLen) {
			var sameKeys = true, dirty:Array<Int> = [];
			for (i in 0...curLen) {
				var oldFn = prevRw == null ? null : prevRw.get(i);
				if (oldFn == null)
					oldFn = prevIn[i];
				var curFn = curOut[i];
				if (curFn != oldFn) {
					if (curFn.symbol.functionKey() != oldFn.symbol.functionKey()) {
						sameKeys = false;
						break;
					}
					dirty.push(i);
				}
			}
			if (sameKeys) {
				changes.produced(producer, prevSent, dirty, curLen);
				return;
			}
		}
		var prevByKey = new Map<Int, Int>();
		for (i in 0...prevLen) {
			var oldFn = prevRw == null ? null : prevRw.get(i);
			if (oldFn == null)
				oldFn = prevIn[i];
			var key = oldFn.symbol.functionKey();
			if (prevByKey.exists(key)) {
				changes.produced(producer, 0, null, curLen);
				return;
			}
			prevByKey.set(key, i);
		}
		var prevPos:Array<Int> = [], dirty:Array<Int> = [];
		prevPos.resize(curLen);
		for (i in 0...curLen) {
			var cur = curOut[i], old = prevByKey.get(cur.symbol.functionKey());
			if (old == null) {
				prevPos[i] = -1;
				dirty.push(i);
			} else {
				prevPos[i] = old;
				var oldFn = prevRw == null ? null : prevRw.get(old);
				if (oldFn == null)
					oldFn = prevIn[old];
				if (cur != oldFn)
					dirty.push(i);
			}
		}
		changes.producedStructural(producer, prevSent, dirty, prevPos, curLen);
	}

	static function sameObjectFieldSchema(a:Array<IrObject>, b:Array<IrObject>):Bool {
		if (a == b)
			return true;
		if (a.length != b.length)
			return false;
		for (i in 0...a.length) {
			var oa = a[i], ob = b[i];
			if (oa == ob)
				continue;
			if (oa.name != ob.name || oa.base != ob.base
				|| (oa.nativeLayout == null) != (ob.nativeLayout == null)
				|| oa.isValue != ob.isValue || oa.fields.length != ob.fields.length)
				return false;
			for (j in 0...oa.fields.length) {
				var fa = oa.fields[j], fb = ob.fields[j];
				if (fa == fb)
					continue;
				if (fa.name != fb.name
					|| (fa.nativeLayout == null) != (fb.nativeLayout == null)
					|| fa.type.match(I32) != fb.type.match(I32))
					return false;
			}
		}
		return true;
	}

	static function sameStaticFieldSchema(a:Array<IrStaticField>, b:Array<IrStaticField>):Bool {
		if (a == b)
			return true;
		if (a.length != b.length)
			return false;
		for (i in 0...a.length) {
			var sa = a[i], sb = b[i];
			if (sa == sb)
				continue;
			if (sa.name != sb.name || sa.type.match(I32) != sb.type.match(I32))
				return false;
		}
		return true;
	}

	function sameRangesAs(solved:IrIntFieldRangesSolved):Bool {
		if (!allInstanceFieldsInvalidated || !solved.allInstanceFieldsInvalidated) {
			var cFMin = solved.fieldMin, cFMax = solved.fieldMax, cFT = solved.fieldTrackable;
			if (cFT.length != fieldTrackable.length)
				return false;
			for (i in 0...fieldTrackable.length)
				if (cFT[i] != fieldTrackable[i] || cFMin[i] != fieldMin[i] || cFMax[i] != fieldMax[i])
					return false;
		}
		var cGMin = solved.globalMin, cGMax = solved.globalMax, cGT = solved.globalTrackable;
		if (cGT.length != globalTrackable.length)
			return false;
		for (i in 0...globalTrackable.length)
			if (cGT[i] != globalTrackable[i] || cGMin[i] != globalMin[i] || cGMax[i] != globalMax[i])
				return false;
		return true;
	}

	static function hasReflectiveNativeDecl(program:IrProgram):Bool {
		// Synthetic unverified test programs leave `natives` and `cNatives` empty while still emitting reflective `Call`s.
		if (program.natives.length == 0 && program.cNatives.length == 0)
			return true;
		for (native in program.natives)
			if (isReflectiveWrite(native.name))
				return true;
		for (native in program.cNatives)
			if (isReflectiveWrite(native.name))
				return true;
		return false;
	}

	static function hasReflectiveFunctionDecl(functions:Array<IrFunction>):Bool {
		for (fn in functions)
			if (isReflectiveWrite(fn.name))
				return true;
		return false;
	}

	static inline function isLikelyReflectiveCallerName(name:String):Bool
		return name.startsWith("runtime.DynamicAccess.") || name.startsWith("Reflect.")
			|| name.startsWith("__reflect") || name.contains(".Reflect.");

	function invalidateFieldSlot(slot:Int):Void {
		fieldMin[slot] = I32_MIN;
		fieldMax[slot] = I32_MAX;
		fieldTrackable[slot] = false;
	}

	function invalidateFieldByName(fId:SymbolId):Void {
		var slots = slotsByFieldName.get(fId);
		if (slots == null)
			return;
		for (slot in slots)
			invalidateFieldSlot(slot);
	}

	function invalidateAllInstanceFields():Void {
		if (allInstanceFieldsInvalidated)
			return;
		allInstanceFieldsInvalidated = true;
		for (slot in 0...fieldTrackable.length)
			invalidateFieldSlot(slot);
	}

	function escapesAnyTrackable(escapes:Array<SymbolId>, trackable:Array<Bool>):Bool {
		for (fId in escapes) {
			var slots = slotsByFieldName.get(fId);
			if (slots == null)
				continue;
			for (slot in slots)
				if (trackable[slot])
					return true;
		}
		return false;
	}

	function resolveFieldSlot(ownerId:SymbolId, fId:SymbolId):Int {
		if (ownerId.isNone())
			return -1;
		var idx = objectIndices.get(ownerId);
		var depth = 0;
		while (idx != null && idx >= 0 && depth++ < MAX_BASE_DEPTH) {
			var found = fieldNameLookup[idx].get(fId);
			if (found != null)
				return found;
			idx = bases[idx];
		}
		return -1;
	}

	static inline function isReflectiveWrite(symbol:String):Bool
		return RuntimeNativeFlags.hasAny(symbol, RuntimeNativeFlags.REFLECT_FIELD_WRITE);

	/**
	 * Scans a single function for escaped writes, `Obj` field writes, and `I32` field/global writes.
	 * Stores any escaped field names in `lastScannedEscapes` (null when none).
	 * When `onlyGlobals` is true (`allInstanceFieldsInvalidated` already holds), only `GlobalSet` is inspected.
	 * When `postEscapeF`/`postEscapeG` are non-null, also sets `FLAG_ACTIVE_WRITER` if any `I32` write targets
	 * a currently trackable slot.
	 */
	function scanOneFunction(fn:IrFunction, checkCalls:Bool, onlyGlobals:Bool, postEscapeF:Null<Array<Bool>>,
			postEscapeG:Null<Array<Bool>>):Int {
		lastScannedEscapes = null;
		if (onlyGlobals) {
			if (!fn.mayContain(IrOpcode.GlobalSet))
				return FLAG_SCANNED_GLOBALS;
			var body = fn.encodedBody();
			var i32 = body.typeId(I32);
			var flags = FLAG_SCANNED_GLOBALS;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.GlobalSet && body.operandCount(row) == 1) {
						var val = body.resolve(body.operand(row, 0));
						if (body.valueTypeId(val) == i32) {
							var gSlot = globalIndices.get(body.symbol(row).symbolId());
							if (gSlot != null && initialGlobalTrackable[gSlot]) {
								flags |= FLAG_HAS_I32_GLOBAL_SET;
								if (postEscapeG != null && postEscapeG[gSlot])
									flags |= FLAG_ACTIVE_WRITER;
							}
						}
					}
					row = body.nextRow(row);
				}
			}
			return flags;
		}

		var hasFieldSet = fn.mayContain(IrOpcode.FieldSet);
		var hasStructSet = fn.mayContain(IrOpcode.StructureSet);
		var hasGlobalSet = fn.mayContain(IrOpcode.GlobalSet);
		var hasCall = checkCalls && fn.mayContain(IrOpcode.Call);
		var baseFlags = FLAG_SCANNED | FLAG_SCANNED_GLOBALS | (checkCalls ? FLAG_SCANNED_CALLS : 0);
		if (!hasFieldSet && !hasStructSet && !hasGlobalSet && !hasCall)
			return baseFlags;

		var body = fn.encodedBody();
		var i32 = body.typeId(I32);
		var flags = baseFlags;
		var escapes:Null<Array<SymbolId>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.FieldSet && body.operandCount(row) >= 1) {
					var symId = body.symbol(row).symbolId();
					var recv = body.resolve(body.operand(row, 0));
					var slot = -1;
					switch body.valueType(recv) {
						case Obj(ownerId):
							flags |= FLAG_HAS_OBJ_FIELD_SET;
							slot = resolveFieldSlot(ownerId, symId);
						default:
					}
					if (slot < 0) {
						flags |= FLAG_HAS_ESCAPE;
						if (escapes == null)
							escapes = [];
						escapes.push(symId);
					} else if (body.operandCount(row) == 2 && initialFieldTrackable[slot]) {
						var val = body.resolve(body.operand(row, 1));
						if (body.valueTypeId(val) == i32) {
							flags |= FLAG_HAS_I32_FIELD_SET;
							if (postEscapeF != null && postEscapeF[slot])
								flags |= FLAG_ACTIVE_WRITER;
						}
					}
				} else if (op == IrOpcode.StructureSet) {
					flags |= FLAG_HAS_ESCAPE;
					if (escapes == null)
						escapes = [];
					escapes.push(body.symbol(row).symbolId());
				} else if (op == IrOpcode.GlobalSet && body.operandCount(row) == 1) {
					var val = body.resolve(body.operand(row, 0));
					if (body.valueTypeId(val) == i32) {
						var gSlot = globalIndices.get(body.symbol(row).symbolId());
						if (gSlot != null && initialGlobalTrackable[gSlot]) {
							flags |= FLAG_HAS_I32_GLOBAL_SET;
							if (postEscapeG != null && postEscapeG[gSlot])
								flags |= FLAG_ACTIVE_WRITER;
						}
					}
				} else if (hasCall && op == IrOpcode.Call) {
					if (body.symbol(row).hasNativeFlag(RuntimeNativeFlags.REFLECT_FIELD_WRITE)) {
						if (body.operandCount(row) >= 2) {
							var nameDef = body.definingRow(body.resolve(body.operand(row, 1)));
							if (nameDef >= 0 && body.opcode(nameDef) == IrOpcode.ConstString) {
								flags |= FLAG_HAS_ESCAPE;
								if (escapes == null)
									escapes = [];
								escapes.push(SymbolTable.intern(body.string(nameDef)));
							} else {
								flags |= FLAG_INVALIDATES_ALL;
							}
						} else {
							flags |= FLAG_INVALIDATES_ALL;
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		lastScannedEscapes = escapes;
		return flags;
	}

	inline function oldIndexOf(i:Int, fn:IrFunction, prevCache:Null<IrIntFieldRangesCache>,
			prevByVersion:Null<Map<Int, Int>>, isSameLayout:Bool):Int {
		if (prevCache == null)
			return -1;
		if (isSameLayout)
			return fn == prevCache.functionsIn[i] ? i : -1;
		if (prevByVersion == null)
			return -1;
		var oldIdx = prevByVersion.get(fn.version);
		return oldIdx != null ? oldIdx : -1;
	}

	/**
	 * Single-pass escaped-write invalidation + candidate I32 writer classification.
	 * Reuses per-function scan flags from `prevSolved` for unchanged `IrFunction` objects without decoding them.
	 * When `checkCalls` is true, checks likely reflective wrappers (`Reflect.*`, `__reflect*`) first so any
	 * dynamic reflective write sets `allInstanceFieldsInvalidated` immediately and skips decoding `Call`-only bodies.
	 */
	function scanEscapesAndWriters(functions:Array<IrFunction>, checkCalls:Bool,
			prevCache:Null<IrIntFieldRangesCache>, prevSolved:Null<IrIntFieldRangesSolved>,
			prevByVersion:Null<Map<Int, Int>>, isSameLayout:Bool, sameObjects:Bool, sameStatics:Bool,
			fnFlags:Array<Int>, escapeFields:Map<Int, Array<SymbolId>>):Void {
		var count = functions.length;
		// Pre-check likely reflective callers so dynamic reflective writes bail out early without scanning all Calls.
		if (checkCalls && !allInstanceFieldsInvalidated) {
			for (i in 0...count) {
				var fn = functions[i];
				if (!fn.mayContain(IrOpcode.Call) || !isLikelyReflectiveCallerName(fn.name))
					continue;
				scanOrReuseAt(i, fn, checkCalls, prevCache, prevSolved, prevByVersion, isSameLayout, sameObjects,
					sameStatics, fnFlags, escapeFields);
				if (allInstanceFieldsInvalidated)
					break;
			}
		}
		// Main pass over all functions (skips already-scanned entries from the pre-check).
		for (i in 0...count) {
			if (fnFlags[i] != 0)
				continue;
			scanOrReuseAt(i, functions[i], checkCalls, prevCache, prevSolved, prevByVersion, isSameLayout,
				sameObjects, sameStatics, fnFlags, escapeFields);
		}
	}

	function scanOrReuseAt(i:Int, fn:IrFunction, checkCalls:Bool, prevCache:Null<IrIntFieldRangesCache>,
			prevSolved:Null<IrIntFieldRangesSolved>, prevByVersion:Null<Map<Int, Int>>, isSameLayout:Bool,
			sameObjects:Bool, sameStatics:Bool, fnFlags:Array<Int>,
			escapeFields:Map<Int, Array<SymbolId>>):Void {
		var oldIdx = oldIndexOf(i, fn, prevCache, prevByVersion, isSameLayout);
		if (oldIdx >= 0 && prevSolved != null) {
			var oldFlags = prevSolved.fnFlags[oldIdx];
			if (allInstanceFieldsInvalidated) {
				if ((oldFlags & FLAG_SCANNED_GLOBALS) != 0 && (sameStatics || !fn.mayContain(IrOpcode.GlobalSet))) {
					var reused = oldFlags & (FLAG_SCANNED_GLOBALS | FLAG_HAS_I32_GLOBAL_SET);
					if (sameObjects && (oldFlags & FLAG_SCANNED) != 0
						&& (!checkCalls || (oldFlags & FLAG_SCANNED_CALLS) != 0)) {
						reused = oldFlags & ~FLAG_ACTIVE_WRITER;
						var oldEsc = prevSolved.escapeFields.get(oldIdx);
						if (oldEsc != null)
							escapeFields.set(i, oldEsc);
					}
					fnFlags[i] = reused;
					return;
				}
			} else if ((oldFlags & FLAG_SCANNED) != 0
				&& (!checkCalls || (oldFlags & FLAG_SCANNED_CALLS) != 0)
				&& (sameObjects || (oldFlags & (FLAG_HAS_OBJ_FIELD_SET | FLAG_HAS_I32_FIELD_SET)) == 0)
				&& (sameStatics || !fn.mayContain(IrOpcode.GlobalSet))) {
				var reused = oldFlags & ~FLAG_ACTIVE_WRITER;
				fnFlags[i] = reused;
				if ((reused & FLAG_INVALIDATES_ALL) != 0)
					invalidateAllInstanceFields();
				if ((reused & FLAG_HAS_ESCAPE) != 0) {
					var oldEsc = prevSolved.escapeFields.get(oldIdx);
					if (oldEsc != null) {
						escapeFields.set(i, oldEsc);
						if (!allInstanceFieldsInvalidated)
							for (symId in oldEsc)
								invalidateFieldByName(symId);
					}
				}
				return;
			}
		}

		var f = scanOneFunction(fn, checkCalls, allInstanceFieldsInvalidated, null, null);
		var escapes = lastScannedEscapes;
		fnFlags[i] = f;
		if ((f & FLAG_INVALIDATES_ALL) != 0)
			invalidateAllInstanceFields();
		if (escapes != null) {
			escapeFields.set(i, escapes);
			if (!allInstanceFieldsInvalidated)
				for (symId in escapes)
					invalidateFieldByName(symId);
		}
	}

	/**
	 * Dependency-tracked Gauss-Seidel fixed-point solver over only functions that actually write a
	 * trackable `I32` field or global. Produces bit-for-bit identical ranges to the dense solver while
	 * skipping non-`I32` writers entirely and skipping unchanged writers on iterations `1..7`.
	 */
	function solveFields(functions:Array<IrFunction>, fnFlags:Array<Int>, postEscapeF:Array<Bool>,
			postEscapeG:Array<Bool>):Void {
		var candidateWriters:Array<Int> = [];
		var skipFields = allInstanceFieldsInvalidated;
		for (i in 0...functions.length) {
			var f = fnFlags[i];
			if ((!skipFields && (f & FLAG_HAS_I32_FIELD_SET) != 0) || (f & FLAG_HAS_I32_GLOBAL_SET) != 0)
				candidateWriters.push(i);
		}
		if (candidateWriters.length == 0)
			return;

		var fieldModifiedAt:Array<Int> = [];
		fieldModifiedAt.resize(fieldTrackable.length, 0);
		var globalModifiedAt:Array<Int> = [];
		globalModifiedAt.resize(globalTrackable.length, 0);
		solveEpoch = 1;

		// Iteration 0: inspect each candidate writer once, classify `FLAG_ACTIVE_WRITER`,
		// collect its `I32` field/global read dependencies, and join its writes.
		var dependentWriters:Array<DependentWriter> = [];
		var changed = false;
		for (idx in candidateWriters) {
			var body = functions[idx].encodedBody();
			var i32 = body.typeId(I32);
			var writesActive = false;
			var readFields:Null<Array<Int>> = null;
			var readGlobals:Null<Array<Int>> = null;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var op = body.opcode(row);
					if (op == IrOpcode.FieldSet && !skipFields && body.operandCount(row) == 2) {
						var val = body.resolve(body.operand(row, 1));
						if (body.valueTypeId(val) == i32) {
							var recv = body.resolve(body.operand(row, 0));
							switch body.valueType(recv) {
								case Obj(ownerId):
									var slot = resolveFieldSlot(ownerId, body.symbol(row).symbolId());
									if (slot >= 0 && postEscapeF[slot])
										writesActive = true;
								default:
							}
						}
					} else if (op == IrOpcode.GlobalSet && body.operandCount(row) == 1) {
						var val = body.resolve(body.operand(row, 0));
						if (body.valueTypeId(val) == i32) {
							var gSlot = globalIndices.get(body.symbol(row).symbolId());
							if (gSlot != null && postEscapeG[gSlot])
								writesActive = true;
						}
					} else if (op == IrOpcode.FieldGet && !skipFields && body.operandCount(row) >= 1) {
						var out = body.output(row);
						if (out.exists() && body.valueTypeId(out) == i32) {
							var recv = body.resolve(body.operand(row, 0));
							switch body.valueType(recv) {
								case Obj(ownerId):
									var slot = resolveFieldSlot(ownerId, body.symbol(row).symbolId());
									if (slot >= 0 && postEscapeF[slot]) {
										if (readFields == null)
											readFields = [];
										if (!readFields.contains(slot))
											readFields.push(slot);
									}
								default:
							}
						}
					} else if (op == IrOpcode.GlobalGet) {
						var out = body.output(row);
						if (out.exists() && body.valueTypeId(out) == i32) {
							var gSlot = globalIndices.get(body.symbol(row).symbolId());
							if (gSlot != null && postEscapeG[gSlot]) {
								if (readGlobals == null)
									readGlobals = [];
								if (!readGlobals.contains(gSlot))
									readGlobals.push(gSlot);
							}
						}
					}
					row = body.nextRow(row);
				}
			}
			if (!writesActive)
				continue;
			fnFlags[idx] |= FLAG_ACTIVE_WRITER;
			var evalEpoch = solveEpoch;
			analyzeBody(body);
			if (joinFieldWrites(body, false, fieldModifiedAt, globalModifiedAt))
				changed = true;
			if (readFields != null || readGlobals != null) {
				dependentWriters.push({
					body: body,
					readFields: readFields,
					readGlobals: readGlobals,
					lastEpoch: evalEpoch
				});
			}
		}

		// Iterations 1..MAX_FIELD_ITERATIONS-1: re-evaluate only writers whose read slots changed since last run.
		var iter = 1;
		while (changed && iter < MAX_FIELD_ITERATIONS && dependentWriters.length > 0) {
			changed = false;
			var isLast = iter == MAX_FIELD_ITERATIONS - 1;
			for (w in dependentWriters) {
				var needsEval = false;
				var rf = w.readFields;
				if (rf != null) {
					for (slot in rf) {
						if (fieldModifiedAt[slot] > w.lastEpoch) {
							needsEval = true;
							break;
						}
					}
				}
				if (!needsEval) {
					var rg = w.readGlobals;
					if (rg != null) {
						for (gSlot in rg) {
							if (globalModifiedAt[gSlot] > w.lastEpoch) {
								needsEval = true;
								break;
							}
						}
					}
				}
				if (!needsEval)
					continue;
				w.lastEpoch = solveEpoch;
				analyzeBody(w.body);
				if (joinFieldWrites(w.body, isLast, fieldModifiedAt, globalModifiedAt))
					changed = true;
			}
			iter++;
		}
	}

	function joinFieldWrites(body:IrBody, widenIfGrowing:Bool, fieldModifiedAt:Array<Int>,
			globalModifiedAt:Array<Int>):Bool {
		var i32 = body.typeId(I32);
		var changed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.FieldSet && body.operandCount(row) == 2) {
					var val = body.resolve(body.operand(row, 1));
					if (body.valueTypeId(val) == i32) {
						var recv = body.resolve(body.operand(row, 0));
						switch body.valueType(recv) {
							case Obj(ownerId):
								var slot = resolveFieldSlot(ownerId, body.symbol(row).symbolId());
								if (slot >= 0 && fieldTrackable[slot] && valHas[val]) {
									var nMin = valMin[val] < fieldMin[slot] ? valMin[val] : fieldMin[slot];
									var nMax = valMax[val] > fieldMax[slot] ? valMax[val] : fieldMax[slot];
									if (nMin != fieldMin[slot] || nMax != fieldMax[slot]) {
										if (widenIfGrowing) {
											invalidateFieldSlot(slot);
										} else {
											fieldMin[slot] = nMin;
											fieldMax[slot] = nMax;
										}
										fieldModifiedAt[slot] = ++solveEpoch;
										changed = true;
									}
								}
							default:
						}
					}
				} else if (op == IrOpcode.GlobalSet && body.operandCount(row) == 1) {
					var val = body.resolve(body.operand(row, 0));
					if (body.valueTypeId(val) == i32) {
						var gSlot = globalIndices.get(body.symbol(row).symbolId());
						if (gSlot != null && globalTrackable[gSlot] && valHas[val]) {
							var nMin = valMin[val] < globalMin[gSlot] ? valMin[val] : globalMin[gSlot];
							var nMax = valMax[val] > globalMax[gSlot] ? valMax[val] : globalMax[gSlot];
							if (nMin != globalMin[gSlot] || nMax != globalMax[gSlot]) {
								if (widenIfGrowing) {
									globalMin[gSlot] = I32_MIN;
									globalMax[gSlot] = I32_MAX;
									globalTrackable[gSlot] = false;
								} else {
									globalMin[gSlot] = nMin;
									globalMax[gSlot] = nMax;
								}
								globalModifiedAt[gSlot] = ++solveEpoch;
								changed = true;
							}
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		return changed;
	}

	function ensureValueBuffers(count:Int):Void {
		if (valMin.length < count) {
			valMin.resize(count, I32_MIN);
			valMax.resize(count, I32_MAX);
			valHas.resize(count, false);
			valIsI32.resize(count, false);
		}
	}

	inline function setRange(v:Int, lo:Int, hi:Int):Bool {
		if (!valHas[v]) {
			valHas[v] = true;
			valMin[v] = lo;
			valMax[v] = hi;
			return true;
		}
		if (valMin[v] != lo || valMax[v] != hi) {
			valMin[v] = lo;
			valMax[v] = hi;
			return true;
		}
		return false;
	}

	inline function setTop(v:Int):Bool
		return setRange(v, I32_MIN, I32_MAX);

	function analyzeBody(body:IrBody):Void {
		var count = body.valueLimit();
		ensureValueBuffers(count);
		var i32 = body.typeId(I32);
		for (v in 0...count) {
			var isInt = body.valueTypeId(IrValueId.of(v)) == i32;
			valIsI32[v] = isInt;
			valHas[v] = isInt;
			valMin[v] = I32_MIN;
			valMax[v] = I32_MAX;
		}
		// Reset phi and defined instruction outputs to bottom so local fixed-point converges tightly.
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists() && valIsI32[out])
					valHas[out] = false;
				row = body.nextRow(row);
			}
		}

		for (iter in 0...MAX_LOCAL_ITERATIONS) {
			var changed = false;
			var isLast = iter == MAX_LOCAL_ITERATIONS - 1;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var out = body.output(row);
					if (out.exists() && valIsI32[out]) {
						var op = body.opcode(row);
						var rowChanged = evalRow(body, row, op, out, i32);
						if (rowChanged)
							changed = true;
						if (isLast && op == IrOpcode.Phi && rowChanged)
							setTop(out);
					}
					row = body.nextRow(row);
				}
			}
			if (!changed)
				break;
		}
	}

	function evalRow(body:IrBody, row:Int, op:IrOpcode, out:Int, i32:Int):Bool {
		return switch op {
			case IrOpcode.ConstInt:
				var c = body.aux(row);
				setRange(out, c, c);
			case IrOpcode.ArraySize, IrOpcode.StringLength, IrOpcode.EnumIndex:
				setRange(out, 0, I32_MAX);
			case IrOpcode.StringByteAt:
				setRange(out, 0, 255);
			case IrOpcode.FieldGet:
				if (!allInstanceFieldsInvalidated && body.operandCount(row) >= 1) {
					var recv = body.resolve(body.operand(row, 0));
					switch body.valueType(recv) {
						case Obj(ownerId):
							var slot = resolveFieldSlot(ownerId, body.symbol(row).symbolId());
							if (slot >= 0 && fieldTrackable[slot])
								setRange(out, fieldMin[slot], fieldMax[slot]);
							else
								setTop(out);
						default:
							setTop(out);
					}
				} else {
					setTop(out);
				}
			case IrOpcode.GlobalGet:
				var gSlot = globalIndices.get(body.symbol(row).symbolId());
				if (gSlot != null && globalTrackable[gSlot])
					setRange(out, globalMin[gSlot], globalMax[gSlot]);
				else
					setTop(out);
			case IrOpcode.Add:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						var lo = Int64.add(Int64.ofInt(valMin[a]), Int64.ofInt(valMin[b]));
						var hi = Int64.add(Int64.ofInt(valMax[a]), Int64.ofInt(valMax[b]));
						if (Int64.compare(lo, MIN64) >= 0 && Int64.compare(hi, MAX64) <= 0)
							setRange(out, Int64.toInt(lo), Int64.toInt(hi));
						else
							setTop(out);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.Sub:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						var lo = Int64.sub(Int64.ofInt(valMin[a]), Int64.ofInt(valMax[b]));
						var hi = Int64.sub(Int64.ofInt(valMax[a]), Int64.ofInt(valMin[b]));
						if (Int64.compare(lo, MIN64) >= 0 && Int64.compare(hi, MAX64) <= 0)
							setRange(out, Int64.toInt(lo), Int64.toInt(hi));
						else
							setTop(out);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.Mul:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						var a0 = Int64.ofInt(valMin[a]), a1 = Int64.ofInt(valMax[a]);
						var b0 = Int64.ofInt(valMin[b]), b1 = Int64.ofInt(valMax[b]);
						var p1 = Int64.mul(a0, b0), p2 = Int64.mul(a0, b1);
						var p3 = Int64.mul(a1, b0), p4 = Int64.mul(a1, b1);
						var lo = min64(min64(p1, p2), min64(p3, p4));
						var hi = max64(max64(p1, p2), max64(p3, p4));
						if (Int64.compare(lo, MIN64) >= 0 && Int64.compare(hi, MAX64) <= 0)
							setRange(out, Int64.toInt(lo), Int64.toInt(hi));
						else
							setTop(out);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.Mod, IrOpcode.UnsignedMod:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						if (valMin[a] >= 0 && valMin[b] > 0) {
							setRange(out, 0, valMax[b] - 1);
						} else {
							setTop(out);
						}
					} else false;
				} else setTop(out);
			case IrOpcode.Div, IrOpcode.UnsignedDiv:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						if (valMin[a] >= 0 && valMin[b] > 0)
							setRange(out, Int64.toInt(Int64.div(Int64.ofInt(valMin[a]), Int64.ofInt(valMax[b]))),
								Int64.toInt(Int64.div(Int64.ofInt(valMax[a]), Int64.ofInt(valMin[b]))));
						else
							setTop(out);
					} else false;
				} else setTop(out);
			case IrOpcode.BitAnd:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						if (valMin[b] >= 0) {
							setRange(out, 0, valMax[b]);
						} else if (valMin[a] >= 0) {
							setRange(out, 0, valMax[a]);
						} else {
							setTop(out);
						}
					} else false;
				} else setTop(out);
			case IrOpcode.BitOr, IrOpcode.BitXor:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						if (valMin[a] >= 0 && valMin[b] >= 0)
							setRange(out, 0, I32_MAX);
						else
							setTop(out);
					} else false;
				} else setTop(out);
			case IrOpcode.ShiftRight:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]
						&& valMin[b] == valMax[b] && valMin[b] >= 0 && valMin[b] < 32) {
						var sh = valMin[b];
						setRange(out, valMin[a] >> sh, valMax[a] >> sh);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.UnsignedShiftRight:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b] && valMin[b] == valMax[b]) {
						var sh = valMin[b] & 31;
						if (sh == 0)
							setRange(out, valMin[a], valMax[a]);
						else
							setRange(out, 0, (-1) >>> sh);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.ShiftLeft:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]
						&& valMin[b] == valMax[b] && valMin[b] >= 0 && valMin[b] < 32) {
						var mult = Int64.ofInt(1 << valMin[b]);
						var lo = Int64.mul(Int64.ofInt(valMin[a]), mult);
						var hi = Int64.mul(Int64.ofInt(valMax[a]), mult);
						if (Int64.compare(lo, MIN64) >= 0 && Int64.compare(hi, MAX64) <= 0)
							setRange(out, Int64.toInt(lo), Int64.toInt(hi));
						else
							setTop(out);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.Phi:
				var lo = 1, hi = 0, any = false;
				for (i in 0...body.operandCount(row)) {
					var src = body.resolve(body.operand(row, i));
					if (!valIsI32[src]) {
						lo = I32_MIN;
						hi = I32_MAX;
						any = true;
						break;
					}
					if (valHas[src]) {
						if (!any) {
							lo = valMin[src];
							hi = valMax[src];
							any = true;
						} else {
							if (valMin[src] < lo) lo = valMin[src];
							if (valMax[src] > hi) hi = valMax[src];
						}
					}
				}
				any ? setRange(out, lo, hi) : false;
			case IrOpcode.Select:
				if (body.operandCount(row) == 3) {
					var t = body.resolve(body.operand(row, 1)), f = body.resolve(body.operand(row, 2));
					if (valIsI32[t] && valIsI32[f] && valHas[t] && valHas[f])
						setRange(out, valMin[t] < valMin[f] ? valMin[t] : valMin[f],
							valMax[t] > valMax[f] ? valMax[t] : valMax[f]);
					else if (valHas[t] && valHas[f]) setTop(out);
					else false;
				} else setTop(out);
			default:
				setTop(out);
		};
	}

	static inline function min64(a:Int64, b:Int64):Int64
		return Int64.compare(a, b) <= 0 ? a : b;

	static inline function max64(a:Int64, b:Int64):Int64
		return Int64.compare(a, b) >= 0 ? a : b;

	function rewriteCold(program:IrProgram, scratch:Null<IrPassScratch>, ?rewrittenIndices:Array<Int>):Int {
		var total = 0;
		for (i in 0...program.functions.length) {
			var fn = program.functions[i];
			if (!hasCandidateOp(fn))
				continue;
			var body = fn.encodedBody();
			analyzeBody(body);
			var candidates = findRewritableOps(body);
			if (candidates.length == 0)
				continue;
			var s = scratch != null ? scratch : IrPassScratch.worker();
			var edit = IrBodyEdit.open(body, s.bodyBuilder);
			var rewritten = rewriteOps(edit.acquire(s.bodyBuilder), candidates);
			if (rewritten > 0) {
				program.functions[i] = IrFunction.ofOwnedBody(edit.publish(false), fn);
				if (rewrittenIndices != null)
					rewrittenIndices.push(i);
				total += rewritten;
			} else
				edit.discard();
		}
		return total;
	}

	function rewriteOne(fn:IrFunction, scratch:IrPassScratch, memos:IrStageMemos,
			builder:IrBodyBuilder):Null<{
				kept:IrFunction,
				slot:Int,
				count:Int
			}> {
		var body = fn.encodedBody();
		analyzeBody(body);
		var candidates = findRewritableOps(body);
		if (candidates.length == 0)
			return null;
		var edit = IrBodyEdit.open(body, scratch.bodyBuilder);
		var rewritten = rewriteOps(edit.acquire(scratch.bodyBuilder), candidates);
		if (rewritten <= 0) {
			edit.discard();
			return null;
		}
		var made = IrFunction.ofOwnedBody(edit.publish(false), fn);
		var settled = memos.sharedStage("ir-settled", true);
		var key = settled.sharedKey(STAGE_NAME, made.symbol.functionKey());
		made.freeze(builder);
		var kept = settled.functions.put(memos.database, key, made);
		var slot = settled.functions.slotOf(key);
		if (kept == made)
			memos.packFunction(kept);
		return {kept: kept, slot: slot, count: rewritten};
	}

	function rewriteWithSession(program:IrProgram, scratch:IrPassScratch, memos:IrStageMemos,
			reusableCache:Null<IrIntFieldRangesCache>, reusableSolved:Null<IrIntFieldRangesSolved>,
			prevByVersion:Null<Map<Int, Int>>, isSameLayout:Bool, outIndices:Array<Int>,
			outMap:Map<Int, IrFunction>, outSlots:Map<Int, Int>):Int {
		var functions = program.functions;
		var total = 0;
		var builder = scratch.bodyBuilder;
		var settledKind = memos.sharedStage("ir-settled", true).functions;
		var db = memos.database;
		for (i in 0...functions.length) {
			var fn = functions[i];
			if (!hasCandidateOp(fn))
				continue;
			if (reusableCache != null && reusableSolved != null) {
				var oldIdx = oldIndexOf(i, fn, reusableCache, prevByVersion, isSameLayout);
				if (oldIdx >= 0) {
					var prevOut = reusableSolved.rewrittenMap.get(oldIdx);
					if (prevOut != null) {
						functions[i] = prevOut;
						outIndices.push(i);
						outMap.set(i, prevOut);
						var prevSlot = reusableSolved.rewrittenSlots.get(oldIdx);
						if (prevSlot != null) {
							settledKind.hold(db, prevSlot);
							outSlots.set(i, prevSlot);
						}
						total++;
					}
					continue;
				}
			}
			var rw = rewriteOne(fn, scratch, memos, builder);
			if (rw != null) {
				functions[i] = rw.kept;
				outIndices.push(i);
				outMap.set(i, rw.kept);
				outSlots.set(i, rw.slot);
				total += rw.count;
			}
		}
		return total;
	}

	function findRewritableOps(body:IrBody):Array<Int> {
		var outs:Array<Int> = [];
		var i32 = body.typeId(I32);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if ((op == IrOpcode.Mod || op == IrOpcode.Div) && body.operandCount(row) == 2) {
					var out = body.output(row);
					if (out.exists() && body.valueTypeId(out) == i32) {
						var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
						if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]
							&& valMin[a] >= 0 && valMin[b] > 0) {
							outs.push(out);
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		return outs;
	}

	static function rewriteOps(body:IrBody, targetOutputs:Array<Int>):Int {
		var targetSet = new Map<Int, Bool>();
		for (out in targetOutputs)
			targetSet.set(out, true);
		var count = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				var out = body.output(row);
				var op = body.opcode(row);
				if (out.exists() && targetSet.exists(out) && (op == IrOpcode.Mod || op == IrOpcode.Div)
					&& body.operandCount(row) == 2) {
					var left = body.resolve(body.operand(row, 0)),
						right = body.resolve(body.operand(row, 1)),
						where = body.position(row),
						unsignedOp = op == IrOpcode.Mod ? IrOpcode.UnsignedMod : IrOpcode.UnsignedDiv;
					body.beginRow();
					body.pushOperand(left);
					body.pushOperand(right);
					var unsignedRow = body.endRow(unsignedOp, out, 0, where);
					body.removeRow(block, row);
					body.linkBefore(block, next, unsignedRow);
					count++;
				}
				row = next;
			}
		}
		return count;
	}
}
