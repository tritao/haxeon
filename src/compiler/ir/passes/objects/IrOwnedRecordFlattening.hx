package compiler.ir.passes.objects;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.objects.IrOwnedRecordSummary.IrOwnedRecordUses;
import compiler.ir.passes.scalars.IrStoreNormalization;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrStageQueries;
import compiler.ir.reuse.IrStepKey;
import compiler.ir.reuse.IrWalkMemo;

/**
 * Whole-program owned-record field flattening for closed non-escaping record fields, implemented as a
 * two-phase `IrFunctionStages.programStage` (`IrFunctionPass`).
 *
 * When a plain class `C` (with no subclasses) declares a field `f: R` (or a monomorphic `SharedRef`/`Dyn`
 * field `f` storing only `ToDyn(Obj(R))`) where `R` is a concrete closed data record (no base, no subclasses,
 * no interfaces, no methods, no optional/wrapper/native metadata):
 * 1. `f` is never null and is written exactly once during `NewObject(C)` construction with a fresh
 *    single-block `NewObject(R)` (or `ToDyn(fresh NewObject(R))`) that does not escape;
 * 2. every read `FieldGet(c, f)` is consumed strictly inside the same basic block by `FieldGet(r, sub)`
 *    or `FieldSet(r, sub, v)` (plus optional `$checked-dynamic-cast:check-nullable` + `SafeCast` for
 *    `SharedRef`/`Dyn` fields, unused `$receiver:check`, or `Equal(r, ConstNull)`), and for nullable
 *    non-fresh receivers no side-effecting/throwing instruction occurs before the first rewritten access;
 * 3. neither `C` nor `R` has `nativeLayout != null` or appears in `program.natives`/`program.cNatives`,
 *    and neither escapes through reflection, `ToVirtual`, `TypeValue`, `TypeDescriptor`, `SafeCast` to
 *    `Structure`/`Virtual`, or `ToDyn(owner, Dyn)` when reflection or `StructureGet`/`StructureSet` is used.
 *
 * When all conditions hold, `f` on `C` is replaced by flat fields `f$sub` directly on `C`, eliminating the
 * separate heap allocation of `R` and the pointer indirection on every `c.f.sub` access across all backends.
 */
class IrOwnedRecordFlattening extends IrFunctionPass {
	public static inline final STAGE = "owned-record-flattening";

	/** Whole-program owned-record flattening choice, cached across builds while tables and summaries hold. */
	@:processWide("a step's declaration, only ever read")
	public static final CHOICE =
		new IrStepKey<IrOwnedRecordSummary, OwnedRecordPlan>("owned-record-flattening-choice",
		IrOwnedRecordSummary.same);

	static inline final MAX_FIELDS = 8;

	/** Fact kind: 1 when any owned-record field is flattened, 0 otherwise. */
	static inline final ANY_ACTIVE = 0;

	final program:IrProgram;
	final builder:IrBodyBuilder;
	final stageMemos:Null<IrStageMemos>;
	final onObjectsChanged:Null<(IrProgram) -> Void>;

	var activeByOwner:Map<String, Map<Int, OwnedFieldCandidate>> = OwnedRecordPlan.EMPTY.activeByOwner;
	var activeByOwnerField:Map<String, Bool> = OwnedRecordPlan.EMPTY.activeByOwnerField;
	var activeByOwnerFieldName:Map<String, Map<String, OwnedFieldCandidate>> =
		OwnedRecordPlan.EMPTY.activeByOwnerFieldName;
	var activeCount = 0;
	var activeSignature = "";
	var activePlan:OwnedRecordPlan = OwnedRecordPlan.EMPTY;
	var projected:Null<IrProgram> = null;
	var coldSummaries:Null<Map<Int, IrOwnedRecordSummary>> = null;
	var stageRun:Null<IrStageRun> = null;

	public function new(program:IrProgram, scratch:IrPassScratch, stageMemos:Null<IrStageMemos>,
			?onObjectsChanged:(IrProgram) -> Void) {
		this.program = program;
		this.builder = scratch.bodyBuilder;
		this.stageMemos = stageMemos;
		this.onObjectsChanged = onObjectsChanged;
	}

	/** Standalone entry point for tests / non-pipeline callers (without session memos). */
	public static function run(program:IrProgram, scratch:IrPassScratch):IrProgram {
		var pass = new IrOwnedRecordFlattening(program, scratch, null);
		program.functions = IrFunctionStages.apply(STAGE, pass, program.functions);
		return pass.result();
	}

	/** The program with flattened `IrObject` layouts once `finish` runs; `program` itself when none qualify. */
	public function result():IrProgram {
		var made = projected;
		if (made == null)
			throw new InternalError("The owned record flattening pass has not finished");
		return made;
	}

	/** `transform` rewrites field accesses alone, so a function without one is handed on as it is. */
	override public function rewrites():Null<Array<IrOpcode>>
		return [IrOpcode.FieldGet, IrOpcode.FieldSet];

	override public function hasSummary():Bool
		return true;

	override public function skipsEmptySummary():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return IrOwnedRecordSummary.hasCandidateFieldAccess(fn) ? 1 : 0;

	override public function parallelSummarize():Bool
		return true;

	override public function parallelMemoizedSummarize():Bool
		return true;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function keepsPlaces():Bool
		return true;

	override public function factsUnchanged(stage:IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool
		return stage.sameLayoutPrint(activeSignature);

	override public function fact(kind:Int, key:String):Int
		return activeCount > 0 ? 1 : 0;

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("Owned record flattening asks for no helper");

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:IrStageRun):Void {
		stageRun = run;
		prepare(functions, summaries, names);
		stageRun = null;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:IrFunctionIndex):Void {
		var known = stageMemos, usesLayouts = IrObjectReflection.usedByProgram(program);
		var plan:OwnedRecordPlan;
		if (known == null) {
			plan = computePlan(functions, usesLayouts, null);
		} else {
			var memo = CHOICE.of(known),
				store = IrOwnedRecordSummary.SUMMARIES.of(known),
				uses = new IrOwnedRecordUses(),
				given = [usesLayouts ? "1" : "0"],
				kept = memo.kept(known.database, program, functions, given, [],
					fn -> store.made(fn, fn -> IrOwnedRecordSummary.summarizeFunction(fn, uses)), stageRun);
			if (kept != null) {
				plan = kept;
				if (known.checks) {
					var fresh = computePlan(functions, usesLayouts, null);
					if (fresh.activeSignature != kept.activeSignature)
						throw new InternalError('--check-reuse: owned-record-flattening reused a choice that differs from computing now');
				}
			} else {
				memo.begin(known.database);
				plan = computePlan(functions, usesLayouts, memo);
				memo.end(known.database, plan);
			}
		}
		activePlan = plan;
		activeByOwner = plan.activeByOwner;
		activeByOwnerField = plan.activeByOwnerField;
		activeByOwnerFieldName = plan.activeByOwnerFieldName;
		activeCount = plan.activeCount;
		activeSignature = plan.activeSignature;
	}

	function computePlan(functions:Array<IrFunction>, usesLayouts:Bool,
			memo:Null<IrWalkMemo<IrOwnedRecordSummary, OwnedRecordPlan>>):OwnedRecordPlan {
		var objects = program.objects;
		if (objects.length == 0 || functions.length == 0)
			return OwnedRecordPlan.EMPTY;

		var objectsByName = new Map<String, IrObject>();
		var hasSubclass = new Map<String, Bool>();
		for (object in objects) {
			objectsByName.set(object.name, object);
			if (object.base != null)
				hasSubclass.set(object.base, true);
		}
		var nativeTypes = collectNativeReferencedTypes(program);

		// Step 1: discover structural candidates (exact `Obj(R)` and potential `SharedRef`/`Dyn` fields).
		var candidates:Array<OwnedFieldCandidate> = [];
		var byOwner = new Map<String, Map<Int, OwnedFieldCandidate>>();
		var byOwnerField = new Map<String, OwnedFieldCandidate>();
		var byRecord = new Map<String, Array<OwnedFieldCandidate>>();
		var sharedPending:Array<{
			owner:IrObject,
			fieldName:String,
			fieldSym:SymbolId,
			existingNames:Map<String, Bool>,
			key:String
		}> = [];
		var sharedPendingByKey = new Map<String, {
			recordName:Null<String>,
			valid:Bool
		}>();

		for (object in objects) {
			if (!isEligibleOwner(object, hasSubclass, nativeTypes))
				continue;
			var existingNames = collectFieldNames(object, objectsByName);
			var ownerFields:Null<Map<Int, OwnedFieldCandidate>> = null;
			var usedFlatNames = new Map<String, Bool>();
			for (field in object.fields) {
				if (field.type == IrType.SharedRef || field.type == IrType.Dyn) {
					var fieldSym = SymbolTable.intern(field.name);
					var key = object.name + "." + field.name;
					sharedPending.push({
						owner: object,
						fieldName: field.name,
						fieldSym: fieldSym,
						existingNames: existingNames,
						key: key
					});
					sharedPendingByKey.set(key, {recordName: null, valid: true});
					continue;
				}
				var recordName = IrOwnedRecordSummary.exactObjName(field.type);
				if (recordName == null || recordName == object.name)
					continue;
				var record = objectsByName.get(recordName);
				if (record == null || !isEligibleRecord(record, hasSubclass, nativeTypes, objectsByName))
					continue;
				var flat = buildFlatLayout(field.name, record, existingNames, usedFlatNames);
				if (flat == null)
					continue;
				var fieldSym = SymbolTable.intern(field.name);
				var cand = new OwnedFieldCandidate(object.name, field.name, fieldSym, record, flat.names, flat.syms,
					flat.subIndexBySym, false);
				candidates.push(cand);
				if (ownerFields == null) {
					ownerFields = new Map<Int, OwnedFieldCandidate>();
					byOwner.set(object.name, ownerFields);
				}
				ownerFields.set(fieldSym.toInt(), cand);
				byOwnerField.set(object.name + "." + field.name, cand);
				var recList = byRecord.get(recordName);
				if (recList == null) {
					recList = [];
					byRecord.set(recordName, recList);
				}
				recList.push(cand);
			}
		}

		if (candidates.length == 0 && sharedPending.length == 0)
			return OwnedRecordPlan.EMPTY;

		// Step 2: obtain memoized per-function summaries (decoding only uncached functions).
		var fnSummaries = collectSummaries(functions, memo);
		var programUsesStructureOps = false;
		for (summary in fnSummaries) {
			if (summary.hasStructureOps) {
				programUsesStructureOps = true;
				break;
			}
		}

		// Step 3: infer concrete closed record types for `SharedRef`/`Dyn` fields from summaries.
		if (sharedPending.length > 0) {
			for (summary in fnSummaries) {
				var recs = summary.sharedFieldRecords;
				var i = 0;
				while (i < recs.length) {
					var entry = sharedPendingByKey.get(recs[i]);
					if (entry != null && entry.valid) {
						var innerName = recs[i + 1];
						if (innerName == "") {
							entry.valid = false;
						} else if (entry.recordName == null) {
							entry.recordName = innerName;
						} else if (entry.recordName != innerName) {
							entry.valid = false;
						}
					}
					i += 2;
				}
				var casts = summary.sharedFieldCasts;
				var j = 0;
				while (j < casts.length) {
					var entry = sharedPendingByKey.get(casts[j]);
					if (entry != null && entry.valid) {
						var castName = casts[j + 1];
						if (castName == "") {
							entry.valid = false;
						} else if (entry.recordName == null) {
							entry.recordName = castName;
						} else if (entry.recordName != castName) {
							entry.valid = false;
						}
					}
					j += 2;
				}
			}
			for (p in sharedPending) {
				var entry = sharedPendingByKey.get(p.key);
				if (entry == null || !entry.valid || entry.recordName == null)
					continue;
				var recordName:String = entry.recordName;
				var record = objectsByName.get(recordName);
				if (record == null || !isEligibleRecord(record, hasSubclass, nativeTypes, objectsByName))
					continue;
				var existingNames = p.existingNames;
				var usedFlatNames = new Map<String, Bool>();
				var existingOwnerMap = byOwner.get(p.owner.name);
				if (existingOwnerMap != null)
					for (existing in existingOwnerMap)
						for (fn in existing.flatNames)
							usedFlatNames.set(fn, true);
				var flat = buildFlatLayout(p.fieldName, record, existingNames, usedFlatNames);
				if (flat == null)
					continue;
				var cand = new OwnedFieldCandidate(p.owner.name, p.fieldName, p.fieldSym, record, flat.names,
					flat.syms, flat.subIndexBySym, true);
				candidates.push(cand);
				var ownerFields = byOwner.get(p.owner.name);
				if (ownerFields == null) {
					ownerFields = new Map<Int, OwnedFieldCandidate>();
					byOwner.set(p.owner.name, ownerFields);
				}
				ownerFields.set(p.fieldSym.toInt(), cand);
				byOwnerField.set(p.key, cand);
				var recList = byRecord.get(recordName);
				if (recList == null) {
					recList = [];
					byRecord.set(recordName, recList);
				}
				recList.push(cand);
			}
		}

		if (candidates.length == 0)
			return OwnedRecordPlan.EMPTY;

		// Step 4: global soundness resolution in O(summaries touching candidates).
		var blockStructOwnerDyn = usesLayouts || programUsesStructureOps;
		for (summary in fnSummaries) {
			if (summary == IrOwnedRecordSummary.EMPTY)
				continue;
			for (name in summary.invalidOwners)
				invalidateOwner(byOwner, name);
			if (usesLayouts)
				for (name in summary.invalidOwnersOnLayout)
					invalidateOwner(byOwner, name);
			if (blockStructOwnerDyn)
				for (name in summary.invalidOwnersOnStruct)
					invalidateOwner(byOwner, name);
			for (name in summary.invalidRecords) {
				var list = byRecord.get(name);
				if (list != null)
					for (cand in list)
						if (!cand.isSharedRef)
							cand.valid = false;
			}
			for (name in summary.invalidSharedRecords) {
				var list = byRecord.get(name);
				if (list != null)
					for (cand in list)
						cand.valid = false;
			}
			if (usesLayouts)
				for (name in summary.invalidRecordsOnLayout)
					invalidateRecord(byRecord, name);
			for (key in summary.invalidFields) {
				var cand = byOwnerField.get(key);
				if (cand != null)
					cand.valid = false;
			}
			if (summary.newOwners.length > 0) {
				// Any `NewObject(C)` must validly initialize every candidate field of `C` with matching record/mode.
				for (ownerName in summary.newOwners) {
					var ownerMap = byOwner.get(ownerName);
					if (ownerMap == null)
						continue;
					for (cand in ownerMap)
						cand.seenInThisNew = false;
				}
				for (i in 0...summary.validInitOwners.length) {
					var ownerName = summary.validInitOwners[i];
					var ownerMap = byOwner.get(ownerName);
					if (ownerMap == null)
						continue;
					var fieldSym = SymbolTable.known(summary.validInitFields[i]);
					var cand = fieldSym.isNone() ? null : ownerMap.get(fieldSym.toInt());
					if (cand == null || !cand.valid)
						continue;
					if (summary.validInitRecords[i] == cand.record.name
						&& summary.validInitShared[i] == cand.isSharedRef) {
						cand.seenInThisNew = true;
						cand.sawInit = true;
					} else {
						cand.valid = false;
					}
				}
				for (ownerName in summary.newOwners) {
					var ownerMap = byOwner.get(ownerName);
					if (ownerMap == null)
						continue;
					for (cand in ownerMap)
						if (!cand.seenInThisNew)
							cand.valid = false;
				}
			}
		}

		// Disallow flattening a field whose record is itself an owner with active candidates (single-pass).
		for (cand in candidates) {
			if (cand.valid && cand.sawInit && byOwner.exists(cand.record.name)) {
				var inner = byOwner.get(cand.record.name);
				if (inner != null)
					for (innerCand in inner)
						if (innerCand.valid && innerCand.sawInit) {
							cand.valid = false;
							break;
						}
			}
		}

		var nextActiveByOwner = new Map<String, Map<Int, OwnedFieldCandidate>>();
		var nextActiveByOwnerField = new Map<String, Bool>();
		var nextActiveByOwnerFieldName = new Map<String, Map<String, OwnedFieldCandidate>>();
		var nextActiveCount = 0;
		var sigParts:Array<String> = [];
		for (cand in candidates) {
			if (!cand.valid || !cand.sawInit)
				continue;
			nextActiveCount++;
			var key = cand.owner + "." + cand.fieldName;
			nextActiveByOwnerField.set(key, true);
			var symMap = nextActiveByOwner.get(cand.owner);
			if (symMap == null) {
				symMap = new Map<Int, OwnedFieldCandidate>();
				nextActiveByOwner.set(cand.owner, symMap);
			}
			symMap.set(cand.fieldSym.toInt(), cand);
			var nameMap = nextActiveByOwnerFieldName.get(cand.owner);
			if (nameMap == null) {
				nameMap = new Map<String, OwnedFieldCandidate>();
				nextActiveByOwnerFieldName.set(cand.owner, nameMap);
			}
			nameMap.set(cand.fieldName, cand);
			sigParts.push(key + "->" + cand.record.name + (cand.isSharedRef ? ":s" : ""));
		}

		if (nextActiveCount == 0)
			return OwnedRecordPlan.EMPTY;

		std.Comparison.sort(sigParts);
		return new OwnedRecordPlan(nextActiveByOwner, nextActiveByOwnerField, nextActiveByOwnerFieldName,
			nextActiveCount, sigParts.join(";"));
	}

	function collectSummaries(functions:Array<IrFunction>,
			memo:Null<IrWalkMemo<IrOwnedRecordSummary, OwnedRecordPlan>>):Array<IrOwnedRecordSummary> {
		var memos = stageMemos;
		var result:Array<IrOwnedRecordSummary> = [];
		result.resize(functions.length, IrOwnedRecordSummary.EMPTY);
		if (memos != null) {
			var store = IrOwnedRecordSummary.SUMMARIES.of(memos);
			var missing:Array<IrFunction> = [];
			if (memo != null) {
				for (fn in memo.unsummarized(functions))
					if (!store.has(fn))
						missing.push(fn);
			} else {
				for (fn in functions)
					if (!store.has(fn))
						missing.push(fn);
			}
			if (missing.length > 0)
				store.readAhead(missing, memos, () -> {
					var own = new IrOwnedRecordUses();
					fn -> IrOwnedRecordSummary.summarizeFunction(fn, own);
				});
			if (memo != null) {
				for (i in 0...functions.length)
					result[i] = memo.summary(functions[i]);
			} else {
				var uses = new IrOwnedRecordUses();
				for (i in 0...functions.length) {
					var fn = functions[i];
					result[i] = store.made(fn, fn -> IrOwnedRecordSummary.summarizeFunction(fn, uses));
				}
			}
			return result;
		}
		var map = new Map<Int, IrOwnedRecordSummary>();
		coldSummaries = map;
		var uses = new IrOwnedRecordUses();
		for (i in 0...functions.length) {
			var fn = functions[i];
			var s = IrOwnedRecordSummary.summarizeFunction(fn, uses);
			result[i] = s;
			map.set(fn.version, s);
		}
		return result;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		reader.read(ANY_ACTIVE, "");
		if (activeCount == 0)
			return fn;
		var memos = stageMemos;
		var fnSummary = memos != null ? IrOwnedRecordSummary.SUMMARIES.of(memos).of(fn)
			: coldSummaries != null ? coldSummaries.get(fn.version) : null;
		if (fnSummary != null) {
			var touchesActive = false;
			for (key in fnSummary.touchedFields)
				if (activeByOwnerField.exists(key)) {
					touchesActive = true;
					break;
				}
			if (!touchesActive)
				return fn;
		}
		return rewriteFunction(fn, activeByOwner, builder);
	}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		if (activeCount == 0) {
			projected = program;
			return functions;
		}
		var objects = program.objects;
		var nextObjects = activePlan.flattenedObjectsFor(objects);
		if (nextObjects == null) {
			var built = objects.copy();
			var changedObjects = false;
			for (i in 0...built.length) {
				var object = built[i];
				var nameMap = activeByOwnerFieldName.get(object.name);
				if (nameMap == null)
					continue;
				changedObjects = true;
				var nextFields:Array<IrObjectField> = [];
				for (field in object.fields) {
					var cand = nameMap.get(field.name);
					if (cand == null) {
						nextFields.push(field);
					} else {
						for (subIndex in 0...cand.record.fields.length) {
							var sub = cand.record.fields[subIndex];
							nextFields.push({
								name: cand.flatNames[subIndex],
								type: sub.type,
								nativeLayout: null
							});
						}
					}
				}
				built[i] = IrObjectTools.withFields(object, nextFields);
			}
			if (!changedObjects) {
				projected = program;
				return functions;
			}
			nextObjects = built;
			activePlan.cacheFlattenedObjects(objects, nextObjects);
		}
		var result = new IrProgram(program.entryPoint);
		result.natives = program.natives;
		result.cNatives = program.cNatives;
		result.functions = functions;
		result.objects = nextObjects;
		result.interfaces = program.interfaces;
		result.enums = program.enums;
		result.staticFields = program.staticFields;
		result.keepFacts(program);
		result.index = null;
		if (onObjectsChanged != null)
			onObjectsChanged(result);
		projected = result;
		return functions;
	}

	// ---- Structural candidate helpers ----

	static function collectNativeReferencedTypes(program:IrProgram):Map<String, Bool> {
		var types = new Map<String, Bool>();
		for (native in program.natives) {
			for (arg in native.arguments)
				markReferencedObjects(arg, types);
			markReferencedObjects(native.result, types);
		}
		for (native in program.cNatives) {
			for (arg in native.arguments)
				markReferencedObjects(arg, types);
			markReferencedObjects(native.result, types);
		}
		return types;
	}

	static function markReferencedObjects(type:IrType, types:Map<String, Bool>):Void {
		switch type {
			case Obj(sym):
				types.set(sym.name(), true);
			case Nullable(inner), Array(inner), Iterator(inner):
				markReferencedObjects(inner, types);
			case Function(args, result):
				for (arg in args)
					markReferencedObjects(arg, types);
				markReferencedObjects(result, types);
			default:
		}
	}

	static function hasAnyNativeFieldLayout(object:IrObject):Bool {
		if (object.nativeLayout != null)
			return true;
		for (field in object.fields)
			if (field.nativeLayout != null)
				return true;
		return false;
	}

	static function isEligibleOwner(object:IrObject, hasSubclass:Map<String, Bool>,
			nativeTypes:Map<String, Bool>):Bool
		return !object.isValue
			&& !hasSubclass.exists(object.name)
			&& !nativeTypes.exists(object.name)
			&& !hasAnyNativeFieldLayout(object)
			&& object.boxedValue == null
			&& object.inlineEnum == null
			&& object.optionalComponents == null
			&& object.nullableResult == null;

	static function isEligibleRecord(object:IrObject, hasSubclass:Map<String, Bool>,
			nativeTypes:Map<String, Bool>, objectsByName:Map<String, IrObject>):Bool
		return !object.isValue
			&& !hasInlineValueField(object, objectsByName)
			&& object.base == null
			&& object.interfaces.length == 0
			&& !hasSubclass.exists(object.name)
			&& !nativeTypes.exists(object.name)
			&& !hasAnyNativeFieldLayout(object)
			&& object.methods.length == 0
			&& object.boxedValue == null
			&& object.inlineEnum == null
			&& object.optionalComponents == null
			&& object.nullableResult == null
			&& object.optionalFields == null
			&& object.fields.length > 0
			&& object.fields.length <= MAX_FIELDS;

	/**
	 * A read of a value-class field is the address of its storage inside the object, which a constructor writes through with no
	 * `FieldSet` of the field: taking it for a field not stored yet would give it a null.
	 */
	static function hasInlineValueField(object:IrObject, objectsByName:Map<String, IrObject>):Bool {
		for (field in object.fields)
			switch IrTypeTools.valueType(field.type) {
				case Obj(sym):
					var nested = objectsByName.get(sym.name());
					if (nested != null && nested.isValue)
						return true;
				default:
			}
		return false;
	}

	static function buildFlatLayout(fieldName:String, record:IrObject, existingNames:Map<String, Bool>,
			usedFlatNames:Map<String, Bool>):Null<{
				names:Array<String>,
				syms:Array<SymbolId>,
				subIndexBySym:Map<Int, Int>
			}> {
		var flatNames:Array<String> = [];
		var flatSyms:Array<SymbolId> = [];
		var subIndexBySym = new Map<Int, Int>();
		for (subIndex in 0...record.fields.length) {
			var sub = record.fields[subIndex];
			if (sub.type == IrType.Void)
				return null;
			var flatName = fieldName + "$" + sub.name;
			if (existingNames.exists(flatName) || usedFlatNames.exists(flatName))
				return null;
			flatNames.push(flatName);
			flatSyms.push(SymbolTable.intern(flatName));
			IrSymbol.of(flatName);
			subIndexBySym.set(SymbolTable.intern(sub.name).toInt(), subIndex);
		}
		for (flatName in flatNames)
			usedFlatNames.set(flatName, true);
		return {names: flatNames, syms: flatSyms, subIndexBySym: subIndexBySym};
	}

	static function collectFieldNames(object:IrObject, objectsByName:Map<String, IrObject>):Map<String, Bool> {
		var names = new Map<String, Bool>();
		var current:Null<IrObject> = object;
		while (current != null) {
			for (field in current.fields)
				names.set(field.name, true);
			current = current.base != null ? objectsByName.get(current.base) : null;
		}
		return names;
	}

	static function invalidateOwner(byOwner:Map<String, Map<Int, OwnedFieldCandidate>>, name:String):Void {
		var map = byOwner.get(name);
		if (map != null)
			for (cand in map)
				cand.valid = false;
	}

	static function invalidateRecord(byRecord:Map<String, Array<OwnedFieldCandidate>>, name:String):Void {
		var list = byRecord.get(name);
		if (list != null)
			for (cand in list)
				cand.valid = false;
	}

	// ---- Per-function rewrite ----

	static function rewriteFunction(fn:IrFunction, activeByOwner:Map<String, Map<Int, OwnedFieldCandidate>>,
			builder:IrBodyBuilder):IrFunction {
		var source = fn.encodedBody();
		var found = false;
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				var op = source.opcode(row);
				if (op == IrOpcode.FieldGet || op == IrOpcode.FieldSet) {
					var ownerName = IrOwnedRecordSummary.objOrNullableName(source.valueType(source.operand(row, 0)));
					var ownerMap = ownerName != null ? activeByOwner.get(ownerName) : null;
					if (ownerMap != null && ownerMap.exists(source.aux(row))) {
						found = true;
						break;
					}
				}
				row = source.nextRow(row);
			}
			if (found)
				break;
		}
		if (!found)
			return fn;

		var edit = IrBodyEdit.open(source, builder),
			body = edit.acquire(builder);
		var removed = new Map<Int, Bool>();
		var aliased = false;

		for (block in 0...body.blockCount()) {
			var initStores:Array<{row:Int, c:IrValueId, r:IrValueId, cand:OwnedFieldCandidate}> = [];
			var fieldGets:Array<{row:Int, c:IrValueId, r:IrValueId, cand:OwnedFieldCandidate}> = [];
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.FieldSet) {
					var c = body.operand(row, 0);
					var ownerName = IrOwnedRecordSummary.objOrNullableName(body.valueType(c));
					var ownerMap = ownerName != null ? activeByOwner.get(ownerName) : null;
					if (ownerMap != null) {
						var cand = ownerMap.get(body.aux(row));
						if (cand != null)
							initStores.push({
								row: row,
								c: c,
								r: body.operand(row, 1),
								cand: cand
							});
					}
				} else if (op == IrOpcode.FieldGet) {
					var c = body.operand(row, 0);
					var ownerName = IrOwnedRecordSummary.objOrNullableName(body.valueType(c));
					var ownerMap = ownerName != null ? activeByOwner.get(ownerName) : null;
					if (ownerMap != null) {
						var cand = ownerMap.get(body.aux(row));
						if (cand != null)
							fieldGets.push({
								row: row,
								c: c,
								r: body.output(row),
								cand: cand
							});
					}
				}
				row = body.nextRow(row);
			}

			// 1. Rewrite init stores `FieldSet(c, f, r)`.
			for (init in initStores) {
				var cand = init.cand;
				var boxRow = -1;
				var recVal = init.r;
				if (cand.isSharedRef) {
					boxRow = body.definingRow(init.r);
					if (boxRow >= 0 && body.opcode(boxRow) == IrOpcode.ToDyn && body.operandCount(boxRow) == 1)
						recVal = body.operand(boxRow, 0);
				}
				var rRaw:Int = recVal;
				var rDef = body.definingRow(recVal);
				var subCount = cand.record.fields.length;
				var latest = [for (_ in 0...subCount) -1];
				var seenStore = false;

				var cur = rDef >= 0 ? body.nextRow(rDef) : body.firstRow(block);
				while (cur >= 0) {
					if (cur == boxRow) {
						removed.set(boxRow, true);
						cur = body.nextRow(cur);
						continue;
					}
					if (cur == init.row) {
						var pos = body.position(init.row);
						for (subIdx in 0...subCount) {
							var valId = latest[subIdx];
							if (valId < 0) {
								valId = emitZero(body, block, init.row, cand.record.fields[subIdx].type,
									cand.flatNames[subIdx], pos);
								latest[subIdx] = valId;
							}
							body.beginRow();
							body.pushOperand(init.c);
							body.pushOperand(IrValueId.of(valId));
							var setRow = body.endRow(IrOpcode.FieldSet, IrValueId.of(-1), cand.flatSyms[subIdx].toInt(),
								pos);
							body.linkBefore(block, init.row, setRow);
						}
						removed.set(init.row, true);
						if (rDef >= 0)
							removed.set(rDef, true);
						seenStore = true;
						cur = body.nextRow(cur);
						continue;
					}

					var op = body.opcode(cur);
					if (!seenStore) {
						if (op == IrOpcode.FieldSet && (body.operand(cur, 0):Int) == rRaw) {
							var subIdx = cand.subIndexBySym.get(body.aux(cur));
							if (subIdx != null) {
								latest[subIdx] = body.operand(cur, 1);
								removed.set(cur, true);
							}
						} else if (op == IrOpcode.FieldGet && (body.operand(cur, 0):Int) == rRaw) {
							var subIdx = cand.subIndexBySym.get(body.aux(cur));
							if (subIdx != null) {
								var valId = latest[subIdx];
								if (valId < 0) {
									valId = emitZero(body, block, cur, cand.record.fields[subIdx].type,
										cand.flatNames[subIdx], body.position(cur));
									latest[subIdx] = valId;
								}
								body.alias(body.output(cur), IrValueId.of(valId));
								aliased = true;
								removed.set(cur, true);
							}
						} else if (IrOwnedRecordSummary.isReceiverCheck(body, cur)
							&& (body.operand(cur, 0):Int) == rRaw) {
							removed.set(cur, true);
						} else if (IrOwnedRecordSummary.isNullCompare(body, cur, rRaw)) {
							foldEqualFalse(body, block, cur, removed);
						}
					} else {
						if ((op == IrOpcode.FieldSet || op == IrOpcode.FieldGet)
							&& (body.operand(cur, 0):Int) == rRaw) {
							var subIdx = cand.subIndexBySym.get(body.aux(cur));
							if (subIdx != null) {
								body.setOperand(cur, 0, init.c);
								body.setAux(cur, cand.flatSyms[subIdx].toInt());
							}
						} else if (IrOwnedRecordSummary.isReceiverCheck(body, cur)
							&& (body.operand(cur, 0):Int) == rRaw) {
							removed.set(cur, true);
						} else if (IrOwnedRecordSummary.isNullCompare(body, cur, rRaw)) {
							foldEqualFalse(body, block, cur, removed);
						}
					}
					cur = body.nextRow(cur);
				}
			}

			// 2. Rewrite `FieldGet(c, f)` reads.
			for (get in fieldGets) {
				var cand = get.cand;
				var rRaw:Int = get.r;
				var checkRaws:Array<Int> = [];
				var castRaws:Array<Int> = [];
				var cur = body.nextRow(get.row);
				while (cur >= 0) {
					var op = body.opcode(cur);
					if (cand.isSharedRef && IrOwnedRecordSummary.isCheckNullableCall(body, cur)
						&& (body.operand(cur, 0):Int) == rRaw) {
						var chkOut = body.output(cur);
						if (chkOut.exists())
							checkRaws.push(chkOut);
						removed.set(cur, true);
					} else if (cand.isSharedRef && op == IrOpcode.SafeCast && body.operandCount(cur) == 1) {
						var op0:Int = body.operand(cur, 0);
						if (op0 == rRaw || checkRaws.contains(op0)) {
							var castOut = body.output(cur);
							if (castOut.exists())
								castRaws.push(castOut);
							removed.set(cur, true);
						}
					} else if ((op == IrOpcode.FieldGet || op == IrOpcode.FieldSet) && body.operandCount(cur) > 0) {
						var op0:Int = body.operand(cur, 0);
						var matches = (!cand.isSharedRef && op0 == rRaw)
							|| (cand.isSharedRef && castRaws.contains(op0));
						if (matches) {
							var subIdx = cand.subIndexBySym.get(body.aux(cur));
							if (subIdx != null) {
								body.setOperand(cur, 0, get.c);
								body.setAux(cur, cand.flatSyms[subIdx].toInt());
							}
						}
					} else if (IrOwnedRecordSummary.isReceiverCheck(body, cur)) {
						var op0:Int = body.operand(cur, 0);
						if (op0 == rRaw || (cand.isSharedRef && (checkRaws.contains(op0) || castRaws.contains(op0))))
							removed.set(cur, true);
					} else if (IrOwnedRecordSummary.isNullCompare(body, cur, rRaw)) {
						foldEqualFalse(body, block, cur, removed);
					} else if (cand.isSharedRef) {
						var folded = false;
						for (cr in checkRawSetOf(checkRaws))
							if (IrOwnedRecordSummary.isNullCompare(body, cur, cr)) {
								foldEqualFalse(body, block, cur, removed);
								folded = true;
								break;
							}
						if (!folded)
							for (cr in castRaws)
								if (IrOwnedRecordSummary.isNullCompare(body, cur, cr)) {
									foldEqualFalse(body, block, cur, removed);
									break;
								}
					}
					cur = body.nextRow(cur);
				}
				removed.set(get.row, true);
			}

			// 3. Remove marked rows from this block.
			var toRemove:Array<Int> = [];
			var r = body.firstRow(block);
			while (r >= 0) {
				if (removed.exists(r))
					toRemove.push(r);
				r = body.nextRow(r);
			}
			for (r in toRemove)
				body.removeRow(block, r);
		}

		if (aliased)
			body.sweepAliases();
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	static inline function checkRawSetOf(list:Array<Int>):Array<Int>
		return list;

	static function emitZero(body:IrBody, block:Int, beforeRow:Int, type:IrType, name:String,
			pos:IrPosition):Int {
		var held = IrTypeTools.valueType(type);
		var value = body.newValue(name, body.typeId(held));
		var zeroRow = IrStoreNormalization.zeroRow(body, value, held, pos);
		body.linkBefore(block, beforeRow, zeroRow);
		return value;
	}

	static function foldEqualFalse(body:IrBody, block:Int, row:Int, removed:Map<Int, Bool>):Void {
		body.beginRow();
		var newRow = body.endRow(IrOpcode.ConstBool, body.output(row), 0, body.position(row));
		body.linkBefore(block, row, newRow);
		removed.set(row, true);
	}
}

private class OwnedRecordPlan {
	@:processWide("immutable empty flattening plan singleton, only ever read")
	public static final EMPTY = new OwnedRecordPlan(new Map(), new Map(), new Map(), 0, "");

	public final activeByOwner:Map<String, Map<Int, OwnedFieldCandidate>>;
	public final activeByOwnerField:Map<String, Bool>;
	public final activeByOwnerFieldName:Map<String, Map<String, OwnedFieldCandidate>>;
	public final activeCount:Int;
	public final activeSignature:String;

	var cachedSourceObjects:Null<Array<IrObject>> = null;
	var cachedFlattenedObjects:Null<Array<IrObject>> = null;

	public function new(activeByOwner:Map<String, Map<Int, OwnedFieldCandidate>>,
			activeByOwnerField:Map<String, Bool>,
			activeByOwnerFieldName:Map<String, Map<String, OwnedFieldCandidate>>, activeCount:Int,
			activeSignature:String) {
		this.activeByOwner = activeByOwner;
		this.activeByOwnerField = activeByOwnerField;
		this.activeByOwnerFieldName = activeByOwnerFieldName;
		this.activeCount = activeCount;
		this.activeSignature = activeSignature;
	}

	public function flattenedObjectsFor(objects:Array<IrObject>):Null<Array<IrObject>> {
		var source = cachedSourceObjects, flat = cachedFlattenedObjects;
		if (source == null || flat == null)
			return null;
		if (source == objects)
			return flat;
		if (source.length != objects.length)
			return null;
		for (i in 0...source.length)
			if (source[i] != objects[i])
				return null;
		return flat;
	}

	public function cacheFlattenedObjects(source:Array<IrObject>, flattened:Array<IrObject>):Void {
		cachedSourceObjects = source;
		cachedFlattenedObjects = flattened;
	}
}

private class OwnedFieldCandidate {
	public final owner:String;
	public final fieldName:String;
	public final fieldSym:SymbolId;
	public final record:IrObject;
	public final flatNames:Array<String>;
	public final flatSyms:Array<SymbolId>;
	public final subIndexBySym:Map<Int, Int>;
	public final isSharedRef:Bool;
	public var valid = true;
	public var sawInit = false;
	public var seenInThisNew = false;

	public function new(owner:String, fieldName:String, fieldSym:SymbolId, record:IrObject, flatNames:Array<String>,
			flatSyms:Array<SymbolId>, subIndexBySym:Map<Int, Int>, isSharedRef:Bool) {
		this.owner = owner;
		this.fieldName = fieldName;
		this.fieldSym = fieldSym;
		this.record = record;
		this.flatNames = flatNames;
		this.flatSyms = flatSyms;
		this.subIndexBySym = subIndexBySym;
		this.isSharedRef = isSharedRef;
	}
}
