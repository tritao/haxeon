package compiler.backend.hl.lower;

import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.lower.HlLower;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import runtime.ValueText;

/** Object and enum layout: fields, constructors and field reads. */
@:allow(compiler.backend.hl.lower)
class HlObjectLower {
	static function objectTypeReady(lower:HlLower, type:IrType):Bool
		return switch type {
			case Obj(nameSym):
				var name = nameSym.name();
				lower.objectTypeIndices.exists(name) || lower.symbols.hasType('obj:$name');
			case Function(arguments, result):
				var ready = objectTypeReady(lower, result);
				for (argument in arguments)
					if (!objectTypeReady(lower, argument))
						ready = false;
				ready;
			default: true;
		};

	/** The shape of the structure value `object`: the name of its record. */
	static function structureShape(lower:HlLower, object:IrValueId):String
		return switch lower.requireBody().valueType(object) {
			case Structure(shapeSym): shapeSym.name();
			default: throw new InternalError('IR value ${(object : Int)} is not a structure');
		};

	static function lowerFieldGet(lower:HlLower, row:Int, output:IrValueId, registers:Array<Int>,
			registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void {
		var body = lower.requireBody();
		var object = body.operand(row, 0),
			fieldSym = body.symbol(row),
			fieldName = fieldSym.name,
			local = lower.scratch.scalarLocals.get(object);
		if (local != null) {
			var source:Int = cast local.fields.get(fieldName);
			instructions.emit(HlOp.Move, HlSymbolLower.defineRegister(lower, output, registers, registerTypes), source);
			return;
		}
		var objectType = body.valueType(object),
			outputType = body.valueType(output),
			destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes),
			nativeLayout = objectFieldNativeLayout(lower, objectType, object, fieldName),
			storageType = HlSymbolLower.internNativeStorage(lower, outputType, nativeLayout);
		if (outputType.match(I64) && storageType != null && HlSymbolLower.narrowerThanRegister(outputType,
			nativeLayout)) {
			var stored = HlSymbolLower.temporaryRegisterType(lower, storageType, registerTypes);
			instructions.emit(HlOp.FieldGet, stored, HlSymbolLower.requireRegister(lower, object, registers),
				requireObjectField(lower, objectType, object, fieldSym));
			instructions.emit(HlOp.ToInt, destination, stored);
			if (nativeLayout != null && !nativeLayout.signed) {
				var shift = HlSymbolLower.temporaryRegister(lower, IrType.I32, registerTypes);
				instructions.emit(HlOp.LoadInt, shift, HlSymbolLower.internInt(lower, 32));
				instructions.emit(HlOp.ShiftLeft, destination, destination, shift);
				instructions.emit(HlOp.UnsignedShiftRight, destination, destination, shift);
			}
		} else
			instructions.emit(HlOp.FieldGet, destination, HlSymbolLower.requireRegister(lower, object, registers),
				requireObjectField(lower, objectType, object, fieldSym));
		// A byte or short field reads at its width, sign-extended when its type is flavored signed: the runtime widens it.
	}

	/**
	 * The type index of object `name`. An object the program no longer has can still be named by a function the module keeps
	 * for the running program's closures (`HlModuleAssembler.dropGuards`), such as a lambda an edit deleted or whose captures
	 * changed, with its environment. A resident session reuses that function's lowered code, but a resumed one lowers it again
	 * from its IR, so such an object resolves to the type the running module has (`publishedObjectType`).
	 */
	static function requireObjectType(lower:HlLower, name:String, ?id:SymbolId):Int {
		var byId = lower.objectTypeIndicesById;
		var index = id != null && !id.isNone() && byId != null ? byId.get(id) : lower.objectTypeIndices.get(name);
		if (index == null)
			index = publishedObjectType(lower, name);
		if (index == null)
			throw new HlMissingEntity('Unknown IR object "$name"');
		var reqLog = lower.requestLog;
		if (reqLog != null)
			reqLog.recordType(IrTypeIds.id(IrType.Obj(SymbolTable.intern(name))), index);
		var keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordType(IrTypeIds.id(IrType.Obj(SymbolTable.intern(name))), index, keys,
				lower.recordedAnswers);
		return index;
	}

	/** The published type index of object `name` when the program does not declare it, else null (see `requireObjectType`). */
	static function publishedObjectType(lower:HlLower, name:String):Null<Int> {
		if (lower.view.shape(name) != null)
			return null;
		var published = lower.symbols.objectDefinition(name);
		return published == null ? null : published.index;
	}

	/** HashLink's index of field `name` in published object `typeName`, declared by it or one of its published bases. */
	static function publishedFieldIndex(lower:HlLower, typeName:String, name:String):Null<{index:Int, owner:String}> {
		var owner:Null<String> = typeName;
		while (owner != null) {
			var index = lower.symbols.objectFieldIndex(owner, name),
				published = lower.symbols.objectDefinition(owner);
			if (index != null)
				return {index: index, owner: owner};
			owner = published == null ? null : switch published.definition {
				case Object(_, base, _, _, _, _, _, _) if (base >= 0):
					switch lower.symbols.types[base] {
						case Object(baseName, _, _, _, _, _, _, _): lower.symbols.string(baseName);
						default: null;
					}
				default: null;
			};
		}
		return null;
	}

	static function requireEnumConstructor(lower:HlLower, typeName:String, type:IrType, constructor:Int,
			?id:SymbolId):Int {
		var name = switch type {
			case Enum(valueSym): valueSym.name();
			default: throw new InternalError('IR value is not an enum');
		};
		if (name != typeName)
			throw new InternalError('IR enum constructor type mismatch');
		var byId = lower.enumTypeIndicesById;
		var known = id != null && !id.isNone() && byId != null ? byId.exists(id) : lower.enumTypeIndices.exists(name);
		if (!known)
			throw new InternalError('Unknown IR enum "$name"');
		if (constructor < 0)
			throw new InternalError('Invalid IR enum constructor $constructor');
		return constructor;
	}

	static function requireObjectField(lower:HlLower, objectType:IrType, object:IrValueId, fieldSym:IrSymbol):Int {
		var typeName = switch objectType {
			case Obj(valueSym): valueSym.name();
			default: throw new InternalError('IR value ${(object : Int)} is not an object');
		};
		return requireObjectFieldByType(lower, lower.requireBody().valueSymbolId(object), typeName, fieldSym);
	}

	/**
	 * The field's index in the type this build publishes. A live patch keeps every field where the running module has it,
	 * moves none, and gives added ones reserved slots, so the index comes from the type, not from the field's position in
	 * the IR: the IR declares the field's owner, the type its slot.
	 */
	static function requireObjectFieldByType(lower:HlLower, typeId:SymbolId, typeName:String, fieldSym:IrSymbol):Int {
		var name = fieldSym.name,
			fieldId = fieldSym.id,
			byField = lower.fieldSlots.get(typeId),
			cached = byField == null ? null : byField.get(fieldId);
		if (cached != null) {
			var reqLog = lower.requestLog;
			if (reqLog != null)
				reqLog.recordFieldSlot(cached.owner, name, cached.index);
			var keys = lower.recordedKeys;
			if (keys != null)
				lower.requestKeys.recordFieldSlot(cached.owner, name, cached.index, keys, lower.recordedAnswers);
			return cached.index;
		}
		var owner = typeName, ownerId = typeId;
		while (true) {
			var descriptor = lower.view.shapeById(ownerId);
			if (descriptor == null) {
				// An object only a function the program no longer has names: its fields are where the running module has them.
				var published:Null<{index:Int, owner:String}> = null;
				if (owner == typeName && publishedObjectType(lower, typeName) != null)
					published = publishedFieldIndex(lower, typeName, name);
				if (published != null) {
					if (byField == null) {
						byField = [];
						lower.fieldSlots.set(typeId, byField);
					}
					byField.set(fieldId, published);
					var reqLog = lower.requestLog;
					if (reqLog != null)
						reqLog.recordFieldSlot(published.owner, name, published.index);
					var keys = lower.recordedKeys;
					if (keys != null)
						lower.requestKeys.recordFieldSlot(published.owner, name, published.index, keys,
							lower.recordedAnswers);
					return published.index;
				}
				throw new HlMissingEntity('Unknown IR object "$owner"');
			}
			if (lower.view.field(ownerId, name) != null)
				break;
			if (descriptor.base == null)
				throw new HlMissingEntity('Unknown IR field "$typeName.$name"');
			owner = ValueText.of(descriptor.base);
			ownerId = SymbolTable.intern(owner);
		}
		var index = lower.symbols.objectFieldIndex(owner, name);
		if (index == null)
			throw new InternalError('IR field "$owner.$name" has no slot in its HashLink type');
		var resolved:Int = index;
		if (byField == null) {
			byField = [];
			lower.fieldSlots.set(typeId, byField);
		}
		byField.set(fieldId, {index: resolved, owner: owner});
		var reqLog = lower.requestLog;
		if (reqLog != null)
			reqLog.recordFieldSlot(owner, name, resolved);
		var keys = lower.recordedKeys;
		if (keys != null)
			lower.requestKeys.recordFieldSlot(owner, name, resolved, keys, lower.recordedAnswers);
		return resolved;
	}

	static function objectFieldNativeLayout(lower:HlLower, objectType:IrType, object:IrValueId,
			name:String):Null<compiler.ir.Ir.IrScalarStorage> {
		var typeName = switch objectType {
			case Obj(valueSym): valueSym.name();
			default: return null;
		};
		return objectFieldNativeLayoutForType(lower, typeName, name, lower.requireBody().valueSymbolId(object));
	}

	static function objectFieldNativeLayoutForType(lower:HlLower, typeName:String, name:String,
			?typeId:SymbolId):Null<compiler.ir.Ir.IrScalarStorage> {
		var id = typeId ?? SymbolTable.intern(typeName), descriptor = lower.view.shapeById(id);
		if (descriptor == null)
			return null;
		var field = lower.view.field(id, name);
		if (field != null)
			return compiler.ir.IrFieldStorage.scalar(field.type, field.nativeLayout);
		return descriptor.base == null
			? null : objectFieldNativeLayoutForType(lower, ValueText.of(descriptor.base), name);
	}

	/** Whether `name`, the type of `value`, is a value object: one other objects hold inline, not a reference. */
	static function isValueObject(lower:HlLower, value:IrValueId, name:String):Bool {
		var descriptor = lower.view.shapeById(lower.requireBody().valueSymbolId(value));
		return descriptor != null && descriptor.isValue;
	}
}
