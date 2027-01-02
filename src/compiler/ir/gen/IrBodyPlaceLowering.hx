package compiler.ir.gen;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBuilder;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.ir.IrTypeTools;
import compiler.ir.gen.IrBodyLowering.BodyOptionalFieldPlace;
import compiler.ir.passes.nullability.IrOptionalFieldPlaces;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedExprId;

private typedef BodyArrayValuePath = {
	final name:String;
	final type:CompilerType;
}

private typedef BodyArrayValuePlace = {
	final array:TypedExprId;
	final index:TypedExprId;
	final root:TypedExprId;
	final elementType:CompilerType;
	final path:Array<BodyArrayValuePath>;
}

typedef BodyFlatProjection = {
	/** The pointer, or `NONE` when `held` has it. */
	final pointer:TypedExprId;

	/** The local a compound assignment holds its pointer in, evaluated once. */
	final held:Null<TypedLocal>;
	final recordName:String;
	final path:Array<String>;

	/** Where the scalars of a record with no native layout lie, null for one that has it. */
	final places:Null<FlatPlaces>;
}

/** Value-place, optional-field, array-value-place, flat-pointer projection, and special field mutation lowering from `TypedBody`. */
@:allow(compiler.ir.gen)
class IrBodyPlaceLowering {
	static function hasSpecialPlace(gen:IrGenerator, body:TypedBody, id:TypedExprId):Bool {
		return switch body.exprKindAt(id) {
			case KLocal:
				var local = body.locals[body.exprArg0At(id)];
				gen.scratch.bodyLocalOptionalPlaces.exists(local) || gen.scratch.bodyLocalFlatPlaces.exists(local)
					|| gen.scratch.cells.exists(local);
			case KCaptured:
				gen.scratch.cellCaptures.exists(body.strings[body.exprArg0At(id)]);
			case KIndex:
				var arrType = body.types[body.exprTypeAt(body.exprArg0At(id))];
				switch arrType {
					case TArray(el): IrValueAndArrayLowering.isValueType(gen, el)
						|| IrValueAndArrayLowering.isNullableValueType(gen, el);
					default: false;
				};
			case KCall:
				var name = body.strings[body.exprArg0At(id)];
				name == "$value.place" || name == "$rawptr.ref.flat";
			case KCast | KAbiCast:
				var inner = body.exprArg0At(id);
				if (body.exprKindAt(inner) == KField
					&& IrValueAndArrayLowering.isNullableValueType(gen, body.types[body.exprTypeAt(inner)]))
					true;
				else
					hasSpecialPlace(gen, body, inner);
			case KField:
				hasSpecialPlace(gen, body, body.exprArg0At(id));
			default:
				false;
		};
	}

	static function isCurrentObjectInBody(body:TypedBody, id:TypedExprId):Bool
		return switch body.exprKindAt(id) {
			case KLocal: body.locals[body.exprArg0At(id)] == TypedLocal.RECEIVER;
			case KCast | KAbiCast: isCurrentObjectInBody(body, body.exprArg0At(id));
			default: false;
		};

	static function temporaryValueCopyInBody(body:TypedBody, id:TypedExprId):Bool {
		return switch body.exprKindAt(id) {
			case KCopy: true;
			case KCast | KAbiCast: temporaryValueCopyInBody(body, body.exprArg0At(id));
			default: false;
		};
	}

	static function lowerProjectedPointer(gen:IrGenerator, body:TypedBody, projection:BodyFlatProjection,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var held = projection.held;
		return held == null ? IrBodyLowering.lowerExpr(gen, body, projection.pointer, builder, localTypes)
			: builder.load(held, gen.requireLocalType(localTypes, held, "A held pointer has no local"));
	}

	static function flatPlacesOf(body:TypedBody, textId:TypedExprId):FlatPlaces {
		if (body.exprKindAt(textId) != KStringLiteral)
			throw new InternalError("RawPtr.ref places must be constant");
		return FlatPlaces.parse(body.strings[body.exprArg0At(textId)]);
	}

	/** The places the `$rawptr.ref.flat` call `id` carries, for a struct with no native layout; null for one that has it. */
	static function flatPlacesInBody(body:TypedBody, id:TypedExprId):Null<FlatPlaces> {
		if (body.exprAuxAt(id) != 2)
			return null;
		return flatPlacesOf(body, body.poolAt(body.exprArg1At(id) + 1));
	}

	static function flatRawPointerProjectionInBody(gen:IrGenerator, body:TypedBody,
			id:TypedExprId):Null<BodyFlatProjection> {
		return switch body.exprKindAt(id) {
			case KCall if (body.strings[body.exprArg0At(id)] == "$rawptr.ref.flat"):
				var places = flatPlacesInBody(body, id),
					type = body.types[body.exprTypeAt(id)],
					recordName = places == null ? IrValueAndArrayLowering.flatValueObjectName(gen, type)
						: IrValueAndArrayLowering.valueRepresentationName(gen, type);
				recordName == null ? null : {
					pointer: body.poolAt(body.exprArg1At(id)),
					held: null,
					recordName: recordName,
					path: [],
					places: places
				};
			case KField:
				var projection = flatRawPointerProjectionInBody(gen, body, body.exprArg0At(id));
				projection == null ? null : {
					pointer: projection.pointer,
					held: projection.held,
					recordName: projection.recordName,
					path: projection.path.concat([body.strings[body.exprArg1At(id)]]),
					places: projection.places
				};
			case KLocal: gen.scratch.bodyLocalFlatPlaces.get(body.locals[body.exprArg0At(id)]);
			case KCast | KAbiCast: flatRawPointerProjectionInBody(gen, body, body.exprArg0At(id));
			default: null;
		};
	}

	static function optionalFieldPlaceInBody(gen:IrGenerator, body:TypedBody,
			id:TypedExprId):Null<BodyOptionalFieldPlace> {
		return switch body.exprKindAt(id) {
			case KLocal:
				var local = body.locals[body.exprArg0At(id)];
				var existing = gen.scratch.bodyLocalOptionalPlaces.get(local);
				if (existing != null)
					return existing;
				var st = IrBodyLowering.storageTypeOf(body, id);
				if (gen.scratch.cells.exists(local) && st != null
					&& IrValueAndArrayLowering.isNullableValueType(gen, st)) {
					return {
						ownerKind: 2,
						ownerExpr: TypedExprId.NONE,
						ownerLocal: local,
						ownerIrType: null,
						ownerCellClass: gen.scratch.cells.get(local) ?? "",
						ownerCaptureName: null,
						field: "value",
						path: [],
						checkedDepth: -1
					};
				}
				null;
			case KCaptured:
				var name = body.strings[body.exprArg0At(id)];
				var st = IrBodyLowering.storageTypeOf(body, id);
				if (gen.scratch.cellCaptures.exists(name) && st != null
					&& IrValueAndArrayLowering.isNullableValueType(gen, st)) {
					return {
						ownerKind: 3,
						ownerExpr: TypedExprId.NONE,
						ownerLocal: null,
						ownerIrType: null,
						ownerCellClass: gen.captureCell(name),
						ownerCaptureName: name,
						field: "value",
						path: [],
						checkedDepth: -1
					};
				}
				null;
			case KCall if (body.strings[body.exprArg0At(id)] == "$value.place" && body.exprAuxAt(id) == 1):
				optionalFieldPlaceInBody(gen, body, body.poolAt(body.exprArg1At(id)));
			case KCast | KAbiCast:
				var inner:TypedExprId = body.exprArg0At(id);
				var innerType = body.types[body.exprTypeAt(inner)];
				switch body.exprKindAt(inner) {
					case KLocal if (gen.scratch.cells.exists(body.locals[body.exprArg0At(inner)])
						&& IrValueAndArrayLowering.isNullableValueType(gen, innerType)):
						var local = body.locals[body.exprArg0At(inner)];
						{
							ownerKind: 2,
							ownerExpr: TypedExprId.NONE,
							ownerLocal: local,
							ownerIrType: null,
							ownerCellClass: gen.scratch.cells.get(local) ?? "",
							ownerCaptureName: null,
							field: "value",
							path: [],
							checkedDepth: -1
						};
					case KCaptured if (gen.scratch.cellCaptures.exists(body.strings[body.exprArg0At(inner)])
						&& IrValueAndArrayLowering.isNullableValueType(gen, innerType)):
						var name = body.strings[body.exprArg0At(inner)];
						{
							ownerKind: 3,
							ownerExpr: TypedExprId.NONE,
							ownerLocal: null,
							ownerIrType: null,
							ownerCellClass: gen.captureCell(name),
							ownerCaptureName: name,
							field: "value",
							path: [],
							checkedDepth: -1
						};
					case KField if (IrValueAndArrayLowering.isNullableValueType(gen, innerType)):
						var ownerId:TypedExprId = body.exprArg0At(inner);
						var field = body.strings[body.exprArg1At(inner)];
						var parent = optionalFieldPlaceInBody(gen, body, ownerId);
						parent == null ? {
							ownerKind: 0,
							ownerExpr: ownerId,
							ownerLocal: null,
							ownerIrType: null,
							ownerCellClass: null,
							ownerCaptureName: null,
							field: field,
							path: [],
							checkedDepth: -1
						} : {
							ownerKind: parent.ownerKind,
							ownerExpr: parent.ownerExpr,
							ownerLocal: parent.ownerLocal,
							ownerIrType: parent.ownerIrType,
							ownerCellClass: parent.ownerCellClass,
							ownerCaptureName: parent.ownerCaptureName,
							field: parent.field,
							path: parent.path.concat([field]),
							checkedDepth: parent.checkedDepth
						};
					default: optionalFieldPlaceInBody(gen, body, inner);
				}
			case KField:
				var t = body.types[body.exprTypeAt(id)];
				if (!IrValueAndArrayLowering.isValueType(gen, t)
					&& !IrValueAndArrayLowering.isNullableValueType(gen, t))
					return null;
				var place = optionalFieldPlaceInBody(gen, body, body.exprArg0At(id));
				place == null ? null : {
					ownerKind: place.ownerKind,
					ownerExpr: place.ownerExpr,
					ownerLocal: place.ownerLocal,
					ownerIrType: place.ownerIrType,
					ownerCellClass: place.ownerCellClass,
					ownerCaptureName: place.ownerCaptureName,
					field: place.field,
					path: place.path.concat([body.strings[body.exprArg1At(id)]]),
					checkedDepth: place.checkedDepth
				};
			default: null;
		};
	}

	static function prepareBodyOptionalFieldPlace(gen:IrGenerator, body:TypedBody, place:BodyOptionalFieldPlace,
			builder:IrBuilder, localTypes:IrLocalTypes):{
				local:TypedLocal,
				type:IrType
			} {
		var ownerVal:IrValue = switch place.ownerKind {
			case 0: IrBodyLowering.lowerExpr(gen, body, place.ownerExpr, builder, localTypes);
			case 1:
				var loc = place.ownerLocal ?? throw new InternalError("Missing optional place local");
				var irType = place.ownerIrType ?? throw new InternalError("Missing optional place local type");
				builder.load(loc, irType);
			case 2:
				var loc = place.ownerLocal ?? throw new InternalError("Missing optional cell local");
				var cls = place.ownerCellClass ?? "";
				builder.load(gen.scratch.cellLocal(loc), Obj(SymbolTable.intern(cls)));
			default:
				var name = place.ownerCaptureName ?? "";
				var cls = place.ownerCellClass ?? "";
				var env = gen.environmentType(localTypes, "Captured cell", name);
				builder.fieldGet(builder.load(TypedLocal.RECEIVER, env), name, Obj(SymbolTable.intern(cls)));
		};
		return IrValueAndArrayLowering.prepareOptionalFieldPlaceFromOwner(gen, ownerVal, place.field, place.path,
			place.checkedDepth, builder,
			localTypes);
	}

	static function arrayValuePlaceInBody(gen:IrGenerator, body:TypedBody, id:TypedExprId):Null<BodyArrayValuePlace> {
		return switch body.exprKindAt(id) {
			case KIndex:
				var arrId:TypedExprId = body.exprArg0At(id);
				var idxId:TypedExprId = body.exprArg1At(id);
				var element = switch body.types[body.exprTypeAt(arrId)] {
					case TArray(value): value;
					default: null;
				};
				(element != null && (IrValueAndArrayLowering.isValueType(gen, element)
					|| IrValueAndArrayLowering.isNullableValueType(gen, element))) ? {
						array: arrId,
						index: idxId,
						root: id,
						elementType: element,
						path: []
					} : null;
			case KField if (IrValueAndArrayLowering.isValueType(gen, body.types[body.exprTypeAt(id)])):
				var parentPlace = arrayValuePlaceInBody(gen, body, body.exprArg0At(id));
				parentPlace == null ? null : {
					array: parentPlace.array,
					index: parentPlace.index,
					root: parentPlace.root,
					elementType: parentPlace.elementType,
					path: parentPlace.path.concat([
						{
							name: body.strings[body.exprArg1At(id)],
							type: body.types[body.exprTypeAt(id)]
						}
					])
				};
			case KCast | KAbiCast: arrayValuePlaceInBody(gen, body, body.exprArg0At(id));
			case KCall if (body.strings[body.exprArg0At(id)] == "$value.place" && body.exprAuxAt(id) == 1):
				arrayValuePlaceInBody(gen, body, body.poolAt(body.exprArg1At(id)));
			default: null;
		};
	}

	static function simpleBodyArrayValuePath(gen:IrGenerator, place:BodyArrayValuePlace):Bool {
		for (part in place.path) {
			var valid = switch part.type {
				case TInstance(NominalKind.Class, name, _): gen.facts.valueClassIds.exists(name.symbol);
				default: false;
			};
			if (!valid)
				return false;
		}
		return switch place.elementType {
			case TNullable(TInstance(NominalKind.Class, name, _)),
				TInstance(NominalKind.Class, name, _): gen.facts.valueClassIds.exists(name.symbol);
			default: false;
		};
	}

	static function lowerWithArrayValueRoot(gen:IrGenerator, body:TypedBody, exprId:TypedExprId,
			place:BodyArrayValuePlace, replacementLocal:TypedLocal, replacementType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		if (exprId == place.root)
			return builder.load(replacementLocal, gen.lowerType(replacementType));
		return switch body.exprKindAt(exprId) {
			case KField:
				var objId:TypedExprId = body.exprArg0At(exprId);
				var name = body.strings[body.exprArg1At(exprId)];
				var exprType = body.types[body.exprTypeAt(exprId)];
				var receiver = lowerWithArrayValueRoot(gen, body, objId, place, replacementLocal, replacementType,
					builder, localTypes);
				var objType = objId == place.root ? replacementType : body.types[body.exprTypeAt(objId)];
				if (receiver.type.match(Dyn) && gen.isErasedGenericOwner(objType))
					builder.call(gen.erasedOwnerOperation(objType, "get", name), [receiver], gen.lowerType(exprType));
				else
					builder.fieldGet(receiver, name, gen.lowerType(exprType));
			case KCast | KAbiCast:
				var inner:TypedExprId = body.exprArg0At(exprId);
				var source = lowerWithArrayValueRoot(gen, body, inner, place, replacementLocal, replacementType,
					builder, localTypes);
				var valType = inner == place.root ? replacementType : body.types[body.exprTypeAt(inner)];
				IrBodyLowering.lowerCastFromSource(gen, body, exprId, source, valType,
					body.types[body.exprTypeAt(exprId)],
					body.exprKindAt(exprId) == KCast, builder, localTypes);
			case KCall if (body.strings[body.exprArg0At(exprId)] == "$value.place" && body.exprAuxAt(exprId) == 1):
				lowerWithArrayValueRoot(gen, body, body.poolAt(body.exprArg1At(exprId)), place, replacementLocal,
					replacementType, builder, localTypes);
			default:
				IrBodyLowering.lowerExpr(gen, body, exprId, builder, localTypes);
		};
	}

	static function lowerArrayValueReceiverInBody(gen:IrGenerator, body:TypedBody, exprId:TypedExprId,
			place:BodyArrayValuePlace, builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var arrVal = IrBodyLowering.lowerExpr(gen, body, place.array, builder, localTypes);
		if (builder.isTerminated())
			return arrVal;
		var idxVal = IrBodyLowering.lowerExpr(gen, body, place.index, builder, localTypes);
		if (builder.isTerminated())
			return idxVal;
		var rootType = gen.lowerType(place.elementType),
			valueType = switch place.elementType {
				case TNullable(inner): inner;
				default: place.elementType;
			},
				rootLocal = new TypedLocal('$' + 'array-place-binding:${gen.scratch.arrayValuePlaceSerial++}');
		var previous = builder.beginGenerated(IrGenerator.ArrayValuePlaceReason);
		var root = IrValueAndArrayLowering.elementGet(gen, builder, arrVal, idxVal, rootType, place.elementType);
		builder.restoreSource(previous);
		if (!gen.sameIrType(rootType, gen.lowerType(valueType))) {
			var missing = builder.createBlock(),
				present = builder.createBlock(),
				rawLocal = new TypedLocal(rootLocal.text + ":nullable");
			localTypes.set(rawLocal, rootType);
			builder.store(rawLocal, root);
			builder.branch(builder.equal(builder.load(rawLocal, rootType), builder.constNull(rootType)), missing,
				present);
			builder.select(missing);
			builder.throwValue(builder.toDyn(builder.constString("Null access")));
			builder.select(present);
			root = builder.safeCast(builder.load(rawLocal, rootType), gen.lowerType(valueType));
		}
		localTypes.set(rootLocal, root.type);
		builder.store(rootLocal, root);
		return lowerWithArrayValueRoot(gen, body, exprId, place, rootLocal, valueType, builder, localTypes);
	}

	static function optionalFieldCopyInBody(gen:IrGenerator, body:TypedBody, id:TypedExprId):Null<{
		owner:TypedExprId,
		field:String,
		value:TypedExprId
	}> {
		if (body.exprKindAt(id) != KCopy)
			return null;
		var valId:TypedExprId = body.exprArg0At(id);
		if (!IrValueAndArrayLowering.isNullableValueType(gen, body.types[body.exprTypeAt(valId)]))
			return null;
		if (body.exprKindAt(valId) != KField)
			return null;
		return {
			owner: body.exprArg0At(valId),
			field: body.strings[body.exprArg1At(valId)],
			value: valId
		};
	}

	static function nullableFieldComparedWithNullInBody(gen:IrGenerator, body:TypedBody, a:TypedExprId,
			b:TypedExprId):Null<{
				owner:TypedExprId,
				field:String
			}> {
		var candidate:TypedExprId = IrBodyLowering.isNullExpr(body, a) ? b : IrBodyLowering.isNullExpr(body, b)
			? a : TypedExprId.NONE;
		if (candidate == TypedExprId.NONE
			|| !IrValueAndArrayLowering.isNullableValueType(gen, body.types[body.exprTypeAt(candidate)]))
			return null;
		if (body.exprKindAt(candidate) != KField)
			return null;
		var ownerId:TypedExprId = body.exprArg0At(candidate);
		var field = body.strings[body.exprArg1At(candidate)];
		if (optionalFieldPlaceInBody(gen, body, ownerId) != null
			|| IrValueAndArrayLowering.optionalStoredFieldOwner(gen,
			gen.lowerType(body.types[body.exprTypeAt(ownerId)]), field) != null)
			return {owner: ownerId, field: field};
		return null;
	}

	static function lowerOwnerReceiver(gen:IrGenerator, body:TypedBody, id:TypedExprId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		if (body.exprKindAt(id) == KLocal) {
			var local = body.locals[body.exprArg0At(id)];
			if (local == TypedLocal.RECEIVER && gen.isErasedGenericOwner(body.types[body.exprTypeAt(id)])) {
				var receiverType = localTypes.get(TypedLocal.RECEIVER);
				if (receiverType != null)
					return builder.load(TypedLocal.RECEIVER, receiverType);
			}
		}
		var value = IrBodyLowering.lowerExpr(gen, body, id, builder, localTypes);
		return switch value.type {
			case Nullable(Obj(nameSym)): gen.abiBoundaryCast(builder, value, Obj(nameSym));
			default: value;
		};
	}

	static function lowerValuePlaceVar(gen:IrGenerator, body:TypedBody, local:TypedLocal, initId:TypedExprId,
			builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var innerId:TypedExprId = body.poolAt(body.exprArg1At(initId));
		var arrayPlace = arrayValuePlaceInBody(gen, body, innerId);
		var place = optionalFieldPlaceInBody(gen, body, innerId);
		if (arrayPlace != null && simpleBodyArrayValuePath(gen, arrayPlace)) {
			gen.initializeLocal(local,
				lowerArrayValueReceiverInBody(gen, body, innerId, arrayPlace, builder, localTypes),
				builder, localTypes);
		} else if (place == null) {
			var projection = flatRawPointerProjectionInBody(gen, body, innerId);
			if (projection == null) {
				gen.initializeLocal(local, IrBodyLowering.lowerExpr(gen, body, initId, builder, localTypes), builder,
					localTypes);
				return;
			}
			// Reads of the local are of the value there before the assignment; a write through it reaches the memory.
			var pointer = lowerProjectedPointer(gen, body, projection, builder, localTypes),
				held = new TypedLocal(local.text + ":pointer");
			if (builder.isTerminated())
				return;
			localTypes.set(held, pointer.type);
			builder.store(held, pointer);
			gen.initializeLocal(local,
				IrValueAndArrayLowering.lowerFlatValueAtPath(gen, projection.recordName, projection.path, pointer,
				builder, projection.places), builder, localTypes);
			gen.scratch.hasFlatPlaces = true;
			gen.scratch.bodyLocalFlatPlaces.set(local, {
				pointer: TypedExprId.NONE,
				held: held,
				recordName: projection.recordName,
				path: projection.path,
				places: projection.places
			});
		} else {
			var owner = prepareBodyOptionalFieldPlace(gen, body, place, builder, localTypes),
				declaring = IrValueAndArrayLowering.optionalFieldOwner(gen, owner.type, place.field),
				receiver = builder.load(owner.local, owner.type);
			if (!gen.sameIrType(owner.type, Obj(SymbolTable.intern(declaring))))
				receiver = builder.upcast(receiver, Obj(SymbolTable.intern(declaring)));
			var initIrType = gen.lowerType(body.types[body.exprTypeAt(initId)]);
			gen.initializeLocal(local,
				builder.call(IrOptionalFieldPlaces.getName(place.field, place.path), [receiver],
				initIrType), builder, localTypes);
			gen.scratch.bodyLocalOptionalPlaces.set(local, {
				ownerKind: 1,
				ownerExpr: TypedExprId.NONE,
				ownerLocal: owner.local,
				ownerIrType: owner.type,
				ownerCellClass: null,
				ownerCaptureName: null,
				field: place.field,
				path: place.path,
				checkedDepth: place.path.length + 1
			});
			gen.scratch.hasOptionalPlaces = true;
		}
	}

	static function lowerFieldAssignSpecial(gen:IrGenerator, body:TypedBody, objId:TypedExprId, objType:CompilerType,
			name:String, valId:TypedExprId, builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var observableBit = gen.observableFieldBit(objType, name);
		var valType = body.types[body.exprTypeAt(valId)];
		if (gen.isErasedGenericOwner(objType) && observableBit == null) {
			var v0 = lowerOwnerReceiver(gen, body, objId, builder, localTypes);
			if (builder.isTerminated())
				return;
			var v1 = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
			if (builder.isTerminated())
				return;
			if (v0.type.match(Dyn))
				builder.call(gen.erasedOwnerOperation(objType, "set", name), [v0, v1], Void);
			else
				builder.fieldSet(v0, name, v1);
		} else if (observableBit != null) {
			var v0 = lowerOwnerReceiver(gen, body, objId, builder, localTypes);
			if (builder.isTerminated())
				return;
			var v1 = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
			if (builder.isTerminated())
				return;
			if (gen.scratch.observableConstructorInitialization && isCurrentObjectInBody(body, objId))
				builder.fieldSet(v0, name, v1);
			else {
				var before = IrValueAndArrayLowering.observableOwnerGet(gen, builder, v0,
					IrValueAndArrayLowering.erasedObservableOwner(gen, v0, objType), name, gen.lowerType(valType));
				IrValueAndArrayLowering.lowerObservableFieldWrite(gen, v0, objType, name, observableBit, valType,
					before, v1, builder,
					localTypes);
			}
		} else {
			var arrayPlace = arrayValuePlaceInBody(gen, body, objId),
				projection = flatRawPointerProjectionInBody(gen, body, objId),
				optionalPlace = optionalFieldPlaceInBody(gen, body, objId),
				copy = optionalFieldCopyInBody(gen, body, valId),
				targetOwner = IrValueAndArrayLowering.optionalStoredFieldOwner(gen, gen.lowerType(objType), name);
			if (arrayPlace != null && simpleBodyArrayValuePath(gen, arrayPlace)) {
				var arrVal = IrBodyLowering.lowerExpr(gen, body, arrayPlace.array, builder, localTypes);
				if (builder.isTerminated())
					return;
				var idxVal = IrBodyLowering.lowerExpr(gen, body, arrayPlace.index, builder, localTypes);
				if (builder.isTerminated())
					return;
				var arrayLocal = new TypedLocal('$' + 'array-value-place-array:${gen.scratch.arrayValuePlaceSerial}'),
					indexLocal = new TypedLocal('$' + 'array-value-place-index:${gen.scratch.arrayValuePlaceSerial}'),
					rootLocal = new TypedLocal('$' + 'array-value-place-value:${gen.scratch.arrayValuePlaceSerial}'),
					rootObjectLocal = new TypedLocal('$'
						+ 'array-value-place-object:${gen.scratch.arrayValuePlaceSerial++}'),
					rootType = gen.lowerType(arrayPlace.elementType),
					valueType = switch arrayPlace.elementType {
						case TNullable(inner): inner;
						default: arrayPlace.elementType;
					},
						rootClass = switch valueType {
					case TInstance(NominalKind.Class, className, _): className;
					default: throw new InternalError("Array value place requires a struct element");
				},
					rootObjectType = Obj(SymbolTable.intern(rootClass.name));
				localTypes.set(arrayLocal, arrVal.type);
				localTypes.set(indexLocal, idxVal.type);
				localTypes.set(rootLocal, rootType);
				localTypes.set(rootObjectLocal, rootObjectType);
				builder.store(arrayLocal, arrVal);
				builder.store(indexLocal, idxVal);
				var placeOrigin = builder.beginGenerated(IrGenerator.ArrayValuePlaceReason);
				var rawRoot = IrValueAndArrayLowering.elementGet(gen, builder, builder.load(arrayLocal, arrVal.type),
					builder.load(indexLocal, idxVal.type), rootType, arrayPlace.elementType);
				builder.restoreSource(placeOrigin);
				builder.store(rootLocal, rawRoot);
				switch rootType {
					case Nullable(_):
						var missing = builder.createBlock(), present = builder.createBlock();
						builder.branch(builder.equal(builder.load(rootLocal, rootType), builder.constNull(rootType)),
							missing, present);
						builder.select(missing);
						builder.throwValue(builder.toDyn(builder.constString("Null access")));
						builder.select(present);
						builder.store(rootObjectLocal,
							builder.safeCast(builder.load(rootLocal, rootType), rootObjectType));
					default:
						builder.store(rootObjectLocal, builder.load(rootLocal, rootType));
				}
				var receiver = lowerWithArrayValueRoot(gen, body, objId, arrayPlace, rootObjectLocal, valueType,
					builder, localTypes),
					receiverLocal = new TypedLocal('$'
						+ 'array-value-place-receiver:${gen.scratch.arrayValuePlaceSerial - 1}');
				localTypes.set(receiverLocal, receiver.type);
				builder.store(receiverLocal, receiver);
				var assigned = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
				if (!builder.isTerminated()) {
					builder.fieldSet(builder.load(receiverLocal, receiver.type), name, assigned);
					IrValueAndArrayLowering.elementSet(gen, builder, builder.load(arrayLocal, arrVal.type),
						builder.load(indexLocal, idxVal.type),
						gen.sameIrType(rootType, rootObjectType) ? builder.load(rootObjectLocal,
						rootObjectType) : builder.toDyn(builder.load(rootObjectLocal, rootObjectType), rootType));
				}
			} else if (projection == null && optionalPlace == null && copy != null && targetOwner != null
				&& gen.sameIrType(gen.lowerType(valType), gen.lowerType(body.types[body.exprTypeAt(copy.value)]))) {
				var sourceOwner = IrValueAndArrayLowering.optionalStoredFieldOwner(gen,
					gen.lowerType(body.types[body.exprTypeAt(copy.owner)]),
					copy.field);
				if (sourceOwner != null && optionalFieldPlaceInBody(gen, body, copy.owner) == null
					&& flatRawPointerProjectionInBody(gen, body, copy.owner) == null) {
					var v0 = IrBodyLowering.lowerExpr(gen, body, objId, builder, localTypes);
					if (builder.isTerminated())
						return;
					var v1 = IrBodyLowering.lowerExpr(gen, body, copy.owner, builder, localTypes);
					if (!builder.isTerminated())
						builder.call(IrOptionalFieldPlaces.copyName(targetOwner, name, sourceOwner, copy.field),
							[v0, v1], Void);
				} else {
					var v0 = IrBodyLowering.lowerExpr(gen, body, objId, builder, localTypes);
					if (builder.isTerminated())
						return;
					var v1 = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
					if (!builder.isTerminated())
						builder.fieldSet(v0, name, v1);
				}
			} else if (optionalPlace != null) {
				var owner = prepareBodyOptionalFieldPlace(gen, body, optionalPlace, builder, localTypes),
					assigned = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
				if (!builder.isTerminated()) {
					var path = optionalPlace.path.concat([name]),
						target = builder.load(owner.local, owner.type);
					if (IrValueAndArrayLowering.isInlineAtomic(gen, gen.lowerType(valType)))
						builder.fieldSet(target, IrOptionalFieldPlaces.value(optionalPlace.field, path), assigned);
					else {
						var declaring = IrValueAndArrayLowering.optionalFieldOwner(gen, owner.type,
							optionalPlace.field);
						if (!gen.sameIrType(owner.type, Obj(SymbolTable.intern(declaring))))
							target = builder.upcast(target, Obj(SymbolTable.intern(declaring)));
						builder.call(IrOptionalFieldPlaces.setName(optionalPlace.field, path), [target, assigned],
							Void);
					}
				}
			} else if (projection != null) {
				var fullPath = projection.path.concat([name]),
					optionalPlace = projection.places == null ? null : projection.places.optional(fullPath);
				if (optionalPlace != null) {
					var ptrVal = lowerProjectedPointer(gen, body, projection, builder, localTypes);
					if (builder.isTerminated())
						return;
					var assigned = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
					if (!builder.isTerminated())
						IrValueAndArrayLowering.lowerFlatOptionalStore(gen, optionalPlace, gen.lowerType(valType),
							ptrVal, assigned, builder, [], projection.places, fullPath);
				} else {
					var field = IrValueAndArrayLowering.flatFieldAtPath(gen, projection.recordName, fullPath,
						projection.places),
						layout = field.layout;
					var ptrVal = lowerProjectedPointer(gen, body, projection, builder, localTypes);
					if (builder.isTerminated())
						return;
					var assigned = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
					if (!builder.isTerminated()) {
						var address = IrValueAndArrayLowering.flatFieldPointer(gen, ptrVal, field.offset, builder);
						if (layout.inlineRecord) {
							var nested = IrValueAndArrayLowering.nestedFlatName(gen, projection.recordName, field.field,
								projection.places);
							IrValueAndArrayLowering.lowerFlatValueStore(gen, nested, address, assigned, builder, [],
								projection.places, fullPath);
						} else {
							if (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8)
								throw new InternalError('Unsupported scalar field width ${layout.size} in Flat value "${projection.recordName}"');
							builder.memoryStore(address, assigned, layout.size);
						}
					}
				}
			} else {
				var v0 = IrBodyLowering.lowerExpr(gen, body, objId, builder, localTypes);
				if (builder.isTerminated())
					return;
				var v1 = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
				if (!builder.isTerminated())
					builder.fieldSet(v0, name, v1);
			}
		}
	}

	static function lowerPostfixFieldInBody(gen:IrGenerator, body:TypedBody, objId:TypedExprId, name:String, delta:Int,
			exprType:CompilerType, builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var objType = body.types[body.exprTypeAt(objId)];
		var observableBit = gen.observableFieldBit(objType, name),
			projection = flatRawPointerProjectionInBody(gen, body, objId),
			optionalPlace = optionalFieldPlaceInBody(gen, body, objId),
			arrayPlace = arrayValuePlaceInBody(gen, body, objId);
		if (gen.isErasedGenericOwner(objType) && observableBit == null) {
			var receiver = lowerOwnerReceiver(gen, body, objId, builder, localTypes),
				type = gen.lowerType(exprType),
				oldValue = receiver.type.match(Dyn) ? builder.call(gen.erasedOwnerOperation(objType, "get", name),
					[receiver], type) : builder.fieldGet(receiver, name, type),
				one = IrTypeLowering.incrementOne(exprType, builder),
				after = IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder);
			if (receiver.type.match(Dyn))
				builder.call(gen.erasedOwnerOperation(objType, "set", name), [receiver, after], Void);
			else
				builder.fieldSet(receiver, name, after);
			return oldValue;
		}
		if (observableBit != null) {
			var receiver = lowerOwnerReceiver(gen, body, objId, builder, localTypes),
				before = IrValueAndArrayLowering.observableOwnerGet(gen, builder, receiver,
					IrValueAndArrayLowering.erasedObservableOwner(gen, receiver, objType), name,
					gen.lowerType(exprType)),
				one = IrTypeLowering.incrementOne(exprType, builder),
				after = IrTypeLowering.stepped(gen, exprType, before, one, delta, builder);
			return IrValueAndArrayLowering.lowerObservableFieldWrite(gen, receiver, objType, name, observableBit,
				exprType, before, after,
				builder,
				localTypes);
		}
		if (optionalPlace != null) {
			var owner = prepareBodyOptionalFieldPlace(gen, body, optionalPlace, builder, localTypes),
				field = IrOptionalFieldPlaces.value(optionalPlace.field, optionalPlace.path.concat([name])),
				oldValue = builder.fieldGet(builder.load(owner.local, owner.type), field, gen.lowerType(exprType)),
				one = IrTypeLowering.incrementOne(exprType, builder);
			builder.fieldSet(builder.load(owner.local, owner.type), field,
				IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
			return oldValue;
		}
		if (projection != null) {
			var field = IrValueAndArrayLowering.flatFieldAtPath(gen, projection.recordName,
				projection.path.concat([name]), projection.places),
				layout = field.layout;
			if (layout.inlineRecord
				|| (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8))
				throw new InternalError('Unsupported Flat increment field "${projection.recordName}.${name}"');
			var pointer = lowerProjectedPointer(gen, body, projection, builder, localTypes),
				address = IrValueAndArrayLowering.flatFieldPointer(gen, pointer, field.offset, builder),
				oldValue = builder.memoryLoad(address, IrTypeTools.valueType(field.field.type), layout.size,
					layout.signed),
				one = IrTypeLowering.incrementOne(exprType, builder);
			builder.memoryStore(address, IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder),
				layout.size);
			return oldValue;
		}
		var receiver = (arrayPlace != null && simpleBodyArrayValuePath(gen, arrayPlace))
			? lowerArrayValueReceiverInBody(gen, body, objId, arrayPlace, builder, localTypes)
			: IrBodyLowering.lowerExpr(gen, body, objId, builder, localTypes),
			oldValue = builder.fieldGet(receiver, name, gen.lowerType(exprType)),
			one = IrTypeLowering.incrementOne(exprType, builder);
		builder.fieldSet(receiver, name, IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
		return oldValue;
	}
}
