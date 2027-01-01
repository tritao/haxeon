package compiler.ir.passes.objects;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.reuse.IrContributionKey;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * Per-function summary of facts needed by `IrOwnedRecordFlattening`.
 *
 * Depends strictly on a single `IrFunction` (never on `program.objects` or another function), and never
 * retains an `IrBody`. Cached in the session database via `IrOwnedRecordSummary.SUMMARIES` so warm
 * edits never decode unchanged packed bodies.
 */
class IrOwnedRecordSummary {
	@:processWide("shared immutable empty string list sentinel, never mutated")
	static final NO_STRINGS:Array<String> = [];

	@:processWide("shared immutable empty bool list sentinel, never mutated")
	static final NO_BOOLS:Array<Bool> = [];

	@:processWide("an immutable empty summary singleton, only ever read")
	public static final EMPTY = new IrOwnedRecordSummary();

	/** Per-function summary contribution cached in the session database. */
	@:processWide("a contribution's declaration, only ever read")
	public static final SUMMARIES =
		new IrContributionKey<IrOwnedRecordSummary>("ir-owned-record-summaries", same, write, read);

	static inline final INVALID_USE = "$invalid";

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

	/**
	 * `text` as the symbol table holds it. Most names repeat across the summaries of a program, so a session holds each once, and
	 * a waiting server moves it out of the heap with the symbols.
	 */
	static inline function held(text:String):String
		return SymbolTable.intern(text).name();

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
			target.push(held(input.text()));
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

	// ---- Shared single-function IR queries ----

	public static inline function exactObjName(type:IrType):Null<String>
		return switch type {
			case Obj(sym): sym.name();
			default: null;
		};

	public static inline function objOrNullableName(type:IrType):Null<String>
		return switch type {
			case Obj(sym), Nullable(Obj(sym)): sym.name();
			default: null;
		};

	public static inline function isCheckNullableCall(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.operandCount(row) >= 1
			&& body.symbol(row).name == "$checked-dynamic-cast:check-nullable";

	public static inline function isReceiverCheck(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.NullCheck && body.operandCount(row) > 0;

	public static function isNullCompare(body:IrBody, row:Int, valRaw:Int):Bool {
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

	// ---- Per-function summarization ----

	static inline function isCandidateFieldType(type:IrType):Bool
		return switch type {
			case Obj(_), Nullable(Obj(_)), SharedRef, Dyn: true;
			default: false;
		};

	/**
	 * Whether `fn` contains any `FieldGet` or `FieldSet` on an object receiver whose field type could be a candidate
	 * owned record (`Obj`, `Nullable(Obj)`, `SharedRef`, `Dyn`). Functions without one never touch a flattened field,
	 * so `IrOwnedRecordFlattening` can skip them without running `transform`.
	 */
	public static function hasCandidateFieldAccess(fn:IrFunction):Bool {
		if (!fn.mayContain(IrOpcode.FieldGet) && !fn.mayContain(IrOpcode.FieldSet))
			return false;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.FieldGet && body.operandCount(row) >= 1) {
					var out = body.output(row);
					if (out.exists() && objOrNullableName(body.valueType(body.operand(row, 0))) != null
						&& isCandidateFieldType(body.valueType(out)))
						return true;
				} else if (op == IrOpcode.FieldSet && body.operandCount(row) >= 2) {
					if (objOrNullableName(body.valueType(body.operand(row, 0))) != null) {
						var val = body.operand(row, 1);
						if (val.exists()) {
							var valType = body.valueType(val);
							if (isCandidateFieldType(valType))
								return true;
							var def = body.definingRow(val);
							if (def >= 0
								&& (body.opcode(def) == IrOpcode.ToDyn || body.opcode(def) == IrOpcode.ConstNull))
								return true;
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	static function marked(set:Null<Map<String, Bool>>, key:String):Map<String, Bool> {
		var result:Map<String, Bool> = set ?? new Map<String, Bool>();
		result.set(key, true);
		return result;
	}

	static function mapKeysOrEmpty(map:Null<Map<String, Bool>>):Array<String> {
		if (map == null)
			return EMPTY.touchedFields;
		var out:Null<Array<String>> = null;
		for (k in map.keys()) {
			if (out == null)
				out = [];
			out.push(held(k));
		}
		return out ?? EMPTY.touchedFields;
	}

	static function mapPairsOrEmpty(map:Null<Map<String, String>>):Array<String> {
		if (map == null)
			return EMPTY.touchedFields;
		var out:Null<Array<String>> = null;
		for (k => v in map) {
			if (out == null)
				out = [];
			out.push(held(k));
			out.push(held(v));
		}
		return out ?? EMPTY.touchedFields;
	}

	public static function summarizeFunction(fn:IrFunction, uses:IrOwnedRecordUses):IrOwnedRecordSummary {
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
			return EMPTY;
		var body = fn.encodedBody();

		var summary = new IrOwnedRecordSummary();
		summary.hasStructureOps = hasStruct;

		var touchedSet:Null<Map<String, Bool>> = null;
		var newOwnerSet:Null<Map<String, Bool>> = null;
		var invalidFieldSet:Null<Map<String, Bool>> = null;
		var invalidOwnerSet:Null<Map<String, Bool>> = null;
		var invalidOwnerLayoutSet:Null<Map<String, Bool>> = null;
		var invalidOwnerStructSet:Null<Map<String, Bool>> = null;
		var invalidRecordSet:Null<Map<String, Bool>> = null;
		var invalidRecordLayoutSet:Null<Map<String, Bool>> = null;
		var invalidSharedRecordSet:Null<Map<String, Bool>> = null;
		var sharedRecMap:Null<Map<String, String>> = null;
		var sharedCastMap:Null<Map<String, String>> = null;

		uses.start(body.valueLimit());

		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				var out = body.output(row);
				if (out.exists())
					uses.define(out, row, block);
				var opCount = body.operandCount(row);
				for (i in 0...opCount) {
					var operand = body.operand(row, i);
					if (!operand.exists())
						continue;
					var vt = body.valueType(operand);
					if (objOrNullableName(vt) != null || vt == IrType.SharedRef || vt == IrType.Dyn)
						uses.add(operand, row, block, i);
				}
				if (op == IrOpcode.TypeValue) {
					var name = objOrNullableName(body.typeOperand(row));
					if (name != null) {
						invalidOwnerLayoutSet = marked(invalidOwnerLayoutSet, name);
						invalidRecordLayoutSet = marked(invalidRecordLayoutSet, name);
					}
				} else if (op == IrOpcode.TypeDescriptor) {
					var name = body.symbol(row).name;
					invalidOwnerLayoutSet = marked(invalidOwnerLayoutSet, name);
					invalidRecordLayoutSet = marked(invalidRecordLayoutSet, name);
				} else if (op == IrOpcode.ToVirtual && opCount > 0) {
					var name = objOrNullableName(body.valueType(body.operand(row, 0)));
					if (name != null) {
						invalidOwnerSet = marked(invalidOwnerSet, name);
						invalidRecordSet = marked(invalidRecordSet, name);
					}
				} else if (op == IrOpcode.ToDyn && opCount > 0) {
					var srcType = body.valueType(body.operand(row, 0));
					var name = objOrNullableName(srcType);
					if (name != null) {
						var isSharedBox = out.exists()
							&& (body.valueType(out) == IrType.SharedRef || body.valueType(out) == IrType.Dyn);
						invalidRecordSet = marked(invalidRecordSet, name);
						if (!isSharedBox)
							invalidSharedRecordSet = marked(invalidSharedRecordSet, name);
						if (out.exists() && body.valueType(out) == IrType.Dyn)
							invalidOwnerStructSet = marked(invalidOwnerStructSet, name);
					}
				} else if (op == IrOpcode.SafeCast && opCount > 0 && out.exists()) {
					var name = objOrNullableName(body.valueType(body.operand(row, 0)));
					var target = body.valueType(out);
					if (name != null) {
						invalidRecordSet = marked(invalidRecordSet, name);
						invalidSharedRecordSet = marked(invalidSharedRecordSet, name);
						switch target {
							case Structure(_), Virtual(_): invalidOwnerSet = marked(invalidOwnerSet, name);
							case Dyn: invalidOwnerLayoutSet = marked(invalidOwnerLayoutSet, name);
							default:
						}
					}
				}
				row = body.nextRow(row);
			}
		}

		// Per-owner valid init intersection across all `NewObject(owner)` in this function.
		var ownerInits:Null<Map<String, Map<String, {record:String, isSharedRef:Bool}>>> = null;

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
							var thisInits = collectOwnerInits(body, block, row, cRaw, ownerName, uses);
							var inits = ownerInits;
							if (inits == null)
								ownerInits = inits = new Map<String, Map<String, {record:String, isSharedRef:Bool}>>();
							if (newOwnerSet == null || !newOwnerSet.exists(ownerName)) {
								newOwnerSet = marked(newOwnerSet, ownerName);
								inits.set(ownerName, thisInits);
							} else {
								var existing = inits.get(ownerName);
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
						var valDef = val.exists() ? uses.definingRow(val) : -1;
						if (isCandidateFieldType(valType)
							|| (valDef >= 0 && (body.opcode(valDef) == IrOpcode.ToDyn
							|| body.opcode(valDef) == IrOpcode.ConstNull))) {
							var fieldSym = body.aux(row);
							var fieldName = IrSymbol.at(fieldSym).name;
							var key = ownerName + "." + fieldName;
							touchedSet = marked(touchedSet, key);
							if (valType == IrType.SharedRef || valType == IrType.Dyn
								|| (valDef >= 0 && body.opcode(valDef) == IrOpcode.ToDyn)) {
								var inferred = "";
								if (valDef >= 0 && body.opcode(valDef) == IrOpcode.ToDyn
									&& body.operandCount(valDef) == 1) {
									var innerName = exactObjName(body.valueType(body.operand(valDef, 0)));
									if (innerName != null && innerName != ownerName)
										inferred = innerName;
								}
								sharedRecMap = recordSharedHint(sharedRecMap, key, inferred);
							}
							var recvDef = uses.definingRow(recv);
							if (recvDef < 0 || body.opcode(recvDef) != IrOpcode.NewObject
								|| uses.definingBlock(recv) != block) {
								invalidFieldSet = marked(invalidFieldSet, key);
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
						touchedSet = marked(touchedSet, key);
						var recvDef = uses.definingRow(recv);
						var recvIsNew = recvDef >= 0 && body.opcode(recvDef) == IrOpcode.NewObject;
						var recvIsNullable = switch recvType {
							case Nullable(_): true;
							default: false;
						};
						var outType = body.valueType(out);
						var isShared = outType == IrType.SharedRef || outType == IrType.Dyn;
						var castRecord = checkFieldGetUses(body, block, row, out, recvIsNew, recvIsNullable,
							isShared, uses);
						if (castRecord == INVALID_USE) {
							invalidFieldSet = marked(invalidFieldSet, key);
						} else if (isShared && castRecord != null) {
							sharedCastMap = recordSharedHint(sharedCastMap, key, castRecord);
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
		if (ownerInits != null)
			for (ownerName => map in ownerInits) for (fieldName => info in map) {
				var key = ownerName + "." + fieldName;
				if (invalidFieldSet == null || !invalidFieldSet.exists(key)) {
					if (initOwners == null || initFields == null || initRecords == null || initShared == null) {
						initOwners = [];
						initFields = [];
						initRecords = [];
						initShared = [];
					}
					initOwners.push(held(ownerName));
					initFields.push(held(fieldName));
					initRecords.push(held(info.record));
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

		return summary.isEmpty() ? EMPTY : summary;
	}

	static function recordSharedHint(map:Null<Map<String, String>>, key:String, value:String):Map<String, String> {
		var result:Map<String, String> = map ?? new Map<String, String>();
		var existing = result.get(key);
		if (existing == null)
			result.set(key, value);
		else if (existing != value)
			result.set(key, "");
		return result;
	}

	static function collectOwnerInits(body:IrBody, block:Int, newRow:Int, cRaw:Int, ownerName:String,
			uses:IrOwnedRecordUses):Map<String, {
				record:String,
				isSharedRef:Bool
			}> {
		var result = new Map<String, {record:String, isSharedRef:Bool}>();
		if (uses.first(cRaw) < 0)
			return result;

		// Gather candidate init stores `FieldSet(c, f, val)` in this block.
		var storeRows = new Map<Int, Int>();
		var storeDup = new Map<Int, Bool>();
		var use = uses.first(cRaw);
		while (use >= 0) {
			var uRow = uses.row(use);
			if (body.opcode(uRow) == IrOpcode.FieldSet && uses.operand(use) == 0) {
				var fieldSym = body.aux(uRow);
				if (uses.block(use) != block || storeRows.exists(fieldSym)) {
					storeDup.set(fieldSym, true);
				} else {
					storeRows.set(fieldSym, uRow);
				}
			}
			use = uses.next(use);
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
			var valDef = uses.definingRow(initValRaw);
			var isSharedRef = false;
			if (valDef >= 0 && body.opcode(valDef) == IrOpcode.ToDyn && body.operandCount(valDef) == 1) {
				var outType = body.valueType(initVal);
				if (outType != IrType.SharedRef && outType != IrType.Dyn)
					continue;
				if (uses.definingBlock(initValRaw) != block)
					continue;
				var box = uses.first(initValRaw);
				if (box < 0 || uses.next(box) >= 0 || uses.row(box) != initRow || uses.operand(box) != 1
					|| uses.block(box) != block)
					continue;
				var inner = body.operand(valDef, 0);
				if (!inner.exists())
					continue;
				boxRow = valDef;
				recRaw = inner;
				valDef = uses.definingRow(recRaw);
				isSharedRef = true;
			}
			if (valDef < 0 || body.opcode(valDef) != IrOpcode.NewObject || uses.definingBlock(recRaw) != block)
				continue;
			var recName = exactObjName(body.valueType(IrValueId.of(recRaw)));
			if (recName == null || recName == ownerName)
				continue;

			var recUse = uses.first(recRaw);
			if (recUse < 0)
				continue;
			var okUses = true;
			while (recUse >= 0) {
				if (uses.block(recUse) != block) {
					okUses = false;
					break;
				}
				var uRow = uses.row(recUse);
				var k = uses.operand(recUse);
				recUse = uses.next(recUse);
				if (!isSharedRef && uRow == initRow && k == 1)
					continue;
				if (isSharedRef && uRow == boxRow && k == 0)
					continue;
				var uOp = body.opcode(uRow);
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

	static function checkCastTargetUses(body:IrBody, block:Int, castOut:IrValueId, uses:IrOwnedRecordUses,
			castRawSet:Map<Int, Bool>):{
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
		var accesses = 0, use = uses.first(castRaw);
		while (use >= 0) {
			if (uses.block(use) != block)
				return {accesses: -1, recordName: null};
			var cuRow = uses.row(use);
			var cuOp = body.opcode(cuRow);
			var ck = uses.operand(use);
			use = uses.next(use);
			if ((cuOp == IrOpcode.FieldGet || cuOp == IrOpcode.FieldSet) && ck == 0) {
				accesses++;
			} else if (isReceiverCheck(body, cuRow)) {} else if (isNullCompare(body, cuRow, castRaw)) {} else {
				return {accesses: -1, recordName: null};
			}
		}
		return {accesses: accesses, recordName: recName};
	}

	static function checkFieldGetUses(body:IrBody, block:Int, getRow:Int, rRaw:Int, recvIsNew:Bool,
			recvIsNullable:Bool, isSharedRef:Bool, uses:IrOwnedRecordUses):Null<String> {
		var use = uses.first(rRaw);
		if (use < 0)
			return recvIsNew ? null : INVALID_USE;
		var sawFieldAccess = false;
		var inferredCastRecord:Null<String> = null;
		var checkRawSet = new Map<Int, Bool>();
		var castRawSet = new Map<Int, Bool>();

		while (use >= 0) {
			if (uses.block(use) != block)
				return INVALID_USE;
			var uRow = uses.row(use);
			var uOp = body.opcode(uRow);
			var k = uses.operand(use);
			use = uses.next(use);
			if (isSharedRef && uOp == IrOpcode.SafeCast && k == 0) {
				var res = checkCastTargetUses(body, block, body.output(uRow), uses, castRawSet);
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
				var checked = uses.first(chkRaw);
				while (checked >= 0) {
					if (uses.block(checked) != block)
						return INVALID_USE;
					var kuRow = uses.row(checked), kuOperand = uses.operand(checked);
					checked = uses.next(checked);
					if (body.opcode(kuRow) == IrOpcode.SafeCast && kuOperand == 0) {
						var res = checkCastTargetUses(body, block, body.output(kuRow), uses, castRawSet);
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
				IrOpcode.Upcast, IrOpcode.ExactCast, IrOpcode.ExactTypeTest, IrOpcode.Select, IrOpcode.FloatUnary,
				IrOpcode.RefEqual, IrOpcode.BitCast:
				true;
			default:
				false;
		};

	static function isConstNull(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstNull;
	}
}

/**
 * The definitions and uses of one body's values, as `IrOwnedRecordSummary.summarizeFunction` reads them, in flat tables that one
 * worker's summaries share: a summary is made of every function of a program.
 */
class IrOwnedRecordUses {
	static inline final STRIDE = 4;
	static inline final NEXT = 0;
	static inline final ROW = 1;
	static inline final BLOCK = 2;
	static inline final OPERAND = 3;

	/** By value: the row and block that define it, or -1, and the first and last of its entries in `entries`, or -1. */
	final rows:Array<Int> = [];

	final blocks:Array<Int> = [];
	final heads:Array<Int> = [];
	final tails:Array<Int> = [];

	/** `STRIDE` integers per use; a use is named by where it starts. */
	final entries:Array<Int> = [];

	public function new() {}

	public function start(values:Int):Void {
		IrPassScratch.filledInts(rows, values, -1);
		IrPassScratch.filledInts(blocks, values, -1);
		IrPassScratch.filledInts(heads, values, -1);
		IrPassScratch.filledInts(tails, values, -1);
		entries.resize(0);
	}

	public inline function define(value:Int, row:Int, block:Int):Void {
		rows[value] = row;
		blocks[value] = block;
	}

	public inline function definingRow(value:Int):Int
		return rows[value];

	public inline function definingBlock(value:Int):Int
		return blocks[value];

	/** Adds a use of `value`, after those it has. */
	public function add(value:Int, row:Int, block:Int, operand:Int):Void {
		var use = entries.length;
		entries.push(-1);
		entries.push(row);
		entries.push(block);
		entries.push(operand);
		if (heads[value] < 0)
			heads[value] = use;
		else
			entries[tails[value] + NEXT] = use;
		tails[value] = use;
	}

	/** The first use of `value`, in the order the rows were walked, or -1. */
	public inline function first(value:Int):Int
		return heads[value];

	public inline function next(use:Int):Int
		return entries[use + NEXT];

	public inline function row(use:Int):Int
		return entries[use + ROW];

	public inline function block(use:Int):Int
		return entries[use + BLOCK];

	public inline function operand(use:Int):Int
		return entries[use + OPERAND];
}
