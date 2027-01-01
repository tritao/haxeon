package compiler.ir.passes.objects;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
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

	static function mapKeysOrEmpty(map:Map<String, Bool>):Array<String> {
		var out:Null<Array<String>> = null;
		for (k in map.keys()) {
			if (out == null)
				out = [];
			out.push(held(k));
		}
		return out ?? EMPTY.touchedFields;
	}

	static function mapPairsOrEmpty(map:Map<String, String>):Array<String> {
		var out:Null<Array<String>> = null;
		for (k => v in map) {
			if (out == null)
				out = [];
			out.push(held(k));
			out.push(held(v));
		}
		return out ?? EMPTY.touchedFields;
	}

	public static function summarizeFunction(fn:IrFunction, builder:IrBodyBuilder):IrOwnedRecordSummary {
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
