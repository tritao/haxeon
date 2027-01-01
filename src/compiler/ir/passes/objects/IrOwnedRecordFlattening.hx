package compiler.ir.passes.objects;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.scalars.IrStoreNormalization;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrContributionKey;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrStageQueries;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * Per-function summary of facts needed by `IrOwnedRecordFlattening`.
 *
 * Depends strictly on a single `IrFunction` (never on `program.objects` or another function), and never
 * retains an `IrBody`. Cached in the session database via `IrOwnedRecordFlattening.SUMMARIES` so warm
 * edits never decode unchanged packed bodies.
 */
class IrOwnedRecordSummary {
	@:processWide("shared immutable empty string list sentinel, never mutated")
	static final NO_STRINGS:Array<String> = [];

	@:processWide("shared immutable empty bool list sentinel, never mutated")
	static final NO_BOOLS:Array<Bool> = [];

	@:processWide("an immutable empty summary singleton, only ever read")
	public static final EMPTY = new IrOwnedRecordSummary();

	public var hasStructureOps = false;
	public var touchedFields:Array<String> = NO_STRINGS;
	public var newOwners:Array<String> = NO_STRINGS;
	public var validInitOwners:Array<String> = NO_STRINGS;
	public var validInitFields:Array<String> = NO_STRINGS;
	public var validInitRecords:Array<String> = NO_STRINGS;
	public var validInitShared:Array<Bool> = NO_BOOLS;
	public var invalidFields:Array<String> = NO_STRINGS;

	/** Flat pairs `[ownerField, inferredRecordOrEmpty, ...]` for `SharedRef`/`Dyn` `FieldSet` stores. */
	public var sharedFieldRecords:Array<String> = NO_STRINGS;

	/** Flat pairs `[ownerField, castRecord, ...]` for `SharedRef`/`Dyn` `FieldGet` `SafeCast` targets. */
	public var sharedFieldCasts:Array<String> = NO_STRINGS;

	public var invalidOwners:Array<String> = NO_STRINGS;
	public var invalidOwnersOnLayout:Array<String> = NO_STRINGS;
	public var invalidOwnersOnStruct:Array<String> = NO_STRINGS;
	public var invalidRecords:Array<String> = NO_STRINGS;
	public var invalidRecordsOnLayout:Array<String> = NO_STRINGS;
	public var invalidSharedRecords:Array<String> = NO_STRINGS;

	public function new() {}

	public function isEmpty():Bool
		return !hasStructureOps
			&& touchedFields.length == 0
			&& newOwners.length == 0
			&& validInitOwners.length == 0
			&& invalidFields.length == 0
			&& sharedFieldRecords.length == 0
			&& sharedFieldCasts.length == 0
			&& invalidOwners.length == 0
			&& invalidOwnersOnLayout.length == 0
			&& invalidOwnersOnStruct.length == 0
			&& invalidRecords.length == 0
			&& invalidRecordsOnLayout.length == 0
			&& invalidSharedRecords.length == 0;

	public static function same(left:IrOwnedRecordSummary, right:IrOwnedRecordSummary):Bool {
		if (left == right)
			return true;
		if (left.hasStructureOps != right.hasStructureOps)
			return false;
		if (!sameStrings(left.touchedFields, right.touchedFields)
			|| !sameStrings(left.newOwners, right.newOwners)
			|| !sameStrings(left.validInitOwners, right.validInitOwners)
			|| !sameStrings(left.validInitFields, right.validInitFields)
			|| !sameStrings(left.validInitRecords, right.validInitRecords)
			|| !sameBools(left.validInitShared, right.validInitShared)
			|| !sameStrings(left.invalidFields, right.invalidFields)
			|| !sameStrings(left.sharedFieldRecords, right.sharedFieldRecords)
			|| !sameStrings(left.sharedFieldCasts, right.sharedFieldCasts)
			|| !sameStrings(left.invalidOwners, right.invalidOwners)
			|| !sameStrings(left.invalidOwnersOnLayout, right.invalidOwnersOnLayout)
			|| !sameStrings(left.invalidOwnersOnStruct, right.invalidOwnersOnStruct)
			|| !sameStrings(left.invalidRecords, right.invalidRecords)
			|| !sameStrings(left.invalidRecordsOnLayout, right.invalidRecordsOnLayout)
			|| !sameStrings(left.invalidSharedRecords, right.invalidSharedRecords))
			return false;
		return true;
	}

	static function sameStrings(a:Array<String>, b:Array<String>):Bool {
		if (a.length != b.length)
			return false;
		for (i in 0...a.length)
			if (a[i] != b[i])
				return false;
		return true;
	}

	static function sameBools(a:Array<Bool>, b:Array<Bool>):Bool {
		if (a.length != b.length)
			return false;
		for (i in 0...a.length)
			if (a[i] != b[i])
				return false;
		return true;
	}

	static function writeStrings(output:QueryStoreWriter, values:Array<String>):Void {
		output.count(values.length);
		for (value in values)
			output.text(value);
	}

	static function readStrings(input:QueryStoreReader):Array<String> {
		var count = input.count();
		if (count == 0)
			return NO_STRINGS;
		var target:Array<String> = [];
		for (_ in 0...count)
			target.push(input.text());
		return target;
	}

	public static function write(summary:IrOwnedRecordSummary, table:compiler.ir.codec.IrFunctionTable,
			output:QueryStoreWriter):Void {
		output.flag(summary.hasStructureOps);
		writeStrings(output, summary.touchedFields);
		writeStrings(output, summary.newOwners);
		writeStrings(output, summary.validInitOwners);
		writeStrings(output, summary.validInitFields);
		writeStrings(output, summary.validInitRecords);
		output.count(summary.validInitShared.length);
		for (b in summary.validInitShared)
			output.flag(b);
		writeStrings(output, summary.invalidFields);
		writeStrings(output, summary.sharedFieldRecords);
		writeStrings(output, summary.sharedFieldCasts);
		writeStrings(output, summary.invalidOwners);
		writeStrings(output, summary.invalidOwnersOnLayout);
		writeStrings(output, summary.invalidOwnersOnStruct);
		writeStrings(output, summary.invalidRecords);
		writeStrings(output, summary.invalidRecordsOnLayout);
		writeStrings(output, summary.invalidSharedRecords);
	}

	public static function read(table:compiler.ir.codec.IrFunctionTable,
			input:QueryStoreReader):IrOwnedRecordSummary {
		var summary = new IrOwnedRecordSummary();
		summary.hasStructureOps = input.flag();
		summary.touchedFields = readStrings(input);
		summary.newOwners = readStrings(input);
		summary.validInitOwners = readStrings(input);
		summary.validInitFields = readStrings(input);
		summary.validInitRecords = readStrings(input);
		var sharedCount = input.count();
		if (sharedCount > 0) {
			var shared:Array<Bool> = [];
			for (_ in 0...sharedCount)
				shared.push(input.flag());
			summary.validInitShared = shared;
		}
		summary.invalidFields = readStrings(input);
		summary.sharedFieldRecords = readStrings(input);
		summary.sharedFieldCasts = readStrings(input);
		summary.invalidOwners = readStrings(input);
		summary.invalidOwnersOnLayout = readStrings(input);
		summary.invalidOwnersOnStruct = readStrings(input);
		summary.invalidRecords = readStrings(input);
		summary.invalidRecordsOnLayout = readStrings(input);
		summary.invalidSharedRecords = readStrings(input);
		return summary.isEmpty() ? EMPTY : summary;
	}
}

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

	/** Per-function summary contribution cached in the session database. */
	@:processWide("a contribution's declaration, only ever read")
	public static final SUMMARIES =
		new IrContributionKey<IrOwnedRecordSummary>("ir-owned-record-summaries", IrOwnedRecordSummary.same,
		IrOwnedRecordSummary.write, IrOwnedRecordSummary.read);

	static inline final MAX_FIELDS = 8;

	/** Fact kind: 1 when any owned-record field is flattened, 0 otherwise. */
	static inline final ANY_ACTIVE = 0;

	final program:IrProgram;
	final builder:IrBodyBuilder;
	final stageMemos:Null<IrStageMemos>;
	final onObjectsChanged:Null<(IrProgram) -> Void>;

	var activeByOwner:Map<String, Map<Int, OwnedFieldCandidate>> = new Map();
	var activeByOwnerField:Map<String, Bool> = new Map();
	var activeByOwnerFieldName:Map<String, Map<String, OwnedFieldCandidate>> = new Map();
	var activeCount = 0;
	var activeSignature = "";
	var projected:Null<IrProgram> = null;
	var coldSummaries:Null<Map<Int, IrOwnedRecordSummary>> = null;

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

	override public function hasSummary():Bool
		return false;

	override public function summarize(fn:IrFunction):Int
		return 0;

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
		prepare(functions, summaries, names);
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:IrFunctionIndex):Void {
		activeByOwner = new Map();
		activeByOwnerField = new Map();
		activeByOwnerFieldName = new Map();
		activeCount = 0;
		activeSignature = "";

		var objects = program.objects;
		if (objects.length == 0 || functions.length == 0)
			return;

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
				var recordName = exactObjName(field.type);
				if (recordName == null || recordName == object.name)
					continue;
				var record = objectsByName.get(recordName);
				if (record == null || !isEligibleRecord(record, hasSubclass, nativeTypes))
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
			return;

		// Step 2: obtain memoized per-function summaries (decoding only uncached functions).
		var fnSummaries = collectSummaries(functions);
		var usesLayouts = IrObjectReflection.usedByProgram(program);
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
				if (record == null || !isEligibleRecord(record, hasSubclass, nativeTypes))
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
			return;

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
					var key = ownerName + "." + summary.validInitFields[i];
					var cand = byOwnerField.get(key);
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

		var sigParts:Array<String> = [];
		for (cand in candidates) {
			if (!cand.valid || !cand.sawInit)
				continue;
			activeCount++;
			var key = cand.owner + "." + cand.fieldName;
			activeByOwnerField.set(key, true);
			var symMap = activeByOwner.get(cand.owner);
			if (symMap == null) {
				symMap = new Map<Int, OwnedFieldCandidate>();
				activeByOwner.set(cand.owner, symMap);
			}
			symMap.set(cand.fieldSym.toInt(), cand);
			var nameMap = activeByOwnerFieldName.get(cand.owner);
			if (nameMap == null) {
				nameMap = new Map<String, OwnedFieldCandidate>();
				activeByOwnerFieldName.set(cand.owner, nameMap);
			}
			nameMap.set(cand.fieldName, cand);
			sigParts.push(key + "->" + cand.record.name + (cand.isSharedRef ? ":s" : ""));
		}

		if (activeCount == 0)
			return;

		std.Comparison.sort(sigParts);
		activeSignature = sigParts.join(";");
	}

	function collectSummaries(functions:Array<IrFunction>):Array<IrOwnedRecordSummary> {
		var memos = stageMemos;
		var result:Array<IrOwnedRecordSummary> = [];
		result.resize(functions.length, IrOwnedRecordSummary.EMPTY);
		if (memos != null) {
			var store = SUMMARIES.of(memos);
			var missing:Array<IrFunction> = [];
			for (fn in functions)
				if (!store.has(fn))
					missing.push(fn);
			if (missing.length > 0)
				store.readAhead(missing, memos, () -> {
					var own = new IrBodyBuilder();
					fn -> summarizeFunction(fn, own);
				});
			for (i in 0...functions.length) {
				var fn = functions[i];
				result[i] = store.made(fn, fn -> summarizeFunction(fn, builder));
			}
			return result;
		}
		var map = new Map<Int, IrOwnedRecordSummary>();
		coldSummaries = map;
		for (i in 0...functions.length) {
			var fn = functions[i];
			var s = summarizeFunction(fn, builder);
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
		var fnSummary = memos != null ? SUMMARIES.of(memos).of(fn)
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
		var nextObjects = objects.copy();
		var changedObjects = false;
		for (i in 0...nextObjects.length) {
			var object = nextObjects[i];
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
			nextObjects[i] = IrObjectTools.withFields(object, nextFields);
		}
		if (!changedObjects) {
			projected = program;
			return functions;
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
			nativeTypes:Map<String, Bool>):Bool
		return !object.isValue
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

	static inline function exactObjName(type:IrType):Null<String>
		return switch type {
			case Obj(sym): sym.name();
			default: null;
		};

	static inline function objOrNullableName(type:IrType):Null<String>
		return switch type {
			case Obj(sym), Nullable(Obj(sym)): sym.name();
			default: null;
		};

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

	// ---- Per-function summarization ----

	static inline function isCandidateFieldType(type:IrType):Bool
		return switch type {
			case Obj(_), Nullable(Obj(_)), SharedRef, Dyn: true;
			default: false;
		};

	static function mapKeysOrEmpty(map:Map<String, Bool>):Array<String> {
		var out:Null<Array<String>> = null;
		for (k in map.keys()) {
			if (out == null)
				out = [];
			out.push(k);
		}
		return out ?? IrOwnedRecordSummary.EMPTY.touchedFields;
	}

	static function mapPairsOrEmpty(map:Map<String, String>):Array<String> {
		var out:Null<Array<String>> = null;
		for (k => v in map) {
			if (out == null)
				out = [];
			out.push(k);
			out.push(v);
		}
		return out ?? IrOwnedRecordSummary.EMPTY.touchedFields;
	}

	static function summarizeFunction(fn:IrFunction, builder:IrBodyBuilder):IrOwnedRecordSummary {
		var hasStruct = fn.mayContain(IrOpcode.StructureGet) || fn.mayContain(IrOpcode.StructureSet);
		if (!hasStruct
			&& !fn.mayContain(IrOpcode.NewObject)
			&& !fn.mayContain(IrOpcode.FieldGet)
			&& !fn.mayContain(IrOpcode.FieldSet)
			&& !fn.mayContain(IrOpcode.TypeValue)
			&& !fn.mayContain(IrOpcode.TypeDescriptor)
			&& !fn.mayContain(IrOpcode.ToVirtual)
			&& !fn.mayContain(IrOpcode.ToDyn)
			&& !fn.mayContain(IrOpcode.SafeCast))
			return IrOwnedRecordSummary.EMPTY;
		var body = fn.encodedBody();

		var summary = new IrOwnedRecordSummary();
		summary.hasStructureOps = hasStruct;

		var touchedSet = new Map<String, Bool>();
		var newOwnerSet = new Map<String, Bool>();
		var invalidFieldSet = new Map<String, Bool>();
		var invalidOwnerSet = new Map<String, Bool>();
		var invalidOwnerLayoutSet = new Map<String, Bool>();
		var invalidOwnerStructSet = new Map<String, Bool>();
		var invalidRecordSet = new Map<String, Bool>();
		var invalidRecordLayoutSet = new Map<String, Bool>();
		var invalidSharedRecordSet = new Map<String, Bool>();
		var sharedRecMap = new Map<String, String>();
		var sharedCastMap = new Map<String, String>();

		var valueCount = body.valueLimit();
		var defRow = [for (_ in 0...valueCount) -1];
		var defBlock = [for (_ in 0...valueCount) -1];
		var useRows:Array<Null<Array<Int>>> = [for (_ in 0...valueCount) null];
		var useBlocks:Array<Null<Array<Int>>> = [for (_ in 0...valueCount) null];
		var useOpIndex:Array<Null<Array<Int>>> = [for (_ in 0...valueCount) null];

		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				var out = body.output(row);
				if (out.exists()) {
					var outRaw:Int = out;
					defRow[outRaw] = row;
					defBlock[outRaw] = block;
				}
				var opCount = body.operandCount(row);
				for (i in 0...opCount) {
					var operand = body.operand(row, i);
					if (!operand.exists())
						continue;
					var raw:Int = operand;
					var vt = body.valueType(operand);
					var name = objOrNullableName(vt);
					if (name != null || vt == IrType.SharedRef || vt == IrType.Dyn) {
						var rows = useRows[raw];
						var blocks = useBlocks[raw];
						var opIndices = useOpIndex[raw];
						if (rows == null || blocks == null || opIndices == null) {
							rows = [];
							blocks = [];
							opIndices = [];
							useRows[raw] = rows;
							useBlocks[raw] = blocks;
							useOpIndex[raw] = opIndices;
						}
						rows.push(row);
						blocks.push(block);
						opIndices.push(i);
					}
				}
				if (op == IrOpcode.TypeValue) {
					var name = objOrNullableName(body.typeOperand(row));
					if (name != null) {
						invalidOwnerLayoutSet.set(name, true);
						invalidRecordLayoutSet.set(name, true);
					}
				} else if (op == IrOpcode.TypeDescriptor) {
					var name = body.symbol(row).name;
					invalidOwnerLayoutSet.set(name, true);
					invalidRecordLayoutSet.set(name, true);
				} else if (op == IrOpcode.ToVirtual && opCount > 0) {
					var name = objOrNullableName(body.valueType(body.operand(row, 0)));
					if (name != null) {
						invalidOwnerSet.set(name, true);
						invalidRecordSet.set(name, true);
					}
				} else if (op == IrOpcode.ToDyn && opCount > 0) {
					var srcType = body.valueType(body.operand(row, 0));
					var name = objOrNullableName(srcType);
					if (name != null) {
						var isSharedBox = out.exists()
							&& (body.valueType(out) == IrType.SharedRef || body.valueType(out) == IrType.Dyn);
						invalidRecordSet.set(name, true);
						if (!isSharedBox)
							invalidSharedRecordSet.set(name, true);
						if (out.exists() && body.valueType(out) == IrType.Dyn)
							invalidOwnerStructSet.set(name, true);
					}
				} else if (op == IrOpcode.SafeCast && opCount > 0 && out.exists()) {
					var name = objOrNullableName(body.valueType(body.operand(row, 0)));
					var target = body.valueType(out);
					if (name != null) {
						invalidRecordSet.set(name, true);
						invalidSharedRecordSet.set(name, true);
						switch target {
							case Structure(_), Virtual(_): invalidOwnerSet.set(name, true);
							case Dyn: invalidOwnerLayoutSet.set(name, true);
							default:
						}
					}
				}
				row = body.nextRow(row);
			}
		}

		// Per-owner valid init intersection across all `NewObject(owner)` in this function.
		var ownerInits = new Map<String, Map<String, {record:String, isSharedRef:Bool}>>();

		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.NewObject) {
					var out = body.output(row);
					if (out.exists()) {
						var ownerName = exactObjName(body.valueType(out));
						if (ownerName != null) {
							var cRaw:Int = out;
							var thisInits = collectOwnerInits(body, block, row, cRaw, ownerName, defRow, defBlock,
								useRows, useBlocks, useOpIndex);
							if (!newOwnerSet.exists(ownerName)) {
								newOwnerSet.set(ownerName, true);
								ownerInits.set(ownerName, thisInits);
							} else {
								var existing = ownerInits.get(ownerName);
								if (existing != null) {
									var drop:Array<String> = [];
									for (fieldName => info in existing) {
										var other = thisInits.get(fieldName);
										if (other == null || other.record != info.record
											|| other.isSharedRef != info.isSharedRef)
											drop.push(fieldName);
									}
									for (fieldName in drop)
										existing.remove(fieldName);
								}
							}
						}
					}
				} else if (op == IrOpcode.FieldSet) {
					var recv = body.operand(row, 0);
					var ownerName = objOrNullableName(body.valueType(recv));
					if (ownerName != null) {
						var val = body.operand(row, 1);
						var valType = val.exists() ? body.valueType(val) : IrType.Void;
						var valDef = val.exists() ? defRow[val] : -1;
						if (isCandidateFieldType(valType)
							|| (valDef >= 0 && (body.opcode(valDef) == IrOpcode.ToDyn
							|| body.opcode(valDef) == IrOpcode.ConstNull))) {
							var fieldSym = body.aux(row);
							var fieldName = IrSymbol.at(fieldSym).name;
							var key = ownerName + "." + fieldName;
							touchedSet.set(key, true);
							if (valType == IrType.SharedRef || valType == IrType.Dyn
								|| (valDef >= 0 && body.opcode(valDef) == IrOpcode.ToDyn)) {
								var inferred = "";
								if (valDef >= 0 && body.opcode(valDef) == IrOpcode.ToDyn
									&& body.operandCount(valDef) == 1) {
									var innerName = exactObjName(body.valueType(body.operand(valDef, 0)));
									if (innerName != null && innerName != ownerName)
										inferred = innerName;
								}
								recordSharedHint(sharedRecMap, key, inferred);
							}
							var recvRaw:Int = recv;
							var recvDef = defRow[recvRaw];
							if (recvDef < 0 || body.opcode(recvDef) != IrOpcode.NewObject
								|| defBlock[recvRaw] != block) {
								invalidFieldSet.set(key, true);
							}
						}
					}
				} else if (op == IrOpcode.FieldGet) {
					var recv = body.operand(row, 0);
					var recvType = body.valueType(recv);
					var ownerName = objOrNullableName(recvType);
					var out = body.output(row);
					if (ownerName != null && out.exists() && isCandidateFieldType(body.valueType(out))) {
						var fieldSym = body.aux(row);
						var fieldName = IrSymbol.at(fieldSym).name;
						var key = ownerName + "." + fieldName;
						touchedSet.set(key, true);
						var recvRaw:Int = recv;
						var recvIsNew = defRow[recvRaw] >= 0 && body.opcode(defRow[recvRaw]) == IrOpcode.NewObject;
						var recvIsNullable = switch recvType {
							case Nullable(_): true;
							default: false;
						};
						var outType = body.valueType(out);
						var isShared = outType == IrType.SharedRef || outType == IrType.Dyn;
						var castRecord = checkFieldGetUses(body, block, row, out, recvIsNew, recvIsNullable,
							isShared, useRows, useBlocks, useOpIndex);
						if (castRecord == INVALID_USE) {
							invalidFieldSet.set(key, true);
						} else if (isShared && castRecord != null) {
							recordSharedHint(sharedCastMap, key, castRecord);
						}
					}
				}
				row = body.nextRow(row);
			}
		}

		summary.touchedFields = mapKeysOrEmpty(touchedSet);
		summary.newOwners = mapKeysOrEmpty(newOwnerSet);
		var initOwners:Null<Array<String>> = null;
		var initFields:Null<Array<String>> = null;
		var initRecords:Null<Array<String>> = null;
		var initShared:Null<Array<Bool>> = null;
		for (ownerName => map in ownerInits)
			for (fieldName => info in map) {
				var key = ownerName + "." + fieldName;
				if (!invalidFieldSet.exists(key)) {
					if (initOwners == null || initFields == null || initRecords == null || initShared == null) {
						initOwners = [];
						initFields = [];
						initRecords = [];
						initShared = [];
					}
					initOwners.push(ownerName);
					initFields.push(fieldName);
					initRecords.push(info.record);
					initShared.push(info.isSharedRef);
				}
			}
		if (initOwners != null && initFields != null && initRecords != null && initShared != null) {
			summary.validInitOwners = initOwners;
			summary.validInitFields = initFields;
			summary.validInitRecords = initRecords;
			summary.validInitShared = initShared;
		}
		summary.invalidFields = mapKeysOrEmpty(invalidFieldSet);
		summary.sharedFieldRecords = mapPairsOrEmpty(sharedRecMap);
		summary.sharedFieldCasts = mapPairsOrEmpty(sharedCastMap);
		summary.invalidOwners = mapKeysOrEmpty(invalidOwnerSet);
		summary.invalidOwnersOnLayout = mapKeysOrEmpty(invalidOwnerLayoutSet);
		summary.invalidOwnersOnStruct = mapKeysOrEmpty(invalidOwnerStructSet);
		summary.invalidRecords = mapKeysOrEmpty(invalidRecordSet);
		summary.invalidRecordsOnLayout = mapKeysOrEmpty(invalidRecordLayoutSet);
		summary.invalidSharedRecords = mapKeysOrEmpty(invalidSharedRecordSet);

		return summary.isEmpty() ? IrOwnedRecordSummary.EMPTY : summary;
	}

	static inline final INVALID_USE = "$invalid";

	static function recordSharedHint(map:Map<String, String>, key:String, value:String):Void {
		var existing = map.get(key);
		if (existing == null)
			map.set(key, value);
		else if (existing != value)
			map.set(key, "");
	}

	static function collectOwnerInits(body:IrBody, block:Int, newRow:Int, cRaw:Int, ownerName:String,
			defRow:Array<Int>, defBlock:Array<Int>, useRows:Array<Null<Array<Int>>>,
			useBlocks:Array<Null<Array<Int>>>,
			useOpIndex:Array<Null<Array<Int>>>):Map<String, {
				record:String,
				isSharedRef:Bool
			}> {
		var result = new Map<String, {record:String, isSharedRef:Bool}>();
		var rows = useRows[cRaw];
		var blocks = useBlocks[cRaw];
		var opIndices = useOpIndex[cRaw];
		if (rows == null || blocks == null || opIndices == null)
			return result;

		// Gather candidate init stores `FieldSet(c, f, val)` in this block.
		var storeRows = new Map<Int, Int>();
		var storeDup = new Map<Int, Bool>();
		for (i in 0...rows.length) {
			var uRow = rows[i];
			if (body.opcode(uRow) == IrOpcode.FieldSet && opIndices[i] == 0) {
				var fieldSym = body.aux(uRow);
				if (blocks[i] != block || storeRows.exists(fieldSym)) {
					storeDup.set(fieldSym, true);
				} else {
					storeRows.set(fieldSym, uRow);
				}
			}
		}

		for (fieldSym => initRow in storeRows) {
			if (storeDup.exists(fieldSym))
				continue;
			var initVal = body.operand(initRow, 1);
			if (!initVal.exists())
				continue;
			var initValRaw:Int = initVal;

			// Ensure `c` has no read of `f` and no escaping use BEFORE `initRow` in this block.
			var cur = body.nextRow(newRow);
			var okBefore = true;
			while (cur >= 0 && cur != initRow) {
				var op = body.opcode(cur);
				var opCount = body.operandCount(cur);
				for (k in 0...opCount) {
					var operand = body.operand(cur, k);
					if (!operand.exists() || (operand:Int) != cRaw)
						continue;
					var allowed = (op == IrOpcode.FieldSet && k == 0 && body.aux(cur) != fieldSym)
						|| (op == IrOpcode.FieldGet && k == 0 && body.aux(cur) != fieldSym)
						|| isReceiverCheck(body, cur);
					if (!allowed) {
						okBefore = false;
						break;
					}
				}
				if (!okBefore)
					break;
				cur = body.nextRow(cur);
			}
			if (!okBefore || cur != initRow)
				continue;

			// Determine exact vs SharedRef/Dyn box.
			var boxRow = -1;
			var recRaw = initValRaw;
			var valDef = defRow[initValRaw];
			var isSharedRef = false;
			if (valDef >= 0 && body.opcode(valDef) == IrOpcode.ToDyn && body.operandCount(valDef) == 1) {
				var outType = body.valueType(initVal);
				if (outType != IrType.SharedRef && outType != IrType.Dyn)
					continue;
				if (defBlock[initValRaw] != block)
					continue;
				var boxRows = useRows[initValRaw];
				var boxBlocks = useBlocks[initValRaw];
				var boxOps = useOpIndex[initValRaw];
				if (boxRows == null || boxBlocks == null || boxOps == null || boxRows.length != 1
					|| boxRows[0] != initRow || boxOps[0] != 1 || boxBlocks[0] != block)
					continue;
				var inner = body.operand(valDef, 0);
				if (!inner.exists())
					continue;
				boxRow = valDef;
				recRaw = inner;
				valDef = defRow[recRaw];
				isSharedRef = true;
			}
			if (valDef < 0 || body.opcode(valDef) != IrOpcode.NewObject || defBlock[recRaw] != block)
				continue;
			var recName = exactObjName(body.valueType(IrValueId.of(recRaw)));
			if (recName == null || recName == ownerName)
				continue;

			var valRows = useRows[recRaw];
			var valBlocks = useBlocks[recRaw];
			var valOps = useOpIndex[recRaw];
			if (valRows == null || valBlocks == null || valOps == null)
				continue;
			var okUses = true;
			for (i in 0...valRows.length) {
				if (valBlocks[i] != block) {
					okUses = false;
					break;
				}
				var uRow = valRows[i];
				if (!isSharedRef && uRow == initRow && valOps[i] == 1)
					continue;
				if (isSharedRef && uRow == boxRow && valOps[i] == 0)
					continue;
				var uOp = body.opcode(uRow);
				var k = valOps[i];
				if ((uOp == IrOpcode.FieldGet || uOp == IrOpcode.FieldSet) && k == 0) {
					// Field access on fresh record allocation.
				} else if (isReceiverCheck(body, uRow)) {
					// unused $receiver:check on fresh allocation
				} else if (isNullCompare(body, uRow, recRaw)) {
					// Equal(val, ConstNull)
				} else {
					okUses = false;
					break;
				}
			}
			if (!okUses)
				continue;
			var fieldName = IrSymbol.at(fieldSym).name;
			result.set(fieldName, {record: recName, isSharedRef: isSharedRef});
		}
		return result;
	}

	static inline function isCheckNullableCall(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.operandCount(row) >= 1
			&& body.symbol(row).name == "$checked-dynamic-cast:check-nullable";

	static function checkCastTargetUses(body:IrBody, block:Int, castOut:IrValueId,
			useRows:Array<Null<Array<Int>>>, useBlocks:Array<Null<Array<Int>>>,
			useOpIndex:Array<Null<Array<Int>>>, castRawSet:Map<Int, Bool>):{
				accesses:Int,
				recordName:Null<String>
			} {
		if (!castOut.exists())
			return {accesses: -1, recordName: null};
		var recName = exactObjName(body.valueType(castOut));
		if (recName == null)
			return {accesses: -1, recordName: null};
		var castRaw:Int = castOut;
		castRawSet.set(castRaw, true);
		var cRows = useRows[castRaw];
		var cBlocks = useBlocks[castRaw];
		var cOps = useOpIndex[castRaw];
		if (cRows == null || cBlocks == null || cOps == null)
			return {accesses: 0, recordName: recName};
		var accesses = 0;
		for (j in 0...cRows.length) {
			if (cBlocks[j] != block)
				return {accesses: -1, recordName: null};
			var cuRow = cRows[j];
			var cuOp = body.opcode(cuRow);
			var ck = cOps[j];
			if ((cuOp == IrOpcode.FieldGet || cuOp == IrOpcode.FieldSet) && ck == 0) {
				accesses++;
			} else if (isReceiverCheck(body, cuRow)) {} else if (isNullCompare(body, cuRow, castRaw)) {} else {
				return {accesses: -1, recordName: null};
			}
		}
		return {accesses: accesses, recordName: recName};
	}

	static function checkFieldGetUses(body:IrBody, block:Int, getRow:Int, rRaw:Int, recvIsNew:Bool,
			recvIsNullable:Bool, isSharedRef:Bool, useRows:Array<Null<Array<Int>>>,
			useBlocks:Array<Null<Array<Int>>>, useOpIndex:Array<Null<Array<Int>>>):Null<String> {
		var rows = useRows[rRaw];
		if (rows == null || rows.length == 0)
			return recvIsNew ? null : INVALID_USE;
		var blocks = useBlocks[rRaw];
		var opIndices = useOpIndex[rRaw];
		if (blocks == null || opIndices == null)
			return INVALID_USE;
		var sawFieldAccess = false;
		var inferredCastRecord:Null<String> = null;
		var checkRawSet = new Map<Int, Bool>();
		var castRawSet = new Map<Int, Bool>();

		for (i in 0...rows.length) {
			if (blocks[i] != block)
				return INVALID_USE;
			var uRow = rows[i];
			var uOp = body.opcode(uRow);
			var k = opIndices[i];
			if (isSharedRef && uOp == IrOpcode.SafeCast && k == 0) {
				var res = checkCastTargetUses(body, block, body.output(uRow), useRows, useBlocks, useOpIndex,
					castRawSet);
				if (res.accesses < 0 || res.recordName == null)
					return INVALID_USE;
				if (inferredCastRecord == null)
					inferredCastRecord = res.recordName;
				else if (inferredCastRecord != res.recordName)
					return INVALID_USE;
				if (res.accesses > 0)
					sawFieldAccess = true;
			} else if (isSharedRef && isCheckNullableCall(body, uRow) && k == 0) {
				var chkOut = body.output(uRow);
				if (!chkOut.exists())
					return INVALID_USE;
				var chkRaw:Int = chkOut;
				checkRawSet.set(chkRaw, true);
				var kRows = useRows[chkRaw];
				var kBlocks = useBlocks[chkRaw];
				var kOps = useOpIndex[chkRaw];
				if (kRows == null || kBlocks == null || kOps == null)
					continue;
				for (m in 0...kRows.length) {
					if (kBlocks[m] != block)
						return INVALID_USE;
					var kuRow = kRows[m];
					if (body.opcode(kuRow) == IrOpcode.SafeCast && kOps[m] == 0) {
						var res = checkCastTargetUses(body, block, body.output(kuRow), useRows, useBlocks,
							useOpIndex, castRawSet);
						if (res.accesses < 0 || res.recordName == null)
							return INVALID_USE;
						if (inferredCastRecord == null)
							inferredCastRecord = res.recordName;
						else if (inferredCastRecord != res.recordName)
							return INVALID_USE;
						if (res.accesses > 0)
							sawFieldAccess = true;
					} else if (isReceiverCheck(body, kuRow)) {} else if (isNullCompare(body, kuRow, chkRaw)) {} else {
						return INVALID_USE;
					}
				}
			} else if (!isSharedRef && (uOp == IrOpcode.FieldGet || uOp == IrOpcode.FieldSet) && k == 0) {
				sawFieldAccess = true;
			} else if (isReceiverCheck(body, uRow)) {
				// Safe: owned record field is never null.
			} else if (isNullCompare(body, uRow, rRaw)) {
				// Safe: folds to ConstBool(false).
			} else {
				return INVALID_USE;
			}
		}
		if (!sawFieldAccess && !recvIsNew)
			return INVALID_USE;

		// Soundness guard: for a nullable non-fresh receiver, verify no side-effecting or throwing
		// instruction occurs between `FieldGet(c, f)` and the first rewritten `FieldGet`/`FieldSet(c, f$sub)`.
		if (recvIsNullable && !recvIsNew && sawFieldAccess) {
			var cur = body.nextRow(getRow);
			var reachedAccess = false;
			while (cur >= 0) {
				var op = body.opcode(cur);
				if ((op == IrOpcode.FieldGet || op == IrOpcode.FieldSet) && body.operandCount(cur) > 0) {
					var op0:Int = body.operand(cur, 0);
					if ((!isSharedRef && op0 == rRaw) || (isSharedRef && castRawSet.exists(op0))) {
						reachedAccess = true;
						break;
					}
				}
				var isChainRow = false;
				if (isSharedRef && isCheckNullableCall(body, cur) && (body.operand(cur, 0):Int) == rRaw) {
					isChainRow = true;
				} else if (isSharedRef && op == IrOpcode.SafeCast && body.operandCount(cur) == 1) {
					var op0:Int = body.operand(cur, 0);
					if (op0 == rRaw || checkRawSet.exists(op0))
						isChainRow = true;
				} else if (isReceiverCheck(body, cur)) {
					var op0:Int = body.operand(cur, 0);
					if (op0 == rRaw || (isSharedRef && (checkRawSet.exists(op0) || castRawSet.exists(op0))))
						isChainRow = true;
				} else if (isNullCompare(body, cur, rRaw)) {
					isChainRow = true;
				} else if (isSharedRef) {
					for (cr in checkRawSet.keys())
						if (isNullCompare(body, cur, cr)) {
							isChainRow = true;
							break;
						}
					if (!isChainRow)
						for (cr in castRawSet.keys())
							if (isNullCompare(body, cur, cr)) {
								isChainRow = true;
								break;
							}
				}
				if (!isChainRow && !isPureNonThrowing(op))
					return INVALID_USE;
				cur = body.nextRow(cur);
			}
			if (!reachedAccess)
				return INVALID_USE;
		}

		return inferredCastRecord;
	}

	static function isPureNonThrowing(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.ConstInt64,
				IrOpcode.StaticDataAddress, IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt,
				IrOpcode.Int64ToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.UnsignedToFloat,
				IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr,
				IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual, IrOpcode.Equal,
				IrOpcode.Upcast, IrOpcode.ExactCast, IrOpcode.ExactTypeTest:
				true;
			default:
				false;
		};

	static inline function isReceiverCheck(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.aux(row) == IrReceiverCheck.symbol()
			&& !body.output(row).exists() && body.operandCount(row) > 0;

	static function isNullCompare(body:IrBody, row:Int, valRaw:Int):Bool {
		if (body.opcode(row) != IrOpcode.Equal || body.operandCount(row) != 2)
			return false;
		var a = body.operand(row, 0);
		var b = body.operand(row, 1);
		if (a.exists() && (a:Int) == valRaw && b.exists() && isConstNull(body, b))
			return true;
		if (b.exists() && (b:Int) == valRaw && a.exists() && isConstNull(body, a))
			return true;
		return false;
	}

	static function isConstNull(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstNull;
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
					var ownerName = objOrNullableName(source.valueType(source.operand(row, 0)));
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

		var body = source.forEditing(builder);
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
					var ownerName = objOrNullableName(body.valueType(c));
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
					var ownerName = objOrNullableName(body.valueType(c));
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
						} else if (isReceiverCheck(body, cur) && (body.operand(cur, 0):Int) == rRaw) {
							removed.set(cur, true);
						} else if (isNullCompare(body, cur, rRaw)) {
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
						} else if (isReceiverCheck(body, cur) && (body.operand(cur, 0):Int) == rRaw) {
							removed.set(cur, true);
						} else if (isNullCompare(body, cur, rRaw)) {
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
					if (cand.isSharedRef && isCheckNullableCall(body, cur)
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
					} else if (isReceiverCheck(body, cur)) {
						var op0:Int = body.operand(cur, 0);
						if (op0 == rRaw || (cand.isSharedRef && (checkRaws.contains(op0) || castRaws.contains(op0))))
							removed.set(cur, true);
					} else if (isNullCompare(body, cur, rRaw)) {
						foldEqualFalse(body, block, cur, removed);
					} else if (cand.isSharedRef) {
						var folded = false;
						for (cr in checkRawSetOf(checkRaws))
							if (isNullCompare(body, cur, cr)) {
								foldEqualFalse(body, block, cur, removed);
								folded = true;
								break;
							}
						if (!folded)
							for (cr in castRaws)
								if (isNullCompare(body, cur, cr)) {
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
		return IrFunction.ofOwnedBody(body, fn);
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
