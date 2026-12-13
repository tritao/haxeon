package compiler.ir.passes.cleanup;

import compiler.core.Maps;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrPassScratch.IrValueMarks;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFieldStorage;
import compiler.ir.passes.scalars.IrScalarWordBits;
import compiler.ir.passes.scalars.IrStoreNormalization;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.names.IrReceiverCheck;
import compiler.ir.names.IrReferenceIdentity;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrValueId;
import compiler.core.InternalError;
import compiler.ir.model.Ir;

/**
 * Cross-block field and block-local array reload elimination, on a body in place.
 * Also skips redundant default initialization on fresh reference objects.
 * Runtime array-cast checks enforce concrete storage types; differently typed arrays cannot alias
 * the same elements. Erased dynamic array accesses use calls, which invalidate all known loads.
 * Object layouts distinguish managed reference fields from inline values and native storage.
 */
@:nullSafety(Strict)
class IrLoadStoreForwarding {
	/**
	 * Unlinks forwarded loads and aliases their outputs to known values. Returns true if any load or
	 * redundant default initializer was removed.
	 */
	public static function runBody(body:IrBody, objects:Null<IrObjectTable>, scratch:IrPassScratch):Bool
		return IrBodyLoadStoreForwarding.run(body, objects, scratch);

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
				case Obj(value): objects.get(value);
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
@:nullSafety(Strict)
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
							|| isPureScalarMathCall(body, row, sym.name, true)) {
							// Pure non-escaping runtime helper: preserves fields, array elements, and fresh object.
						} else if (sym.hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY)
							|| readsValueArray(sym)
							|| isArrayPreservingRuntimeCall(sym.name)) {
							fresh = -1;
						} else if (isFieldPreservingArrayCall(sym.name)) {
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
				case Obj(target):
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
		var resumeAt = IrPassScratch.filledInts(tables.resumeAt, blockCount, -2), settled = tables.settled;
		settled.clear();
		for (id in graph.order) {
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
			for (id in graph.order) {
				var block = graph.indexOf(id), resume = resumeAt[id], row = body.firstRow(block);
				if (resume != -2) {
					if (!settled.add(id))
						continue;
					after.clear();
					row = resume;
				} else
					meet(id, after);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.FieldSet:
							var key = fieldFirst.get(body.aux(row)) ?? -1;
							while (key >= 0) {
								after.present[key] = false;
								key = nextOfField[key];
							}
						case IrOpcode.FieldGet if (!excludedFieldValue(body, body.output(row), objects)):
							var key = tables.keyOf(body.operand(row, 0), body.aux(row));
							if (key < 0)
								throw new InternalError('No field key for ${IrSymbol.at(body.aux(row)).name}');
							if (!after.present[key]) {
								after.present[key] = true;
								after.values[key] = body.output(row);
							}
						default:
					}
					row = body.nextRow(row);
				}
				if (!after.matches(outgoing[id])) {
					after.storeInto(outgoing[id]);
					changed = true;
				}
			}
		}
		var starts = IrPassScratch.filledInts(tables.incomingStart, blockCount, 0),
			counts = IrPassScratch.filledInts(tables.incomingCount, blockCount, 0),
			keys = tables.incomingKeys,
			values = tables.incomingValues;
		keys.truncate(0);
		values.truncate(0);
		for (id in graph.order) {
			meet(id, before);
			starts[id] = keys.length;
			for (key in 0...count) {
				var value = before.values[key];
				if (before.present[key] && value >= 0) {
					keys.push(key);
					values.push(value);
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
					|| isPureScalarMathCall(body, row, sym.name, false)
					|| readsValueArray(sym)
					|| isLengthPreservingRuntimeCall(sym.name)
					|| isFieldPreservingArrayCall(sym.name));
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
			case IrOpcode.Equal: !isPureEqual(body, row, resolved);
			// A terminator ends the block's facts' walk; it writes nothing the walk could still see.
			case opcode if (opcode.isTerminator()): false;
			default: true;
		};

	static inline function isConstNull(body:IrBody, value:IrValueId, resolved:Bool):Bool {
		var v = resolved ? body.resolve(value) : value;
		var def = body.definingRow(v);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstNull;
	}

	/** Whether `IrOpcode.Equal` between values of `type` cannot invoke user code (`__compare` / `hl_dyn_compare`). */
	static function isPureEqualType(type:IrType):Bool
		return switch type {
			case F64, F32, I32, I64, Bool, EnumTag(_), Bytes, ManagedBytes, RawPtr, TypeRef, Array(_), Enum(_): true;
			case Nullable(inner):
				switch inner {
					case F64, F32, I32, I64, Bool, EnumTag(_), Bytes, ManagedBytes, RawPtr, TypeRef, Array(_),
						Enum(_): true;
					default: false;
				}
			default: false;
		};

	static function isPureEqual(body:IrBody, row:Int, resolved:Bool):Bool {
		if (body.operandCount(row) != 2)
			return false;
		var a = body.operand(row, 0), b = body.operand(row, 1);
		if (isConstNull(body, a, resolved) || isConstNull(body, b, resolved))
			return true;
		var ra = resolved ? body.resolve(a) : a;
		var rb = resolved ? body.resolve(b) : b;
		return isPureEqualType(body.valueType(ra)) && isPureEqualType(body.valueType(rb));
	}

	static function isPureScalarMathCall(body:IrBody, row:Int, name:String, resolved:Bool):Bool {
		switch name {
			case "__math_sqrt", "__math_abs", "__math_floor", "__math_ceil", "__math_min", "__math_max",
				"__math_is_finite", "__math_is_nan", "__math_fmod", "__std_int_f64":
				var out = body.output(row);
				if (out.exists() && !primitive(body.valueType(out)))
					return false;
				for (i in 0...body.operandCount(row))
					if (!primitiveOperand(body, row, i, resolved))
						return false;
				return true;
			default:
				return false;
		}
	}

	static function isLengthPreservingRuntimeCall(name:String):Bool {
		if (name.length < 7 || StringTools.fastCodeAt(name, 0) != 95 || StringTools.fastCodeAt(name, 1) != 95)
			return false;
		if (StringTools.startsWith(name, "__string_"))
			return switch name {
				case "__string_length", "__string_equal", "__string_compare_full", "__string_hash",
					"__string_index_of", "__string_index_of_from", "__string_last_index_of",
					"__string_last_index_of_from", "__string_substring", "__string_substr", "__string_byte_slice",
					"__string_from_char_code", "__string_char_at", "__string_char_code_at", "__string_concat",
					"__string_concat3", "__string_concat4", "__string_concat5", "__string_concat6",
					"__string_concat7", "__string_concat8", "__string_from_int", "__string_from_f64",
					"__string_to_lower_case", "__string_to_upper_case", "__string_ltrim", "__string_rtrim",
					"__string_trim", "__string_replace", "__string_split", "__string_from_bytes", "__string_bytes",
					"__string_buffer_new", "__string_buffer_add", "__string_buffer_add_char",
					"__string_buffer_add_sub", "__string_buffer_to_string", "__string_buffer_length":
					true;
				default:
					false;
			};
		if (StringTools.startsWith(name, "__bytes_"))
			return switch name {
				case "__bytes_length", "__bytes_get", "__bytes_get_data", "__bytes_get_i32", "__bytes_get_float",
					"__bytes_get_double", "__bytes_try_set", "__bytes_try_set_i32", "__bytes_try_set_float",
					"__bytes_try_set_double", "__bytes_try_blit", "__bytes_compare", "__bytes_to_string",
					"__bytes_alloc", "__bytes_of_string", "__bytes_sub", "__bytes_get_string", "__bytes_of_data":
					true;
				default:
					false;
			};
		return StringTools.startsWith(name, "__map_");
	}

	/** `haxeon_runtime` helpers that never mutate existing array elements or Haxe object fields. */
	static function isArrayPreservingRuntimeCall(name:String):Bool
		return isLengthPreservingRuntimeCall(name)
			|| (StringTools.startsWith(name, "__array_")
			&& (StringTools.startsWith(name, "__array_copy_")
			|| StringTools.startsWith(name, "__array_slice_")
			|| StringTools.startsWith(name, "__array_concat_")
			|| StringTools.startsWith(name, "__array_get_")));

	/** `haxeon_runtime` array helpers that may mutate array storage/length, but never Haxe object fields. */
	static function isFieldPreservingArrayCall(name:String):Bool {
		if (!StringTools.startsWith(name, "__array_"))
			return false;
		return StringTools.startsWith(name, "__array_push_")
			|| StringTools.startsWith(name, "__array_pop_")
			|| StringTools.startsWith(name, "__array_resize_")
			|| StringTools.startsWith(name, "__array_copy_")
			|| StringTools.startsWith(name, "__array_slice_")
			|| StringTools.startsWith(name, "__array_concat_")
			|| StringTools.startsWith(name, "__array_splice_")
			|| StringTools.startsWith(name, "__array_shift_")
			|| StringTools.startsWith(name, "__array_unshift_")
			|| StringTools.startsWith(name, "__array_reverse_")
			|| StringTools.startsWith(name, "__array_insert_")
			|| StringTools.startsWith(name, "__array_get_")
			|| StringTools.startsWith(name, "__array_set_");
	}

	static function readsValueArray(sym:compiler.ir.model.IrSymbol):Bool {
		if (IrScalarWordBits.isTransport(sym.intrinsic()))
			return true;
		var name = sym.name;
		return StringTools.startsWith(name, "__value_array_read_") || name == "__value_array_validate"
			|| name == "__value_array_check_index" || name == "__value_array_is_initialized";
	}

	static function primitiveOperand(body:IrBody, row:Int, index:Int, resolved:Bool):Bool {
		var value = body.operand(row, index);
		return primitive(body.valueType(resolved ? body.resolve(value) : value));
	}

	static function primitive(type:IrType):Bool
		return switch type {
			case I32, I64, F32, F64, Bool, EnumTag(_): true;
			default: false;
		};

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
@:nullSafety(Strict)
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
 * The available-field state being computed at one program point, one slot per field key of the function: a key is absent,
 * present with -1 (the analysis top), or present with its value id. A function keeps only a few of these.
 */
@:nullSafety(Strict)
private class BodyFieldStates {
	public final present:Array<Bool> = [];
	public final values:Array<Int> = [];

	final marks:Array<Int> = [];
	final marked:Array<Int> = [];
	var generation = 0;

	public function new() {}

	public function reset(count:Int):BodyFieldStates {
		IrPassScratch.filledBools(present, count, false);
		IrPassScratch.filledInts(marks, count, 0);
		IrPassScratch.filledInts(values, count, -1);
		IrPassScratch.filledInts(marked, count, -1);
		return this;
	}

	public function clear():Void
		for (key in 0...present.length)
			present[key] = false;

	public function load(fields:Null<BodyBlockFields>):Void {
		if (fields != null && fields.everything) {
			for (key in 0...present.length) {
				present[key] = true;
				values[key] = -1;
			}
			return;
		}
		clear();
		if (fields != null)
			for (index in 0...fields.keys.length) {
				var key = fields.keys[index];
				present[key] = true;
				values[key] = fields.values[index];
			}
	}

	public function intersect(fields:Null<BodyBlockFields>):Void {
		if (fields != null && fields.everything)
			return;
		generation++;
		if (fields != null)
			for (index in 0...fields.keys.length) {
				var key = fields.keys[index];
				marks[key] = generation;
				marked[key] = fields.values[index];
			}
		for (key in 0...present.length) {
			if (!present[key])
				continue;
			if (marks[key] != generation) {
				present[key] = false;
				continue;
			}
			var mine = values[key], theirs = marked[key];
			if (mine < 0)
				values[key] = theirs;
			else if (theirs >= 0 && mine != theirs)
				present[key] = false;
		}
	}

	public function matches(fields:BodyBlockFields):Bool {
		if (fields.everything) {
			for (key in 0...present.length)
				if (!present[key] || values[key] >= 0)
					return false;
			return true;
		}
		var count = 0;
		for (key in 0...present.length)
			if (present[key])
				count++;
		if (count != fields.keys.length)
			return false;
		for (index in 0...fields.keys.length) {
			var key = fields.keys[index], mine = values[key], theirs = fields.values[index];
			if (!present[key] || mine != theirs)
				return false;
		}
		return true;
	}

	public function storeInto(fields:BodyBlockFields):Void {
		fields.everything = false;
		fields.keys.truncate(0);
		fields.values.truncate(0);
		for (key in 0...present.length)
			if (present[key]) {
				fields.keys.push(key);
				fields.values.push(values[key]);
			}
	}
}

/** The tables of `IrBodyLoadStoreForwarding`, kept from one function to the next (`IrPassScratch.bodyLoadStore`). */
@:allow(compiler.ir.passes.cleanup.IrBodyLoadStoreForwarding)
@:nullSafety(Strict)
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
	final settled = new IrValueMarks();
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
			if (fieldNames[index] != field || object >= 0 && fieldObjects[index] != object) {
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
