package compiler.ir.gen;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrInstructions;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.ir.model.IrFunction;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.runtime.RuntimeType;
import compiler.types.TypedAst.TypedLocal;
import compiler.ir.model.IrSsaVariables.IrLocalTypes;
import compiler.ir.model.IrBlockId;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.Ir.IrType;
import compiler.core.StdlibNames;

/** Resolved key and value types of a map operation being lowered. */
typedef MapTypes = {
	final key:CompilerType;
	final value:CompilerType;
}

/**
 * The locals of a walk over a map: the map, the walk record, the end of the entries the walk visits, the next position
 * to look at, and the current entry.
 */
typedef MapWalkLocals = {
	final map:TypedLocal;
	final record:TypedLocal;
	final end:TypedLocal;
	final position:TypedLocal;
	final entry:TypedLocal;
}


/** Map allocation, lookup/mutation, key/value boxing, and map-walk iteration lowering (ADR 0029). */
@:allow(compiler.ir.gen)
@:nullSafety(Strict)
class IrMapLowering {
	/** The IR type of a loop's walk record over a map (ADR 0029). */
	static final MAP_WALK_TYPE:IrType = Abstract(RuntimeType.MAP_WALK);

	/** Consume the source Map representation selected by the typer. */
	static function isSpecializedMap(gen:IrGenerator, key:CompilerType, value:CompilerType):Bool
		return gen.ownerAlias(TMap(key, value)) != null;

	static function specializedMapOwner(gen:IrGenerator, key:CompilerType, value:CompilerType):String {
		var owner = gen.ownerAlias(TMap(key, value));
		if (owner == null)
			throw new InternalError('Missing specialized generic map owner for $key -> $value');
		return owner;
	}

	/**
	 * The value type a specialized map's owner stores entries as: a `HashMap` holds a value that is not a scalar or a value
	 * class as a `runtime.SharedReference` (`RuntimeType.mapStoredValue`), which an entry is cast from where it is read
	 * (`readStoredValue`) and to where it is written; an `ObjectMap` holds its values as they are.
	 */
	static function storedValue(gen:IrGenerator, key:CompilerType, value:CompilerType):CompilerType
		return compiler.semantic.GeneratedNames.specializedFunction(specializedMapOwner(gen, key, value))
			== compiler.semantic.GeneratedNames.ownerOrigin(StdlibNames.OBJECT_MAP)
			? value : RuntimeType.mapStoredValue(value,
			type -> switch type {
				case TInstance(NominalKind.Class, name, _): gen.facts.valueClassIds.exists(name.symbol);
				default: false;
			});

	/**
	 * An entry a specialized map gave as the type it stores it as, as `target`. Every entry a map holds was written as its
	 * value type, so a reference held as a `SharedReference` is itself as that type: the cast is proven
	 * (`IrBuilder.provenCast`), as a `@:generic` class's shared member reads are.
	 */
	static function readStoredValue(gen:IrGenerator, builder:IrBuilder, stored:IrValue, target:IrType):IrValue
		return stored.type.match(Dyn | SharedRef)
			&& IrBodyLowering.provenReference(gen, target) ? builder.provenCast(stored, target)
			: gen.abiBoundaryCast(builder, stored, target);

	static function lowerMapGet(gen:IrGenerator, builder:IrBuilder, localTypes:IrLocalTypes, map:IrValue,
			key:IrValue,
			keyType:CompilerType, valueType:CompilerType,
			?resultType:CompilerType):IrValue {
		if (isSpecializedMap(gen, keyType, valueType)) {
			var nullable =
				gen.lowerType(compiler.types.typing.calls.BuiltinMethodCalls.nullableMapValue(storedValue(gen,
				keyType, valueType))),
				result = lowerSpecializedMapCall(gen, builder, map, "get", [lowerMapKey(gen, builder, key, keyType)],
					keyType,
					valueType, nullable),
				target = gen.lowerType(resultType == null ? valueType : resultType);
			return readStoredValue(gen, builder, result, target);
		}
		var name = RuntimeType.requireMapName(keyType, valueType),
			target = gen.lowerType(resultType == null ? valueType : resultType);
		if (RuntimeType.hasScalarValues(name))
			return lowerScalarMapGet(gen, builder, localTypes, name, map, lowerMapKey(gen, builder, key, keyType),
				target);
		// A target whose value classes have no header stores them boxed (`IrTargetLowering`).
		return gen.abiBoundaryCast(builder,
			builder.call('__${name}_get', [map, lowerMapKey(gen, builder, key, keyType)],
			Dyn), target);
	}

	/**
	 * A lookup in a map of scalar values: the entry holding the key, then its value, so nothing is boxed. A missing key
	 * gives null, or zero for a target that cannot hold null. The result joins the two as a nullable scalar, which stays in
	 * presence/payload form where it does not escape (`IrNullableScalarFlow`).
	 */
	static function lowerScalarMapGet(gen:IrGenerator, builder:IrBuilder, localTypes:IrLocalTypes, name:String,
			map:IrValue,
			key:IrValue, target:IrType):IrValue {
		var index = builder.call('__${name}_index', [map, key], I32),
			resultLocal = new TypedLocal('$' + 'map-value:${index.id}'),
			presentBlock = builder.createBlock(),
			missingBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		localTypes.set(resultLocal, target);
		builder.branch(builder.less(index, builder.constInt(0)), missingBlock, presentBlock);
		builder.select(missingBlock);
		builder.store(resultLocal, IrInstructions.zero(builder, target));
		builder.jump(afterBlock);
		builder.select(presentBlock);
		var payload = builder.call('__${name}_value', [map, index],
			payloadType(gen, name));
		builder.store(resultLocal, gen.abiBoundaryCast(builder, payload, target));
		builder.jump(afterBlock);
		builder.select(afterBlock);
		return builder.load(resultLocal, target);
	}

	static function lowerMapSet(gen:IrGenerator, builder:IrBuilder, localTypes:IrLocalTypes, map:IrValue,
			key:IrValue,
			value:IrValue,
			keyType:CompilerType,
			valueType:CompilerType):IrValue {
		if (isSpecializedMap(gen, keyType, valueType))
			return lowerSpecializedMapCall(gen, builder, map, "set", [
				lowerMapKey(gen, builder, key, keyType),
				gen.abiBoundaryCast(builder, value, gen.lowerType(storedValue(gen, keyType, valueType)))
			], keyType, valueType, Void);
		var name = RuntimeType.requireMapName(keyType, valueType);
		var stored = value;
		if (StringTools.endsWith(name, "_ref") && gen.requiresDynamicBox(value.type))
			stored = gen.abiBoundaryCast(builder, value, Dyn);
		return builder.call('__${name}_set', [map, lowerMapKey(gen, builder, key, keyType), stored], Void);
	}

	static function lowerSpecializedMapAllocation(gen:IrGenerator, builder:IrBuilder, key:CompilerType,
			value:CompilerType):IrValue {
		var owner = specializedMapOwner(gen, key, value),
			map = builder.newObject(owner);
		builder.call(owner + ".new", [map], Void);
		return map;
	}

	static function lowerMapAllocation(gen:IrGenerator, builder:IrBuilder, key:CompilerType, value:CompilerType,
			result:IrType):IrValue
		return isSpecializedMap(gen, key, value) ? lowerSpecializedMapAllocation(gen, builder, key, value)
			: builder.call(RuntimeType.mapNative(key, value, "alloc"), [], result);

	static function lowerSpecializedMapCall(gen:IrGenerator, builder:IrBuilder, map:IrValue, operation:String,
			arguments:Array<IrValue>,
			key:CompilerType, value:CompilerType,
			result:IrType):IrValue {
		var owner = specializedMapOwner(gen, key, value);
		if (operation == "values")
			return lowerSpecializedMapValues(gen, builder, map, owner, key, value, result);
		// Collection lowering consumes snapshots, while ObjectMap.keys() returns an iterator.
		if (compiler.semantic.GeneratedNames.specializedFunction(owner)
			== compiler.semantic.GeneratedNames.ownerOrigin(StdlibNames.OBJECT_MAP))
			operation = switch operation {
				case "keys": "keyArray";
				case "values": "valueArray";
				default: operation;
			};
		return builder.call(owner + "." + operation, [map].concat(arguments), result);
	}

	/**
	 * The values of a specialized map as an array of `result`'s element type: the owner's array of the values it stores, viewed
	 * as the source's element type where those differ (`__array_check_cast` retypes the fresh array of `Dynamic` values).
	 */
	static function lowerSpecializedMapValues(gen:IrGenerator, builder:IrBuilder, map:IrValue, owner:String,
			key:CompilerType, value:CompilerType, result:IrType):IrValue {
		var stored:IrType = Array(gen.lowerArrayElement(storedValue(gen, key, value))),
			operation = compiler.semantic.GeneratedNames.specializedFunction(owner)
				== compiler.semantic.GeneratedNames.ownerOrigin(StdlibNames.OBJECT_MAP) ? "valueArray" : "values",
			values = builder.call(owner + "." + operation, [map], stored);
		if (gen.sameIrType(stored, result))
			return values;
		var element = switch result {
			case Array(element): element;
			default: throw new InternalError('Map values are not an array: $result');
		};
		var checked = builder.call("__array_check_cast", [values, builder.typeValue(element)], Array(Dyn));
		return builder.safeCast(builder.toDyn(checked), result);
	}

	static function mapEnumName(gen:IrGenerator, type:CompilerType):Null<String>
		return switch type {
			case TAbstract(_, _, representation): mapEnumName(gen, representation);
			case TInstance(NominalKind.Enum, name, _): name.name;
			default: null;
		};

	/** The IR type of the values runtime map `name` stores unboxed. */
	static function payloadType(gen:IrGenerator, name:String):IrType {
		var valueType = RuntimeType.mapValueType(name);
		if (valueType == null)
			throw new InternalError('Runtime map "$name" stores no unboxed value');
		return gen.lowerType(valueType);
	}

	static function requireMapEnumName(gen:IrGenerator, type:CompilerType):String {
		var name = mapEnumName(gen, type);
		if (name == null)
			throw new InternalError("Expected an enum map key");
		return name;
	}

	static function isPayloadEnumKey(gen:IrGenerator, type:CompilerType):Bool {
		var name = mapEnumName(gen, type);
		return name != null && gen.facts.enumPayloadTypes.exists(name);
	}

	static function lowerMapKey(gen:IrGenerator, builder:IrBuilder, key:IrValue, keyType:CompilerType):IrValue
		return mapEnumName(gen, keyType) == null || isPayloadEnumKey(gen, keyType) ? key : builder.enumIndex(key);

	/** The walk over a map that a loop or comprehension over it is (ADR 0029), or null for any other iterable. */
	/**
	 * One operation of a walk over a map: the walk record and the end of the entries it starts from, the next entry
	 * position, the key or value there, and the map's size. A map class has them as methods. After the map moved its
	 * entries, every map's loop translates its position through the record and takes the record's successor with the
	 * runtime's walk record operations.
	 */
	static function lowerMapWalkCallByTypes(gen:IrGenerator, builder:IrBuilder, key:CompilerType,
			value:CompilerType, operation:String,
			arguments:Array<IrValue>, result:IrType):IrValue {
		switch operation {
			case "translate": return builder.call(RuntimeType.WALK_TRANSLATE, arguments, result);
			case "successor": return builder.call(RuntimeType.WALK_SUCCESSOR, arguments, result);
			default:
		}
		if (isSpecializedMap(gen, key, value))
			return builder.call(specializedMapOwner(gen, key, value) + "." + switch operation {
				case "walk": "walkRecord";
				case "end": "walkEnd";
				case "next": "walkNext";
				case "key": "walkKey";
				case "value": "walkValue";
				case "size": "size";
				default: throw new InternalError('Unknown map walk operation "$operation"');
			}, arguments, result);
		return builder.call(RuntimeType.mapNative(key, value, operation), arguments, result);
	}

	/** The key at an entry position of a walk, as the source sees it: an int-backed enum key becomes its constructor. */
	static function lowerMapWalkKeyByTypes(gen:IrGenerator, builder:IrBuilder, localTypes:IrLocalTypes,
			keyType:CompilerType,
			valueType:CompilerType, map:IrValue, position:IrValue):IrValue {
		if (mapEnumName(gen, keyType) == null || isPayloadEnumKey(gen, keyType))
			return lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "key", [map, position],
				gen.lowerArrayElement(keyType));
		var enumName = requireMapEnumName(gen, keyType),
			runtimeName = IrGenerator.enumRuntimeName(keyType),
			enumConstructorCount = gen.facts.enumConstructorCounts.get(enumName);
		if (enumConstructorCount == null || enumConstructorCount == 0)
			throw new InternalError('Missing non-empty enum layout for map key "$enumName"');
		var sourceKeyType = gen.lowerType(keyType),
			raw = lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "key", [map, position], I32),
			rawLocal = new TypedLocal('$' + 'map-walk-key-raw:${raw.id}'),
			keyLocal = new TypedLocal('$' + 'map-walk-key:${raw.id}'),
			joinBlock = builder.createBlock();
		localTypes.set(rawLocal, I32);
		localTypes.set(keyLocal, sourceKeyType);
		builder.store(rawLocal, raw);
		for (constructor in 0...enumConstructorCount) {
			var constructorBlock = builder.createBlock(),
				nextBlock = builder.createBlock();
			builder.branch(builder.equal(builder.load(rawLocal, I32), builder.constInt(constructor)), constructorBlock,
				nextBlock);
			builder.select(constructorBlock);
			builder.store(keyLocal, builder.makeEnum(runtimeName, constructor, []));
			builder.jump(joinBlock);
			builder.select(nextBlock);
		}
		builder.markUnreachable();
		builder.select(joinBlock);
		return builder.load(keyLocal, sourceKeyType);
	}

	/** The value at an entry position of a walk. */
	static function lowerMapWalkValueByTypes(gen:IrGenerator, builder:IrBuilder, keyType:CompilerType,
			valueType:CompilerType,
			map:IrValue, position:IrValue):IrValue {
		var target = gen.lowerType(valueType);
		if (isSpecializedMap(gen, keyType, valueType))
			return readStoredValue(gen, builder,
				lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "value", [map, position],
				gen.lowerType(storedValue(gen, keyType, valueType))), target);
		var name = RuntimeType.requireMapName(keyType, valueType);
		if (StringTools.endsWith(name, "_ref"))
			return gen.abiBoundaryCast(builder,
				lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "value", [map, position], Dyn), target);
		var payload = lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "value", [map, position],
			payloadType(gen, name));
		return gen.sameIrType(payload.type, target) ? payload : gen.abiBoundaryCast(builder, payload, target);
	}

	/**
	 * Starts a walk over a map: stores the map, its walk record, the end of its entries and the first position to
	 * look at.
	 */
	static function startMapWalkValue(gen:IrGenerator, keyType:CompilerType, valueType:CompilerType, mapType:IrType,
			mapValue:IrValue,
			names:MapWalkLocals, builder:IrBuilder, localTypes:IrLocalTypes):Void {
		localTypes.set(names.map, mapType);
		localTypes.set(names.record, MAP_WALK_TYPE);
		localTypes.set(names.end, I32);
		localTypes.set(names.position, I32);
		localTypes.set(names.entry, I32);
		builder.store(names.map, mapValue);
		builder.store(names.record,
			lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "walk", [builder.load(names.map, mapType)],
			MAP_WALK_TYPE));
		builder.store(names.end,
			lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "end", [builder.load(names.map, mapType)], I32));
		builder.store(names.position, builder.constInt(0));
	}

	/**
	 * One step of a walk: finds the next live entry before the end and branches to `body` at it, or to `after` when none
	 * is left. When the map moved its entries since the walk took its record, the position and the end are translated
	 * through the record, the walk moves on to the record's successor, and the step looks again.
	 */
	static function stepMapWalkByTypes(gen:IrGenerator, keyType:CompilerType, valueType:CompilerType, mapType:IrType,
			names:MapWalkLocals,
			body:IrBlockId, after:IrBlockId, builder:IrBuilder):Void {
		var lookBlock = builder.createOpenBlock(),
			foundBlock = builder.createBlock(),
			endedBlock = builder.createBlock(),
			movedBlock = builder.createBlock();
		builder.jump(lookBlock);
		builder.select(lookBlock);
		var entry = lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "next", [
			builder.load(names.map, mapType),
			builder.load(names.record, MAP_WALK_TYPE),
			builder.load(names.position, I32),
			builder.load(names.end, I32)
		], I32);
		builder.store(names.entry, entry);
		builder.branch(builder.less(entry, builder.constInt(0)), endedBlock, foundBlock);
		builder.select(foundBlock);
		builder.store(names.position, builder.add(builder.load(names.entry, I32), builder.constInt(1)));
		builder.jump(body);
		builder.select(endedBlock);
		builder.branch(builder.equal(builder.load(names.entry, I32), builder.constInt(-1)), after, movedBlock);
		builder.select(movedBlock);
		builder.store(names.position, lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "translate", [
			builder.load(names.record, MAP_WALK_TYPE),
			builder.load(names.position, I32)
		], I32));
		builder.store(names.end, lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "translate", [
			builder.load(names.record, MAP_WALK_TYPE),
			builder.load(names.end, I32)
		], I32));
		builder.store(names.record,
			lowerMapWalkCallByTypes(gen, builder, keyType, valueType, "successor",
			[builder.load(names.record, MAP_WALK_TYPE)], MAP_WALK_TYPE));
		builder.jump(lookBlock);
		builder.seal(lookBlock);
	}

	/** Binds the key and the value a walk's loop binds at the current entry. */
	static function bindMapWalkEntryByTypes(gen:IrGenerator, keyType:CompilerType, valueType:CompilerType,
			mapType:IrType, names:MapWalkLocals,
			keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>, builder:IrBuilder,
			localTypes:IrLocalTypes):Void {
		if (keyLocal != null)
			gen.initializeLocal(keyLocal,
				lowerMapWalkKeyByTypes(gen, builder, localTypes, keyType, valueType, builder.load(names.map, mapType),
				builder.load(names.entry, I32)),
				builder, localTypes);
		if (valueLocal != null)
			gen.initializeLocal(valueLocal,
				lowerMapWalkValueByTypes(gen, builder, keyType, valueType, builder.load(names.map, mapType),
				builder.load(names.entry, I32)),
				builder, localTypes);
	}

	static function mapWalkNames(gen:IrGenerator, builder:IrBuilder):MapWalkLocals
		return {
			map: builder.internalLocal('walk-map'),
			record: builder.internalLocal('walk-record'),
			end: builder.internalLocal('walk-end'),
			position: builder.internalLocal('walk-position'),
			entry: builder.internalLocal('walk-entry')
		};

	/** Convert an int-backed enum key array back to source-level enum values. */
	static function lowerMapKeys(gen:IrGenerator, builder:IrBuilder, localTypes:IrLocalTypes, map:IrValue,
			keyType:CompilerType,
			valueType:CompilerType):IrValue {
		var specialized = isSpecializedMap(gen, keyType, valueType),
			nativeKeyArrayType:IrType = Array(I32),
			sourceKeyArrayType:IrType = Array(gen.lowerArrayElement(keyType));
		if (mapEnumName(gen, keyType) == null || isPayloadEnumKey(gen, keyType))
			return specialized ? lowerSpecializedMapCall(gen, builder, map, "keys", [], keyType, valueType,
				sourceKeyArrayType) : builder.call(RuntimeType.mapNative(keyType, valueType, "keys"), [map],
				sourceKeyArrayType);

		var enumName = requireMapEnumName(gen, keyType),
			runtimeName = IrGenerator.enumRuntimeName(keyType),
			enumConstructorCount = gen.facts.enumConstructorCounts.get(enumName);
		if (enumConstructorCount == null || enumConstructorCount == 0)
			throw new InternalError('Missing non-empty enum layout for map key "$enumName"');
		var sourceKeyType = gen.lowerType(keyType),
			rawArray = specialized ? lowerSpecializedMapCall(gen, builder, map, "keys", [], keyType, valueType,
				nativeKeyArrayType) : builder.call(RuntimeType.mapNative(keyType, valueType, "keys"), [map],
				nativeKeyArrayType),
			rawLocal = new TypedLocal('$' + 'map-enum-keys-raw:${rawArray.id}'),
			resultLocal = new TypedLocal('$' + 'map-enum-keys-result:${rawArray.id}'),
			indexLocal = new TypedLocal('$' + 'map-enum-keys-index:${rawArray.id}'),
			rawKeyLocal = new TypedLocal('$' + 'map-enum-key-raw:${rawArray.id}');
		localTypes.set(rawLocal, nativeKeyArrayType);
		localTypes.set(resultLocal, sourceKeyArrayType);
		localTypes.set(indexLocal, I32);
		localTypes.set(rawKeyLocal, I32);
		builder.store(rawLocal, rawArray);
		builder.store(resultLocal,
			IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, keyType,
			builder.arraySize(builder.load(rawLocal, nativeKeyArrayType))));
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		builder.branch(builder.less(builder.load(indexLocal, I32),
			builder.arraySize(builder.load(rawLocal, nativeKeyArrayType))), bodyBlock, afterBlock);
		builder.select(bodyBlock);
		var index = builder.load(indexLocal, I32),
			enumKeyLocal = new TypedLocal('$' + 'map-enum-key:${rawArray.id}'),
			enumJoinBlock = builder.createBlock(),
			nextCheckBlock = bodyBlock;
		localTypes.set(enumKeyLocal, sourceKeyType);
		builder.store(rawKeyLocal, builder.arrayGet(builder.load(rawLocal, nativeKeyArrayType), index, I32));
		for (constructor in 0...enumConstructorCount) {
			builder.select(nextCheckBlock);
			var constructorBlock = builder.createBlock(),
				nextBlock = builder.createBlock();
			builder.branch(builder.equal(builder.load(rawKeyLocal, I32), builder.constInt(constructor)),
				constructorBlock, nextBlock);
			builder.select(constructorBlock);
			builder.store(enumKeyLocal, builder.makeEnum(runtimeName, constructor, []));
			builder.jump(enumJoinBlock);
			nextCheckBlock = nextBlock;
		}
		builder.select(nextCheckBlock);
		builder.markUnreachable();
		builder.select(enumJoinBlock);
		var resultIndex = builder.load(indexLocal, I32);
		builder.arraySet(builder.load(resultLocal, sourceKeyArrayType), resultIndex,
			builder.load(enumKeyLocal, sourceKeyType));
		builder.store(indexLocal, builder.add(resultIndex, builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
		return builder.load(resultLocal, sourceKeyArrayType);
	}
}
