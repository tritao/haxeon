package compiler.ir.gen;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.ir.IrBuilder;
import compiler.ir.gen.IrLoopContext;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBlockId;
import compiler.ir.IrInstructions;
import compiler.ir.IrIteratorReplacement;
import compiler.ir.IrTypeTools;
import compiler.ir.IrReferenceIdentity;
import compiler.ir.passes.arrays.IrValueArrayElementRewrite;
import compiler.ir.passes.nullability.IrOptionalFieldPlaces;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.passes.nullability.IrOptionalValueFlow;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyCapture;
import compiler.types.TypedBody.TypedBodyCatch;
import compiler.types.TypedBody.TypedBodySwitchArm;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.TypedBody.TypedStmtKind;

typedef BodyOptionalFieldPlace = {
	final ownerKind:Int; // 0=expr, 1=local, 2=localCell, 3=capturedCell
	final ownerExpr:TypedExprId;
	final ownerLocal:Null<TypedLocal>;
	final ownerIrType:Null<IrType>;
	final ownerCellClass:Null<String>;
	final ownerCaptureName:Null<String>;
	final field:String;
	final path:Array<String>;
	final checkedDepth:Int; // -1 if none
}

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

private typedef BodyFlatProjection = {
	final pointer:TypedExprId;
	final recordName:String;
	final path:Array<String>;
}

/**
 * Direct columnar lowering from `TypedBody` into `IrBuilder`, avoiding `TypedStatement` /
 * `TypedExpression` / `SourceSpan` re-allocation during IR generation.
 *
 * Every statement and expression kind lowers directly from `TypedBody`'s flat integer/byte columns
 * with zero AST reconstruction.
 */
@:allow(compiler.ir.gen)
class IrBodyLowering {
	public static function lowerRoot(gen:IrGenerator, body:TypedBody, builder:IrBuilder,
			localTypes:IrLocalTypes, scopeEnd:Int):Void {
		lowerStmts(gen, body, body.rootStart, body.rootCount, builder, localTypes, scopeEnd);
	}

	static inline function stmtsScopeEnd(body:TypedBody, start:Int, count:Int, fallback:Int):Int
		return count == 0 ? fallback : body.stmtSpanEndAt(body.poolAt(start + count - 1));

	static function hasSpecialPlace(gen:IrGenerator, body:TypedBody, id:TypedExprId):Bool {
		return switch body.exprKindAt(id) {
			case KLocal:
				var local = body.locals[body.exprArg0At(id)];
				gen.scratch.bodyLocalOptionalPlaces.exists(local) || gen.scratch.cells.exists(local);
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

	static function isNullExpr(body:TypedBody, id:TypedExprId):Bool {
		return switch body.exprKindAt(id) {
			case KNullLiteral: true;
			case KNullableWrap | KToDynamic:
				body.exprKindAt(body.exprArg0At(id)) == KNullLiteral;
			default: false;
		};
	}

	static function isNullableEnumExpr(gen:IrGenerator, body:TypedBody, id:TypedExprId):Bool {
		if (IrSwitchLowering.isNullableEnumType(gen, body.types[body.exprTypeAt(id)]))
			return true;
		return switch body.exprKindAt(id) {
			case KCast | KAbiCast: isNullableEnumExpr(gen, body, body.exprArg0At(id));
			default: false;
		};
	}

	static function nullableScalarEqualityInBody(gen:IrGenerator, body:TypedBody, a:TypedExprId, b:TypedExprId):Bool {
		if (isNullExpr(body, a) || isNullExpr(body, b))
			return false;
		var lt = gen.lowerType(body.types[body.exprTypeAt(a)]),
			rt = gen.lowerType(body.types[body.exprTypeAt(b)]);
		if (!compiler.ir.IrTypeIdentity.same(lt, rt))
			return false;
		return IrValueAndArrayLowering.isNullableScalar(lt);
	}

	static function isCurrentObjectInBody(body:TypedBody, id:TypedExprId):Bool
		return switch body.exprKindAt(id) {
			case KLocal: body.locals[body.exprArg0At(id)] == TypedLocal.RECEIVER;
			case KCast | KAbiCast: isCurrentObjectInBody(body, body.exprArg0At(id));
			default: false;
		};

	static function flatRawPointerProjectionInBody(gen:IrGenerator, body:TypedBody,
			id:TypedExprId):Null<BodyFlatProjection> {
		return switch body.exprKindAt(id) {
			case KCall if (body.strings[body.exprArg0At(id)] == "$rawptr.ref.flat" && body.exprAuxAt(id) == 1):
				var recordName = IrValueAndArrayLowering.flatValueObjectName(gen, body.types[body.exprTypeAt(id)]);
				recordName == null ? null : {
					pointer: body.poolAt(body.exprArg1At(id)),
					recordName: recordName,
					path: []
				};
			case KField:
				var projection = flatRawPointerProjectionInBody(gen, body, body.exprArg0At(id));
				projection == null ? null : {
					pointer: projection.pointer,
					recordName: projection.recordName,
					path: projection.path.concat([body.strings[body.exprArg1At(id)]])
				};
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
				var st = storageTypeOf(body, id);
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
				var st = storageTypeOf(body, id);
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
			case 0: lowerExpr(gen, body, place.ownerExpr, builder, localTypes);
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
				element != null && (IrValueAndArrayLowering.isValueType(gen, element)
					|| IrValueAndArrayLowering.isNullableValueType(gen, element)) ? {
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
				lowerCastFromSource(gen, body, exprId, source, valType, body.types[body.exprTypeAt(exprId)],
					body.exprKindAt(exprId) == KCast, builder, localTypes);
			case KCall if (body.strings[body.exprArg0At(exprId)] == "$value.place" && body.exprAuxAt(exprId) == 1):
				lowerWithArrayValueRoot(gen, body, body.poolAt(body.exprArg1At(exprId)), place, replacementLocal,
					replacementType, builder, localTypes);
			default:
				lowerExpr(gen, body, exprId, builder, localTypes);
		};
	}

	static function lowerArrayValueReceiverInBody(gen:IrGenerator, body:TypedBody, exprId:TypedExprId,
			place:BodyArrayValuePlace, builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var arrVal = lowerExpr(gen, body, place.array, builder, localTypes);
		if (builder.isTerminated())
			return arrVal;
		var idxVal = lowerExpr(gen, body, place.index, builder, localTypes);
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
		var candidate:TypedExprId = isNullExpr(body, a) ? b : isNullExpr(body, b) ? a : TypedExprId.NONE;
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

	static function containsLoopJumpInBody(body:TypedBody, id:TypedExprId):Bool {
		var found = false;
		var visitStmts:Int->Int->Void = (_, _) -> {};
		function visitExpr(eid:TypedExprId):Void {
			if (found)
				return;
			switch body.exprKindAt(eid) {
				case KBreakExpression | KContinueExpression: found = true;
				default: body.forEachExprChild(eid, visitExpr, visitStmts);
			}
		}
		visitStmts = (sStart:Int, sCount:Int) -> {
			for (i in 0...sCount) {
				if (found)
					return;
				var sid:TypedStmtId = body.poolAt(sStart + i);
				switch body.stmtKindAt(sid) {
					case SBreak | SContinue: found = true;
					default: body.forEachStmtChild(sid, visitExpr, visitStmts);
				}
			}
		};
		visitExpr(id);
		return found;
	}

	static function temporaryValueCopyInBody(body:TypedBody, id:TypedExprId):Bool {
		return switch body.exprKindAt(id) {
			case KCopy: true;
			case KCast | KAbiCast: temporaryValueCopyInBody(body, body.exprArg0At(id));
			default: false;
		};
	}

	/** Whether `id` is a boundary cast the typer proved (`TypedParameterSource.proven`). */
	static function provenBoundary(body:TypedBody, id:TypedExprId):Bool {
		var extraId = body.exprExtraAt(id);
		if (extraId < 0 || body.exprKindAt(id) != KAbiCast)
			return false;
		var cold = body.cold;
		if (cold == null || cold.extras == null)
			return false;
		var source = cold.extras[extraId].parameterSource;
		return source != null && source.proven == true;
	}

	/**
	 * Whether a `Dyn` proven to be of `target` is that value itself, so the cast to it can be proven (`IrBuilder.provenCast`): an
	 * object of a class with identity, a String or an interface value. An array's cast also gives a dynamic array's storage its
	 * element type, which a view of it relies on, so it is always checked.
	 */
	static function provenReference(gen:IrGenerator, target:IrType):Bool
		return switch target {
			case Obj(nameSym): var name = nameSym.name();
				!gen.facts.isValueClass(name);
			case Bytes, Virtual(_): true;
			default: false;
		};

	/**
	 * Reference targets that `$receiver:check` can guard against `null` when a `Dyn`/`SharedRef` crosses into a
	 * non-nullable slot in strict code (ADR 0041 Stage 2). Value classes, scalars, `EnumTag` (`I32`), and `Nullable`
	 * boxes are excluded.
	 */
	static function isCheckableNonNullTarget(gen:IrGenerator, target:IrType):Bool
		return switch target {
			case Obj(nameSym): var name = nameSym.name();
				!gen.facts.isValueClass(name);
			case Bytes, ManagedBytes, TypeRef, Array(_), Enum(_), Virtual(_), Structure(_), Iterator(_),
				Function(_, _): true;
			default: false;
		};

	static function storageTypeOf(body:TypedBody, id:TypedExprId):Null<CompilerType> {
		var extraId = body.exprExtraAt(id);
		if (extraId < 0)
			return null;
		var cold = body.cold;
		if (cold == null || cold.extras == null)
			return null;
		var st = cold.extras[extraId].storageType;
		return st < 0 ? null : body.types[st];
	}

	static function hasMapKeySource(body:TypedBody, id:TypedExprId):Bool {
		var extraId = body.exprExtraAt(id);
		if (extraId < 0)
			return false;
		var cold = body.cold;
		return cold != null && cold.extras != null && cold.extras[extraId].mapKeySource != TypedExprId.NONE;
	}

	static inline function isStringAddType(gen:IrGenerator, type:CompilerType):Bool {
		return switch type {
			case TString: true;
			case TInt | TFloat | TInt64 | TNativeScalar(_): false;
			default: gen.lowerType(type).match(Bytes);
		};
	}

	static inline function isScalarNonNullType(type:CompilerType):Bool {
		return switch type {
			case TInt | TFloat | TBool | TInt64 | TNativeScalar(_): true;
			default: false;
		};
	}

	static function lowerStmts(gen:IrGenerator, body:TypedBody, start:Int, count:Int, builder:IrBuilder,
			localTypes:IrLocalTypes, scopeEnd:Int):Void {
		var loops = gen.loopContexts;
		var ints = body.ints;
		var bytes = body.bytes;
		var files = body.files;
		var cold = body.cold;
		var spanFiles = cold == null ? null : cold.spanFiles;
		var singleFile = spanFiles == null && files.length > 0 ? files[0] : null;
		var exprCount = body.exprCount;
		var stmtTableBase = body.stmtBase;
		var poolBase = body.poolBase;
		for (statementIndex in 0...count) {
			if (builder.isTerminated())
				break;
			var stmtId:TypedStmtId = ints[poolBase + start + statementIndex];
			var sBase = stmtTableBase + (cast stmtId:Int) * TypedBody.STMT_STRIDE;
			var spanFile = singleFile;
			if (spanFile == null) {
				if (spanFiles == null)
					throw new InternalError("A body with statements names no source file");
				spanFile = files[spanFiles[exprCount + (cast stmtId:Int)]];
			}
			var packed = ints[sBase];
			var spanStart:Int, spanEnd:Int;
			if (packed >= 0) {
				spanStart = packed >>> 12;
				spanEnd = spanStart + (packed & 0xFFF);
			} else {
				var lp = (~packed) * 2;
				spanStart = body.longSpanAt(lp);
				spanEnd = body.longSpanAt(lp + 1);
			}
			builder.atCoords(spanFile, spanStart, spanEnd);
			var sArg0 = ints[sBase + 1];
			var sArg1 = ints[sBase + 2];
			var sArg2 = ints[sBase + 3];
			switch (cast bytes[exprCount + (cast stmtId:Int)]:TypedStmtKind) {
				case SDefer:
					var deferSpan = new compiler.core.Source.SourceSpan(spanFile, spanStart, spanEnd);
					lowerCleanupRegionInBody(gen, body, sArg0, sArg1, start + statementIndex + 1,
						count - statementIndex - 1, deferSpan, sArg2 != 0, builder, localTypes, scopeEnd);
					return;
				case SDeclare:
					var local = body.locals[sArg0];
					var type = body.types[sArg1];
					localTypes.set(local, gen.lowerType(type));
					builder.debugLocalCoords(local, spanFile, spanStart, spanEnd, scopeEnd);
					var cellClass = gen.scratch.cells.get(local);
					if (cellClass != null) {
						localTypes.set(gen.scratch.cellLocal(local), Obj(SymbolTable.intern(cellClass)));
						builder.store(gen.scratch.cellLocal(local), builder.newObject(cellClass));
					}
				case SVar:
					var local = body.locals[sArg0];
					var initId:TypedExprId = sArg1;
					builder.debugLocalCoords(local, spanFile, spanStart, spanEnd, scopeEnd);
					if (body.exprKindAt(initId) == KCall && body.strings[body.exprArg0At(initId)] == "$value.place"
						&& body.exprAuxAt(initId) == 1) {
						var innerId:TypedExprId = body.poolAt(body.exprArg1At(initId));
						var arrayPlace = arrayValuePlaceInBody(gen, body, innerId);
						var place = optionalFieldPlaceInBody(gen, body, innerId);
						if (arrayPlace != null && simpleBodyArrayValuePath(gen, arrayPlace)) {
							gen.initializeLocal(local,
								lowerArrayValueReceiverInBody(gen, body, innerId, arrayPlace, builder, localTypes),
								builder, localTypes);
						} else if (place == null) {
							gen.initializeLocal(local, lowerExpr(gen, body, initId, builder, localTypes), builder,
								localTypes);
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
					} else {
						gen.initializeLocal(local, lowerExpr(gen, body, initId, builder, localTypes), builder,
							localTypes);
					}
				case SAssign:
					var local = body.locals[sArg0];
					var loweredValue = lowerExpr(gen, body, sArg1, builder, localTypes),
						cellClass = gen.scratch.cells.get(local);
					if (!builder.isTerminated())
						if (cellClass == null)
							builder.store(local, loweredValue);
						else
							builder.fieldSet(builder.load(gen.scratch.cellLocal(local),
								Obj(SymbolTable.intern(cellClass))), "value",
								loweredValue);
				case SCapturedAssign:
					var name = body.strings[sArg0];
					var owner = gen.environmentType(localTypes, "Captured assignment", name),
						cellClass = gen.captureCell(name);
					var loweredValue = lowerExpr(gen, body, sArg1, builder, localTypes);
					if (!builder.isTerminated()) {
						var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
							Obj(SymbolTable.intern(cellClass)));
						builder.fieldSet(cell, "value", loweredValue);
					}
				case SFieldAssign:
					var objId:TypedExprId = sArg0;
					var name = body.strings[sArg1];
					var valId:TypedExprId = sArg2;
					var objType = body.types[body.exprTypeAt(objId)];
					if (gen.observableFieldBit(objType, name) != null || gen.isErasedGenericOwner(objType)
						|| hasSpecialPlace(gen, body, objId)
						|| IrValueAndArrayLowering.optionalStoredFieldOwner(gen, gen.lowerType(objType), name) != null)
						{
						lowerFieldAssignSpecial(gen, body, objId, objType, name, valId, builder, localTypes);
					} else {
						var v0 = lowerExpr(gen, body, objId, builder, localTypes);
						if (!builder.isTerminated()) {
							var v1 = lowerExpr(gen, body, valId, builder, localTypes);
							if (!builder.isTerminated())
								builder.fieldSet(v0, name, v1);
						}
					}
				case SStaticFieldAssign:
					var name = body.strings[sArg0];
					var field = body.strings[sArg1];
					var loweredValue = lowerExpr(gen, body, sArg2, builder, localTypes);
					if (!builder.isTerminated())
						builder.globalSet(name + "." + field, loweredValue);
				case SIndexAssign:
					var v0 = lowerExpr(gen, body, sArg0, builder, localTypes);
					if (!builder.isTerminated()) {
						var v1 = lowerExpr(gen, body, sArg1, builder, localTypes);
						if (!builder.isTerminated()) {
							var v2 = lowerExpr(gen, body, sArg2, builder, localTypes);
							if (!builder.isTerminated())
								IrValueAndArrayLowering.elementSet(gen, builder, v0, v1, v2);
						}
					}
				case SMapAssign:
					var mapId:TypedExprId = sArg0;
					var mapType = switch body.types[body.exprTypeAt(mapId)] {
						case TMap(keyType, valueType): {key: keyType, value: valueType};
						default: throw new InternalError("Map assignment requires a map value");
					};
					var v0 = lowerExpr(gen, body, mapId, builder, localTypes);
					if (!builder.isTerminated()) {
						var v1 = lowerExpr(gen, body, sArg1, builder, localTypes);
						if (!builder.isTerminated()) {
							var v2 = lowerExpr(gen, body, sArg2, builder, localTypes);
							if (!builder.isTerminated())
								IrMapLowering.lowerMapSet(gen, builder, v0, v1, v2, mapType.key, mapType.value);
						}
					}
				case SReturn:
					var returnValue = lowerExpr(gen, body, sArg0, builder, localTypes);
					if (!builder.isTerminated()) {
						var savedReturn:Null<TypedLocal> = null;
						if (gen.scratch.cleanupRegions.length > 0) {
							savedReturn = new TypedLocal('$' + 'cleanup-return:${builder.currentBlock().id}');
							localTypes.set(savedReturn, returnValue.type);
							builder.store(savedReturn, returnValue);
						}
						emitExitCleanups(gen, builder, localTypes, 0, 0);
						if (!builder.isTerminated())
							builder.returnValue(savedReturn == null ? returnValue : builder.load(savedReturn,
								returnValue.type));
					}
				case SReturnVoid:
					emitExitCleanups(gen, builder, localTypes, 0, 0);
					if (!builder.isTerminated()) {
						if (gen.scratch.valueConstructor == null)
							builder.returnVoid();
						else
							builder.returnValue(builder.load(TypedLocal.RECEIVER,
								Obj(SymbolTable.intern(gen.scratch.valueConstructor))));
					}
				case SThrow:
					var thrown = builder.toDyn(lowerExpr(gen, body, sArg0, builder, localTypes));
					if (isActiveCatchLocal(gen, body, sArg0))
						builder.rethrow(thrown);
					else
						builder.throwValue(thrown);
				case STry:
					lowerTry(gen, body, stmtId, spanEnd, builder, localTypes);
				case SBreak:
					if (loops.length == 0)
						throw new InternalError("break outside loop");
					var loop = loops[loops.length - 1];
					emitExitCleanups(gen, builder, localTypes, loops.length, loop.trapDepth);
					if (builder.isTerminated())
						break;
					loop.breakUsed = true;
					builder.store(loop.breakFlag, builder.constBool(true));
					builder.jump(loop.continueBlock);
				case SContinue:
					if (loops.length == 0)
						throw new InternalError("continue outside loop");
					var loop = loops[loops.length - 1];
					emitExitCleanups(gen, builder, localTypes, loops.length, loop.trapDepth);
					if (builder.isTerminated())
						break;
					builder.jump(loop.continueBlock);
				case SIncrement:
					var local = body.locals[sArg0];
					var valueType = body.types[sArg1];
					var delta = sArg2;
					if (gen.scratch.cells.exists(local)) {
						var cell = builder.load(gen.scratch.cellLocal(local),
							Obj(SymbolTable.intern(gen.scratch.cells.get(local) ?? ""))),
							value = builder.fieldGet(cell, "value", gen.lowerType(valueType)),
							one = (switch valueType {
								case TInt: true;
								default: false;
							}) ? builder.constInt(1) : builder.constFloat(1.0);
						builder.fieldSet(cell, "value", delta > 0 ? builder.add(value, one) : builder.sub(value, one));
					} else {
						var type = gen.localType(localTypes, local, "Missing increment local");
						var one = (switch type {
							case I32: true;
							default: false;
						}) ? builder.constInt(1) : builder.constFloat(1.0);
						builder.store(local, delta > 0 ? builder.add(builder.load(local, type),
							one) : builder.sub(builder.load(local, type), one));
					}
				case SCapturedIncrement:
					var name = body.strings[sArg0];
					var valueType = body.types[sArg1];
					var delta = sArg2;
					var owner = gen.environmentType(localTypes, "Captured increment", name);
					var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
						Obj(SymbolTable.intern(gen.captureCell(name)))),
						value = builder.fieldGet(cell, "value", gen.lowerType(valueType)),
						one = (switch valueType {
							case TInt: true;
							default: false;
						}) ? builder.constInt(1) : builder.constFloat(1.0);
					builder.fieldSet(cell, "value", delta > 0 ? builder.add(value, one) : builder.sub(value, one));
				case SIf:
					var condId:TypedExprId = sArg0;
					var meta = poolBase + sArg1;
					var thenStart = ints[meta], thenCount = ints[meta + 1];
					var elseStart = ints[meta + 2], elseCount = ints[meta + 3];
					if (body.exprKindAt(condId) == KBoolLiteral) {
						if (body.exprArg0At(condId) != 0)
							lowerStmts(gen, body, thenStart, thenCount, builder, localTypes,
								stmtsScopeEnd(body, thenStart, thenCount, spanEnd));
						else
							lowerStmts(gen, body, elseStart, elseCount, builder, localTypes,
								stmtsScopeEnd(body, elseStart, elseCount, spanEnd));
					} else {
						var thenBlock = builder.createBlock(),
							elseBlock = builder.createBlock();
						lowerBranch(gen, body, condId, thenBlock, elseBlock, builder, localTypes);
						builder.select(thenBlock);
						lowerStmts(gen, body, thenStart, thenCount, builder, localTypes,
							stmtsScopeEnd(body, thenStart, thenCount, spanEnd));
						var thenActive = !builder.isTerminated(),
							thenExit = builder.currentBlock();
						builder.select(elseBlock);
						lowerStmts(gen, body, elseStart, elseCount, builder, localTypes,
							stmtsScopeEnd(body, elseStart, elseCount, spanEnd));
						var elseActive = !builder.isTerminated(),
							elseExit = builder.currentBlock(),
							joinBlock = builder.createBlock();
						if (thenActive)
							builder.jumpFrom(thenExit, joinBlock);
						if (elseActive)
							builder.jumpFrom(elseExit, joinBlock);
						if (thenActive || elseActive)
							builder.select(joinBlock);
					}
				case SWhile:
					var condId:TypedExprId = sArg0;
					var bodyStart = sArg1, bodyCount = sArg2;
					var infinite = body.exprKindAt(condId) == KBoolLiteral && body.exprArg0At(condId) != 0
						&& !canBreakCurrentLoop(body, bodyStart, bodyCount);
					var breakFlag = builder.internalLocal('while-break');
					localTypes.set(breakFlag, Bool);
					builder.store(breakFlag, builder.constBool(false));
					var conditionBlock = builder.createBlock(),
						checkBlock = builder.createOpenBlock(),
						bodyBlock = builder.createBlock(),
						afterBlock = builder.createBlock();
					builder.jump(conditionBlock);
					builder.select(checkBlock);
					lowerBranch(gen, body, condId, bodyBlock, afterBlock, builder, localTypes);
					builder.select(bodyBlock);
					var loop:IrLoopContext = {
						breakBlock: afterBlock,
						continueBlock: conditionBlock,
						breakFlag: breakFlag,
						trapDepth: builder.trapDepth(),
						breakUsed: false
					};
					loops.push(loop);
					lowerStmts(gen, body, bodyStart, bodyCount, builder, localTypes,
						stmtsScopeEnd(body, bodyStart, bodyCount, spanEnd));
					loops.pop();
					if (!builder.isTerminated())
						builder.jump(conditionBlock);
					lowerLoopHeader(builder, body.decodeStmtSpan(stmtId), conditionBlock, checkBlock, afterBlock,
						loop);
					builder.select(afterBlock);
					if (infinite)
						builder.markUnreachable();
				case SDoWhile:
					var condId:TypedExprId = sArg0;
					var bodyStart = sArg1, bodyCount = sArg2;
					var breakFlag = builder.internalLocal('do-while-break');
					localTypes.set(breakFlag, Bool);
					builder.store(breakFlag, builder.constBool(false));
					var bodyBlock = builder.createOpenBlock(),
						conditionBlock = builder.createBlock(),
						conditionCheck = builder.createBlock(),
						afterBlock = builder.createBlock();
					builder.jump(bodyBlock);
					builder.select(bodyBlock);
					var loop:IrLoopContext = {
						breakBlock: afterBlock,
						continueBlock: conditionBlock,
						breakFlag: breakFlag,
						trapDepth: builder.trapDepth(),
						breakUsed: false
					};
					loops.push(loop);
					lowerStmts(gen, body, bodyStart, bodyCount, builder, localTypes,
						stmtsScopeEnd(body, bodyStart, bodyCount, spanEnd));
					loops.pop();
					if (!builder.isTerminated())
						builder.jump(conditionBlock);
					lowerLoopHeader(builder, body.decodeStmtSpan(stmtId), conditionBlock, conditionCheck,
						afterBlock, loop);
					builder.select(conditionCheck);
					lowerBranch(gen, body, condId, bodyBlock, afterBlock, builder, localTypes);
					builder.select(afterBlock);
				case SForIn:
					lowerForIn(gen, body, stmtId, spanEnd, builder, localTypes, scopeEnd);
				case SSwitch:
					lowerSwitch(gen, body, stmtId, spanEnd, builder, localTypes);
				case SExpression:
					var exprId:TypedExprId = sArg0;
					lowerExpr(gen, body, exprId, builder, localTypes);
					if ((switch body.types[body.exprTypeAt(exprId)] {
						case TNever: true;
						default: false;
					}))
						builder.markUnreachable();
				default:
					throw new InternalError('Unhandled TypedStmtKind in IrBodyLowering');
			}
		}
	}

	/** Protect the remaining statements from the registration point through block exit. */
	static function lowerCleanupBody(gen:IrGenerator, typedBody:TypedBody, stmtsStart:Int, stmtsCount:Int,
			span:compiler.core.Source.SourceSpan, scopedDisposal:Bool, builder:IrBuilder,
			localTypes:IrLocalTypes):Void {
		var previous = gen.scratch.loweringScopedDisposal;
		gen.scratch.loweringScopedDisposal = scopedDisposal;
		try {
			lowerStmts(gen, typedBody, stmtsStart, stmtsCount, builder, localTypes, span.end);
		} catch (error:haxe.Exception) {
			gen.scratch.loweringScopedDisposal = previous;
			throw error;
		}
		gen.scratch.loweringScopedDisposal = previous;
	}

	/** Emit the applicable cleanups on a return or loop exit, closing only traps crossed by that exit. */
	static function emitExitCleanups(gen:IrGenerator, builder:IrBuilder, localTypes:IrLocalTypes, loopDepth:Int,
			destinationTrapDepth:Int):Void {
		var original = gen.scratch.cleanupRegions,
			depth = builder.trapDepth(),
			index = original.length;
		while (index > 0) {
			index--;
			var region = original[index];
			if (loopDepth > 0 && region.loopDepth < loopDepth)
				break;
			builder.closeTrapsBetween(depth, region.trapDepth - 1);
			depth = region.trapDepth - 1;
			gen.scratch.cleanupRegions = original.slice(0, index);
			lowerCleanupBody(gen, region.typedBody, region.stmtsStart, region.stmtsCount, region.span,
				region.scopedDisposal, builder, localTypes);
			if (builder.isTerminated())
				break;
		}
		gen.scratch.cleanupRegions = original;
		if (!builder.isTerminated())
			builder.closeTrapsBetween(depth, destinationTrapDepth);
	}

	static function lowerCleanupRegionInBody(gen:IrGenerator, body:TypedBody, deferStart:Int, deferCount:Int,
			remStart:Int, remCount:Int, span:compiler.core.Source.SourceSpan, scopedDisposal:Bool,
			builder:IrBuilder, localTypes:IrLocalTypes, scopeEnd:Int):Void {
		var handler = builder.createBlock(), after = builder.createBlock();
		builder.enterTry(handler, after);
		gen.scratch.cleanupRegions.push({
			typedBody: body,
			stmtsStart: deferStart,
			stmtsCount: deferCount,
			span: span,
			trapDepth: builder.trapDepth(),
			loopDepth: gen.loopContexts.length,
			scopedDisposal: scopedDisposal
		});
		lowerStmts(gen, body, remStart, remCount, builder, localTypes, scopeEnd);
		gen.scratch.cleanupRegions.pop();
		var continues = !builder.isTerminated();
		if (continues) {
			builder.leaveTry();
			lowerCleanupBody(gen, body, deferStart, deferCount, span, scopedDisposal, builder, localTypes);
			continues = !builder.isTerminated();
			if (continues)
				builder.jump(after);
		} else
			builder.discardTry();

		builder.select(handler);
		var primary = new TypedLocal('$' + 'cleanup-exception:${handler.id}');
		localTypes.set(primary, Dyn);
		builder.store(primary, builder.caught());
		var suppressed = builder.createBlock(), rethrow = builder.createBlock();
		builder.enterTry(suppressed, rethrow, true);
		lowerCleanupBody(gen, body, deferStart, deferCount, span, scopedDisposal, builder, localTypes);
		if (builder.isTerminated())
			builder.discardTry();
		else {
			builder.leaveTry();
			builder.jump(rethrow);
		}
		builder.select(suppressed);
		builder.caught();
		builder.jump(rethrow);
		builder.select(rethrow);
		builder.rethrow(builder.load(primary, Dyn));
		builder.select(after);
		if (!continues)
			builder.markUnreachable();
	}

	static function lowerFieldAssignSpecial(gen:IrGenerator, body:TypedBody, objId:TypedExprId, objType:CompilerType,
			name:String, valId:TypedExprId, builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var observableBit = gen.observableFieldBit(objType, name);
		var valType = body.types[body.exprTypeAt(valId)];
		if (gen.isErasedGenericOwner(objType) && observableBit == null) {
			var v0 = lowerOwnerReceiver(gen, body, objId, builder, localTypes);
			if (builder.isTerminated())
				return;
			var v1 = lowerExpr(gen, body, valId, builder, localTypes);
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
			var v1 = lowerExpr(gen, body, valId, builder, localTypes);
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
				var arrVal = lowerExpr(gen, body, arrayPlace.array, builder, localTypes);
				if (builder.isTerminated())
					return;
				var idxVal = lowerExpr(gen, body, arrayPlace.index, builder, localTypes);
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
				var assigned = lowerExpr(gen, body, valId, builder, localTypes);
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
					var v0 = lowerExpr(gen, body, objId, builder, localTypes);
					if (builder.isTerminated())
						return;
					var v1 = lowerExpr(gen, body, copy.owner, builder, localTypes);
					if (!builder.isTerminated())
						builder.call(IrOptionalFieldPlaces.copyName(targetOwner, name, sourceOwner, copy.field),
							[v0, v1], Void);
				} else {
					var v0 = lowerExpr(gen, body, objId, builder, localTypes);
					if (builder.isTerminated())
						return;
					var v1 = lowerExpr(gen, body, valId, builder, localTypes);
					if (!builder.isTerminated())
						builder.fieldSet(v0, name, v1);
				}
			} else if (optionalPlace != null) {
				var owner = prepareBodyOptionalFieldPlace(gen, body, optionalPlace, builder, localTypes),
					assigned = lowerExpr(gen, body, valId, builder, localTypes);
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
				var field = IrValueAndArrayLowering.flatFieldAtPath(gen, projection.recordName,
					projection.path.concat([name])),
					layout = field.field.nativeLayout;
				if (layout == null)
					throw new InternalError('Missing Flat field layout for "${field.field.name}"');
				var ptrVal = lowerExpr(gen, body, projection.pointer, builder, localTypes);
				if (builder.isTerminated())
					return;
				var assigned = lowerExpr(gen, body, valId, builder, localTypes);
				if (!builder.isTerminated()) {
					var address = IrValueAndArrayLowering.flatFieldPointer(gen, ptrVal, field.offset, builder);
					if (layout.inlineRecord) {
						var nested = IrValueAndArrayLowering.flatObjectName(gen, field.field.type);
						if (nested == null)
							throw new InternalError('Flat inline field "${field.field.name}" has no Flat value type');
						IrValueAndArrayLowering.lowerFlatValueStore(gen, nested, address, assigned, builder, []);
					} else {
						if (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8)
							throw new InternalError('Unsupported scalar field width ${layout.size} in Flat value "${projection.recordName}"');
						builder.memoryStore(address, assigned, layout.size);
					}
				}
			} else {
				var v0 = lowerExpr(gen, body, objId, builder, localTypes);
				if (builder.isTerminated())
					return;
				var v1 = lowerExpr(gen, body, valId, builder, localTypes);
				if (!builder.isTerminated())
					builder.fieldSet(v0, name, v1);
			}
		}
	}

	/**
	 * Whether a `break` of the loop whose body is the given statements can run: one of its own, as a statement or an
	 * expression, also inside an expression's statements (as in a switch expression's case), not one of a nested loop's body.
	 */
	static function canBreakCurrentLoop(body:TypedBody, start:Int, count:Int):Bool {
		var found = false;
		var visitStmts:Int->Int->Void = (_, _) -> {};
		function visitExpr(eid:TypedExprId):Void {
			if (found)
				return;
			switch body.exprKindAt(eid) {
				case KBreakExpression: found = true;
				default: body.forEachExprChild(eid, visitExpr, visitStmts);
			}
		}
		visitStmts = (sStart:Int, sCount:Int) -> {
			for (i in 0...sCount) {
				if (found)
					return;
				var sid:TypedStmtId = body.poolAt(sStart + i);
				switch body.stmtKindAt(sid) {
					case SBreak: found = true;
					// A nested loop's body breaks that loop; only its condition or iterable runs in this one.
					case SWhile | SDoWhile | SForIn: visitExpr(body.stmtArg0At(sid));
					default: body.forEachStmtChild(sid, visitExpr, visitStmts);
				}
			}
		};
		visitStmts(start, count);
		return found;
	}

	static function isActiveCatchLocal(gen:IrGenerator, body:TypedBody, id:TypedExprId):Bool {
		var active = gen.scratch.catchLocals;
		for (i in 0...active.length)
			if (isCatchLocalRefInBody(body, id, active[i]))
				return true;
		return false;
	}

	static function isLocalReassignedInBody(body:TypedBody, start:Int, count:Int, target:TypedLocal):Bool {
		var mutated = false;
		var checkStmts:Int->Int->Void = (_, _) -> {};
		function checkExpr(eid:TypedExprId):Void {
			if (mutated)
				return;
			switch body.exprKindAt(eid) {
				case KPostfixLocal if (body.locals[body.exprArg0At(eid)] == target):
					mutated = true;
					return;
				case KLambda:
					var meta = body.exprAuxAt(eid);
					var coldData = body.cold;
					var capTable = coldData == null ? null : coldData.captures;
					if (meta >= 0 && capTable != null) {
						var capStart = body.poolAt(meta), capCount = body.poolAt(meta + 1);
						for (ci in 0...capCount) {
							var cap = capTable[capStart + ci];
							if (cap.sourceKind == TypedBodyCapture.SRC_CELL_LOCAL
								&& body.locals[cap.sourceArg0] == target) {
								mutated = true;
								return;
							}
						}
					}
				default:
			}
			body.forEachExprChild(eid, checkExpr, checkStmts);
		}
		checkStmts = (sStart:Int, sCount:Int) -> {
			for (i in 0...sCount) {
				if (mutated)
					return;
				var sid:TypedStmtId = body.poolAt(sStart + i);
				switch body.stmtKindAt(sid) {
					case SAssign | SIncrement if (body.locals[body.stmtArg0At(sid)] == target):
						mutated = true;
						return;
					default:
				}
				body.forEachStmtChild(sid, checkExpr, checkStmts);
			}
		};
		checkStmts(start, count);
		return mutated;
	}

	static function isCatchLocalRefInBody(body:TypedBody, id:TypedExprId, target:TypedLocal):Bool {
		return switch body.exprKindAt(id) {
			case KLocal: body.locals[body.exprArg0At(id)] == target;
			case KToDynamic | KCast | KAbiCast: isCatchLocalRefInBody(body, body.exprArg0At(id), target);
			default: false;
		};
	}

	/**
	 * Whether catch `c` is the only one of its try and ends rethrowing its binding unchanged, so the thrown value is rethrown as
	 * it is. Only a catch that binds the thrown value itself (`TypeRelations.catchesEveryValue`) does: a catch of Exception binds
	 * the exception that wraps a thrown non-exception, and `throw e` throws that wrapper, as in Haxe.
	 */
	static function isRethrowOnlyCatchInBody(body:TypedBody, c:TypedBodyCatch):Bool {
		if (!TypeRelations.catchesEveryValue(body.types[c.type]) || c.stmtsCount == 0)
			return false;
		var target = body.locals[c.local];
		var lastId:TypedStmtId = body.poolAt(c.stmtsStart + c.stmtsCount - 1);
		if (body.stmtKindAt(lastId) != SThrow || !isCatchLocalRefInBody(body, body.stmtArg0At(lastId), target))
			return false;
		if (c.stmtsCount == 1)
			return true;
		var used = false;
		var checkStmts:Int->Int->Void = (_, _) -> {};
		function checkExpr(eid:TypedExprId):Void {
			if (used)
				return;
			switch body.exprKindAt(eid) {
				case KLocal | KPostfixLocal if (body.locals[body.exprArg0At(eid)] == target):
					used = true;
					return;
				case KLambda:
					var meta = body.exprAuxAt(eid);
					var coldData = body.cold;
					var capTable = coldData == null ? null : coldData.captures;
					if (meta >= 0 && capTable != null) {
						var capStart = body.poolAt(meta), capCount = body.poolAt(meta + 1);
						for (ci in 0...capCount) {
							var cap = capTable[capStart + ci];
							if ((cap.sourceKind == TypedBodyCapture.SRC_LOCAL
								|| cap.sourceKind == TypedBodyCapture.SRC_CELL_LOCAL)
								&& body.locals[cap.sourceArg0] == target) {
								used = true;
								return;
							}
						}
					}
				default:
			}
			body.forEachExprChild(eid, checkExpr, checkStmts);
		}
		checkStmts = (sStart:Int, sCount:Int) -> {
			for (i in 0...sCount) {
				if (used)
					return;
				var sid:TypedStmtId = body.poolAt(sStart + i);
				switch body.stmtKindAt(sid) {
					case SAssign | SIncrement if (body.locals[body.stmtArg0At(sid)] == target):
						used = true;
						return;
					default:
				}
				body.forEachStmtChild(sid, checkExpr, checkStmts);
			}
		};
		checkStmts(c.stmtsStart, c.stmtsCount - 1);
		return !used;
	}

	static function lowerTry(gen:IrGenerator, body:TypedBody, stmtId:TypedStmtId, spanEnd:Int,
			builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var tryStart = body.stmtArg0At(stmtId), tryCount = body.stmtArg1At(stmtId);
		var meta = body.stmtArg2At(stmtId);
		var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
		var cold = body.cold;
		var catchTable = cold == null ? null : cold.catches;
		var catchBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.enterTry(catchBlock, afterBlock);
		lowerStmts(gen, body, tryStart, tryCount, builder, localTypes,
			stmtsScopeEnd(body, tryStart, tryCount, spanEnd));
		var tryActive = !builder.isTerminated();
		if (!tryActive)
			builder.discardTry();
		else {
			builder.leaveTry();
			builder.jump(afterBlock);
		}
		builder.select(catchBlock);
		var exception = builder.caught(),
			exceptionLocal = new TypedLocal('$' + 'exception:${catchBlock}'),
			catchActive = false,
			catchesEveryValue = false;
		var exceptionType:IrType = Dyn;
		localTypes.set(exceptionLocal, exceptionType);
		builder.store(exceptionLocal, exception);
		if (cCount == 1 && catchTable != null && isRethrowOnlyCatchInBody(body, catchTable[cStart])) {
			var c = catchTable[cStart];
			if (c.stmtsCount > 1)
				lowerStmts(gen, body, c.stmtsStart, c.stmtsCount - 1, builder, localTypes, c.spanEnd);
			if (!builder.isTerminated())
				builder.rethrow(builder.load(exceptionLocal, Dyn));
			builder.select(afterBlock);
			if (!tryActive)
				builder.markUnreachable();
			return;
		}
		var caughtLocal = new TypedLocal('$' + 'exception-caught:${catchBlock}'),
			unwrappedLocal = new TypedLocal('$' + 'exception-unwrapped:${catchBlock}'),
			madeCaught = false,
			madeUnwrapped = false;
		if (catchTable != null) {
			for (i in 0...cCount)
				switch catchTable[cStart + i].subject {
					case Caught if (!madeCaught):
						madeCaught = true;
						localTypes.set(caughtLocal, Dyn);
						builder.store(caughtLocal,
							builder.toDyn(builder.call(StdlibNames.EXCEPTION_CAUGHT,
							[builder.load(exceptionLocal, Dyn)],
							gen.lowerType(TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.EXCEPTION), [])))));
					case Unwrapped if (!madeUnwrapped):
						madeUnwrapped = true;
						localTypes.set(unwrappedLocal, Dyn);
						builder.store(unwrappedLocal,
							builder.call(StdlibNames.EXCEPTION_CAUGHT_VALUE, [builder.load(exceptionLocal, Dyn)], Dyn));
					default:
				}
			for (i in 0...cCount) {
				var c = catchTable[cStart + i],
					cType = body.types[c.type],
					cLocal = body.locals[c.local],
					catchIrType = gen.lowerType(cType),
					subjectLocal = switch c.subject {
						case Thrown: exceptionLocal;
						case Caught: caughtLocal;
						case Unwrapped: unwrappedLocal;
					},
						nextDispatch:Null<IrBlockId> = null;
				var catchesAll = TypeRelations.catchesEveryValue(cType) || switch cType {
					case TInstance(_, name, _): name.name == StdlibNames.EXCEPTION;
					default: false;
				};
				if (!catchesAll) {
					var handlerBlock = builder.createBlock(),
						mismatchBlock = builder.createBlock();
					nextDispatch = mismatchBlock;
					builder.branch(builder.call("__exception_matches", [
						builder.load(subjectLocal, Dyn),
						builder.typeValue(catchIrType)
					], Bool),
						handlerBlock, mismatchBlock);
					builder.select(handlerBlock);
				} else
					catchesEveryValue = true;
				localTypes.set(cLocal, catchIrType);
				builder.debugLocalCoords(cLocal, body.files[c.spanFile], c.spanStart, c.spanEnd, c.spanEnd);
				var caught = builder.load(subjectLocal, Dyn);
				gen.initializeLocal(cLocal, TypeRelations.catchesEveryValue(cType) ? caught : builder.safeCast(caught,
					catchIrType), builder, localTypes);
				var canRethrow = !gen.scratch.cells.exists(cLocal)
					&& !isLocalReassignedInBody(body, c.stmtsStart, c.stmtsCount, cLocal);
				if (canRethrow)
					gen.scratch.catchLocals.push(cLocal);
				lowerStmts(gen, body, c.stmtsStart, c.stmtsCount, builder, localTypes, c.spanEnd);
				if (canRethrow)
					gen.scratch.catchLocals.pop();
				if (!builder.isTerminated()) {
					catchActive = true;
					builder.jump(afterBlock);
				}
				if (nextDispatch == null)
					break;
				builder.select(nextDispatch);
			}
		}
		if (!catchesEveryValue && !builder.isTerminated())
			builder.rethrow(builder.load(exceptionLocal, Dyn));
		builder.select(afterBlock);
		if (!tryActive && !catchActive)
			builder.markUnreachable();
	}

	static function arrayIteratorSourceInBody(body:TypedBody, id:TypedExprId):TypedExprId {
		if (body.exprKindAt(id) == KCall && body.strings[body.exprArg0At(id)] == "__iterator_new"
			&& body.exprAuxAt(id) == 1) {
			var source:TypedExprId = body.poolAt(body.exprArg1At(id));
			var arrayId:TypedExprId = body.exprKindAt(source) == KToDynamic ? body.exprArg0At(source) : source;
			switch body.types[body.exprTypeAt(arrayId)] {
				case TArray(_): return arrayId;
				default:
			}
		}
		return id;
	}

	/** A fresh array consumed through a fresh iterator. Keep next() on the runtime path if it could be exhausted. */
	static function immediateIteratorArray(gen:IrGenerator, body:TypedBody, iterator:TypedExprId,
			nextType:Null<IrType>):TypedExprId {
		var source = arrayIteratorSourceInBody(body, iterator);
		if (source == iterator)
			return iterator;
		var nonempty = switch body.exprKindAt(source) {
			case KArrayLiteral: body.exprArg1At(source) > 0;
			case KNewArray:
				var length:TypedExprId = body.exprArg1At(source);
				body.exprKindAt(length) == KIntLiteral && body.exprArg0At(length) > 0;
			case KArrayComprehension: false;
			default: return iterator;
		};
		if (nextType == null)
			return source;
		if (!nonempty || !IrIteratorReplacement.replaceable(nextType))
			return iterator;
		return switch body.types[body.exprTypeAt(source)] {
			case TArray(element) if (compiler.ir.IrTypeIdentity.same(gen.lowerArrayElement(element), nextType))
				: source;
			default: iterator;
		};
	}

	static function lowerMapWalkLoopInBody(gen:IrGenerator, body:TypedBody, keyLocal:Null<TypedLocal>,
			valueLocal:Null<TypedLocal>, mapExprId:TypedExprId, keyType:CompilerType, valueType:CompilerType,
			bodyStart:Int, bodyCount:Int, span:compiler.core.Source.SourceSpan, builder:IrBuilder,
			localTypes:IrLocalTypes):Void {
		var names = IrMapLowering.mapWalkNames(gen, builder),
			breakFlag = builder.internalLocal('for-break'),
			scopeEnd = stmtsScopeEnd(body, bodyStart, bodyCount, span.end),
			mapIrType = gen.lowerType(body.types[body.exprTypeAt(mapExprId)]);
		localTypes.set(breakFlag, Bool);
		if (keyLocal != null) {
			localTypes.set(keyLocal, gen.lowerType(keyType));
			builder.debugLocal(keyLocal, span, scopeEnd);
		}
		if (valueLocal != null) {
			localTypes.set(valueLocal, gen.lowerType(valueType));
			builder.debugLocal(valueLocal, span, scopeEnd);
		}
		IrMapLowering.startMapWalkValue(gen, keyType, valueType, mapIrType,
			lowerExpr(gen, body, mapExprId, builder, localTypes),
			names, builder, localTypes);
		builder.store(breakFlag, builder.constBool(false));
		var conditionBlock = builder.createBlock(),
			checkBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(checkBlock);
		IrMapLowering.stepMapWalkByTypes(gen, keyType, valueType, mapIrType, names, bodyBlock, afterBlock, builder);
		builder.select(bodyBlock);
		IrMapLowering.bindMapWalkEntryByTypes(gen, keyType, valueType, mapIrType, names, keyLocal, valueLocal, builder,
			localTypes);
		var loop:IrLoopContext = {
			breakBlock: afterBlock,
			continueBlock: conditionBlock,
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
		gen.loopContexts.push(loop);
		lowerStmts(gen, body, bodyStart, bodyCount, builder, localTypes, scopeEnd);
		gen.loopContexts.pop();
		if (!builder.isTerminated())
			builder.jump(conditionBlock);
		lowerLoopHeader(builder, span, conditionBlock, checkBlock, afterBlock, loop);
		builder.select(afterBlock);
	}

	static function lowerForIn(gen:IrGenerator, body:TypedBody, stmtId:TypedStmtId, spanEnd:Int,
			builder:IrBuilder, localTypes:IrLocalTypes, scopeEnd:Int):Void {
		var sourceIterId:TypedExprId = body.stmtArg0At(stmtId);
		var meta = body.stmtArg1At(stmtId);
		var kId = body.poolAt(meta), vId = body.poolAt(meta + 1);
		var bodyStart = body.poolAt(meta + 2), bodyCount = body.poolAt(meta + 3);
		// Map walks (direct map iteration) lower via IrGenerator's shared map-walk helpers.
		var sourceType = body.types[body.exprTypeAt(sourceIterId)];
		switch sourceType {
			case TMap(keyType, valueType):
				lowerMapWalkLoopInBody(gen, body, kId < 0 ? null : body.locals[kId],
					vId < 0 ? null : body.locals[vId], sourceIterId, keyType, valueType, bodyStart, bodyCount,
					body.decodeStmtSpan(stmtId), builder, localTypes);
				return;
			default:
		}
		var item = kId < 0 ? throw new InternalError("A loop over items binds each item") : body.locals[kId];
		var iterableId = arrayIteratorSourceInBody(body, sourceIterId);
		var iterType = body.types[body.exprTypeAt(iterableId)];
		var arrayLocal = builder.internalLocal('for-array'),
			indexLocal = builder.internalLocal('for-index'),
			breakFlag = builder.internalLocal('for-break'),
			iterator = switch iterType {
				case TIterator(_): true;
				default: false;
			};
		var arrayType:IrType = gen.lowerType(iterType);
		var elementCompilerType:Null<CompilerType> = switch iterType {
			case TArray(element): element;
			case TIterator(element): element;
			default: null;
		};
		var elementType = switch iterType {
			case TArray(element): gen.lowerType(element);
			case TIterator(element): gen.lowerType(element);
			case TRange: I32;
			default: throw new InternalError('For-in iterable is not an array');
		};
		var counted = body.exprKindAt(iterableId) == KRange;
		var rangeStart:TypedExprId = counted ? body.exprArg0At(iterableId) : TypedExprId.NONE;
		var rangeEnd:TypedExprId = counted ? body.exprArg1At(iterableId) : TypedExprId.NONE;
		var rangeEndLocal = builder.internalLocal('for-end');
		if (!counted)
			localTypes.set(arrayLocal, arrayType);
		localTypes.set(indexLocal, I32);
		localTypes.set(breakFlag, Bool);
		localTypes.set(item, elementType);
		var loopSpan = body.decodeStmtSpan(stmtId);
		builder.debugLocal(item, loopSpan, stmtsScopeEnd(body, bodyStart, bodyCount, spanEnd));
		if (counted) {
			localTypes.set(rangeEndLocal, I32);
			builder.store(indexLocal,
				builder.sub(lowerExpr(gen, body, rangeStart, builder, localTypes), builder.constInt(1)));
			builder.store(rangeEndLocal, lowerExpr(gen, body, rangeEnd, builder, localTypes));
		} else
			builder.store(arrayLocal, lowerExpr(gen, body, iterableId, builder, localTypes));
		if (!iterator && !counted)
			builder.store(indexLocal, builder.constInt(-1));
		builder.store(breakFlag, builder.constBool(false));
		var conditionBlock = builder.createBlock(),
			checkBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(checkBlock);
		if (counted) {
			var indexValue = builder.add(builder.load(indexLocal, I32), builder.constInt(1));
			builder.store(indexLocal, indexValue);
			builder.branch(builder.less(indexValue, builder.load(rangeEndLocal, I32)), bodyBlock, afterBlock);
		} else if (iterator)
			builder.branch(builder.iteratorHasNext(builder.load(arrayLocal, arrayType)), bodyBlock, afterBlock);
		else {
			var indexValue = builder.add(builder.load(indexLocal, I32), builder.constInt(1));
			builder.store(indexLocal, indexValue);
			var arrayValue = builder.load(arrayLocal, arrayType);
			builder.branch(builder.less(indexValue, builder.arraySize(arrayValue)), bodyBlock, afterBlock);
		}
		builder.select(bodyBlock);
		if (counted)
			gen.initializeLocal(item, builder.load(indexLocal, I32), builder, localTypes);
		else if (iterator) {
			var next = builder.iteratorNext(builder.load(arrayLocal, arrayType), elementType);
			gen.initializeLocal(item, next, builder, localTypes);
		} else {
			var bodyArray = builder.load(arrayLocal, arrayType),
				bodyIndex = builder.load(indexLocal, I32);
			gen.initializeLocal(item,
				IrValueAndArrayLowering.elementGet(gen, builder, bodyArray, bodyIndex, elementType,
				elementCompilerType), builder, localTypes);
		}
		var loops = gen.loopContexts;
		var loop:IrLoopContext = {
			breakBlock: afterBlock,
			continueBlock: conditionBlock,
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
		loops.push(loop);
		lowerStmts(gen, body, bodyStart, bodyCount, builder, localTypes,
			stmtsScopeEnd(body, bodyStart, bodyCount, spanEnd));
		loops.pop();
		if (!builder.isTerminated())
			builder.jump(conditionBlock);
		lowerLoopHeader(builder, loopSpan, conditionBlock, checkBlock, afterBlock, loop);
		builder.select(afterBlock);
	}

	static function lowerSwitch(gen:IrGenerator, body:TypedBody, stmtId:TypedStmtId, spanEnd:Int,
			builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var subjId:TypedExprId = body.stmtArg0At(stmtId);
		var meta = body.stmtArg1At(stmtId);
		var hasDefault = body.stmtArg2At(stmtId) != 0;
		var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
		var defStart = body.poolAt(meta + 2), defCount = body.poolAt(meta + 3);
		var cold = body.cold;
		var caseTable = cold == null ? null : cold.switchCases;
		var armTable = cold == null ? null : cold.switchArms;
		var subjType = body.types[body.exprTypeAt(subjId)];
		var switchLocal = builder.internalLocal('switch'),
			switchType = gen.lowerType(subjType);
		// Store switch subject: handle tuple directly or single expression without decoding.
		var tuple = false;
		if (body.exprKindAt(subjId) == KTuple) {
			tuple = true;
			var tStart = body.exprArg0At(subjId), tCount = body.exprArg1At(subjId);
			for (index in 0...tCount) {
				var elId:TypedExprId = body.poolAt(tStart + index);
				var elementLocal = IrSwitchLowering.tupleElementLocal(gen, switchLocal, index);
				localTypes.set(elementLocal, gen.lowerType(body.types[body.exprTypeAt(elId)]));
				builder.store(elementLocal, lowerExpr(gen, body, elId, builder, localTypes));
			}
		} else {
			localTypes.set(switchLocal, switchType);
			builder.store(switchLocal, lowerExpr(gen, body, subjId, builder, localTypes));
		}
		var exits:Array<IrBlockId> = [];
		var bodyArms:Array<TypedBodySwitchArm> = [];
		var caseOf:Array<Int> = [];
		var bodies:Array<Null<IrBlockId>> = [for (_ in 0...cCount) null];
		if (caseTable != null && armTable != null) {
			for (caseIndex in 0...cCount) {
				var sc = caseTable[cStart + caseIndex];
				for (a in 0...sc.armsCount) {
					bodyArms.push(armTable[sc.armsStart + a]);
					caseOf.push(caseIndex);
				}
			}
		}
		function lowerCaseBody(caseIndex:Int):Void {
			var cases = caseTable, arms = armTable;
			if (cases == null)
				return;
			var shared = bodies[caseIndex], sc = cases[cStart + caseIndex];
			if (shared != null) {
				builder.jump(shared);
				return;
			}
			if (sc.armsCount > 1) {
				var block = builder.createOpenBlock();
				builder.jump(block);
				builder.select(block);
				bodies[caseIndex] = block;
			}
			var firstArmEnd = arms != null && sc.armsCount > 0 ? arms[sc.armsStart].spanEnd : spanEnd;
			lowerStmts(gen, body, sc.stmtsStart, sc.stmtsCount, builder, localTypes, firstArmEnd);
			if (!builder.isTerminated())
				exits.push(builder.currentBlock());
		}
		var tablePlan = bodySwitchTablePlan(gen, body, subjType, bodyArms, true);
		if (tablePlan != null) {
			var defaultBlock = builder.createBlock();
			lowerBodyTableSwitch(gen, body, tablePlan, bodyArms, switchLocal, switchType, defaultBlock, true, builder,
				localTypes, armIndex -> lowerCaseBody(caseOf[armIndex]));
			builder.select(defaultBlock);
			if (!hasDefault && tablePlan.catchAll < 0 && IrSwitchLowering.isNullableEnumType(gen, subjType))
				IrSwitchLowering.throwUnmatchedNull(gen, builder);
			else if (!hasDefault && (IrSwitchLowering.isEnumType(gen, subjType) || tablePlan.catchAll >= 0))
				builder.markUnreachable();
			else
				lowerStmts(gen, body, defStart, defCount, builder, localTypes,
					stmtsScopeEnd(body, defStart, defCount, spanEnd));
			if (!builder.isTerminated())
				exits.push(builder.currentBlock());
			if (exits.length > 0) {
				var joinBlock = builder.createBlock();
				for (exit in exits)
					builder.jumpFrom(exit, joinBlock);
				builder.select(joinBlock);
			}
		} else {
			var checkBlock = builder.currentBlock(),
				matchesEverything = false,
				nullAsFalse = IrSwitchLowering.readsNullAsFalse(gen, body, subjType, bodyArms, hasDefault);
			for (armIndex in 0...bodyArms.length) {
				var caseIndex = caseOf[armIndex], arm = bodyArms[armIndex];
				if (arm.guardExpr == TypedExprId.NONE && arm.isCatchAll)
					matchesEverything = true;
				var matchBlock = builder.createBlock(),
					bodyBlock = arm.guardExpr == TypedExprId.NONE ? matchBlock : builder.createBlock(),
					nextBlock = builder.createBlock();
				if (arm.arrayPattern != null)
					IrSwitchLowering.lowerSwitchArrayPattern(gen, body, arm.arrayPattern, switchLocal, switchType,
						tuple, armIndex,
						checkBlock, matchBlock, nextBlock, builder, localTypes);
				else if (tuple) {
					builder.select(checkBlock);
					builder.jump(matchBlock);
				} else {
					builder.select(checkBlock);
					var subjectValue = builder.load(switchLocal, switchType);
					if (IrSwitchLowering.isNullableEnumType(gen, subjType) && arm.constructorIndex >= 0) {
						var nonNullBlock = builder.createBlock();
						builder.branch(builder.equal(subjectValue, builder.constNull(switchType)), nextBlock,
							nonNullBlock);
						builder.select(nonNullBlock);
						subjectValue = builder.load(switchLocal, switchType);
					}
					var valueType = IrSwitchLowering.nullableSwitchValueType(gen, subjType),
						predicateBlock = arm.predicates.length == 0 ? matchBlock : builder.createBlock(),
						boolPattern = IrSwitchLowering.boolLiteral(body, arm.valueExpr);
					if (valueType != null && !isNullExpr(body, arm.valueExpr) && !arm.isCatchAll) {
						var nonNullBlock = builder.createBlock();
						builder.branch(builder.equal(subjectValue, builder.constNull(switchType)),
							nullAsFalse && boolPattern == false ? predicateBlock : nextBlock, nonNullBlock);
						builder.select(nonNullBlock);
						subjectValue = gen.abiBoundaryCast(builder, builder.load(switchLocal, switchType),
							gen.lowerType(valueType));
					}
					if (arm.isCatchAll)
						builder.jump(predicateBlock);
					else if (boolPattern != null)
						builder.branch(subjectValue, boolPattern ? predicateBlock : nextBlock,
							boolPattern ? nextBlock : predicateBlock);
					else {
						var switchValue = arm.constructorIndex >= 0
							&& IrSwitchLowering.isEnumType(gen, subjType)
							? builder.enumIndex(subjectValue) : subjectValue;
						var caseValue = arm.constructorIndex >= 0
							? builder.constInt(arm.constructorIndex) : lowerExpr(gen, body, arm.valueExpr, builder,
							localTypes);
						var matches = if (isNullExpr(body, arm.valueExpr)) builder.equal(switchValue,
							builder.constNull(switchType));
						else if ((switch switchValue.type {
							case Bytes: true;
							default: false;
						})) builder.call("__string_equal", [switchValue, caseValue], Bool);
						else if (IrValueAndArrayLowering.isNullableScalar(switchValue.type))
							IrValueAndArrayLowering.lowerNullableScalarEquality(gen, switchValue, caseValue, builder,
								localTypes);
						else builder.equal(switchValue, caseValue);
						builder.branch(matches, predicateBlock, nextBlock);
					}
					if (arm.predicates.length > 0)
						IrSwitchLowering.lowerEnumPredicates(gen, body, switchLocal, switchType, arm.constructorIndex,
							arm.predicates,
							predicateBlock, matchBlock, nextBlock, builder, localTypes);
				}
				builder.select(matchBlock);
				if (arm.subjectBinding >= 0) {
					var subjectBinding = body.locals[arm.subjectBinding];
					localTypes.set(subjectBinding, switchType);
					gen.initializeLocal(subjectBinding, builder.load(switchLocal, switchType), builder, localTypes);
					builder.debugLocalCoords(subjectBinding, body.files[arm.spanFile], arm.spanStart, arm.spanEnd,
						arm.spanEnd);
				}
				if (arm.arrayPattern != null)
					IrSwitchLowering.lowerSwitchArrayPatternBindings(gen, body, arm.arrayPattern, switchLocal,
						switchType, tuple,
						body.files[arm.spanFile], arm.spanStart, arm.spanEnd, builder, localTypes);
				else {
					if (arm.constructorIndex >= 0)
						for (binding in arm.bindings) {
							localTypes.set(binding.local, gen.lowerType(binding.type));
							builder.debugLocalCoords(binding.local, body.files[arm.spanFile], arm.spanStart,
								arm.spanEnd, arm.spanEnd);
						}
					for (binding in arm.bindings)
						gen.initializeLocal(binding.local,
							IrSwitchLowering.lowerEnumBinding(gen, builder, builder.load(switchLocal, switchType),
							arm.constructorIndex,
							binding), builder, localTypes);
				}
				if (arm.guardExpr != TypedExprId.NONE) {
					builder.branch(lowerExpr(gen, body, arm.guardExpr, builder, localTypes), bodyBlock, nextBlock);
					builder.select(bodyBlock);
				}
				lowerCaseBody(caseIndex);
				checkBlock = nextBlock;
			}
			builder.select(checkBlock);
			if (!hasDefault
				&& (tuple || IrSwitchLowering.nullReachesFallback(gen, subjType, nullAsFalse) && !matchesEverything))
				IrSwitchLowering.throwUnmatchedNull(gen, builder);
			else if (!hasDefault && (IrSwitchLowering.isEnumType(gen, subjType) || IrSwitchLowering.isBoolType(subjType)
				|| matchesEverything))
				builder.markUnreachable();
			else
				lowerStmts(gen, body, defStart, defCount, builder, localTypes,
					stmtsScopeEnd(body, defStart, defCount, spanEnd));
			if (!builder.isTerminated())
				exits.push(builder.currentBlock());
			if (exits.length > 0) {
				var joinBlock = builder.createBlock();
				for (exit in exits)
					builder.jumpFrom(exit, joinBlock);
				builder.select(joinBlock);
			}
		}
	}

	static function lowerSwitchExpression(gen:IrGenerator, body:TypedBody, id:TypedExprId, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var subjId:TypedExprId = body.exprArg0At(id);
		var defId:TypedExprId = body.exprArg1At(id);
		var meta = body.exprAuxAt(id);
		var hasDefault = defId != TypedExprId.NONE;
		var cStart = meta < 0 ? 0 : body.poolAt(meta), cCount = meta < 0 ? 0 : body.poolAt(meta + 1);
		var cold = body.cold;
		var caseTable = cold == null ? null : cold.switchExprCases;
		var subjType = body.types[body.exprTypeAt(subjId)];
		var subjectLocal = builder.internalLocal('switch-expression-subject'),
			resultLocal = builder.internalLocal('switch-expression-result'),
			subjectType = gen.lowerType(subjType),
			resultType = gen.lowerType(exprType);
		localTypes.set(resultLocal, resultType);
		var tuple = false;
		if (body.exprKindAt(subjId) == KTuple) {
			tuple = true;
			var tStart = body.exprArg0At(subjId), tCount = body.exprArg1At(subjId);
			for (index in 0...tCount) {
				var elId:TypedExprId = body.poolAt(tStart + index);
				var elementLocal = IrSwitchLowering.tupleElementLocal(gen, subjectLocal, index);
				localTypes.set(elementLocal, gen.lowerType(body.types[body.exprTypeAt(elId)]));
				builder.store(elementLocal, lowerExpr(gen, body, elId, builder, localTypes));
			}
		} else {
			localTypes.set(subjectLocal, subjectType);
			builder.store(subjectLocal, lowerExpr(gen, body, subjId, builder, localTypes));
		}
		var armTable = cold == null ? null : cold.switchArms;
		var bodyArms:Array<TypedBodySwitchArm> = [];
		var caseOf:Array<Int> = [];
		var results:Array<Null<IrBlockId>> = [for (_ in 0...cCount) null];
		if (caseTable != null && armTable != null) {
			for (caseIndex in 0...cCount) {
				var sc = caseTable[cStart + caseIndex];
				for (a in 0...sc.armsCount) {
					bodyArms.push(armTable[sc.armsStart + a]);
					caseOf.push(caseIndex);
				}
			}
		}
		function lowerCaseResult(caseIndex:Int, afterBlock:IrBlockId):Void {
			var cases = caseTable;
			if (cases == null)
				return;
			var shared = results[caseIndex], sc = cases[cStart + caseIndex];
			if (shared != null) {
				builder.jump(shared);
				return;
			}
			if (sc.armsCount > 1) {
				var block = builder.createOpenBlock();
				builder.jump(block);
				builder.select(block);
				results[caseIndex] = block;
			}
			var caseResult = gen.abiBoundaryCast(builder, lowerExpr(gen, body, sc.resultExpr, builder, localTypes),
				resultType);
			if (!builder.isTerminated()) {
				builder.store(resultLocal, caseResult);
				builder.jump(afterBlock);
			}
		}
		var tablePlan = bodySwitchTablePlan(gen, body, subjType, bodyArms, hasDefault);
		if (tablePlan != null) {
			var afterBlock = builder.createBlock(), fallbackBlock = builder.createBlock();
			lowerBodyTableSwitch(gen, body, tablePlan, bodyArms, subjectLocal, subjectType, fallbackBlock, false,
				builder, localTypes, armIndex -> lowerCaseResult(caseOf[armIndex], afterBlock));
			builder.select(fallbackBlock);
			if (!hasDefault && tablePlan.catchAll < 0 && IrSwitchLowering.isNullableEnumType(gen, subjType))
				IrSwitchLowering.throwUnmatchedNull(gen, builder);
			else if (!hasDefault)
				builder.markUnreachable();
			else {
				var fallbackResult = gen.abiBoundaryCast(builder, lowerExpr(gen, body, defId, builder, localTypes),
					resultType);
				if (!builder.isTerminated()) {
					builder.store(resultLocal, fallbackResult);
					builder.jump(afterBlock);
				}
			}
			builder.select(afterBlock);
			return builder.load(resultLocal, resultType);
		}
		var entryBlock = builder.currentBlock(),
			nullAsFalse = IrSwitchLowering.readsNullAsFalse(gen, body, subjType, bodyArms, hasDefault),
			throwsAtFallback = !hasDefault
				&& (tuple || IrSwitchLowering.nullReachesFallback(gen, subjType, nullAsFalse));
		var bodyBlocks:Array<IrBlockId> = [];
		var matchBlocks:Array<IrBlockId> = [];
		var checkBlocks:Array<IrBlockId> = [entryBlock];
		for (armIndex in 0...bodyArms.length) {
			var matchBlock = builder.createBlock();
			matchBlocks.push(matchBlock);
			bodyBlocks.push(bodyArms[armIndex].guardExpr == TypedExprId.NONE ? matchBlock : builder.createBlock());
			if (armIndex + 1 < bodyArms.length)
				checkBlocks.push(builder.createBlock());
		}
		var fallbackBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		if (bodyArms.length == 0)
			builder.jumpFrom(entryBlock, fallbackBlock);
		for (armIndex in 0...bodyArms.length) {
			var arm = bodyArms[armIndex],
				isExhaustiveFinalCase = !hasDefault && armIndex == bodyArms.length - 1
					&& arm.guardExpr == TypedExprId.NONE,
				bodyBlock = bodyBlocks[armIndex],
				nextBlock = armIndex + 1 < bodyArms.length
					? checkBlocks[armIndex + 1]
					: (!hasDefault && !throwsAtFallback ? afterBlock : fallbackBlock);
			var matchBlock = matchBlocks[armIndex];
			if (arm.arrayPattern != null)
				IrSwitchLowering.lowerSwitchArrayPattern(gen, body, arm.arrayPattern, subjectLocal, subjectType, tuple,
					armIndex,
					checkBlocks[armIndex], matchBlocks[armIndex], nextBlock, builder, localTypes);
			else if (tuple) {
				builder.select(checkBlocks[armIndex]);
				builder.jump(matchBlock);
			} else {
				builder.select(checkBlocks[armIndex]);
				var subjectValue = builder.load(subjectLocal, subjectType);
				if (IrSwitchLowering.isNullableEnumType(gen, subjType) && arm.constructorIndex >= 0
					&& !isExhaustiveFinalCase) {
					var nonNullBlock = builder.createBlock();
					builder.branch(builder.equal(subjectValue, builder.constNull(subjectType)), nextBlock,
						nonNullBlock);
					builder.select(nonNullBlock);
					subjectValue = builder.load(subjectLocal, subjectType);
				}
				var valueType = IrSwitchLowering.nullableSwitchValueType(gen, subjType),
					boolPattern = IrSwitchLowering.boolLiteral(body, arm.valueExpr);
				if (valueType != null && !isNullExpr(body, arm.valueExpr) && !arm.isCatchAll
					&& !isExhaustiveFinalCase) {
					var nonNullBlock = builder.createBlock();
					builder.branch(builder.equal(subjectValue, builder.constNull(subjectType)),
						nullAsFalse && boolPattern == false ? matchBlock : nextBlock, nonNullBlock);
					builder.select(nonNullBlock);
					subjectValue = gen.abiBoundaryCast(builder, builder.load(subjectLocal, subjectType),
						gen.lowerType(valueType));
				}
				if (arm.isCatchAll)
					builder.jump(matchBlock);
				else if (isExhaustiveFinalCase) {
					if (arm.constructorIndex >= 0 && IrSwitchLowering.isEnumType(gen, subjType))
						builder.enumIndex(subjectValue);
					builder.jump(matchBlock);
				} else if (boolPattern != null)
					builder.branch(subjectValue, boolPattern ? matchBlock : nextBlock,
						boolPattern ? nextBlock : matchBlock);
				else {
					var comparisonValue = arm.constructorIndex >= 0
						&& IrSwitchLowering.isEnumType(gen, subjType) ? builder.enumIndex(subjectValue) : subjectValue;
					var caseValue = arm.constructorIndex >= 0
						? builder.constInt(arm.constructorIndex) : lowerExpr(gen, body, arm.valueExpr, builder,
						localTypes);
					var matches = if (isNullExpr(body, arm.valueExpr)) builder.equal(comparisonValue,
						builder.constNull(subjectType));
					else if ((switch comparisonValue.type {
						case Bytes: true;
						default: false;
					})) builder.call("__string_equal", [comparisonValue, caseValue], Bool);
					else if (IrValueAndArrayLowering.isNullableScalar(comparisonValue.type))
						IrValueAndArrayLowering.lowerNullableScalarEquality(gen, comparisonValue, caseValue, builder,
							localTypes);
					else builder.equal(comparisonValue, caseValue);
					var predicateBlock = arm.predicates.length == 0 ? matchBlock : builder.createBlock();
					builder.branch(matches, predicateBlock, nextBlock);
					if (arm.predicates.length > 0)
						IrSwitchLowering.lowerEnumPredicates(gen, body, subjectLocal, subjectType, arm.constructorIndex,
							arm.predicates,
							predicateBlock, matchBlock, nextBlock, builder, localTypes);
				}
			}
			builder.select(matchBlock);
			if (arm.subjectBinding >= 0) {
				var subjectBinding = body.locals[arm.subjectBinding];
				localTypes.set(subjectBinding, subjectType);
				gen.initializeLocal(subjectBinding, builder.load(subjectLocal, subjectType), builder, localTypes);
			}
			if (arm.arrayPattern != null)
				IrSwitchLowering.lowerSwitchArrayPatternBindings(gen, body, arm.arrayPattern, subjectLocal, subjectType,
					tuple,
					body.files[arm.spanFile], arm.spanStart, arm.spanEnd, builder, localTypes);
			else {
				for (binding in arm.bindings) {
					localTypes.set(binding.local, gen.lowerType(binding.type));
					gen.initializeLocal(binding.local,
						IrSwitchLowering.lowerEnumBinding(gen, builder, builder.load(subjectLocal, subjectType),
						arm.constructorIndex,
						binding), builder, localTypes);
				}
			}
			if (arm.guardExpr != TypedExprId.NONE) {
				builder.branch(lowerExpr(gen, body, arm.guardExpr, builder, localTypes), bodyBlock, nextBlock);
				builder.select(bodyBlock);
			}
			lowerCaseResult(caseOf[armIndex], afterBlock);
		}
		if (throwsAtFallback) {
			builder.select(fallbackBlock);
			IrSwitchLowering.throwUnmatchedNull(gen, builder);
		} else if (hasDefault) {
			builder.select(fallbackBlock);
			var fallbackResult = gen.abiBoundaryCast(builder, lowerExpr(gen, body, defId, builder, localTypes),
				resultType);
			if (!builder.isTerminated()) {
				builder.store(resultLocal, fallbackResult);
				builder.jump(afterBlock);
			}
		}
		builder.select(afterBlock);
		return builder.load(resultLocal, resultType);
	}

	static function bodyIntLiteral(body:TypedBody, id:TypedExprId):Null<Int> {
		return switch body.exprKindAt(id) {
			case KIntLiteral: body.exprArg0At(id);
			case KCast | KAbiCast: bodyIntLiteral(body, body.exprArg0At(id));
			default: null;
		};
	}

	static function bodySwitchTablePlan(gen:IrGenerator, body:TypedBody, subject:CompilerType,
			arms:Array<TypedBodySwitchArm>, hasFallback:Bool):Null<compiler.ir.gen.IrSwitchLowering.SwitchTablePlan> {
		if (!IrSwitchLowering.isEnumType(gen, subject)) {
			switch subject {
				case TInt:
				default:
					return null;
			}
			var catchAll = -1, keys:Array<Int> = [], low = 0, high = 0, constants = 0;
			for (index in 0...arms.length) {
				var arm = arms[index];
				if (arm.arrayPattern != null || arm.predicates.length > 0 || arm.bindings.length > 0
					|| arm.constructorIndex >= 0)
					return null;
				if (arm.isCatchAll) {
					if (arm.guardExpr != TypedExprId.NONE || index != arms.length - 1)
						return null;
					catchAll = index;
					keys.push(0);
					continue;
				}
				var value = bodyIntLiteral(body, arm.valueExpr);
				if (value == null)
					return null;
				if (constants == 0 || value < low)
					low = value;
				if (constants == 0 || value > high)
					high = value;
				constants++;
				keys.push(value);
			}
			if (constants < IrSwitchLowering.MIN_INT_TABLE_CASES || catchAll < 0 && !hasFallback)
				return null;
			var size = high - low + 1;
			if (size <= 0 || size > IrSwitchLowering.MAX_INT_TABLE_SIZE
				|| size > constants * IrSwitchLowering.INT_TABLE_SPREAD)
				return null;
			var fallbacks:Array<Int> = [], entries = [for (_ in 0...size) -1];
			for (index in 0...arms.length) {
				var next = -1;
				if (index != catchAll)
					for (later in index + 1...arms.length)
						if (later == catchAll || keys[later] == keys[index]) {
							next = later;
							break;
						}
				fallbacks.push(next);
				if (index != catchAll && entries[keys[index] - low] < 0)
					entries[keys[index] - low] = index;
			}
			return {
				fallbacks: fallbacks,
				entries: entries,
				nullArm: catchAll,
				catchAll: catchAll,
				nullable: false,
				offset: low
			};
		}
		if (arms.length < 2)
			return null;
		var nullable = IrSwitchLowering.isNullableEnumType(gen, subject), catchAll = -1;
		for (index in 0...arms.length) {
			var arm = arms[index];
			if (arm.arrayPattern != null)
				return null;
			if (arm.isCatchAll) {
				if (arm.guardExpr != TypedExprId.NONE || index != arms.length - 1)
					return null;
				catchAll = index;
			} else if (isNullExpr(body, arm.valueExpr)) {
				if (!nullable)
					return null;
			} else if (arm.constructorIndex < 0)
				return null;
		}
		var fallbacks:Array<Int> = [], entries:Array<Int> = [], nullArm = -1;
		for (index in 0...arms.length) {
			var arm = arms[index], isNull = !arm.isCatchAll && isNullExpr(body, arm.valueExpr), next = -1;
			if (!arm.isCatchAll)
				for (later in index + 1...arms.length) {
					var other = arms[later];
					if (other.isCatchAll
						|| (isNull ? !other.isCatchAll && isNullExpr(body, other.valueExpr)
						: !isNullExpr(body, other.valueExpr) && other.constructorIndex == arm.constructorIndex)) {
						next = later;
						break;
					}
				}
			fallbacks.push(next);
			if (isNull) {
				if (nullArm < 0)
					nullArm = index;
			} else if (!arm.isCatchAll) {
				while (entries.length <= arm.constructorIndex)
					entries.push(-1);
				if (entries[arm.constructorIndex] < 0)
					entries[arm.constructorIndex] = index;
			}
		}
		return {
			fallbacks: fallbacks,
			entries: entries,
			nullArm: nullArm >= 0 ? nullArm : catchAll,
			catchAll: catchAll,
			nullable: nullable,
			offset: null
		};
	}

	static function lowerBodyTableSwitch(gen:IrGenerator, body:TypedBody,
			plan:compiler.ir.gen.IrSwitchLowering.SwitchTablePlan, arms:Array<TypedBodySwitchArm>,
			subjectLocal:TypedLocal,
			subjectType:IrType, defaultBlock:IrBlockId, debugBindings:Bool, builder:IrBuilder,
			localTypes:IrLocalTypes, lowerArm:Int->Void):Void {
		var entryBlocks = [for (_ in arms) builder.createBlock()],
			matchBlocks = [for (index in 0...arms.length) arms[index].predicates.length == 0
				? entryBlocks[index] : builder.createBlock()];
		function blockOf(arm:Int):IrBlockId
			return arm >= 0 ? entryBlocks[arm] : defaultBlock;
		var otherwise = blockOf(plan.catchAll);
		if (plan.nullable) {
			var tableBlock = builder.createBlock();
			builder.branch(builder.equal(builder.load(subjectLocal, subjectType), builder.constNull(subjectType)),
				blockOf(plan.nullArm), tableBlock);
			builder.select(tableBlock);
		}
		var hasAnyEntry = false;
		for (arm in plan.entries)
			if (arm >= 0) {
				hasAnyEntry = true;
				break;
			}
		if (!hasAnyEntry)
			builder.jump(otherwise);
		else {
			var subject = builder.load(subjectLocal, subjectType), offset = plan.offset;
			builder.switchOn(offset == null ? builder.enumIndex(subject) : offset == 0 ? subject : builder.sub(subject,
				builder.constInt(offset)), [for (arm in plan.entries) arm >= 0 ? entryBlocks[arm] : otherwise],
				otherwise);
		}
		for (index in 0...arms.length) {
			var arm = arms[index], failure = blockOf(plan.fallbacks[index]);
			if (arm.predicates.length > 0)
				IrSwitchLowering.lowerEnumPredicates(gen, body, subjectLocal, subjectType, arm.constructorIndex,
					arm.predicates,
					entryBlocks[index], matchBlocks[index], failure, builder, localTypes);
			builder.select(matchBlocks[index]);
			if (arm.subjectBinding >= 0) {
				var subjectBinding = body.locals[arm.subjectBinding];
				localTypes.set(subjectBinding, subjectType);
				gen.initializeLocal(subjectBinding, builder.load(subjectLocal, subjectType), builder, localTypes);
				if (debugBindings)
					builder.debugLocalCoords(subjectBinding, body.files[arm.spanFile], arm.spanStart, arm.spanEnd,
						arm.spanEnd);
			}
			if (arm.constructorIndex >= 0) {
				for (binding in arm.bindings) {
					localTypes.set(binding.local, gen.lowerType(binding.type));
					if (debugBindings)
						builder.debugLocalCoords(binding.local, body.files[arm.spanFile], arm.spanStart, arm.spanEnd,
							arm.spanEnd);
				}
				for (binding in arm.bindings)
					gen.initializeLocal(binding.local,
						IrSwitchLowering.lowerEnumBinding(gen, builder, builder.load(subjectLocal, subjectType),
						arm.constructorIndex,
						binding), builder, localTypes);
			}
			if (arm.guardExpr != TypedExprId.NONE) {
				var bodyBlock = builder.createBlock();
				builder.branch(lowerExpr(gen, body, arm.guardExpr, builder, localTypes), bodyBlock, failure);
				builder.select(bodyBlock);
			}
			lowerArm(index);
		}
	}

	static function lowerBranch(gen:IrGenerator, body:TypedBody, condId:TypedExprId, whenTrue:IrBlockId,
			whenFalse:IrBlockId, builder:IrBuilder, localTypes:IrLocalTypes):Bool {
		switch body.exprKindAt(condId) {
			case KNot:
				return lowerBranch(gen, body, body.exprArg0At(condId), whenFalse, whenTrue, builder, localTypes);
			case KAnd:
				var middle = builder.createBlock();
				if (!lowerBranch(gen, body, body.exprArg0At(condId), middle, whenFalse, builder, localTypes))
					return false;
				builder.select(middle);
				return lowerBranch(gen, body, body.exprArg1At(condId), whenTrue, whenFalse, builder, localTypes);
			case KOr:
				var middle = builder.createBlock();
				if (!lowerBranch(gen, body, body.exprArg0At(condId), whenTrue, middle, builder, localTypes))
					return false;
				builder.select(middle);
				return lowerBranch(gen, body, body.exprArg1At(condId), whenTrue, whenFalse, builder, localTypes);
			default:
				var value = lowerExpr(gen, body, condId, builder, localTypes);
				if (builder.isTerminated())
					return false;
				builder.branch(value, whenTrue, whenFalse);
				return true;
		}
	}

	static function lowerLogical(gen:IrGenerator, body:TypedBody, leftId:TypedExprId, rightId:TypedExprId, and:Bool,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var resultLocal = builder.internalLocal('logical');
		localTypes.set(resultLocal, Bool);
		var sameKind:TypedExprKind = and ? KAnd : KOr;
		var shortBlock = builder.createBlock(),
			joinBlock = builder.createBlock(),
			valueActive = true,
			valueExit:IrBlockId = builder.currentBlock();
		if (body.exprKindAt(leftId) != sameKind && body.exprKindAt(rightId) != sameKind) {
			var leftVal = lowerExpr(gen, body, leftId, builder, localTypes);
			valueActive = !builder.isTerminated();
			valueExit = builder.currentBlock();
			if (valueActive) {
				var nextBlock = builder.createBlock();
				if (and)
					builder.branch(leftVal, nextBlock, shortBlock);
				else
					builder.branch(leftVal, shortBlock, nextBlock);
				builder.select(nextBlock);
				var rightVal = lowerExpr(gen, body, rightId, builder, localTypes);
				valueActive = !builder.isTerminated();
				valueExit = builder.currentBlock();
				if (valueActive)
					builder.store(resultLocal, rightVal);
			}
		} else {
			var operands:Array<TypedExprId> = [],
				pending:Array<TypedExprId> = [rightId, leftId];
			while (pending.length > 0) {
				var current:TypedExprId = cast pending.pop();
				if (body.exprKindAt(current) == sameKind) {
					pending.push(body.exprArg1At(current));
					pending.push(body.exprArg0At(current));
				} else
					operands.push(current);
			}
			for (index in 0...operands.length) {
				var value = lowerExpr(gen, body, operands[index], builder, localTypes);
				valueActive = !builder.isTerminated();
				valueExit = builder.currentBlock();
				if (!valueActive)
					break;
				if (index == operands.length - 1)
					builder.store(resultLocal, value);
				else {
					var nextBlock = builder.createBlock();
					if (and)
						builder.branch(value, nextBlock, shortBlock);
					else
						builder.branch(value, shortBlock, nextBlock);
					builder.select(nextBlock);
				}
			}
		}
		if (valueActive)
			builder.jumpFrom(valueExit, joinBlock);
		builder.select(shortBlock);
		builder.store(resultLocal, builder.constBool(and ? false : true));
		var shortActive = !builder.isTerminated(),
			shortExit = builder.currentBlock();
		if (shortActive)
			builder.jumpFrom(shortExit, joinBlock);
		builder.select(joinBlock);
		return builder.load(resultLocal, Bool);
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
		var value = lowerExpr(gen, body, id, builder, localTypes);
		return switch value.type {
			case Nullable(Obj(nameSym)): gen.abiBoundaryCast(builder, value, Obj(nameSym));
			default: value;
		};
	}

	/** A call's operands after its receiver. */
	static function withReceiver(receiver:IrValue, arguments:haxe.ds.ReadOnlyArray<IrValue>):Array<IrValue> {
		var values = [receiver];
		for (argument in arguments)
			values.push(argument);
		return values;
	}

	static function lowerOperands(gen:IrGenerator, body:TypedBody, start:Int, count:Int, builder:IrBuilder,
			localTypes:IrLocalTypes, firstOwner:Bool = false):haxe.ds.ReadOnlyArray<IrValue> {
		if (count == 0)
			return IrGenerator.EMPTY_VALUES;
		var values:Array<IrValue> = [];
		for (index in 0...count) {
			var exprId:TypedExprId = body.poolAt(start + index);
			var value = firstOwner && index == 0 ? lowerOwnerReceiver(gen, body, exprId, builder,
				localTypes) : lowerExpr(gen, body, exprId, builder, localTypes);
			if (builder.isTerminated())
				return IrGenerator.EMPTY_VALUES;
			values.push(value);
		}
		return values;
	}

	static function lowerExpr(gen:IrGenerator, body:TypedBody, id:TypedExprId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var ints = body.ints;
		var base = (cast id:Int) * TypedBody.EXPR_STRIDE;
		var packed = ints[base + 1];
		var spanStart:Int, spanEnd:Int;
		if (packed >= 0) {
			spanStart = packed >>> 12;
			spanEnd = spanStart + (packed & 0xFFF);
		} else {
			var lp = (~packed) * 2;
			spanStart = body.longSpanAt(lp);
			spanEnd = body.longSpanAt(lp + 1);
		}
		var cold = body.cold;
		var spanFile = body.files[cold == null || cold.spanFiles == null ? 0 : cold.spanFiles[id]];
		var previous = builder.enterSourceCoords(spanFile, spanStart, spanEnd);
		var exprKind = body.exprKindAt(id);
		// Fast path for non-recursive leaf expressions: avoids try/catch trap setup and lowerExprAt call frame.
		switch exprKind {
			case KLocal:
				var local = body.locals[ints[base + 2]];
				if (!gen.scratch.cells.exists(local)) {
					var type = localTypes.get(local);
					if (type != null) {
						var exprType = body.types[ints[base]];
						var loaded = builder.load(local, type);
						var sameScalar = switch exprType {
							case TInt: type.match(I32);
							case TString: type.match(Bytes);
							case TBool: type.match(Bool);
							case TFloat: type.match(F64);
							case TInt64: type.match(I64);
							default: false;
						};
						var res = sameScalar ? loaded : gen.abiBoundaryCast(builder, loaded, gen.lowerType(exprType));
						builder.restoreSource(previous);
						return res;
					}
				}
			case KIntLiteral:
				var exprType = body.types[ints[base]];
				var res = builder.constInt(ints[base + 2], exprType == TInt ? I32 : gen.lowerType(exprType));
				builder.restoreSource(previous);
				return res;
			case KStringLiteral:
				var res = builder.constString(body.strings[ints[base + 2]]);
				builder.restoreSource(previous);
				return res;
			case KBoolLiteral:
				var res = builder.constBool(ints[base + 2] != 0);
				builder.restoreSource(previous);
				return res;
			case KFloatLiteral:
				var exprType = body.types[ints[base]];
				var res = builder.constFloat(body.floats[ints[base + 2]],
					exprType == TFloat ? F64 : gen.lowerType(exprType));
				builder.restoreSource(previous);
				return res;
			case KVoidLiteral:
				var res = builder.constVoid();
				builder.restoreSource(previous);
				return res;
			default:
		}
		try {
			var result = lowerExprAt(gen, body, id, base, exprKind, builder, localTypes);
			builder.restoreSource(previous);
			return result;
		} catch (error:haxe.Exception) {
			builder.restoreSource(previous);
			throw error;
		}
	}

	static inline function isArithmeticKind(k:TypedExprKind):Bool {
		var v:Int = k;
		return v >= (cast KAdd:Int) && v <= (cast KUnsignedShiftRight:Int);
	}

	static inline function emitArithmeticOp(gen:IrGenerator, kind:TypedExprKind, value:IrValue, right:IrValue,
			nodeType:CompilerType, builder:IrBuilder):IrValue {
		return switch kind {
			case KAdd: IrTypeLowering.wrapNarrow(gen, builder.add(value, right), nodeType, builder);
			case KSub: IrTypeLowering.wrapNarrow(gen, builder.sub(value, right), nodeType, builder);
			case KMul: IrTypeLowering.wrapNarrow(gen, builder.mul(value, right), nodeType, builder);
			case KDiv: IrTypeLowering.wrapNarrow(gen,
				TypeRelations.isUnsignedInteger(nodeType) ? builder.unsignedDiv(value,
				right) : builder.div(value, right), nodeType, builder);
			case KMod: IrTypeLowering.wrapNarrow(gen,
				TypeRelations.isUnsignedInteger(nodeType) ? builder.unsignedMod(value,
				right) : builder.mod(value, right), nodeType, builder);
			case KBitAnd: IrTypeLowering.wrapNarrow(gen, builder.bitAnd(value, right), nodeType, builder);
			case KBitXor: IrTypeLowering.wrapNarrow(gen, builder.bitXor(value, right), nodeType, builder);
			case KBitOr: IrTypeLowering.wrapNarrow(gen, builder.bitOr(value, right), nodeType, builder);
			case KShiftLeft: IrTypeLowering.wrapNarrow(gen, builder.shiftLeft(value, right), nodeType, builder);
			case KShiftRight: IrTypeLowering.wrapNarrow(gen, TypeRelations.isUnsignedInteger(nodeType)
				? builder.unsignedShiftRight(value, right) : builder.shiftRight(value, right), nodeType, builder);
			case KUnsignedShiftRight: IrTypeLowering.wrapNarrow(gen, builder.unsignedShiftRight(value, right), nodeType,
				builder);
			default: throw new InternalError("Expected arithmetic operator in TypedBody chain");
		};
	}

	static function lowerArithmeticChain(gen:IrGenerator, body:TypedBody, rootId:TypedExprId, rootKind:TypedExprKind,
			rootType:CompilerType, leftId:TypedExprId, rightId:TypedExprId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		// Fast path for non-chained binary arithmetic (~80% of all arithmetic ops): zero Array allocation.
		var leftKind = body.exprKindAt(leftId);
		if (!isArithmeticKind(leftKind)
			|| (leftKind == KAdd && isStringAddType(gen, body.types[body.exprTypeAt(leftId)]))) {
			var value = lowerExpr(gen, body, leftId, builder, localTypes);
			if (builder.isTerminated())
				return value;
			var right = lowerExpr(gen, body, rightId, builder, localTypes);
			if (builder.isTerminated())
				return right;
			return emitArithmeticOp(gen, rootKind, value, right, rootType, builder);
		}
		var chain:Array<TypedExprId> = [rootId], leftmost:TypedExprId = leftId;
		while (true) {
			var k = body.exprKindAt(leftmost);
			if (!isArithmeticKind(k))
				break;
			if (k == KAdd && isStringAddType(gen, body.types[body.exprTypeAt(leftmost)]))
				break;
			chain.push(leftmost);
			leftmost = body.exprArg0At(leftmost);
		}
		var value = lowerExpr(gen, body, leftmost, builder, localTypes);
		var index = chain.length;
		while (index-- > 0) {
			if (builder.isTerminated())
				return value;
			var nodeId = chain[index];
			var prev = builder.enterSourceCoords(body.files[body.exprSpanFileAt(nodeId)],
				body.exprSpanStartAt(nodeId), body.exprSpanEndAt(nodeId));
			var right = lowerExpr(gen, body, body.exprArg1At(nodeId), builder, localTypes);
			if (builder.isTerminated()) {
				builder.restoreSource(prev);
				return right;
			}
			value = emitArithmeticOp(gen, body.exprKindAt(nodeId), value, right,
				body.types[body.exprTypeAt(nodeId)], builder);
			builder.restoreSource(prev);
		}
		return value;
	}

	static function collectStringConcat(gen:IrGenerator, body:TypedBody, id:TypedExprId,
			parts:Array<TypedExprId>, foldedTexts:Array<Null<String>>):Void {
		var k = body.exprKindAt(id);
		if (k == KAdd && isStringAddType(gen, body.types[body.exprTypeAt(id)])) {
			collectStringConcat(gen, body, body.exprArg0At(id), parts, foldedTexts);
			collectStringConcat(gen, body, body.exprArg1At(id), parts, foldedTexts);
		} else if (k == KStringLiteral) {
			var text = body.strings[body.exprArg0At(id)];
			var len = parts.length, folded = len > 0 ? foldedTexts[len - 1] : null;
			if (folded != null) {
				foldedTexts[len - 1] = folded + text;
			} else {
				parts.push(id);
				foldedTexts.push(text);
			}
		} else {
			parts.push(id);
			foldedTexts.push(null);
		}
	}

	static function lowerStringConcat(gen:IrGenerator, body:TypedBody, id:TypedExprId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var parts:Array<TypedExprId> = [], foldedTexts:Array<Null<String>> = [];
		collectStringConcat(gen, body, id, parts, foldedTexts);
		if (parts.length == 1) {
			var txt = foldedTexts[0];
			if (txt != null) {
				var p = parts[0];
				var prev = builder.enterSourceCoords(body.files[body.exprSpanFileAt(p)], body.exprSpanStartAt(p),
					body.exprSpanEndAt(p));
				var v = builder.constString(txt);
				builder.restoreSource(prev);
				return v;
			}
			return lowerExpr(gen, body, parts[0], builder, localTypes);
		}
		var values:Array<IrValue> = [];
		for (i in 0...parts.length) {
			var p = parts[i], txt = foldedTexts[i];
			var v = if (txt != null) {
				var prev = builder.enterSourceCoords(body.files[body.exprSpanFileAt(p)], body.exprSpanStartAt(p),
					body.exprSpanEndAt(p));
				var lit = builder.constString(txt);
				builder.restoreSource(prev);
				lit;
			} else lowerExpr(gen, body, p, builder, localTypes);
			if (builder.isTerminated()) {
				values.truncate(0);
				break;
			}
			values.push(v);
		}
		if (values.length == 0)
			return builder.constString("");
		// One concatenation of every part, which a target splits into the concatenations its runtime has (`IrTargetLowering`).
		return values.length == 1 ? values[0] : builder.call("__string_concat", values, Bytes);
	}

	static function lowerExprAt(gen:IrGenerator, body:TypedBody, id:TypedExprId, base:Int, exprKind:TypedExprKind,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var ints = body.ints;
		var exprType = body.types[ints[base]];
		var a0 = ints[base + 2];
		var a1 = ints[base + 3];
		return switch exprKind {
			case KParameterConversion | KParameterOperation:
				throw new InternalError("A type parameter's conversion or operation reached IR generation without being elaborated");
			case KCopy:
				var cold = body.cold;
				var layouts = cold == null ? null : cold.copyLayouts;
				if (layouts == null)
					throw new InternalError("Missing copyLayouts table in TypedBody");
				var layout = layouts[body.exprArg1At(id)];
				switch exprType {
					case TNullable(_):
						builder.call(IrOptionalValueFlow.copyName(layout.name),
							[lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes)], gen.lowerType(exprType));
					default: IrValueAndArrayLowering.copyValue(gen, builder,
						lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes),
						layout, localTypes);
				}
			case KIntLiteral: builder.constInt(a0, gen.lowerType(exprType));
			case KInt64Literal: builder.constInt64(a0, a1);
			case KFloatLiteral: builder.constFloat(body.floats[a0], gen.lowerType(exprType));
			case KStringLiteral: builder.constString(body.strings[a0]);
			case KBoolLiteral: builder.constBool(a0 != 0);
			case KEnumLiteral:
				builder.makeEnum(IrGenerator.enumRuntimeName(exprType), a1, []);
			case KEnumConstruct:
				var meta = ints[base + 4];
				var lowered = meta < 0 ? IrGenerator.EMPTY_VALUES : lowerOperands(gen, body, body.poolAt(meta),
					body.poolAt(meta + 1), builder, localTypes);
				builder.makeEnum(IrGenerator.enumRuntimeName(exprType), a1, [
					for (operand in lowered)
						if (!operand.type.match(Void)) operand
				]);
			case KEnumIndex: builder.enumIndex(lowerExpr(gen, body, a0, builder, localTypes));
			case KEnumField:
				IrSwitchLowering.enumPayload(gen, builder, lowerExpr(gen, body, a0, builder, localTypes), a1,
					ints[base + 4],
					gen.lowerType(exprType));
			case KNullLiteral:
				throw new InternalError('Uncoerced null literal typed as $exprType at ${body.files[body.exprSpanFileAt(id)].path}:${body.exprSpanStartAt(id)}');
			case KVoidLiteral: builder.constVoid();
			case KUnreachable:
				var placeholder = IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
				builder.markUnreachable();
				placeholder;
			case KNoReturn:
				var result = lowerExpr(gen, body, a0, builder, localTypes);
				switch exprType {
					case TNever: result;
					default:
						builder.markUnreachable();
						builder.select(builder.createBlock());
						IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
				}
			case KClassRef: builder.typeDescriptor(body.strings[a0]);
			case KStaticField:
				builder.globalGet(body.strings[a0] + "." + body.strings[a1], gen.lowerType(exprType));
			case KNullableWrap:
				var innerId:TypedExprId = a0;
				var innerKind = body.exprKindAt(innerId);
				if (innerKind == KNullLiteral)
					builder.constNull(gen.lowerType(exprType));
				else if (innerKind == KCast
					&& TypeRelations.equals(body.types[body.exprTypeAt(body.exprArg0At(innerId))],
					exprType) && IrTypeTools.isDynamic(gen.lowerType(exprType)))
					lowerExpr(gen, body, body.exprArg0At(innerId), builder, localTypes);
				else {
					var lowered = lowerExpr(gen, body, innerId, builder, localTypes),
						target = gen.lowerType(exprType);
					gen.sameIrType(lowered.type, target) ? lowered : gen.abiBoundaryCast(builder, lowered, target);
				}
			case KIntToFloat:
				var innerId:TypedExprId = a0;
				if (body.exprKindAt(innerId) == KIntLiteral)
					builder.constFloat(body.exprArg0At(innerId));
				else
					builder.intToFloat(lowerExpr(gen, body, innerId, builder, localTypes));
			case KIntToInt64: builder.intToInt64(lowerExpr(gen, body, a0, builder, localTypes));
			case KFloatToInt: builder.floatToInt(lowerExpr(gen, body, a0, builder, localTypes));
			case KToDynamic:
				var innerId:TypedExprId = a0;
				if (body.exprKindAt(innerId) == KNullLiteral)
					builder.constNull(Dyn);
				else
					IrTypeLowering.boxTyped(gen, body.types[body.exprTypeAt(innerId)],
						lowerExpr(gen, body, innerId, builder,
						localTypes), builder, localTypes);
			// The helpers are named by the enum, which `IrEnumDynamicDispatch` reads back from the name and makes them for.
			case KEnumDynamicBox:
				builder.call(IrEnumDynamicDispatch.boxName(gen.lowerType(body.types[body.exprArg1At(id)])),
					[lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes)], Dyn);
			case KEnumDynamicView:
				builder.call(IrEnumDynamicDispatch.viewName(gen.lowerType(body.types[body.exprArg1At(id)])),
					[lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes)], gen.lowerType(exprType));
			case KLocal:
				var local = body.locals[a0];
				if (!gen.scratch.cells.exists(local)) {
					var type = gen.localType(localTypes, local, "Missing typed local");
					gen.abiBoundaryCast(builder, builder.load(local, type), gen.lowerType(exprType));
				} else {
					var cell = builder.load(gen.scratch.cellLocal(local),
						Obj(SymbolTable.intern(gen.scratch.cells.get(local) ?? "")));
					var st = storageTypeOf(body, id);
					gen.abiBoundaryCast(builder,
						builder.fieldGet(cell, "value", gen.lowerType(st == null ? exprType : st)),
						gen.lowerType(exprType));
				}
			case KCaptured:
				var name = body.strings[body.exprArg0At(id)];
				var owner = gen.environmentType(localTypes, "Captured value", name);
				var st = storageTypeOf(body, id);
				if (!gen.scratch.cellCaptures.exists(name)) {
					gen.abiBoundaryCast(builder,
						builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
						gen.lowerType(st == null ? exprType : st)),
						gen.lowerType(exprType));
				} else {
					var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
						Obj(SymbolTable.intern(gen.captureCell(name))));
					gen.abiBoundaryCast(builder,
						builder.fieldGet(cell, "value", gen.lowerType(st == null ? exprType : st)),
						gen.lowerType(exprType));
				}
			case KFunctionRef: builder.staticClosure(body.strings[body.exprArg0At(id)], gen.lowerType(exprType));
			case KLambda:
				var name = body.strings[body.exprArg0At(id)];
				var envId = body.exprArg1At(id);
				if (envId < 0)
					builder.staticClosure(name, gen.lowerType(exprType));
				else {
					var envName = body.strings[envId];
					var object = builder.newObject(envName);
					var meta = body.exprAuxAt(id);
					var cold = body.cold;
					var capTable = cold == null ? null : cold.captures;
					if (meta >= 0 && capTable != null) {
						var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
						for (i in 0...cCount) {
							var cap = capTable[cStart + i];
							var capStorageType = gen.lowerType(body.types[cap.storageType]);
							var fieldType = switch cap.sourceKind {
								case TypedBodyCapture.SRC_CELL_LOCAL | TypedBodyCapture.SRC_CELL_ENV_FIELD:
									Obj(SymbolTable.intern(body.strings[cap.sourceArg1]));
								default: capStorageType;
							};
							var value = switch cap.sourceKind {
								case TypedBodyCapture.SRC_EXPRESSION:
									gen.abiBoundaryCast(builder,
										lowerExpr(gen, body, cap.sourceArg0, builder, localTypes), capStorageType);
								case TypedBodyCapture.SRC_LOCAL:
									var loc = body.locals[cap.sourceArg0];
									gen.abiBoundaryCast(builder,
										builder.load(loc, gen.localType(localTypes, loc, "Missing captured binding")),
										capStorageType);
								case TypedBodyCapture.SRC_RECEIVER:
									gen.abiBoundaryCast(builder, builder.load(TypedLocal.RECEIVER,
										gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
										"Captured receiver has no ABI local")), capStorageType);
								case TypedBodyCapture.SRC_CELL_LOCAL:
									builder.load(gen.scratch.cellLocal(body.locals[cap.sourceArg0]),
										Obj(SymbolTable.intern(body.strings[cap.sourceArg1])));
								case TypedBodyCapture.SRC_ENV_FIELD:
									gen.abiBoundaryCast(builder,
										builder.fieldGet(builder.load(TypedLocal.RECEIVER,
										gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
										"Capture has no environment")), body.strings[cap.sourceArg0], capStorageType),
										gen.lowerType(body.types[cap.type]));
								default:
									builder.fieldGet(builder.load(TypedLocal.RECEIVER,
										gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
										"Capture has no environment")), body.strings[cap.sourceArg0],
										Obj(SymbolTable.intern(body.strings[cap.sourceArg1])));
							};
							builder.fieldSet(object, body.strings[cap.field],
								gen.sameIrType(fieldType, value.type) ? value : gen.abiBoundaryCast(builder, value,
								fieldType));
						}
					}
					builder.instanceClosure(name, object, gen.lowerType(exprType));
				}
			case KAdd if (isStringAddType(gen, exprType)): lowerStringConcat(gen, body, id, builder, localTypes);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight:
				lowerArithmeticChain(gen, body, id, exprKind, exprType, a0, a1, builder, localTypes);
			case KNegate:
				var innerId:TypedExprId = body.exprArg0At(id);
				var innerType = body.types[body.exprTypeAt(innerId)];
				var typed = lowerExpr(gen, body, innerId, builder, localTypes);
				switch innerType {
					case TInt, TInt64, TNativeScalar("u32" | "u64"):
						builder.sub(builder.constInt(0, gen.lowerType(innerType)), typed);
					case TFloat: builder.mul(typed, builder.constFloat(-1.0));
					case TNativeScalar("f32"): builder.mul(typed, builder.constFloat(-1.0, F32));
					case TNativeScalar("i8" | "u8" | "i16" | "u16"):
						IrTypeLowering.wrapNarrow(gen, builder.sub(builder.constInt(0), typed), innerType, builder);
					default: throw new InternalError('Cannot lower numeric negation for $innerType');
				}
			case KLess:
				var left = lowerExpr(gen, body, a0, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpr(gen, body, a1, builder, localTypes);
				if (builder.isTerminated())
					return right;
				TypeRelations.isUnsignedInteger(body.types[body.exprTypeAt(a0)]) ? builder.unsignedLess(left,
					right) : builder.less(left, right);
			case KLessEqual:
				var left = lowerExpr(gen, body, a0, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpr(gen, body, a1, builder, localTypes);
				if (builder.isTerminated())
					return right;
				TypeRelations.isUnsignedInteger(body.types[body.exprTypeAt(a0)]) ? builder.unsignedLessEqual(left,
					right) : builder.lessEqual(left, right);
			case KNot:
				builder.equal(lowerExpr(gen, body, a0, builder, localTypes), builder.constBool(false));
			case KAnd: lowerLogical(gen, body, a0, a1, true, builder, localTypes);
			case KOr: lowerLogical(gen, body, a0, a1, false, builder, localTypes);
			case KEqual:
				var a:TypedExprId = a0, b:TypedExprId = a1;
				var aType = body.types[body.exprTypeAt(a)], bType = body.types[body.exprTypeAt(b)];
				if (isScalarNonNullType(aType) && isScalarNonNullType(bType)) {
					var left = lowerExpr(gen, body, a, builder, localTypes);
					if (builder.isTerminated())
						return left;
					var right = lowerExpr(gen, body, b, builder, localTypes);
					if (builder.isTerminated())
						return right;
					builder.equal(left, right);
				} else if (aType == TString && bType == TString && !isNullExpr(body, a) && !isNullExpr(body, b)) {
					var left = lowerExpr(gen, body, a, builder, localTypes);
					if (builder.isTerminated())
						return left;
					var right = lowerExpr(gen, body, b, builder, localTypes);
					if (builder.isTerminated())
						return right;
					builder.call("__string_equal", [left, right], Bool);
				} else {
					var aIsNull = isNullExpr(body, a), bIsNull = isNullExpr(body, b);
					var nullableField = ((aIsNull && body.exprKindAt(b) == KField
						&& IrValueAndArrayLowering.isNullableValueType(gen, bType))
						|| (bIsNull && body.exprKindAt(a) == KField
						&& IrValueAndArrayLowering.isNullableValueType(gen, aType)))
						? nullableFieldComparedWithNullInBody(gen, body, a, b) : null;
					if (nullableField != null) {
						var place = optionalFieldPlaceInBody(gen, body, nullableField.owner), present:IrValue;
						if (place == null) {
							var owner = lowerExpr(gen, body, nullableField.owner, builder, localTypes);
							present = builder.fieldGet(owner, IrOptionalFieldPlaces.present(nullableField.field, []),
								Bool);
						} else {
							var owner = prepareBodyOptionalFieldPlace(gen, body, place, builder, localTypes);
							present = builder.fieldGet(builder.load(owner.local, owner.type),
								IrOptionalFieldPlaces.present(place.field, place.path.concat([nullableField.field])),
								Bool);
						}
						builder.equal(present, builder.constBool(false));
					} else if (nullableScalarEqualityInBody(gen, body, a, b)) {
						var left = lowerExpr(gen, body, a, builder, localTypes);
						if (builder.isTerminated())
							return left;
						var right = lowerExpr(gen, body, b, builder, localTypes);
						if (builder.isTerminated())
							return right;
						IrValueAndArrayLowering.lowerNullableScalarEquality(gen, left, right, builder, localTypes);
					} else if ((aIsNull && isNullableEnumExpr(gen, body, b))
						|| (bIsNull && isNullableEnumExpr(gen, body, a))) {
						// A test for null, which reads no case: the other operand may be typed non-null by what was last
						// written there, and the literal has no case index to compare with.
						var value = lowerExpr(gen, body, aIsNull ? b : a, builder, localTypes);
						if (builder.isTerminated())
							return value;
						builder.equal(value, builder.constNull(value.type));
					} else if (isNullableEnumExpr(gen, body, a) || isNullableEnumExpr(gen, body, b)) {
						var left = lowerExpr(gen, body, a, builder, localTypes);
						if (builder.isTerminated())
							return left;
						var right = lowerExpr(gen, body, b, builder, localTypes);
						if (builder.isTerminated())
							return right;
						IrValueAndArrayLowering.lowerNullableEnumEqualityFlags(gen, isNullableEnumExpr(gen, body, a),
							isNullableEnumExpr(gen, body, b), left, right, builder, localTypes);
					} else {
						var left = lowerExpr(gen, body, a, builder, localTypes);
						if (builder.isTerminated())
							return left;
						var right = lowerExpr(gen, body, b, builder, localTypes);
						if (builder.isTerminated())
							return right;
						var isEnum = IrSwitchLowering.isDirectEnumType(gen, aType) && !aIsNull && !bIsNull;
						if (isEnum) {
							left = builder.enumIndex(left);
							right = builder.enumIndex(right);
						}
						if (!aIsNull && !bIsNull && IrTypeLowering.isIdentityReference(gen, aType)
							&& IrTypeLowering.isIdentityReference(gen, bType))
							builder.callSymbol(IrReferenceIdentity.symbol(), [left, right], Bool);
						else if (aIsNull || bIsNull)
							builder.equal(left, right);
						else {
							var aIr = gen.lowerType(aType);
							if (aIr.match(Bytes))
								builder.call("__string_equal", [left, right], Bool);
							else if (IrTypeTools.isDynamic(aIr) || IrTypeTools.isDynamic(gen.lowerType(bType)))
								builder.call("__dynamic_equal", [left, right], Bool);
							else
								builder.equal(left, right);
						}
					}
				}
			case KTypeTest:
				var testKind = body.exprAuxAt(id) == 0 ? TypeTestKind.Instance : TypeTestKind.Exact;
				gen.typeTest(builder, lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes),
					body.types[body.exprArg1At(id)], testKind);
			case KCall:
				var name = body.strings[a0];
				var firstChar = name.length > 0 ? StringTools.fastCodeAt(name, 0) : 0;
				var argsStart = a1, argsCount = ints[base + 4];
				var handledCall:Null<IrValue> = null;
				if (firstChar == "$".code) {
					if (name == "$value.place" && argsCount == 1) {
						handledCall = lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
					} else if (name == "$receiver.checked" && argsCount == 1) {
						var checked = lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
						if (!builder.isTerminated())
							builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [checked], Void);
						handledCall = checked;
					} else if (name == "$rawptr.isNull" && argsCount == 1) {
						handledCall = builder.equal(lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes),
							builder.constNull(RawPtr));
					} else if (name == "$rawptr.load" && argsCount == 3) {
						var ptrId:TypedExprId = body.poolAt(argsStart),
							sizeId:TypedExprId = body.poolAt(argsStart + 1),
							signedId:TypedExprId = body.poolAt(argsStart + 2);
						if (body.exprKindAt(sizeId) != KIntLiteral)
							throw new InternalError("RawPtr.load width must be constant");
						if (body.exprKindAt(signedId) != KBoolLiteral)
							throw new InternalError("RawPtr.load signedness must be constant");
						handledCall = builder.memoryLoad(lowerExpr(gen, body, ptrId, builder, localTypes),
							gen.lowerType(exprType), body.exprArg0At(sizeId), body.exprArg0At(signedId) != 0);
					} else if (name == compiler.types.typing.calls.RawMemoryCalls.SPAN_ELEMENT && argsCount == 4) {
						var spanId:TypedExprId = body.poolAt(argsStart),
							idxId:TypedExprId = body.poolAt(argsStart + 1),
							sizeId:TypedExprId = body.poolAt(argsStart + 2),
							signedId:TypedExprId = body.poolAt(argsStart + 3);
						if (body.exprKindAt(sizeId) != KIntLiteral)
							throw new InternalError("Span element width must be constant");
						if (body.exprKindAt(signedId) != KBoolLiteral)
							throw new InternalError("Span element signedness must be constant");
						var v0 = lowerExpr(gen, body, spanId, builder, localTypes);
						if (builder.isTerminated())
							return v0;
						var v1 = lowerExpr(gen, body, idxId, builder, localTypes);
						if (builder.isTerminated())
							return v1;
						handledCall = builder.spanGet(v0, v1, gen.lowerType(exprType), body.exprArg0At(sizeId),
							body.exprArg0At(signedId) != 0);
					} else if (name == "$rawptr.offset" && argsCount == 3) {
						var ptrId:TypedExprId = body.poolAt(argsStart),
							cntId:TypedExprId = body.poolAt(argsStart + 1),
							strideId:TypedExprId = body.poolAt(argsStart + 2);
						if (body.exprKindAt(strideId) != KIntLiteral)
							throw new InternalError("RawPtr.offset stride must be constant");
						var v0 = lowerExpr(gen, body, ptrId, builder, localTypes);
						if (builder.isTerminated())
							return v0;
						var v1 = lowerExpr(gen, body, cntId, builder, localTypes);
						if (builder.isTerminated())
							return v1;
						handledCall = builder.pointerOffset(v0,
							builder.mul(v1, builder.constInt(body.exprArg0At(strideId))));
					} else if (name == "$rawptr.byteOffset" && argsCount == 2) {
						var v0 = lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
						if (builder.isTerminated())
							return v0;
						var v1 = lowerExpr(gen, body, body.poolAt(argsStart + 1), builder, localTypes);
						if (builder.isTerminated())
							return v1;
						handledCall = builder.pointerOffset(v0, v1);
					} else if (name == "$reactive.changeEquals" && argsCount == 2) {
						var leftId:TypedExprId = body.poolAt(argsStart),
							rightId:TypedExprId = body.poolAt(argsStart + 1);
						var v0 = lowerExpr(gen, body, leftId, builder, localTypes);
						if (builder.isTerminated())
							return v0;
						var v1 = lowerExpr(gen, body, rightId, builder, localTypes);
						if (builder.isTerminated())
							return v1;
						handledCall = IrTypeTools.isDynamic(v0.type)
							? IrValueAndArrayLowering.lowerDynamicChangeEquality(gen, v0, v1, builder,
							localTypes) : builder.equal(IrValueAndArrayLowering.observableFieldChanged(gen,
							body.types[body.exprTypeAt(leftId)],
							v0, v1, builder, localTypes), builder.constBool(false));
					} else if (name == "$optional-cell-local" && argsCount == 1) {
						var markerId:TypedExprId = body.poolAt(argsStart);
						if (body.exprKindAt(markerId) != KLocal)
							throw new InternalError("Invalid local cell place");
						handledCall = builder.load(gen.scratch.cellLocal(body.locals[body.exprArg0At(markerId)]),
							gen.lowerType(exprType));
					} else if (name == "$optional-cell-captured" && argsCount == 1) {
						var markerId:TypedExprId = body.poolAt(argsStart);
						if (body.exprKindAt(markerId) != KLocal)
							throw new InternalError("Invalid captured cell place");
						var capName = body.locals[body.exprArg0At(markerId)].text;
						var owner = gen.environmentType(localTypes, "Captured cell", capName);
						handledCall = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), capName,
							gen.lowerType(exprType));
					} else if ((name == "$rawptr.load.flat" || name == "$rawptr.ref.flat") && argsCount == 1) {
						var flatName = IrValueAndArrayLowering.flatValueObjectName(gen, exprType);
						if (flatName == null)
							throw new InternalError('RawPtr flat load lost its concrete value record type: $exprType');
						handledCall = IrValueAndArrayLowering.lowerFlatValueLoad(gen, flatName,
							lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes), builder, []);
					} else if (name == "$rawptr.store" && argsCount == 3) {
						var ptrId:TypedExprId = body.poolAt(argsStart),
							valId:TypedExprId = body.poolAt(argsStart + 1),
							sizeId:TypedExprId = body.poolAt(argsStart + 2);
						if (body.exprKindAt(sizeId) != KIntLiteral)
							throw new InternalError("RawPtr.store width must be constant");
						var v0 = lowerExpr(gen, body, ptrId, builder, localTypes);
						if (builder.isTerminated())
							return v0;
						var v1 = lowerExpr(gen, body, valId, builder, localTypes);
						if (builder.isTerminated())
							return v1;
						builder.memoryStore(v0, v1, body.exprArg0At(sizeId));
						handledCall = builder.constVoid();
					} else if (name == "$rawptr.store.flat" && argsCount == 2) {
						var ptrId:TypedExprId = body.poolAt(argsStart),
							valId:TypedExprId = body.poolAt(argsStart + 1);
						var valType = body.types[body.exprTypeAt(valId)];
						var flatName = IrValueAndArrayLowering.flatValueObjectName(gen, valType);
						if (flatName == null)
							throw new InternalError('RawPtr flat store lost its concrete value record type: $valType');
						var v0 = lowerExpr(gen, body, ptrId, builder, localTypes);
						if (builder.isTerminated())
							return v0;
						var v1 = lowerExpr(gen, body, valId, builder, localTypes);
						if (builder.isTerminated())
							return v1;
						IrValueAndArrayLowering.lowerFlatValueStore(gen, flatName, v0, v1, builder, []);
						handledCall = builder.constVoid();
					} else if (name == "$rawptr.frameBytes" && argsCount == 1) {
						handledCall = builder.call(compiler.ir.passes.IrTargetLowering.FRAME_BYTES,
							[lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes)], RawPtr);
					} else if (name == "$map.floatKeyEquals" && argsCount == 2) {
						var v0 = lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
						if (builder.isTerminated())
							return v0;
						var v1 = lowerExpr(gen, body, body.poolAt(argsStart + 1), builder, localTypes);
						if (builder.isTerminated())
							return v1;
						handledCall = IrValueAndArrayLowering.lowerFloatMapKeyEquality(gen, v0, v1, builder,
							localTypes);
					}
				} else if (firstChar == "_".code) {
					if (name == "__iterator_new" && argsCount == 1) {
						var srcId:TypedExprId = body.poolAt(argsStart);
						var arrId:TypedExprId = body.exprKindAt(srcId) == KToDynamic ? body.exprArg0At(srcId) : srcId;
						var targetId:TypedExprId = body.types[body.exprTypeAt(arrId)].match(TArray(_)) ? arrId : srcId;
						handledCall = builder.iteratorNew(lowerExpr(gen, body, targetId, builder, localTypes));
					} else if ((name == "__iterator_has_next" || name == "__iterator_next") && argsCount == 1) {
						var iterator:TypedExprId = body.poolAt(argsStart);
						var nextType:Null<IrType> = name == "__iterator_next" ? gen.lowerType(exprType) : null;
						var source = immediateIteratorArray(gen, body, iterator, nextType);
						// Lower the entire source once, including effects of elements after the first.
						var value = lowerExpr(gen, body, source, builder, localTypes);
						if (builder.isTerminated())
							return value;
						if (source == iterator)
							handledCall = nextType == null
								? builder.iteratorHasNext(value) : builder.iteratorNext(value, nextType);
						else
							handledCall = nextType == null ? builder.less(builder.constInt(0), builder.arraySize(value))
								: IrValueAndArrayLowering.elementGet(gen, builder, value, builder.constInt(0), nextType,
								exprType);
					} else if (name == "__std_string" && argsCount == 1) {
						// A target with natives that print an Int or a Float without boxing it calls them (`IrTargetLowering`).
						handledCall = builder.call(name,
							[lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes)],
							gen.lowerType(exprType));
					} else if (name == "__array_clear_slot" && argsCount == 2) {
						var v0 = lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes);
						if (builder.isTerminated())
							return v0;
						var v1 = lowerExpr(gen, body, body.poolAt(argsStart + 1), builder, localTypes);
						if (builder.isTerminated())
							return v1;
						var element = IrValueAndArrayLowering.arrayElementType(gen, v0);
						if (element == null)
							throw new InternalError("An array slot clear lost its array operand");
						// A value object has no default to store: the element is made empty, by its array's storage
						// (`IrValueArrayElementRewrite`).
						if (IrValueAndArrayLowering.arrayValueElement(gen, element))
							builder.call(IrValueArrayElementRewrite.CLEAR_SLOT, [v0, v1], Void);
						else
							IrValueAndArrayLowering.elementSet(gen, builder, v0, v1,
								IrInstructions.zero(builder, element));
						handledCall = builder.constVoid();
					} else if (name == "__reference_equal" && argsCount == 2) {
						handledCall = builder.callSymbol(IrReferenceIdentity.symbol(),
							lowerOperands(gen, body, argsStart, argsCount, builder, localTypes), Bool);
					}
				} else if (argsCount == 1 && (firstChar == "s".code || firstChar == "r".code)
					&& (name == StdlibNames.INT64_TO_INT || name == StdlibNames.INT64_TO_FLOAT
					|| name == StdlibNames.VALUE_TEXT_OF)) {
					if (name == StdlibNames.INT64_TO_INT) {
						handledCall = builder.int64ToInt(lowerExpr(gen, body, body.poolAt(argsStart), builder,
							localTypes));
					} else if (name == StdlibNames.INT64_TO_FLOAT) {
						handledCall = builder.int64ToFloat(lowerExpr(gen, body, body.poolAt(argsStart), builder,
							localTypes));
					} else {
						handledCall = builder.call(name,
							[lowerExpr(gen, body, body.poolAt(argsStart), builder, localTypes)],
							gen.lowerType(exprType));
					}
				}
				if (handledCall != null) {
					handledCall;
				} else {
					var specPlace = (argsCount > 0 && compiler.semantic.GeneratedNames.isSpecialization(name)
						&& hasSpecialPlace(gen, body, body.poolAt(argsStart)))
						? optionalFieldPlaceInBody(gen, body, body.poolAt(argsStart)) : null;
					if (specPlace != null) {
						var owner = prepareBodyOptionalFieldPlace(gen, body, specPlace, builder, localTypes),
							arguments = lowerOperands(gen, body, argsStart + 1, argsCount - 1, builder, localTypes),
							declaring = IrValueAndArrayLowering.optionalFieldOwner(gen, owner.type, specPlace.field),
							receiver = builder.load(owner.local, owner.type);
						if (!gen.sameIrType(owner.type, Obj(SymbolTable.intern(declaring))))
							receiver = builder.upcast(receiver, Obj(SymbolTable.intern(declaring)));
						builder.call(IrOptionalFieldPlaces.callName(specPlace.field, name, specPlace.path),
							withReceiver(receiver, arguments), gen.lowerType(exprType));
					} else {
						var directBase = argsCount > 0 && isCurrentObjectInBody(body, body.poolAt(argsStart))
							&& IrTypeLowering.directBaseMethod(gen, name, localTypes);
						builder.call(name, lowerOperands(gen, body, argsStart, argsCount, builder, localTypes,
							directBase), gen.lowerType(exprType));
					}
				}
			case KCNativeCall:
				builder.cNativeCall(body.strings[body.exprArg0At(id)],
					lowerOperands(gen, body, body.exprArg1At(id), body.exprAuxAt(id), builder, localTypes),
					gen.lowerType(exprType));
			case KCollectionCall:
				var recId:TypedExprId = body.exprArg0At(id);
				var written = body.strings[body.exprArg1At(id)];
				var operation = switch written {
					case "keyArray": "keys";
					case "valueArray": "values";
					default: written;
				};
				var recType = body.types[body.exprTypeAt(recId)];
				var meta = body.exprAuxAt(id);
				var argsStart = meta < 0 ? 0 : body.poolAt(meta), argsCount = meta < 0 ? 0 : body.poolAt(meta + 1);
				var lowered:Array<IrValue> = [];
				var recVal = lowerExpr(gen, body, recId, builder, localTypes);
				if (!builder.isTerminated()) {
					lowered.push(recVal);
					for (i in 0...argsCount) {
						var v = lowerExpr(gen, body, body.poolAt(argsStart + i), builder, localTypes);
						if (builder.isTerminated()) {
							lowered.truncate(0);
							break;
						}
						lowered.push(v);
					}
				}
				if (lowered.length == 0)
					recVal;
				else switch recType {
					case TArray(element) if ((operation == "value_index_of" || operation == "index_of")
						&& IrValueAndArrayLowering.usesArraySearchEquality(gen, element)):
						IrValueAndArrayLowering.lowerValueArrayIndexOf(gen, builder, localTypes, element, lowered);
					case TArray(element) if (operation == "remove"
						&& IrValueAndArrayLowering.usesArraySearchEquality(gen, element)):
						IrValueAndArrayLowering.lowerValueArrayRemove(gen, builder, localTypes, element, lowered);
					case TArray(element):
						IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, operation, lowered,
							gen.lowerType(exprType));
					case TMap(key, value) if (operation == "set"):
						IrMapLowering.lowerMapSet(gen, builder, lowered[0], lowered[1], lowered[2], key, value);
					case TMap(key, value) if (operation == "keys"):
						IrMapLowering.lowerMapKeys(gen, builder, localTypes, lowered[0], key, value);
					case TMap(key, value):
						var arguments = lowered.slice(1);
						if ((operation == "exists" || operation == "remove") && arguments.length > 0)
							arguments[0] = IrMapLowering.lowerMapKey(gen, builder, arguments[0], key);
						IrMapLowering.lowerSpecializedMapCall(gen, builder, lowered[0], operation, arguments, key,
							value,
							gen.lowerType(exprType));
					default: throw new InternalError("Collection operation requires an Array or Map receiver");
				}
			case KConditional:
				var yesBlock = builder.createBlock(),
					noBlock = builder.createBlock(),
					afterBlock = builder.createBlock(),
					conditionalLocal = builder.internalLocal('conditional'),
					resultType = gen.lowerType(exprType);
				localTypes.set(conditionalLocal, resultType);
				lowerBranch(gen, body, body.exprArg0At(id), yesBlock, noBlock, builder, localTypes);
				builder.select(yesBlock);
				var yesValue = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (!builder.isTerminated()) {
					builder.store(conditionalLocal, yesValue);
					builder.jump(afterBlock);
				}
				builder.select(noBlock);
				var noValue = lowerExpr(gen, body, body.exprAuxAt(id), builder, localTypes);
				if (!builder.isTerminated()) {
					builder.store(conditionalLocal, noValue);
					builder.jump(afterBlock);
				}
				builder.select(afterBlock);
				builder.load(conditionalLocal, resultType);
			case KBlockExpression:
				var placeholder = IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
				lowerStmts(gen, body, body.exprArg0At(id), body.exprArg1At(id), builder, localTypes,
					body.exprSpanEndAt(id));
				if (builder.isTerminated()) placeholder;
				else lowerExpr(gen, body, body.exprAuxAt(id), builder, localTypes);
			case KThrowExpression:
				var thrown = builder.toDyn(lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes));
				if (isActiveCatchLocal(gen, body, body.exprArg0At(id)))
					builder.rethrow(thrown);
				else
					builder.throwValue(thrown);
				builder.select(builder.createBlock());
				IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
			case KCast | KAbiCast:
				var valId:TypedExprId = a0;
				var valType = body.types[body.exprTypeAt(valId)];
				var emptyRoElement:Null<CompilerType> = null;
				if (body.exprKindAt(valId) == KArrayLiteral && body.exprArg1At(valId) == 0) {
					switch exprType {
						case TAbstract(absId, _, TArray(el)) if (absId.name == "haxe.ds.ReadOnlyArray"
							|| absId.name == StdlibNames.READONLY_ARRAY):
							emptyRoElement = el;
						default:
					}
				}
				if (emptyRoElement != null)
					IrValueAndArrayLowering.lowerEmptyReadOnlyArray(gen, builder, emptyRoElement);
				else
					lowerCastValue(gen, body, id, valId, valType, exprType, exprKind == KCast, builder, localTypes);
			case KSwitchExpression:
				lowerSwitchExpression(gen, body, id, exprType, builder, localTypes);
			case KClosureCall:
				var calleeId:TypedExprId = body.exprArg0At(id);
				var argsStart = body.exprArg1At(id), argsCount = body.exprAuxAt(id);
				var calleeVal = lowerExpr(gen, body, calleeId, builder, localTypes);
				if (builder.isTerminated())
					return calleeVal;
				var loweredArgs = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes);
				if (builder.isTerminated())
					return calleeVal;
				builder.callClosure(calleeVal, loweredArgs, gen.lowerType(exprType));
			case KToInterface:
				builder.toVirtual(lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes),
					Virtual(SymbolTable.intern(body.strings[body.exprArg1At(id)])));
			case KNew:
				var typeName = body.strings[body.exprArg0At(id)];
				var hasConstructor = body.exprArg1At(id) != 0;
				var meta = body.exprAuxAt(id);
				var argsStart = meta < 0 ? 0 : body.poolAt(meta), argsCount = meta < 0 ? 0 : body.poolAt(meta + 1);
				var resultType = gen.lowerType(exprType),
					physicalName = switch resultType {
						case Obj(nameSym): var name = nameSym.name();
							name;
						default: typeName;
					};
				if (gen.facts.isValueClass(physicalName)) {
					var constructed = hasConstructor ? builder.call('$physicalName.new',
						lowerOperands(gen, body, argsStart, argsCount, builder, localTypes),
						Obj(SymbolTable.intern(physicalName))) : builder.valueInit(physicalName);
					switch resultType {
						case Dyn: builder.toDyn(constructed);
						default: constructed;
					}
				} else {
					var object = builder.newObject(physicalName),
						objectType:IrType = Obj(SymbolTable.intern(physicalName)),
						objectLocal = builder.internalLocal('new-object');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					for (array in gen.erasedArrayElements(exprType, physicalName))
						builder.fieldSet(builder.load(objectLocal, objectType), array.field,
							builder.typeValue(array.element));
					if (gen.facts.observableStateOwner(physicalName) != null)
						builder.call(StdlibNames.RECORD_OBSERVABLE_CREATION,
							[builder.toDyn(builder.load(objectLocal, objectType))], Void);
					if (hasConstructor) {
						var loweredArguments = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes),
							constructorArgs:Array<IrValue> = [builder.load(objectLocal, objectType)];
						for (argument in loweredArguments)
							constructorArgs.push(argument);
						builder.call('$physicalName.new', constructorArgs, Void);
					}
					var constructed = builder.load(objectLocal, objectType);
					resultType.match(Dyn) ? builder.toDyn(constructed) : constructed;
				}
			case KObjectLiteral:
				var typeName = body.strings[body.exprArg0At(id)];
				var isDynamic = body.exprArg1At(id) != 0;
				var meta = body.exprAuxAt(id);
				var fStart = meta < 0 ? 0 : body.poolAt(meta), fCount = meta < 0 ? 0 : body.poolAt(meta + 1);
				// A Dynamic object literal is the standard library's object, which a target with dynamic objects of its own makes
				// one of those of (`IrTargetLowering`).
				if (isDynamic) {
					var objectType:IrType = Obj(SymbolTable.intern(StdlibNames.DYNAMIC_OBJECT)),
						object = builder.call(StdlibNames.DYNAMIC_OBJECT_CREATE, [], objectType),
						objectLocal = builder.internalLocal('dynamic-object-literal');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					for (i in 0...fCount) {
						var fName = body.strings[body.poolAt(fStart + i * 2)];
						var fValId:TypedExprId = body.poolAt(fStart + i * 2 + 1);
						var fieldValue = lowerExpr(gen, body, fValId, builder, localTypes);
						builder.call(StdlibNames.DYNAMIC_OBJECT_INITIALIZE, [
							builder.load(objectLocal, objectType),
							builder.constString(fName),
							IrTypeLowering.boxTyped(gen, body.types[body.exprTypeAt(fValId)], fieldValue, builder,
								localTypes)
						], Void);
					}
					builder.toDyn(builder.load(objectLocal, objectType));
				} else {
					var physicalName = switch exprType {
						case TAnonymous(name, _): name;
						default: typeName;
					}, object = gen.facts.isValueClass(physicalName) ? builder.valueInit(physicalName)
						: builder.newObject(physicalName), objectType:IrType = Obj(SymbolTable.intern(physicalName)),
						objectLocal = builder.internalLocal('object-literal');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					for (i in 0...fCount) {
						var fName = body.strings[body.poolAt(fStart + i * 2)];
						var fValId:TypedExprId = body.poolAt(fStart + i * 2 + 1);
						var fieldValue = lowerExpr(gen, body, fValId, builder, localTypes);
						builder.fieldSet(builder.load(objectLocal, objectType), fName, fieldValue);
					}
					if (gen.facts.observableStateOwner(physicalName) != null)
						builder.call(StdlibNames.RECORD_OBSERVABLE_CREATION,
							[builder.toDyn(builder.load(objectLocal, objectType))], Void);
					var record = builder.load(objectLocal, objectType);
					switch gen.lowerType(exprType) {
						case Structure(nameSym) if (nameSym.name() == physicalName): var name = nameSym.name();
							builder.toVirtual(record, Structure(SymbolTable.intern(name)));
						default: record;
					}
				}
			case KArrayLiteral:
				var element = switch exprType {
					case TArray(element): element;
					default: throw new InternalError("Array literal requires an array type");
				};
				var vStart = body.exprArg0At(id), vCount = body.exprArg1At(id);
				if (vCount == 0)
					IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, element, builder.constInt(0));
				else {
					var arrayType:IrType = Array(gen.lowerArrayElement(element)),
						array = IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, element,
							builder.constInt(vCount)),
						arrayLocal = builder.internalLocal('array-literal');
					localTypes.set(arrayLocal, arrayType);
					builder.store(arrayLocal, array);
					for (index in 0...vCount) {
						var elementValue = lowerExpr(gen, body, body.poolAt(vStart + index), builder, localTypes);
						builder.arraySet(builder.load(arrayLocal, arrayType), builder.constInt(index), elementValue,
							true);
					}
					builder.load(arrayLocal, arrayType);
				}
			case KMapLiteral:
				var types = switch exprType {
					case TMap(key, value): {key: key, value: value};
					default: throw new InternalError("Map literal requires a map type");
				}, resultType = gen.lowerType(exprType),
					map = IrMapLowering.lowerMapAllocation(gen, builder, types.key, types.value),
					mapLocal = builder.internalLocal('map-literal');
				localTypes.set(mapLocal, resultType);
				builder.store(mapLocal, map);
				var eStart = body.exprArg0At(id), eCount = body.exprArg1At(id);
				if (eCount > 4 && distinctLiteralKeys(body, eStart, eCount))
					IrMapLowering.reserve(gen, builder, map, types.key, types.value, builder.constInt(eCount));
				for (i in 0...eCount) {
					var kVal = lowerExpr(gen, body, body.poolAt(eStart + i * 2), builder, localTypes);
					if (builder.isTerminated())
						break;
					var vVal = lowerExpr(gen, body, body.poolAt(eStart + i * 2 + 1), builder, localTypes);
					if (builder.isTerminated())
						break;
					IrMapLowering.lowerMapSet(gen, builder, builder.load(mapLocal, resultType), kVal, vVal, types.key,
						types.value);
				}
				builder.load(mapLocal, resultType);
			case KNewArray:
				IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, body.types[body.exprArg0At(id)],
					lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes));
			case KNewMap:
				IrMapLowering.lowerMapAllocation(gen, builder, body.types[body.exprArg0At(id)],
					body.types[body.exprArg1At(id)]);
			case KField:
				var objId:TypedExprId = a0;
				var name = body.strings[a1];
				var objType = body.types[body.exprTypeAt(objId)];
				var observableBit = gen.observableFieldBit(objType, name);
				if (observableBit != null)
					IrValueAndArrayLowering.lowerObservableFieldReadValue(gen,
						lowerOwnerReceiver(gen, body, objId, builder, localTypes),
						objType, name,
						observableBit, gen.lowerType(exprType), builder, localTypes);
				else {
					var receiver = lowerOwnerReceiver(gen, body, objId, builder, localTypes);
					if (receiver.type.match(Dyn) && gen.isErasedGenericOwner(objType))
						builder.call(gen.erasedOwnerOperation(objType, "get", name), [receiver],
							gen.lowerType(exprType));
					else
						builder.fieldGet(receiver, name, gen.lowerType(exprType));
				}
			case KMethodCall:
				var objId:TypedExprId = a0;
				var name = body.strings[a1];
				var meta = ints[base + 4];
				var argsStart = meta < 0 ? 0 : body.poolAt(meta), argsCount = meta < 0 ? 0 : body.poolAt(meta + 1);
				var place = hasSpecialPlace(gen, body, objId) ? optionalFieldPlaceInBody(gen, body, objId) : null;
				var arrayPlace = (place == null && hasSpecialPlace(gen, body, objId))
					? arrayValuePlaceInBody(gen, body, objId) : null;
				if (place != null) {
					var owner = prepareBodyOptionalFieldPlace(gen, body, place, builder, localTypes),
						arguments = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes),
						declaring = IrValueAndArrayLowering.optionalFieldOwner(gen, owner.type, place.field),
						receiver = builder.load(owner.local, owner.type);
					if (!gen.sameIrType(owner.type, Obj(SymbolTable.intern(declaring))))
						receiver = builder.upcast(receiver, Obj(SymbolTable.intern(declaring)));
					builder.call(IrOptionalFieldPlaces.callName(place.field, name, place.path),
						withReceiver(receiver, arguments), gen.lowerType(exprType));
				} else if (arrayPlace != null && simpleBodyArrayValuePath(gen, arrayPlace)) {
					var arrVal = lowerExpr(gen, body, arrayPlace.array, builder, localTypes);
					if (builder.isTerminated())
						return arrVal;
					var idxVal = lowerExpr(gen, body, arrayPlace.index, builder, localTypes);
					if (builder.isTerminated())
						return idxVal;
					var rootCompilerType = body.types[body.exprTypeAt(arrayPlace.root)],
						rootType = gen.lowerType(rootCompilerType),
						rootLocal = new TypedLocal('$'
							+ 'array-method-place-root:${gen.scratch.arrayValuePlaceSerial++}'),
						receiverLocal = new TypedLocal('$'
							+ 'array-method-place-receiver:${gen.scratch.arrayValuePlaceSerial - 1}');
					var previous = builder.beginGenerated(IrGenerator.ArrayValuePlaceReason);
					var root = IrValueAndArrayLowering.elementGet(gen, builder, arrVal, idxVal, rootType,
						rootCompilerType);
					builder.restoreSource(previous);
					localTypes.set(rootLocal, rootType);
					builder.store(rootLocal, root);
					var receiver = lowerWithArrayValueRoot(gen, body, objId, arrayPlace, rootLocal, rootCompilerType,
						builder, localTypes);
					localTypes.set(receiverLocal, receiver.type);
					builder.store(receiverLocal, receiver);
					var arguments = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes),
						separator = IrGenerator.lastSeparator(name);
					builder.methodCall(builder.load(receiverLocal, receiver.type),
						name.substring(separator + 1, name.length), arguments, gen.lowerType(exprType));
				} else {
					var receiver = lowerOwnerReceiver(gen, body, objId, builder, localTypes);
					if (builder.isTerminated())
						return receiver;
					var callArgs = lowerOperands(gen, body, argsStart, argsCount, builder, localTypes);
					if (builder.isTerminated())
						return receiver;
					var separator = IrGenerator.lastSeparator(name);
					var method = name.substring(separator + 1, name.length);
					var objType = body.types[body.exprTypeAt(objId)];
					var retIr = gen.lowerType(exprType);
					if (receiver.type.match(Dyn) && gen.isErasedGenericOwner(objType))
						builder.call(gen.erasedOwnerOperation(objType, "call", method),
							withReceiver(receiver, callArgs),
							retIr);
					else {
						var typedInterface:Null<String> = null;
						var argIrTypes:Null<Array<IrType>> = null;
						switch objType {
							case TInstance(NominalKind.Class, _, _):
							default:
								argIrTypes = [for (argument in callArgs) argument.type];
								typedInterface = IrTypeLowering.typedInterfaceForCall(gen, objType, method, retIr,
									argIrTypes);
						}
						if (typedInterface == null || argIrTypes == null)
							builder.methodCall(receiver, method, callArgs, retIr,
								gen.scratch.loweringScopedDisposal || temporaryValueCopyInBody(body, objId));
						else
							builder.call(IrTypedDispatch.callName(typedInterface, method, argIrTypes, retIr),
								withReceiver(receiver, callArgs), retIr);
					}
				}
			case KSuperCall:
				var owner = body.strings[body.exprArg0At(id)];
				var loweredArguments = lowerOperands(gen, body, body.exprArg1At(id), body.exprAuxAt(id), builder,
					localTypes);
				var receiverType = gen.requireLocalType(localTypes, TypedLocal.RECEIVER,
					"A super call outside a method"),
					physicalBase = switch receiverType {
						case Obj(nameSym): var name = nameSym.name();
							gen.facts.classBase(name);
						default: owner;
					};
				builder.call(physicalBase + ".new",
					withReceiver(builder.load(TypedLocal.RECEIVER, receiverType), loweredArguments), Void);
			case KIndex:
				var v0 = lowerExpr(gen, body, a0, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, a1, builder, localTypes);
				if (builder.isTerminated())
					return v1;
				IrValueAndArrayLowering.elementGet(gen, builder, v0, v1, gen.lowerType(exprType), exprType);
			case KPostfixLocal:
				var local = body.locals[body.exprArg0At(id)], delta = body.exprArg1At(id);
				if (!gen.scratch.cells.exists(local)) {
					var type = gen.lowerType(exprType),
						oldValue = builder.load(local, type),
						one = IrTypeLowering.incrementOne(exprType, builder);
					builder.store(local, IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
					oldValue;
				} else {
					var cell = builder.load(gen.scratch.cellLocal(local),
						Obj(SymbolTable.intern(gen.scratch.cells.get(local) ?? ""))),
						oldValue = builder.fieldGet(cell, "value", gen.lowerType(exprType)),
						one = IrTypeLowering.incrementOne(exprType, builder);
					builder.fieldSet(cell, "value",
						IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
					oldValue;
				}
			case KPostfixCaptured:
				var name = body.strings[body.exprArg0At(id)], delta = body.exprArg1At(id);
				var owner = gen.environmentType(localTypes, "Captured increment", name);
				var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
					Obj(SymbolTable.intern(gen.captureCell(name)))),
					oldValue = builder.fieldGet(cell, "value", gen.lowerType(exprType)),
					one = IrTypeLowering.incrementOne(exprType, builder);
				builder.fieldSet(cell, "value", IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
				oldValue;
			case KPostfixStaticField:
				var key = body.strings[body.exprArg0At(id)] + "." + body.strings[body.exprArg1At(id)];
				var delta = body.exprAuxAt(id);
				var oldValue = builder.globalGet(key, gen.lowerType(exprType)),
					one = IrTypeLowering.incrementOne(exprType, builder);
				builder.globalSet(key, IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
				oldValue;
			case KPostfixIndex:
				var v0 = lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				var oldValue = IrValueAndArrayLowering.elementGet(gen, builder, v0, v1, gen.lowerType(exprType),
					exprType),
					one = IrTypeLowering.incrementOne(exprType, builder);
				IrValueAndArrayLowering.elementSet(gen, builder, v0, v1,
					IrTypeLowering.stepped(gen, exprType, oldValue, one, body.exprAuxAt(id), builder));
				oldValue;
			case KMapGet:
				var mapId:TypedExprId = body.exprArg0At(id);
				var mapType = switch body.types[body.exprTypeAt(mapId)] {
					case TMap(keyType, valueType): {key: keyType, value: valueType};
					default: throw new InternalError("Map read requires a map value");
				};
				var v0 = lowerExpr(gen, body, mapId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				IrMapLowering.lowerMapGet(gen, builder, v0, v1, mapType.key, mapType.value, exprType);
			case KArrayLength:
				builder.arraySize(lowerExpr(gen, body, a0, builder, localTypes));
			case KStringLength:
				builder.call("__string_length", [lowerExpr(gen, body, a0, builder, localTypes)], I32);
			case KStringIndexOf:
				var v0 = lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				builder.call("__string_index_of", [v0, v1], I32);
			case KStringCharCodeAt:
				var v0 = lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				builder.call("__string_char_code_at", [v0, v1], I32);
			case KStringCharAt:
				var v0 = lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				builder.call("__string_char_at", [v0, v1], Bytes);
			case KStringFromCharCode:
				builder.call("__string_from_char_code",
					[lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes)], Bytes);
			case KStringSubstring:
				var v0 = lowerExpr(gen, body, body.exprArg0At(id), builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				var endId:TypedExprId = body.exprAuxAt(id);
				var v2 = endId == TypedExprId.NONE ? builder.call("__string_length", [v0],
					I32) : lowerExpr(gen, body, endId, builder, localTypes);
				if (builder.isTerminated())
					return v2;
				builder.call("__string_substring", [v0, v1, v2], Bytes);
			case KArrayPush:
				var arrId:TypedExprId = body.exprArg0At(id);
				var element = switch body.types[body.exprTypeAt(arrId)] {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.push requires an array value");
				};
				var v0 = lowerExpr(gen, body, arrId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, "push", [v0, v1], I32);
			case KArrayUnshift:
				var arrId:TypedExprId = body.exprArg0At(id);
				var element = switch body.types[body.exprTypeAt(arrId)] {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.unshift requires an array value");
				};
				var v0 = lowerExpr(gen, body, arrId, builder, localTypes);
				if (builder.isTerminated())
					return v0;
				var v1 = lowerExpr(gen, body, body.exprArg1At(id), builder, localTypes);
				if (builder.isTerminated())
					return v1;
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, "unshift", [v0, v1], I32);
			case KArrayPop:
				var arrId:TypedExprId = body.exprArg0At(id);
				var element = switch body.types[body.exprTypeAt(arrId)] {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.pop requires an array value");
				};
				var resultType = gen.lowerType(element),
					loweredArray = lowerExpr(gen, body, arrId, builder, localTypes);
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, element, "pop", [loweredArray], resultType);
			case KRuntimeDataAddress:
				var raw:Array<Int> = [];
				for (i in 0...a1)
					raw.push(body.poolAt(a0 + i));
				builder.staticDataAddress(raw);
			case KMethodRef:
				var objId:TypedExprId = a0;
				var name = body.strings[a1];
				var dynCode = ints[base + 4];
				var objType = body.types[body.exprTypeAt(objId)];
				var dispatched = compiler.types.typing.calls.DefaultArguments.dispatchTarget(name),
					method = dispatched == null ? name : dispatched,
					separator = IrGenerator.lastSeparator(method),
					owner = method.substring(0, separator),
					member = method.substring(separator + 1),
					closureType = gen.lowerType(exprType);
				var typedDispatch:Null<String> = null;
				switch closureType {
					case Function(arguments, result):
						var interfaceName = IrTypeLowering.typedInterfaceForCall(gen, objType, member, result,
							arguments);
						if (interfaceName != null)
							typedDispatch = IrTypedDispatch.callName(interfaceName, member, arguments, result);
					default:
				}
				var target = typedDispatch != null ? typedDispatch : IrTypeLowering.dispatchesVirtually(gen, objType)
					? IrMethodReferences.name(owner,
					dynCode == 2 ? IrMethodReferences.dynamicSlot(member) : member,
					compiler.semantic.SemanticSignature.type(objType),
					compiler.semantic.SemanticSignature.type(exprType)) : name;
				builder.instanceClosure(target, lowerExpr(gen, body, objId, builder, localTypes), closureType);
			case KBreakExpression:
				var loops = gen.loopContexts;
				if (loops.length == 0)
					throw new InternalError("break outside loop");
				var loop = loops[loops.length - 1];
				emitExitCleanups(gen, builder, localTypes, loops.length, loop.trapDepth);
				if (!builder.isTerminated()) {
					loop.breakUsed = true;
					builder.store(loop.breakFlag, builder.constBool(true));
					builder.jump(loop.continueBlock);
				}
				builder.select(builder.createBlock());
				IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
			case KContinueExpression:
				var loops = gen.loopContexts;
				if (loops.length == 0)
					throw new InternalError("continue outside loop");
				var loop = loops[loops.length - 1];
				emitExitCleanups(gen, builder, localTypes, loops.length, loop.trapDepth);
				if (!builder.isTerminated())
					builder.jump(loop.continueBlock);
				builder.select(builder.createBlock());
				IrTypeLowering.unreachableValue(gen.lowerType(exprType), builder);
			case KTuple:
				var span = body.decodeExprSpan(id);
				throw new InternalError('A tuple is only a switch subject, at ${span.file.path}:${span.start}');
			case KArrayComprehension:
				lowerArrayComprehensionInBody(gen, body, id, exprType, builder, localTypes);
			case KMapComprehension:
				lowerMapComprehensionInBody(gen, body, id, exprType, builder, localTypes);
			case KRange:
				var startLocal = builder.internalLocal('range-start'),
					endLocal = builder.internalLocal('range-end'),
					differenceLocal = builder.internalLocal('range-difference'),
					lengthLocal = builder.internalLocal('range-length'),
					resultLocal = builder.internalLocal('range-result'),
					indexLocal = builder.internalLocal('range-index'),
					resultType:IrType = Array(I32);
				for (name in [startLocal, endLocal, differenceLocal, lengthLocal, indexLocal])
					localTypes.set(name, I32);
				localTypes.set(resultLocal, resultType);
				builder.store(startLocal, lowerExpr(gen, body, a0, builder, localTypes));
				builder.store(endLocal, lowerExpr(gen, body, a1, builder, localTypes));
				builder.store(differenceLocal,
					builder.sub(builder.load(endLocal, I32), builder.load(startLocal, I32)));
				var positiveLength = builder.createBlock(),
					emptyLength = builder.createBlock(),
					allocateBlock = builder.createBlock();
				builder.branch(builder.less(builder.load(differenceLocal, I32), builder.constInt(0)), emptyLength,
					positiveLength);
				builder.select(emptyLength);
				builder.store(lengthLocal, builder.constInt(0));
				builder.jump(allocateBlock);
				builder.select(positiveLength);
				builder.store(lengthLocal, builder.load(differenceLocal, I32));
				builder.jump(allocateBlock);
				builder.select(allocateBlock);
				builder.store(resultLocal,
					IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, TInt, builder.load(lengthLocal, I32)));
				builder.store(indexLocal, builder.constInt(0));
				var conditionBlock = builder.createOpenBlock(),
					bodyBlock = builder.createBlock(),
					afterBlock = builder.createBlock();
				builder.jump(conditionBlock);
				builder.select(conditionBlock);
				builder.branch(builder.less(builder.load(indexLocal, I32), builder.load(lengthLocal, I32)), bodyBlock,
					afterBlock);
				builder.select(bodyBlock);
				builder.arraySet(builder.load(resultLocal, resultType), builder.load(indexLocal, I32),
					builder.add(builder.load(startLocal, I32), builder.load(indexLocal, I32)));
				builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
				builder.jump(conditionBlock);
				builder.select(afterBlock);
				// A range the typer gives as an Iterator<Int> (a value, not a loop's head) iterates the array it fills.
				var range = builder.load(resultLocal, resultType);
				exprType.match(TIterator(_)) ? builder.iteratorNew(range) : range;
			case KPostfixField:
				lowerPostfixFieldInBody(gen, body, a0, body.strings[a1], ints[base + 4], exprType, builder, localTypes);
			case KArraySort:
				var arrId:TypedExprId = a0, cmpId:TypedExprId = a1;
				var element = switch body.types[body.exprTypeAt(arrId)] {
					case TArray(value): value;
					default: throw new InternalError("Array.sort requires an array");
				};
				var arrVal = lowerExpr(gen, body, arrId, builder, localTypes);
				if (builder.isTerminated())
					return arrVal;
				var cmpVal = lowerExpr(gen, body, cmpId, builder, localTypes);
				if (builder.isTerminated())
					return cmpVal;
				IrValueAndArrayLowering.lowerArraySortValues(gen, element,
					gen.lowerType(body.types[body.exprTypeAt(cmpId)]),
					body.exprSpanStartAt(id), arrVal, cmpVal, builder, localTypes);
			default:
				throw new InternalError('Unhandled TypedExprKind in IrBodyLowering');
		};
	}

	static function lowerCastValue(gen:IrGenerator, body:TypedBody, id:TypedExprId, valId:TypedExprId,
			valType:CompilerType, targetType:CompilerType, isExplicitCast:Bool, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		if (isExplicitCast) {
			if (TypeRelations.narrowIntegerRange(targetType) != null
				&& !TypeRelations.equals(switch valType {
					case TNullable(element): element;
					default: valType;
				}, targetType))
					return IrTypeLowering.wrapNarrow(gen,
					lowerCastValue(gen, body, id, valId, valType, TInt, true, builder,
					localTypes),
					targetType, builder);
			if ((switch targetType {
				case TNativeScalar(name): IrTypeLowering.cLongBits(gen, name) == 32;
				default: false;
			}) && !TypeRelations.equals(valType, targetType))
				return IrTypeLowering.wrapNarrow(gen,
				lowerCastValue(gen, body, id, valId, valType, TInt64, true, builder, localTypes),
				targetType, builder);
			if ((switch targetType {
				case TNullable(TNativeScalar(name)): IrTypeLowering.cLongBits(gen, name) == 32;
				default: false;
			}) && !valType.match(TNullable(_))) {
				var element = switch targetType {
					case TNullable(inner): inner;
					default: targetType;
				};
				return gen.abiBoundaryCast(builder,
					lowerCastValue(gen, body, id, valId, valType, element, true, builder, localTypes),
					gen.lowerType(targetType));
			}
			var target = gen.lowerType(targetType);
			if (target.match(Dyn) && IrTypeLowering.boxesByWidth(gen, valType))
				return IrTypeLowering.boxTyped(gen, valType, lowerExpr(gen, body, valId, builder, localTypes), builder,
					localTypes);
		}
		var source = lowerExpr(gen, body, valId, builder, localTypes);
		return lowerCastFromSource(gen, body, id, source, valType, targetType, false, builder, localTypes);
	}

	static function lowerCastFromSource(gen:IrGenerator, body:TypedBody, id:TypedExprId, source:IrValue,
			valType:CompilerType, targetType:CompilerType, isExplicitCast:Bool, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var target = gen.lowerType(targetType);
		if (isExplicitCast) {
			if (TypeRelations.narrowIntegerRange(targetType) != null
				&& !TypeRelations.equals(switch valType {
					case TNullable(element): element;
					default: valType;
				}, targetType))
					return IrTypeLowering.wrapNarrow(gen,
					lowerCastFromSource(gen, body, id, source, valType, TInt, false, builder,
					localTypes), targetType, builder);
			if ((switch targetType {
				case TNativeScalar(name): IrTypeLowering.cLongBits(gen, name) == 32;
				default: false;
			}) && !TypeRelations.equals(valType, targetType))
				return IrTypeLowering.wrapNarrow(gen,
				lowerCastFromSource(gen, body, id, source, valType, TInt64, false, builder,
				localTypes), targetType, builder);
			if ((switch targetType {
				case TNullable(TNativeScalar(name)): IrTypeLowering.cLongBits(gen, name) == 32;
				default: false;
			}) && !valType.match(TNullable(_))) {
				var element = switch targetType {
					case TNullable(inner): inner;
					default: targetType;
				};
				return gen.abiBoundaryCast(builder,
					lowerCastFromSource(gen, body, id, source, valType, element, true, builder, localTypes), target);
			}
			if (target.match(Dyn) && IrTypeLowering.boxesByWidth(gen, valType))
				return IrTypeLowering.boxTyped(gen, valType, source, builder, localTypes);
		}
		var unwrapValue = switch valType {
			case TNullable(element):
				var name = IrValueAndArrayLowering.valueRepresentationName(gen, element);
				name != null && gen.sameIrType(target, Obj(SymbolTable.intern(name)));
			default: false;
		};
		if (unwrapValue) {
			var sourceLocal = new TypedLocal('$' + 'nullable-unwrapped:${source.id}'),
				sourceType = source.type,
				missing = builder.createBlock(),
				present = builder.createBlock();
			localTypes.set(sourceLocal, sourceType);
			builder.store(sourceLocal, source);
			builder.branch(builder.equal(source, builder.constNull(source.type)), missing, present);
			builder.select(missing);
			builder.throwValue(builder.toDyn(builder.constString("Null access")));
			builder.select(present);
			source = builder.load(sourceLocal, sourceType);
		}
		var needsNonNullCheck = body.exprKindAt(id) == KCast && body.exprArg1At(id) != 0
			&& isCheckableNonNullTarget(gen, target);
		if (gen.sameIrType(source.type, target)) {
			if (needsNonNullCheck)
				builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [source], Void);
			return source;
		}
		// A structure, class or interface instance seen as a structure is the same object, retyped (STRUCTURE_VALUES.md).
		if (target.match(Structure(_)) && source.type.match(Obj(_) | Structure(_) | Virtual(_)))
			return builder.toVirtual(source, target);
		if (IrTypeTools.nullableElement(source.type) != null || IrTypeTools.nullableElement(target) != null)
			return gen.abiBoundaryCast(builder, source, target);
		if (target.match(Dyn | SharedRef))
			return builder.toDyn(source, target);
		if (source.type.match(Dyn | SharedRef)) {
			var casted = provenReference(gen, target) && provenBoundary(body, id) ? builder.provenCast(source, target)
				: IrTypeLowering.checkedCast(builder, source, target);
			if (needsNonNullCheck)
				builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [casted], Void);
			return casted;
		}
		if (gen.isUpcast(source.type, target)) {
			var upcasted = builder.upcast(source, target);
			if (needsNonNullCheck)
				builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [upcasted], Void);
			return upcasted;
		}
		if (IrTypeLowering.referenceCastType(source.type) && IrTypeLowering.referenceCastType(target)) {
			var casted = IrTypeLowering.checkedCast(builder, builder.toDyn(source), target);
			if (needsNonNullCheck)
				builder.callSymbol(compiler.ir.IrReceiverCheck.symbol(), [casted], Void);
			return casted;
		}
		if (source.type.match(I64) && target.match(I32))
			return builder.int64ToInt(source);
		if (source.type.match(I32) && target.match(I64)) {
			var extended = builder.intToInt64(source);
			return IrTypeLowering.isUnsigned32(valType) ? builder.bitAnd(extended,
				builder.unsignedShiftRight(builder.constInt(-1, I64), builder.constInt(32))) : extended;
		}
		if (source.type.match(F64) && target.match(I32))
			return builder.floatToInt(source);
		if (source.type.match(F32) && target.match(I32))
			return builder.floatToInt(builder.floatToFloat(source, F64));
		if (source.type.match(I32) && target.match(F64))
			return IrTypeLowering.isUnsigned32(valType) ? builder.unsignedToFloat(source) : builder.intToFloat(source);
		if (source.type.match(I32) && target.match(F32))
			return builder.floatToFloat(IrTypeLowering.isUnsigned32(valType) ? builder.unsignedToFloat(source)
				: builder.intToFloat(source), F32);
		if (source.type.match(I64) && (target.match(F64) || target.match(F32))) {
			var wide = TypeRelations.isUnsignedInteger(valType) ? builder.unsignedToFloat(source)
				: builder.int64ToFloat(source);
			return target.match(F32) ? builder.floatToFloat(wide, F32) : wide;
		}
		if ((source.type.match(F64) && target.match(F32)) || (source.type.match(F32) && target.match(F64)))
			return builder.floatToFloat(source, target);
		var span = body.decodeExprSpan(id), position = span.file.lineColumnAt(span.start);
		throw new InternalError('Unsupported cast from ${source.type} to $target at ${span.file.path}:${position.line}:${position.column}',
			span);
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
				projection.path.concat([name])),
				layout = field.field.nativeLayout;
			if (layout == null || layout.inlineRecord
				|| (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8))
				throw new InternalError('Unsupported Flat increment field "${projection.recordName}.${name}"');
			var pointer = lowerExpr(gen, body, projection.pointer, builder, localTypes),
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
			: lowerExpr(gen, body, objId, builder, localTypes),
			oldValue = builder.fieldGet(receiver, name, gen.lowerType(exprType)),
			one = IrTypeLowering.incrementOne(exprType, builder);
		builder.fieldSet(receiver, name, IrTypeLowering.stepped(gen, exprType, oldValue, one, delta, builder));
		return oldValue;
	}

	static function appendFlattenedComprehensionInBody(gen:IrGenerator, body:TypedBody, valId:TypedExprId,
			resultLocal:TypedLocal, resultType:IrType, resultElement:CompilerType, builder:IrBuilder,
			localTypes:IrLocalTypes):Void {
		if (body.exprKindAt(valId) == KArrayComprehension) {
			var innerElement = switch body.types[body.exprTypeAt(valId)] {
				case TArray(element): element;
				default: null;
			};
			if (innerElement != null
				&& gen.sameIrType(gen.lowerType(innerElement), gen.lowerType(resultElement))
				&& gen.sameIrType(gen.lowerArrayElement(innerElement), gen.lowerArrayElement(resultElement))) {
				lowerArrayComprehensionIntoInBody(gen, body, valId, resultLocal, resultType, resultElement, builder,
					localTypes);
				return;
			}
		}
		var sourceType = gen.lowerType(body.types[body.exprTypeAt(valId)]),
			sourceLocal = builder.internalLocal('flattened-comprehension'),
			indexLocal = new TypedLocal(sourceLocal.text + ":index");
		localTypes.set(sourceLocal, sourceType);
		localTypes.set(indexLocal, I32);
		builder.store(sourceLocal, lowerExpr(gen, body, valId, builder, localTypes));
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		builder.branch(builder.less(builder.load(indexLocal, I32),
			builder.arraySize(builder.load(sourceLocal, sourceType))), bodyBlock, afterBlock);
		builder.select(bodyBlock);
		var element = IrValueAndArrayLowering.elementGet(gen, builder, builder.load(sourceLocal, sourceType),
			builder.load(indexLocal, I32),
			gen.lowerType(resultElement), resultElement);
		IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, resultElement, "push", [
			builder.load(resultLocal, resultType),
			element
		], I32);
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
	}

	/**
	 * Whether the value `valId` of the comprehension `id` is a nested `for`, whose elements go into the result one by one. One over
	 * a span, an index and element, or an iterator is a block around its loop (`ExpressionTyper.typeArrayComprehensionId`), and
	 * it alone has the comprehension's own type: any other value has the type of one element.
	 */
	static function flattenedComprehensionInBody(body:TypedBody, id:TypedExprId, valId:TypedExprId):Bool
		return switch body.exprKindAt(valId) {
			case KArrayComprehension: body.poolAt(body.exprAuxAt(valId) + 3) != 0;
			case KBlockExpression: TypeRelations.equals(body.types[body.exprTypeAt(valId)],
				body.types[body.exprTypeAt(id)]);
			default: false;
		};

	static function lowerArrayComprehensionInBody(gen:IrGenerator, body:TypedBody, id:TypedExprId,
			exprType:CompilerType, builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var resultElement = switch exprType {
			case TArray(element): element;
			default: throw new InternalError("Array comprehension requires an array result");
		},
			resultType:IrType = Array(gen.lowerArrayElement(resultElement));
		var resultLocal = lowerArrayComprehensionIntoInBody(gen, body, id, null, resultType, resultElement, builder,
			localTypes);
		return builder.load(resultLocal, resultType);
	}

	static function lowerArrayComprehensionIntoInBody(gen:IrGenerator, body:TypedBody, id:TypedExprId,
			targetResultLocal:Null<TypedLocal>, resultType:IrType, resultElement:CompilerType, builder:IrBuilder,
			localTypes:IrLocalTypes):TypedLocal {
		var meta = body.exprAuxAt(id);
		var kId = body.poolAt(meta), vId = body.poolAt(meta + 1), condId:TypedExprId = body.poolAt(meta + 2);
		var keyLocal:Null<TypedLocal> = kId < 0 ? null : body.locals[kId];
		var valueLocal:Null<TypedLocal> = vId < 0 ? null : body.locals[vId];
		var valId:TypedExprId = body.exprArg1At(id);
		var iterableId = arrayIteratorSourceInBody(body, body.exprArg0At(id));
		var iterType = body.types[body.exprTypeAt(iterableId)];
		var walkKey:Null<CompilerType> = null, walkVal:Null<CompilerType> = null;
		switch iterType {
			case TMap(k, v):
				walkKey = k;
				walkVal = v;
			default:
		}
		var isWalk = walkKey != null;
		var walkNames = IrMapLowering.mapWalkNames(gen, builder),
			itemLocal = keyLocal ?? builder.internalLocal('comprehension-item');
		var inputLocal = builder.internalLocal('comprehension-input'),
			resultLocal = targetResultLocal ?? builder.internalLocal('comprehension-result'),
			indexLocal = builder.internalLocal('comprehension-index'),
			iterator = switch iterType {
				case TIterator(_): true;
				default: false;
			},
				keyType = walkKey != null ? walkKey : switch iterType {
			case TArray(element): element;
			case TIterator(element): element;
			case TRange: TInt;
			default: throw new InternalError("Array comprehension requires an array or iterator iterable");
		},
			inputType:IrType = iterator ? gen.lowerType(iterType) : Array(gen.lowerArrayElement(keyType));
		localTypes.set(inputLocal, inputType);
		if (targetResultLocal == null)
			localTypes.set(resultLocal, resultType);
		localTypes.set(indexLocal, I32);
		if (!isWalk)
			localTypes.set(itemLocal, gen.lowerType(keyType));
		var isRange = !isWalk && body.exprKindAt(iterableId) == KRange;
		var rangeStartLocal = builder.internalLocal('comprehension-range-start'),
			rangeLengthLocal = builder.internalLocal('comprehension-range-length');
		var mapIrType = gen.lowerType(iterType);
		if (isRange) {
			var endLocal = builder.internalLocal('comprehension-range-end');
			for (name in [rangeStartLocal, rangeLengthLocal, endLocal])
				localTypes.set(name, I32);
			builder.store(rangeStartLocal, lowerExpr(gen, body, body.exprArg0At(iterableId), builder, localTypes));
			builder.store(endLocal, lowerExpr(gen, body, body.exprArg1At(iterableId), builder, localTypes));
			var positiveLength = builder.createBlock(),
				emptyLength = builder.createBlock(),
				lengthKnown = builder.createBlock();
			var difference = builder.sub(builder.load(endLocal, I32), builder.load(rangeStartLocal, I32));
			builder.branch(builder.less(difference, builder.constInt(0)), emptyLength, positiveLength);
			builder.select(emptyLength);
			builder.store(rangeLengthLocal, builder.constInt(0));
			builder.jump(lengthKnown);
			builder.select(positiveLength);
			builder.store(rangeLengthLocal, difference);
			builder.jump(lengthKnown);
			builder.select(lengthKnown);
		} else if (walkKey != null && walkVal != null) {
			IrMapLowering.startMapWalkValue(gen, walkKey, walkVal, mapIrType,
				lowerExpr(gen, body, iterableId, builder, localTypes),
				walkNames, builder, localTypes);
		} else {
			builder.store(inputLocal, lowerExpr(gen, body, iterableId, builder, localTypes));
		}
		var flattened = flattenedComprehensionInBody(body, id, valId);
		var jumps = containsLoopJumpInBody(body, valId)
			|| (condId != TypedExprId.NONE && containsLoopJumpInBody(body, condId));
		// Without a condition, a nested `for` or a jump, the result has one element per input, preallocated and set by index;
		// an iterator's length is not known up front, so its elements are pushed.
		var preallocated = targetResultLocal == null && !iterator && condId == TypedExprId.NONE && !flattened && !jumps;
		var inputLengthLocal:Null<TypedLocal> = null;
		if (targetResultLocal == null) {
			var capacity = if (preallocated) {
				if (isRange)
					builder.load(rangeLengthLocal, I32);
				else if (walkKey != null && walkVal != null)
					IrMapLowering.lowerMapWalkCallByTypes(gen, builder, walkKey, walkVal, "size",
						[builder.load(walkNames.map, mapIrType)], I32);
				else {
					inputLengthLocal = builder.internalLocal('comprehension-input-length');
					localTypes.set(inputLengthLocal, I32);
					builder.store(inputLengthLocal, builder.arraySize(builder.load(inputLocal, inputType)));
					builder.load(inputLengthLocal, I32);
				}
			} else
				builder.constInt(0);
			builder.store(resultLocal,
				IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, resultElement, capacity));
		}
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		var loop = jumps ? comprehensionLoop(builder.internalLocal('comprehension-break'), afterBlock,
			builder, localTypes) : null;
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		var index = builder.load(indexLocal, I32);
		if (isRange)
			builder.branch(builder.less(index, builder.load(rangeLengthLocal, I32)), bodyBlock, afterBlock);
		else if (walkKey != null && walkVal != null)
			IrMapLowering.stepMapWalkByTypes(gen, walkKey, walkVal, mapIrType, walkNames, bodyBlock, afterBlock,
				builder);
		else if (iterator)
			builder.branch(builder.iteratorHasNext(builder.load(inputLocal, inputType)), bodyBlock, afterBlock);
		else if (inputLengthLocal != null)
			builder.branch(builder.less(index, builder.load(inputLengthLocal, I32)), bodyBlock, afterBlock);
		else
			builder.branch(builder.less(index, builder.arraySize(builder.load(inputLocal, inputType))), bodyBlock,
				afterBlock);
		builder.select(bodyBlock);
		if (isRange)
			builder.store(itemLocal, builder.add(builder.load(rangeStartLocal, I32), builder.load(indexLocal, I32)));
		else if (walkKey != null && walkVal != null)
			IrMapLowering.bindMapWalkEntryByTypes(gen, walkKey, walkVal, mapIrType, walkNames, keyLocal, valueLocal,
				builder,
				localTypes);
		else if (iterator)
			builder.store(itemLocal, builder.iteratorNext(builder.load(inputLocal, inputType), gen.lowerType(keyType)));
		else
			builder.store(itemLocal,
				IrValueAndArrayLowering.elementGet(gen, builder, builder.load(inputLocal, inputType),
				builder.load(indexLocal, I32), gen.lowerType(keyType), keyType));
		if (loop != null)
			gen.loopContexts.push(loop);
		if (condId == TypedExprId.NONE) {
			if (flattened)
				appendFlattenedComprehensionInBody(gen, body, valId, resultLocal, resultType, resultElement, builder,
					localTypes);
			else if (preallocated) {
				var loweredValue = lowerExpr(gen, body, valId, builder, localTypes);
				builder.arraySet(builder.load(resultLocal, resultType), builder.load(indexLocal, I32), loweredValue,
					true);
			} else {
				var loweredValue = lowerExpr(gen, body, valId, builder, localTypes);
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, resultElement, "push",
					[builder.load(resultLocal, resultType), loweredValue], I32);
			}
		} else {
			var includeBlock = builder.createBlock(),
				excludeBlock = builder.createBlock(),
				nextBlock = builder.createBlock();
			builder.branch(lowerExpr(gen, body, condId, builder, localTypes), includeBlock, excludeBlock);
			builder.select(excludeBlock);
			builder.jump(nextBlock);
			builder.select(includeBlock);
			if (flattened)
				appendFlattenedComprehensionInBody(gen, body, valId, resultLocal, resultType, resultElement, builder,
					localTypes);
			else {
				var loweredValue = lowerExpr(gen, body, valId, builder, localTypes);
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, resultElement, "push",
					[builder.load(resultLocal, resultType), loweredValue], I32);
			}
			builder.jump(nextBlock);
			builder.select(nextBlock);
		}
		if (loop != null)
			endComprehensionLoop(gen, loop, body.decodeExprSpan(id), builder);
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
		return resultLocal;
	}

	/** Integer literals carry the key itself, strings an index in the body's interned strings. */
	static function distinctLiteralKeys(body:TypedBody, start:Int, count:Int):Bool {
		var seen:Map<Int, Bool> = [];
		for (i in 0...count) {
			var key:TypedExprId = body.poolAt(start + 2 * i);
			switch body.exprKindAt(key) {
				case KIntLiteral | KStringLiteral:
					var value = body.exprArg0At(key);
					if (seen.exists(value)) return false;
					seen.set(value, true);
				default: return false;
			}
		}
		return true;
	}

	static function lowerMapComprehensionInBody(gen:IrGenerator, body:TypedBody, id:TypedExprId, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var meta = body.exprAuxAt(id);
		var kId = body.poolAt(meta), vId = body.poolAt(meta + 1), condId:TypedExprId = body.poolAt(meta + 2);
		var keyExprId:TypedExprId = body.exprArg1At(id), valExprId:TypedExprId = body.poolAt(meta + 3);
		var keyLocal:Null<TypedLocal> = kId < 0 ? null : body.locals[kId];
		var valueLocal:Null<TypedLocal> = vId < 0 ? null : body.locals[vId];
		var iterableId = arrayIteratorSourceInBody(body, body.exprArg0At(id));
		var iterType = body.types[body.exprTypeAt(iterableId)];
		var walkKey:Null<CompilerType> = null, walkVal:Null<CompilerType> = null;
		switch iterType {
			case TMap(k, v):
				walkKey = k;
				walkVal = v;
			default:
		}
		var isWalk = walkKey != null;
		var walkNames = IrMapLowering.mapWalkNames(gen, builder),
			itemLocal = keyLocal ?? builder.internalLocal('map-comprehension-item');
		var inputLocal = builder.internalLocal('map-comprehension-input'),
			resultLocal = builder.internalLocal('map-comprehension-result'),
			indexLocal = builder.internalLocal('map-comprehension-index'),
			iterator = switch iterType {
				case TIterator(_): true;
				default: false;
			},
				itemType = walkKey != null ? walkKey : switch iterType {
			case TArray(element): element;
			case TIterator(element): element;
			case TRange: TInt;
			default: throw new InternalError("Map comprehension requires an array or iterator iterable");
		},
			inputType:IrType = iterator ? gen.lowerType(iterType) : Array(gen.lowerArrayElement(itemType));
		var resultKey:CompilerType, resultVal:CompilerType;
		switch exprType {
			case TMap(mapKey, mapValue):
				resultKey = mapKey;
				resultVal = mapValue;
			default:
				throw new InternalError("Map comprehension requires a map result");
		}
		var resultType = gen.lowerType(exprType), mapIrType = gen.lowerType(iterType);
		localTypes.set(inputLocal, inputType);
		localTypes.set(resultLocal, resultType);
		localTypes.set(indexLocal, I32);
		if (!isWalk)
			localTypes.set(itemLocal, gen.lowerType(itemType));
		if (walkKey != null && walkVal != null)
			IrMapLowering.startMapWalkValue(gen, walkKey, walkVal, mapIrType,
				lowerExpr(gen, body, iterableId, builder, localTypes),
				walkNames, builder, localTypes);
		else
			builder.store(inputLocal, lowerExpr(gen, body, iterableId, builder, localTypes));
		var map = IrMapLowering.lowerMapAllocation(gen, builder, resultKey, resultVal);
		builder.store(resultLocal, map);
		// Only a range or a map walk gives distinct inputs. Preserve the original key and take every entry.
		var jumps = containsLoopJumpInBody(body, keyExprId) || containsLoopJumpInBody(body, valExprId)
			|| (condId != TypedExprId.NONE && containsLoopJumpInBody(body, condId));
		if (!jumps && condId == TypedExprId.NONE && keyLocal != null && body.exprKindAt(keyExprId) == KLocal
			&& body.locals[body.exprArg0At(keyExprId)] == keyLocal) {
			if (walkKey != null && walkVal != null)
				IrMapLowering.reserve(gen, builder, map, resultKey, resultVal,
					IrMapLowering.lowerMapWalkCallByTypes(gen, builder, walkKey, walkVal, "size",
					[builder.load(walkNames.map, mapIrType)], I32));
			else if (body.exprKindAt(iterableId) == KRange)
				IrMapLowering.reserve(gen, builder, map, resultKey, resultVal,
					builder.arraySize(builder.load(inputLocal, inputType)));
		}
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		var loop = jumps ? comprehensionLoop(builder.internalLocal('map-comprehension-break'), afterBlock, builder,
			localTypes) : null;
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		if (walkKey != null && walkVal != null)
			IrMapLowering.stepMapWalkByTypes(gen, walkKey, walkVal, mapIrType, walkNames, bodyBlock, afterBlock,
				builder);
		else if (iterator)
			builder.branch(builder.iteratorHasNext(builder.load(inputLocal, inputType)), bodyBlock, afterBlock);
		else
			builder.branch(builder.less(builder.load(indexLocal, I32),
				builder.arraySize(builder.load(inputLocal, inputType))), bodyBlock, afterBlock);
		builder.select(bodyBlock);
		if (walkKey != null && walkVal != null)
			IrMapLowering.bindMapWalkEntryByTypes(gen, walkKey, walkVal, mapIrType, walkNames, keyLocal, valueLocal,
				builder,
				localTypes);
		else if (iterator)
			builder.store(itemLocal,
				builder.iteratorNext(builder.load(inputLocal, inputType), gen.lowerType(itemType)));
		else
			builder.store(itemLocal,
				IrValueAndArrayLowering.elementGet(gen, builder, builder.load(inputLocal, inputType),
				builder.load(indexLocal, I32), gen.lowerType(itemType), itemType));
		if (loop != null)
			gen.loopContexts.push(loop);
		if (condId == TypedExprId.NONE) {
			var kVal = lowerExpr(gen, body, keyExprId, builder, localTypes);
			if (!builder.isTerminated()) {
				var vVal = lowerExpr(gen, body, valExprId, builder, localTypes);
				if (!builder.isTerminated())
					IrMapLowering.lowerMapSet(gen, builder, builder.load(resultLocal, resultType), kVal, vVal,
						resultKey,
						resultVal);
			}
		} else {
			var includeBlock = builder.createBlock(),
				excludeBlock = builder.createBlock(),
				nextBlock = builder.createBlock();
			builder.branch(lowerExpr(gen, body, condId, builder, localTypes), includeBlock, excludeBlock);
			builder.select(excludeBlock);
			builder.jump(nextBlock);
			builder.select(includeBlock);
			var kVal = lowerExpr(gen, body, keyExprId, builder, localTypes);
			if (!builder.isTerminated()) {
				var vVal = lowerExpr(gen, body, valExprId, builder, localTypes);
				if (!builder.isTerminated())
					IrMapLowering.lowerMapSet(gen, builder, builder.load(resultLocal, resultType), kVal, vVal,
						resultKey,
						resultVal);
			}
			builder.jump(nextBlock);
			builder.select(nextBlock);
		}
		if (loop != null)
			endComprehensionLoop(gen, loop, body.decodeExprSpan(id), builder);
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
		return builder.load(resultLocal, resultType);
	}

	/**
	 * The loop a comprehension whose body can `break` or `continue` is to them: a round's end is a block of its own,
	 * `continueBlock`, which `endComprehensionLoop` closes; the comprehension goes on with its step from there.
	 */
	static function comprehensionLoop(breakFlag:TypedLocal, afterBlock:IrBlockId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrLoopContext {
		localTypes.set(breakFlag, Bool);
		builder.store(breakFlag, builder.constBool(false));
		return {
			breakBlock: afterBlock,
			continueBlock: builder.createBlock(),
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
	}

	/**
	 * Ends a round of `loop`'s body (the comprehension at `span`): on to its end block, which leaves after a `break` and
	 * otherwise takes the step.
	 */
	static function endComprehensionLoop(gen:IrGenerator, loop:IrLoopContext, span:compiler.core.Source.SourceSpan,
			builder:IrBuilder):Void {
		gen.loopContexts.pop();
		if (!builder.isTerminated())
			builder.jump(loop.continueBlock);
		var step = builder.createBlock();
		lowerLoopHeader(builder, span, loop.continueBlock, step, loop.breakBlock, loop);
		builder.select(step);
	}

	/**
	 * Closes a loop's header once its body has been lowered, so a loop that never breaks tests nothing: its
	 * `break` flag is only read when some `break` stored to it. Fills `header`, where a round of `loop` (the loop at
	 * `span`) ends: it is lowered after the body, but belongs to the loop itself, so a breakpoint on the body's last
	 * line does not bind to it.
	 */
	static function lowerLoopHeader(builder:IrBuilder, span:compiler.core.Source.SourceSpan, header:IrBlockId,
			check:IrBlockId, after:IrBlockId, loop:IrLoopContext):Void {
		var previous = builder.enterSource(span);
		builder.select(header);
		if (loop.breakUsed)
			builder.branch(builder.load(loop.breakFlag, Bool), after, check);
		else
			builder.jump(check);
		builder.restoreSource(previous);
	}
}
