package compiler.ir.passes.cleanup;

import compiler.core.Maps;
import compiler.ir.IrTypeTools;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrBody;
import compiler.ir.IrFieldStorage;
import compiler.ir.analysis.IrEffectQueries;
import compiler.ir.passes.scalars.IrStoreNormalization;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.core.InternalError;
import compiler.ir.Ir;

/**
 * Cross-block field and block-local array reload elimination, on a body in place.
 * Also skips redundant default initialization on fresh reference objects.
 * Runtime array-cast checks enforce concrete storage types; differently typed arrays cannot alias
 * the same elements. Erased dynamic array accesses use calls, which invalidate all known loads.
 * Object layouts distinguish managed reference fields from inline values and native storage.
 */
class IrLoadStoreForwarding {
	/**
	 * Unlinks forwarded loads and aliases their outputs to known values. Returns true if any load or
	 * redundant default initializer was removed.
	 */
	public static function runBody(body:IrBody, objects:Null<IrObjectTable>, scratch:IrPassScratch):Bool
		return IrBodyLoadStoreForwarding.run(body, objects, scratch);

	/** Whether `row` may write some object's field other than as its own `FieldSet` names, so no field's value outlives it. */
	public static function forgetsFields(body:IrBody, row:Int, objects:Null<IrObjectTable>):Bool
		return IrBodyLoadStoreForwarding.forgetsFields(body, row, objects);

	/** A native-width store may change its input before a later load observes it. */
	public static function storeNeedsNormalization(body:IrBody, receiver:IrValueId, field:String, value:IrValueId,
			objects:Null<IrObjectTable>):Bool {
		var type = body.valueType(receiver), objectId = body.valueSymbolId(receiver);
		if (objects == null)
			return false;
		var object:Null<IrObject> = if (!objectId.isNone()) {
			switch type {
				case Obj(_): objects.getById(objectId);
				default: null;
			}
		} else {
			switch type {
				case Obj(valueSym): var value = valueSym.name();
					objects.get(value);
				default: null;
			}
		};
		while (object != null) {
			for (entry in object.fields)
				if (entry.name == field) {
					// A Float32 field rounds even when its enclosing object has no native layout.
					if (Type.enumEq(entry.type, F32))
						return true;
					var native = IrFieldStorage.scalar(entry.type, entry.nativeLayout);
					if (native == null)
						return false;
					return switch IrTypeTools.valueType(entry.type) {
						case I32: native.size > 0 && native.size < 4
							&& !IrStoreNormalization.fitsInt(body, value, native);
						case I64: native.size > 0 && native.size < 8;
						default: false;
					};
				}
			var base = object.base;
			object = base == null ? null : objects.get(base);
		}
		return false;
	}

}

/** `IrLoadStoreForwarding.runBody`: the facts are value ids, field names symbol ids. */
@:allow(compiler.ir.passes.cleanup.IrLoadStoreForwarding)
private class IrBodyLoadStoreForwarding {
	public static function run(body:IrBody, objects:Null<IrObjectTable>, scratch:IrPassScratch):Bool {
		var hasFieldGet = body.mayContain(IrOpcode.FieldGet),
			hasArrayGet = body.mayContain(IrOpcode.ArrayGet);
		var hasInitializers = objects != null && body.mayContain(IrOpcode.NewObject)
			&& body.mayContain(IrOpcode.FieldSet);
		if (!hasFieldGet && !hasArrayGet && !hasInitializers)
			return false;
		var tables = scratch.bodyLoadStore, constants = tables.constants, constantValues = tables.constantValues;
		constants.clear();
		if (hasArrayGet && body.mayContain(IrOpcode.ConstInt)) {
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.ConstInt) {
						var out:Int = body.output(row);
						constants.add(out);
						while (constantValues.length <= out)
							constantValues.push(0);
						constantValues[out] = body.aux(row);
					}
					row = body.nextRow(row);
				}
			}
		}
		if (hasFieldGet && body.blockCount() > 1)
			incomingFields(body, objects, scratch, tables);
		else
			tables.incomingCount.truncate(0);
		var fieldObjects = tables.fieldObjects, fieldNames = tables.fieldNames, fieldValues = tables.fieldValues;
		var elementArrays = tables.elementArrays,
			elementConstant = tables.elementConstant,
			elementIndices = tables.elementIndices,
			elementValues = tables.elementValues;
		var forwarded = false;
		for (block in 0...body.blockCount()) {
			tables.forgetAll();
			var id = body.blockId(block);
			if (id < tables.incomingCount.length) {
				var start = tables.incomingStart[id];
				for (index in start...start + tables.incomingCount[id]) {
					var key = tables.incomingKeys[index];
					tables.pushField(tables.keyObjects[key], tables.keyFields[key], tables.incomingValues[index]);
				}
			}
			// Track only the latest allocation. Only writes to that receiver and
			// side-effect-free operations can keep it fresh within this block.
			var fresh = -1;
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				switch body.opcode(row) {
					case IrOpcode.FieldSet:
						var object = body.resolve(body.operand(row, 0)),
							value = body.resolve(body.operand(row, 1)),
							field = body.aux(row);
						if (object != fresh)
							fresh = -1;
						if (excludedFieldValue(body, value, objects) || !plainObject(body.valueType(object))) {
							fresh = -1;
							// An inline struct store can overwrite fields reached through earlier interior pointers.
							tables.forgetAll();
						} else {
							if (fresh >= 0 && objects != null
								&& firstDefault(body, object, value, field, objects, tables.initialized)) {
								body.removeRow(block, row);
								forwarded = true;
							}
							tables.dropFields(-1, field);
							if (!IrLoadStoreForwarding.storeNeedsNormalization(body, object, IrSymbol.at(field).name,
								value, objects))
								tables.pushField(object, field, value);
						}
					case IrOpcode.FieldGet:
						fresh = -1;
						var out = body.output(row), object = body.resolve(body.operand(row, 0)), field = body.aux(row);
						if (!plainObject(body.valueType(object)))
							tables.forgetAll();
						else if (!excludedFieldValue(body, out, objects)) {
							var known = -1;
							for (index in 0...fieldObjects.length)
								if (fieldObjects[index] == object && fieldNames[index] == field)
									known = fieldValues[index];
							if (known >= 0 && body.valueTypeId(out) == body.valueTypeId(IrValueId.of(known))) {
								body.alias(out, IrValueId.of(known));
								body.removeRow(block, row);
								forwarded = true;
							} else {
								tables.dropFields(object, field);
								tables.pushField(object, field, out);
							}
						}
					case IrOpcode.ArraySet:
						fresh = -1;
						var array = body.resolve(body.operand(row, 0)),
							index = body.resolve(body.operand(row, 1)),
							value = body.resolve(body.operand(row, 2));
						if (!plainArray(body.valueType(array)) || excludedFieldValue(body, value, objects))
							tables.forgetAll();
						else {
							var constant = constants.has(index),
								key = constant ? constantValues[index] : (index:Int),
								arrayType = body.valueTypeId(array);
							tables.dropAliasedElements(body, array, constant, key, arrayType);
							tables.pushElement(array, constant, key, value);
						}
					case IrOpcode.ArrayGet:
						fresh = -1;
						var out = body.output(row),
							array = body.resolve(body.operand(row, 0)),
							index = body.resolve(body.operand(row, 1));
						if (!plainArray(body.valueType(array)))
							tables.forgetAll();
						else if (!excludedFieldValue(body, out, objects)) {
							var constant = constants.has(index),
								key = constant ? constantValues[index] : (index:Int),
								known = -1;
							for (entry in 0...elementArrays.length)
								if (elementArrays[entry] == array && elementConstant[entry] == constant
									&& elementIndices[entry] == key)
									known = elementValues[entry];
							if (known >= 0 && body.valueTypeId(out) == body.valueTypeId(IrValueId.of(known))) {
								body.alias(out, IrValueId.of(known));
								body.removeRow(block, row);
								forwarded = true;
							} else {
								tables.dropElement(array, constant, key);
								tables.pushElement(array, constant, key, out);
							}
						}
					case IrOpcode.NewObject:
						if (hasInitializers) {
							fresh = body.output(row);
							tables.initialized.clear();
						}
					case IrOpcode.Call:
						var sym = body.symbol(row);
						if (sym.hasFlag(IrSymbol.FLAG_RECEIVER_CHECK | IrSymbol.FLAG_REFERENCE_IDENTITY
							| IrSymbol.FLAG_STRING_LENGTH | IrSymbol.FLAG_STRING_EQUAL)
							|| IrEffectQueries.isPureScalarMathCall(body, row, sym.name, true)) {
							// Pure non-escaping runtime helper: preserves fields, array elements, and fresh object.
						} else if (sym.hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY)
							|| IrEffectQueries.readsValueArray(sym)
							|| isArrayPreservingRuntimeCall(sym.name)) {
							fresh = -1;
						} else if (IrEffectQueries.isFieldPreservingArrayCall(sym.name)) {
							fresh = -1;
							tables.forgetElements();
						} else {
							fresh = -1;
							tables.forgetAll();
						}
					default:
						if (mayWriteMemory(body, row, true)) {
							fresh = -1;
							tables.forgetAll();
						}
				}
				row = next;
			}
		}
		if (forwarded)
			body.sweepAliases();
		return forwarded;
	}

	// Mark every first store, including non-default values. A later reset must remain observable.
	// Use layout indices for the marks so their size depends only on the largest object.
	static function firstDefault(body:IrBody, object:IrValueId, value:IrValueId, field:Int, objects:IrObjectTable,
			initialized:IrValueMarks):Bool {
		var layout = objects.getById(body.valueSymbolId(object));
		if (layout == null || layout.isValue || layout.nativeLayout != null)
			return false;
		var name = IrSymbol.at(field).name;
		for (index in 0...layout.fields.length) {
			var entry = layout.fields[index];
			if (entry.name != name)
				continue;
			if (entry.nativeLayout != null || !initialized.add(index))
				return false;
			var source = body.definingRow(value);
			if (source < 0)
				return false;
			return switch entry.type {
				case Obj(targetSym): var target = targetSym.name();
					var descriptor = objects.get(target);
					body.opcode(source) == IrOpcode.ConstNull && descriptor != null && !descriptor.isValue;
				case Bool: body.opcode(source) == IrOpcode.ConstBool && body.aux(source) == 0;
				case I8, U8, I16, U16, I32, U32: body.opcode(source) == IrOpcode.ConstInt && body.aux(source) == 0;
				default: false;
			};
		}
		return false;
	}

	/**
	 * Fields available on every normal path into each block, as `tables`' incoming rows: per block id, a run of keys (object
	 * value id, field symbol id; see `keyObjects` and `keyFields`) with their values. A block past the rows, or with an empty run,
	 * has none.
	 */
	static function incomingFields(body:IrBody, objects:Null<IrObjectTable>, pass:IrPassScratch,
			tables:IrBodyLoadStoreScratch):Void {
		var keyObjects = tables.keyObjects,
			keyFields = tables.keyFields,
			objectFirst = IrPassScratch.filledInts(tables.objectFirst, body.valueLimit(), -1),
			nextOfObject = tables.nextOfObject,
			fieldFirst = tables.fieldFirst,
			nextOfField = tables.nextOfField,
			repeated = false;
		tables.incomingCount.truncate(0);
		keyObjects.truncate(0);
		keyFields.truncate(0);
		nextOfObject.truncate(0);
		nextOfField.truncate(0);
		if (!Maps.isEmpty(fieldFirst))
			fieldFirst.clear();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch:
						return;
					case IrOpcode.FieldGet, IrOpcode.FieldSet if (plainObject(body.valueType(body.operand(row, 0)))):
						var object:Int = body.operand(row, 0), field = body.aux(row);
						if (tables.keyOf(object, field) >= 0)
							repeated = true;
						else {
							var key = keyObjects.length, sameName = fieldFirst.get(field);
							nextOfObject.push(objectFirst[object]);
							objectFirst[object] = key;
							nextOfField.push(sameName == null ? -1 : sameName);
							fieldFirst.set(field, key);
							keyObjects.push(object);
							keyFields.push(field);
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (!repeated || body.blockCount() < 2)
			return;
		var count = keyObjects.length,
			graph = pass.bodyGraph.reset(body),
			blockCount = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= blockCount)
				blockCount = body.blockId(block) + 1;
		var outgoing = tables.outgoingFields(blockCount);
		for (id in graph.order)
			outgoing[id].setEverything();
		var before = tables.before.reset(count),
			after = tables.after.reset(count),
			entry = body.blockId(0);
		function meet(id:Int, into:BodyFieldStates):Void {
			var count = graph.predecessorCount(id);
			if (id == entry || count == 0) {
				into.clear();
				return;
			}
			into.load(outgoing[graph.predecessor(id, 0)]);
			for (i in 1...count)
				into.intersect(outgoing[graph.predecessor(id, i)]);
		}
		// A block with a row that forgets every field leaves with what the rows after the last such one give: its state is made
		// once, from nothing. `resumeAt` is that row's successor, or -2 for a block that meets its predecessors.
		var resumeAt = IrPassScratch.filledInts(tables.resumeAt, blockCount, -2),
			dirty = IrPassScratch.filledBools(tables.dirty, blockCount, true),
			posOf = IrPassScratch.filledInts(tables.posOf, blockCount, -1),
			order = graph.order;
		for (pos in 0...order.length) {
			var id = order[pos];
			posOf[id] = pos;
			var block = graph.indexOf(id), row = body.firstRow(block);
			while (row >= 0) {
				if (forgetsFields(body, row, objects))
					resumeAt[id] = body.nextRow(row);
				row = body.nextRow(row);
			}
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (pos in 0...order.length) {
				var id = order[pos];
				if (!dirty[id])
					continue;
				dirty[id] = false;
				var block = graph.indexOf(id), resume = resumeAt[id], row = body.firstRow(block);
				if (resume != -2) {
					after.clear();
					row = resume;
				} else
					meet(id, after);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.FieldSet:
							if (after.everything)
								after.materializeEverything(count);
							var key = fieldFirst.get(body.aux(row)) ?? -1;
							while (key >= 0) {
								after.present[key] = false;
								key = nextOfField[key];
							}
						case IrOpcode.FieldGet if (!excludedFieldValue(body, body.output(row), objects)):
							if (after.everything)
								after.materializeEverything(count);
							var key = tables.keyOf(body.operand(row, 0), body.aux(row));
							if (key < 0)
								throw new InternalError('No field key for ${IrSymbol.at(body.aux(row)).name}');
							if (!after.present[key]) {
								after.present[key] = true;
								after.values[key] = body.output(row);
								after.active.push(key);
							}
						default:
					}
					row = body.nextRow(row);
				}
				after.compact();
				if (!after.matches(outgoing[id], count)) {
					after.storeInto(outgoing[id]);
					var term = body.terminatorRow(block);
					if (term >= 0) {
						var succCount = body.successorCount(term);
						for (s in 0...succCount) {
							var succ = body.successor(term, s);
							if (succ >= 0 && succ < blockCount && posOf[succ] >= 0 && resumeAt[succ] == -2) {
								dirty[succ] = true;
								if (posOf[succ] <= pos)
									changed = true;
							}
						}
					}
				}
			}
		}
		var starts = IrPassScratch.filledInts(tables.incomingStart, blockCount, 0),
			counts = IrPassScratch.filledInts(tables.incomingCount, blockCount, 0),
			keys = tables.incomingKeys,
			values = tables.incomingValues;
		keys.truncate(0);
		values.truncate(0);
		for (id in order) {
			meet(id, before);
			starts[id] = keys.length;
			if (!before.everything) {
				for (key in before.active) {
					var value = before.values[key];
					if (before.present[key] && value >= 0) {
						keys.push(key);
						values.push(value);
					}
				}
			}
			counts[id] = keys.length - starts[id];
		}
	}

	static function forgetsFields(body:IrBody, row:Int, objects:Null<IrObjectTable>):Bool
		return switch body.opcode(row) {
			case IrOpcode.FieldSet: excludedFieldValue(body, body.operand(row, 1), objects)
				|| !plainObject(body.valueType(body.operand(row, 0)));
			case IrOpcode.FieldGet: !plainObject(body.valueType(body.operand(row, 0)));
			case IrOpcode.ArraySet: !plainArray(body.valueType(body.operand(row, 0)))
				|| excludedFieldValue(body, body.operand(row, 2), objects);
			case IrOpcode.ArrayGet: !plainArray(body.valueType(body.operand(row, 0)));
			case IrOpcode.Call:
				var sym = body.symbol(row);
				!(sym.hasFlag(IrSymbol.FLAG_RECEIVER_CHECK | IrSymbol.FLAG_REFERENCE_IDENTITY
					| IrSymbol.FLAG_ALLOCATES_ARRAY | IrSymbol.FLAG_STRING_LENGTH | IrSymbol.FLAG_STRING_EQUAL)
					|| IrEffectQueries.isPureScalarMathCall(body, row, sym.name, false)
					|| IrEffectQueries.readsValueArray(sym)
					|| IrEffectQueries.isLengthPreservingRuntimeCall(sym.name)
					|| IrEffectQueries.isFieldPreservingArrayCall(sym.name));
			// A terminator is no instruction: it forgets nothing.
			case opcode if (opcode.isTerminator()): false;
			default: mayWriteMemory(body, row, false);
		};

	/**
	 * Unknown operations kill all facts. Dynamic arithmetic/comparisons can dispatch user code. Operands are resolved through the
	 * aliases when `resolved`.
	 */
	static function mayWriteMemory(body:IrBody, row:Int, resolved:Bool):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString,
				IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue, IrOpcode.TypeDescriptor,
				IrOpcode.StaticDataAddress, IrOpcode.PointerOffset,
				IrOpcode.MemoryLoad, IrOpcode.SpanGet, IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.IntToFloat,
				IrOpcode.IntToInt64,
				IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat, IrOpcode.UnsignedToFloat,
				IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.ToDyn, IrOpcode.SafeCast, IrOpcode.ToVirtual,
				IrOpcode.Upcast, IrOpcode.ExactCast, IrOpcode.ClassId, IrOpcode.ExactTypeTest,
				IrOpcode.StaticClosure, IrOpcode.InstanceClosure, IrOpcode.MakeEnum, IrOpcode.GlobalGet,
				IrOpcode.GlobalSet, IrOpcode.StructureGet, IrOpcode.ArraySize, IrOpcode.EnumIndex,
				IrOpcode.EnumField: false;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitOr,
				IrOpcode.BitXor, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedDiv,
				IrOpcode.UnsignedMod: !primitiveOperand(body, row, 0, resolved)
				|| !primitiveOperand(body, row, 1, resolved);
			case IrOpcode.Equal: !IrEffectQueries.isPureEqual(body, row, resolved);
			// A terminator ends the block's facts' walk; it writes nothing the walk could still see.
			case opcode if (opcode.isTerminator()): false;
			default: true;
		};

	/** `haxeon_runtime` helpers that never mutate existing array elements or Haxe object fields. */
	static function isArrayPreservingRuntimeCall(name:String):Bool
		return IrEffectQueries.isLengthPreservingRuntimeCall(name)
			|| (StringTools.startsWith(name, "__array_")
			&& (StringTools.startsWith(name, "__array_copy_")
			|| StringTools.startsWith(name, "__array_slice_")
			|| StringTools.startsWith(name, "__array_concat_")
			|| StringTools.startsWith(name, "__array_get_")));

	static function primitiveOperand(body:IrBody, row:Int, index:Int, resolved:Bool):Bool {
		var value = body.operand(row, index);
		return IrEffectQueries.isScalar(body.valueType(resolved ? body.resolve(value) : value));
	}

	static function plainObject(type:IrType):Bool
		return switch type {
			case Obj(_): true;
			default: false;
		};

	static function plainArray(type:IrType):Bool
		return switch type {
			case Array(_): true;
			default: false;
		};

	static inline function excludedFieldValue(body:IrBody, value:IrValueId, objects:Null<IrObjectTable>):Bool
		return switch body.valueType(value) {
			case Obj(_): var descriptor = objects == null ? null : objects.getById(body.valueSymbolId(value));
				descriptor == null || descriptor.isValue;
			default: false;
		};
}

/**
 * A block's outgoing available fields, stored compactly: the present keys and their values (-1 for the analysis top), or every
 * key with the top value, the state every block starts from. Each block has its own, refilled as the analysis goes.
 */
private class BodyBlockFields {
	public var everything = true;

	public final keys:Array<Int> = [];
	public final values:Array<Int> = [];

	public function new() {}

	public function setEverything():Void {
		everything = true;
		keys.truncate(0);
		values.truncate(0);
	}
}

/**
 * The available-field state being computed at one program point, one slot per field key of the function: either `everything`
 * (every key implicitly present with top value -1), or sparse `active` listing the distinct keys whose `present[key]` is true.
 */
private class BodyFieldStates {
	public var everything = false;
	public final present:Array<Bool> = [];
	public final values:Array<Int> = [];
	public final active:Array<Int> = [];

	final marks:Array<Int> = [];
	final marked:Array<Int> = [];
	var generation = 0;

	public function new() {}

	public function reset(count:Int):BodyFieldStates {
		everything = false;
		active.truncate(0);
		IrPassScratch.filledBools(present, count, false);
		IrPassScratch.filledInts(marks, count, 0);
		IrPassScratch.filledInts(values, count, -1);
		IrPassScratch.filledInts(marked, count, -1);
		return this;
	}

	public function clear():Void {
		everything = false;
		for (key in active)
			present[key] = false;
		active.truncate(0);
	}

	public function materializeEverything(count:Int):Void {
		everything = false;
		active.truncate(0);
		for (key in 0...count) {
			present[key] = true;
			values[key] = -1;
			active.push(key);
		}
	}

	public function compact():Void {
		if (everything)
			return;
		var kept = 0;
		for (i in 0...active.length) {
			var key = active[i];
			if (present[key])
				active[kept++] = key;
		}
		active.truncate(kept);
	}

	public function load(fields:Null<BodyBlockFields>):Void {
		clear();
		if (fields != null && fields.everything) {
			everything = true;
			return;
		}
		if (fields != null)
			for (index in 0...fields.keys.length) {
				var key = fields.keys[index];
				present[key] = true;
				values[key] = fields.values[index];
				active.push(key);
			}
	}

	public function intersect(fields:Null<BodyBlockFields>):Void {
		if (fields != null && fields.everything)
			return;
		if (everything) {
			load(fields);
			return;
		}
		if (active.length == 0)
			return;
		if (fields == null || fields.keys.length == 0) {
			clear();
			return;
		}
		generation++;
		for (index in 0...fields.keys.length) {
			var key = fields.keys[index];
			marks[key] = generation;
			marked[key] = fields.values[index];
		}
		var kept = 0;
		for (i in 0...active.length) {
			var key = active[i];
			if (!present[key])
				continue;
			if (marks[key] != generation) {
				present[key] = false;
				continue;
			}
			var mine = values[key], theirs = marked[key];
			if (mine < 0) {
				values[key] = theirs;
				active[kept++] = key;
			} else if (theirs >= 0 && mine != theirs) {
				present[key] = false;
			} else {
				active[kept++] = key;
			}
		}
		active.truncate(kept);
	}

	public function matches(fields:BodyBlockFields, totalCount:Int):Bool {
		if (everything)
			return fields.everything;
		if (fields.everything) {
			if (active.length != totalCount)
				return false;
			for (key in active)
				if (values[key] >= 0)
					return false;
			return true;
		}
		if (active.length != fields.keys.length)
			return false;
		for (index in 0...fields.keys.length) {
			var key = fields.keys[index], mine = values[key], theirs = fields.values[index];
			if (!present[key] || mine != theirs)
				return false;
		}
		return true;
	}

	public function storeInto(fields:BodyBlockFields):Void {
		fields.everything = everything;
		fields.keys.truncate(0);
		fields.values.truncate(0);
		if (!everything)
			for (key in active) {
				fields.keys.push(key);
				fields.values.push(values[key]);
			}
	}
}

/** The tables of `IrBodyLoadStoreForwarding`, kept from one function to the next (`IrPassScratch.bodyLoadStore`). */
@:allow(compiler.ir.passes.cleanup.IrBodyLoadStoreForwarding)
class IrBodyLoadStoreScratch {
	final initialized = new IrValueMarks();
	final constants = new IrValueMarks();
	final constantValues:Array<Int> = [];
	final fieldObjects:Array<Int> = [];
	final fieldNames:Array<Int> = [];
	final fieldValues:Array<Int> = [];
	final elementArrays:Array<Int> = [];
	final elementConstant:Array<Bool> = [];
	final elementIndices:Array<Int> = [];
	final elementValues:Array<Int> = [];
	final keyObjects:Array<Int> = [];
	final keyFields:Array<Int> = [];

	/**
	 * The keys as chains: by object value id its latest key, and by key the one before it on the same object; by field symbol
	 * its latest key, and by key the one before it with the same field.
	 */
	final objectFirst:Array<Int> = [];

	final nextOfObject:Array<Int> = [];
	final fieldFirst:Map<Int, Int> = [];
	final nextOfField:Array<Int> = [];

	/** The key of `field` on `object`, or -1: an object's keys are few, so its chain is walked. */
	function keyOf(object:Int, field:Int):Int {
		var key = objectFirst[object];
		while (key >= 0 && keyFields[key] != field)
			key = nextOfObject[key];
		return key;
	}
	final incomingStart:Array<Int> = [];
	final incomingCount:Array<Int> = [];
	final incomingKeys:Array<Int> = [];
	final incomingValues:Array<Int> = [];
	final outgoing:Array<BodyBlockFields> = [];
	final resumeAt:Array<Int> = [];
	final dirty:Array<Bool> = [];
	final posOf:Array<Int> = [];
	final before = new BodyFieldStates();
	final after = new BodyFieldStates();

	public function new() {}

	function forgetAll():Void {
		fieldObjects.truncate(0);
		fieldNames.truncate(0);
		fieldValues.truncate(0);
		resizeElements(0);
	}

	inline function forgetElements():Void
		resizeElements(0);

	inline function pushField(object:Int, field:Int, value:Int):Void {
		fieldObjects.push(object);
		fieldNames.push(field);
		fieldValues.push(value);
	}

	inline function pushElement(array:Int, constant:Bool, index:Int, value:Int):Void {
		elementArrays.push(array);
		elementConstant.push(constant);
		elementIndices.push(index);
		elementValues.push(value);
	}

	/** Drops the facts about `field` of `object`, or of every object when `object` is -1, keeping the others in order. */
	function dropFields(object:Int, field:Int):Void {
		var kept = 0;
		for (index in 0...fieldObjects.length)
			if (fieldNames[index] != field || (object >= 0 && fieldObjects[index] != object)) {
				fieldObjects[kept] = fieldObjects[index];
				fieldNames[kept] = fieldNames[index];
				fieldValues[kept] = fieldValues[index];
				kept++;
			}
		fieldObjects.resize(kept);
		fieldNames.resize(kept);
		fieldValues.resize(kept);
	}

	/** After a store to `array[key]`: keeps the same array's elements at other constant indices and arrays of other types. */
	function dropAliasedElements(body:IrBody, array:Int, constant:Bool, key:Int, arrayType:Int):Void {
		var kept = 0;
		for (index in 0...elementArrays.length)
			if (elementArrays[index] == array ? constant && elementConstant[index]
				&& elementIndices[index] != key : body.valueTypeId(IrValueId.of(elementArrays[index])) != arrayType)
				keepElement(index, kept++);
		resizeElements(kept);
	}

	function dropElement(array:Int, constant:Bool, key:Int):Void {
		var kept = 0;
		for (index in 0...elementArrays.length)
			if (elementArrays[index] != array || elementConstant[index] != constant || elementIndices[index] != key)
				keepElement(index, kept++);
		resizeElements(kept);
	}

	inline function keepElement(from:Int, to:Int):Void {
		elementArrays[to] = elementArrays[from];
		elementConstant[to] = elementConstant[from];
		elementIndices[to] = elementIndices[from];
		elementValues[to] = elementValues[from];
	}

	inline function resizeElements(count:Int):Void {
		elementArrays.resize(count);
		elementConstant.resize(count);
		elementIndices.resize(count);
		elementValues.resize(count);
	}

	function outgoingFields(count:Int):Array<BodyBlockFields> {
		while (outgoing.length < count)
			outgoing.push(new BodyBlockFields());
		return outgoing;
	}
}
