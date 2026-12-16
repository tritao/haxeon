package compiler.types.analysis;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.FlowPlace.FlowMapKey;
import compiler.types.analysis.FlowPlace.FlowPlaces;

/** Applies branch-local type facts without owning declaration or body typing. */
@:nullSafety(Strict)
class FlowAnalysis {
	/** Returns the builder `TypedExprId` of the map whose keys `id` iterates, or `TypedExprId.NONE`. */
	public static function mapKeySourceId(b:TypedBodyBuilder, id:TypedExprId, scope:Scope):TypedExprId {
		return switch b.exprKindAt(id) {
			case KLocal | KCaptured:
				var binding = scope.typedBindingId(b, id),
					source = binding == null ? TypedExprId.NONE : scope.mapKeySourceOf(binding);
				source != TypedExprId.NONE ? source : b.exprMapKeySourceAt(id);
			case KCast | KAbiCast | KToDynamic | KParameterConversion:
				mapKeySourceId(b, b.exprArg0At(id), scope);
			case KParameterOperation:
				var op = b.exprParamOpAt(id);
				op != null && op.match(Represented(_)) && b.exprAuxAt(id) == 1
					? mapKeySourceId(b, b.poolAt(b.exprArg1At(id)), scope)
					: b.exprMapKeySourceAt(id);
			default: b.exprMapKeySourceAt(id);
		};
	}

	// --- Columnar TypedBodyBuilder / TypedExprId equivalents (zero TypedExpression allocation)

	public static function narrowedScopeId(scope:Scope, b:TypedBodyBuilder, condId:TypedExprId, truthy:Bool,
			isPureCall:String->Bool):Scope {
		var result = new Scope(scope);
		applyConditionNarrowingId(result, b, condId, truthy, isPureCall);
		return result;
	}

	public static function refineAfterGuardId(scope:Scope, b:TypedBodyBuilder, condId:TypedExprId,
			isPureCall:String->Bool):Void
		applyConditionNarrowingId(scope, b, condId, false, isPureCall);

	static function applyConditionNarrowingId(scope:Scope, b:TypedBodyBuilder, condId:TypedExprId, truthy:Bool,
			isPureCall:String->Bool):Void {
		switch b.exprKindAt(condId) {
			case KAnd if (truthy):
				var leftId:TypedExprId = b.exprArg0At(condId), rightId:TypedExprId = b.exprArg1At(condId);
				applyConditionNarrowingId(scope, b, leftId, true, isPureCall);
				if (mayHaveEffectId(b, rightId, isPureCall))
					scope.invalidateAllExpressions();
				applyConditionNarrowingId(scope, b, rightId, true, isPureCall);
				return;
			case KOr if (!truthy):
				var leftId:TypedExprId = b.exprArg0At(condId), rightId:TypedExprId = b.exprArg1At(condId);
				applyConditionNarrowingId(scope, b, leftId, false, isPureCall);
				if (mayHaveEffectId(b, rightId, isPureCall))
					scope.invalidateAllExpressions();
				applyConditionNarrowingId(scope, b, rightId, false, isPureCall);
				return;
			default:
		}
		var mapEntry = mapExistenceId(b, condId, scope.places);
		if (mapEntry != null && truthy == mapEntry.existsWhenTrue) {
			scope.refineExpression(mapEntry.place, mapEntry.valueType,
				entryFactsSurviveCallsId(scope, b, mapEntry.mapId));
			return;
		}
		var tt = typeTestId(b, condId, scope.places);
		if (tt != null && truthy == tt.narrowsWhenTrue) {
			refinePlaceId(scope, tt.place, b, tt.valueId, tt.type);
			return;
		}
		var comparison = nullComparisonId(b, condId, scope.places);
		if (comparison != null) {
			var nonNull = truthy == comparison.nonNullWhenTrue,
				refined = nonNull ? comparison.nonNullType : TNull,
				localId = comparison.localId,
				place = comparison.place;
			if (localId != TypedExprId.NONE)
				refineTypedId(scope, b, localId, refined);
			else if (place != null)
				scope.refineExpression(place, refined, comparison.stable);
		}
	}

	public static function mayHaveEffectId(b:TypedBodyBuilder, id:TypedExprId, isPureCall:String->Bool):Bool {
		return switch b.exprKindAt(id) {
			case KIntLiteral | KInt64Literal | KFloatLiteral | KStringLiteral | KRuntimeDataAddress | KBoolLiteral
				| KEnumLiteral | KNullLiteral | KVoidLiteral | KLocal | KCaptured | KClassRef | KStaticField
				| KFunctionRef | KLambda | KNewMap:
				false;
			case KCopy | KEnumIndex | KEnumField | KNullableWrap | KIntToFloat | KIntToInt64 | KFloatToInt | KToDynamic
				| KTypeTest | KNegate | KNot | KCast | KAbiCast | KParameterConversion | KToInterface | KArrayLength
				| KStringLength | KStringFromCharCode | KMethodRef | KField:
				mayHaveEffectId(b, b.exprArg0At(id), isPureCall);
			case KNewArray:
				mayHaveEffectId(b, b.exprArg1At(id), isPureCall);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KEqual | KAnd | KOr | KIndex | KMapGet | KStringIndexOf
				| KStringCharAt | KStringCharCodeAt | KRange:
				mayHaveEffectId(b, b.exprArg0At(id), isPureCall) || mayHaveEffectId(b, b.exprArg1At(id), isPureCall);
			case KStringSubstring:
				var endId:TypedExprId = b.exprAuxAt(id);
				mayHaveEffectId(b, b.exprArg0At(id), isPureCall)
					|| mayHaveEffectId(b, b.exprArg1At(id), isPureCall)
					|| (endId != TypedExprId.NONE && mayHaveEffectId(b, endId, isPureCall));
			case KConditional:
				mayHaveEffectId(b, b.exprArg0At(id), isPureCall)
					|| mayHaveEffectId(b, b.exprArg1At(id), isPureCall)
					|| mayHaveEffectId(b, b.exprAuxAt(id), isPureCall);
			case KEnumConstruct:
				var meta = b.exprAuxAt(id);
				meta >= 0 && anyEffectPool(b, b.poolAt(meta), b.poolAt(meta + 1), isPureCall);
			case KArrayLiteral | KTuple:
				anyEffectPool(b, b.exprArg0At(id), b.exprArg1At(id), isPureCall);
			case KEnumDynamicBox | KEnumDynamicView:
				true;
			case KCall:
				!isPureCall(b.stringAt(b.exprArg0At(id)))
					|| anyEffectPool(b, b.exprArg1At(id), b.exprAuxAt(id), isPureCall);
			case KMethodCall:
				var meta = b.exprAuxAt(id);
				!isPureCall(b.stringAt(b.exprArg1At(id)))
					|| mayHaveEffectId(b, b.exprArg0At(id), isPureCall)
					|| (meta >= 0 && anyEffectPool(b, b.poolAt(meta), b.poolAt(meta + 1), isPureCall));
			case KCollectionCall:
				switch b.stringAt(b.exprArg1At(id)) {
					case "exists" | "index_of" | "copy" | "slice" | "join" | "keys" | "keyArray" | "valueArray":
						var meta = b.exprAuxAt(id);
						mayHaveEffectId(b, b.exprArg0At(id), isPureCall)
							|| (meta >= 0 && anyEffectPool(b, b.poolAt(meta), b.poolAt(meta + 1), isPureCall));
					default: true;
				}
			default: true;
		};
	}

	static function anyEffectPool(b:TypedBodyBuilder, start:Int, count:Int, isPureCall:String->Bool):Bool {
		for (i in 0...count)
			if (mayHaveEffectId(b, b.poolAt(start + i), isPureCall))
				return true;
		return false;
	}

	static function typeTestId(b:TypedBodyBuilder, condId:TypedExprId, places:FlowPlaces):Null<{
		place:FlowPlace,
		valueId:TypedExprId,
		type:CompilerType,
		narrowsWhenTrue:Bool
	}> {
		return switch b.exprKindAt(condId) {
			case KTypeTest if (b.exprAuxAt(condId) == 0):
				var valueId:TypedExprId = b.exprArg0At(condId);
				var target = b.typeAt(b.exprArg1At(condId));
				switch target {
					case TArray(_): null;
					case TInt | TFloat | TInt64 | TNativeScalar(_): null;
					case TInstance(_, _, arguments) if (arguments.length > 0): null;
					default:
						var place = accessPlaceId(b, valueId, places, true);
						place == null ? null : {place: place, valueId: valueId, type: target, narrowsWhenTrue: true};
				}
			case KNot:
				var nested = typeTestId(b, b.exprArg0At(condId), places);
				nested == null ? null : {
					place: nested.place,
					valueId: nested.valueId,
					type: nested.type,
					narrowsWhenTrue: !nested.narrowsWhenTrue
				};
			default: null;
		};
	}

	public static function entryFactsSurviveCallsId(scope:Scope, b:TypedBodyBuilder, mapId:TypedExprId):Bool
		return switch b.exprKindAt(mapId) {
			case KLocal:
				var binding = scope.localBinding(b.localAt(b.exprArg0At(mapId)));
				binding != null && scope.isPrivateMap(binding);
			default: false;
		};

	static function refineTypedId(scope:Scope, b:TypedBodyBuilder, id:TypedExprId, type:CompilerType):Void {
		var binding = scope.typedBindingId(b, id);
		if (binding != null)
			scope.refineBinding(binding, type);
	}

	static function refinePlaceId(scope:Scope, place:FlowPlace, b:TypedBodyBuilder, testedId:TypedExprId,
			type:CompilerType):Void
		switch place.step {
			case LocalRoot(_), CapturedRoot(_):
				refineTypedId(scope, b, unwrappedId(b, testedId), type);
			default:
				if (place.readsAnyField())
					scope.refineExpression(place, type);
		}

	static function unwrappedId(b:TypedBodyBuilder, id:TypedExprId):TypedExprId
		return switch b.exprKindAt(id) {
			case KCast | KAbiCast | KToDynamic | KParameterConversion: unwrappedId(b, b.exprArg0At(id));
			case KParameterOperation:
				var view = b.decisionViewAt(id);
				view < 0 ? id : unwrappedId(b, view);
			default: id;
		};

	static function mapExistenceId(b:TypedBodyBuilder, condId:TypedExprId, places:FlowPlaces):Null<{
		place:FlowPlace,
		valueType:CompilerType,
		existsWhenTrue:Bool,
		mapId:TypedExprId
	}> {
		return switch b.exprKindAt(condId) {
			case KCollectionCall if (b.stringAt(b.exprArg1At(condId)) == "exists"):
				var meta = b.exprAuxAt(condId);
				if (meta < 0 || b.poolAt(meta + 1) != 1)
					return null;
				var recvId:TypedExprId = b.exprArg0At(condId);
				var keyId:TypedExprId = b.poolAt(b.poolAt(meta));
				var place = mapEntryPlaceId(b, recvId, keyId, places, true);
				switch b.exprTypeAt(recvId) {
					case TMap(_, valueType) if (place != null): {
						place: place,
						valueType: valueType,
						existsWhenTrue: true,
						mapId: recvId
					};
					default: null;
				}
			case KNot:
				var existence = mapExistenceId(b, b.exprArg0At(condId), places);
				existence == null ? null : {
					place: existence.place,
					valueType: existence.valueType,
					existsWhenTrue: !existence.existsWhenTrue,
					mapId: existence.mapId
				};
			default: null;
		};
	}

	public static function mapEntryPlaceId(b:TypedBodyBuilder, mapId:TypedExprId, keyId:TypedExprId, places:FlowPlaces,
			create:Bool):Null<FlowPlace> {
		var mapPlace = accessPlaceId(b, mapId, places, create);
		if (mapPlace == null)
			return null;
		var keyPlace = accessPlaceId(b, keyId, places, create);
		if (keyPlace != null)
			return mapPlace.mapEntry(KeyPlace(keyPlace), create);
		return switch b.exprKindAt(keyId) {
			case KStringLiteral: mapPlace.mapEntry(KeyString(b.stringAt(b.exprArg0At(keyId))), create);
			case KIntLiteral: mapPlace.mapEntry(KeyInt(b.exprArg0At(keyId)), create);
			default: null;
		};
	}

	static function nullComparisonId(b:TypedBodyBuilder, condId:TypedExprId, places:FlowPlaces):Null<{
		localId:TypedExprId,
		place:Null<FlowPlace>,
		nonNullType:CompilerType,
		stable:Bool,
		nonNullWhenTrue:Bool
	}> {
		return switch b.exprKindAt(condId) {
			case KEqual:
				var leftId:TypedExprId = b.exprArg0At(condId), rightId:TypedExprId = b.exprArg1At(condId);
				var access = nullableAccessId(b, leftId, places),
					other = isNullValueId(b, rightId);
				if (access == null) {
					access = nullableAccessId(b, rightId, places);
					other = isNullValueId(b, leftId);
				}
				access == null || !other ? null : {
					localId: access.localId,
					place: access.place,
					nonNullType: access.nonNullType,
					stable: access.stable,
					nonNullWhenTrue: false
				};
			case KNot:
				var comparison = nullComparisonId(b, b.exprArg0At(condId), places);
				comparison == null ? null : {
					localId: comparison.localId,
					place: comparison.place,
					nonNullType: comparison.nonNullType,
					stable: comparison.stable,
					nonNullWhenTrue: !comparison.nonNullWhenTrue
				};
			default: null;
		};
	}

	static function nullableAccessId(b:TypedBodyBuilder, id:TypedExprId, places:FlowPlaces):Null<{
		localId:TypedExprId,
		place:Null<FlowPlace>,
		nonNullType:CompilerType,
		stable:Bool
	}> {
		return switch b.exprKindAt(id) {
			case KLocal | KCaptured:
				switch b.exprTypeAt(id) {
					case TNullable(element): {
						localId: id,
						place: null,
						nonNullType: element,
						stable: false
					};
					default: null;
				};
			default:
				switch b.exprTypeAt(id) {
					case TNullable(element):
						var place = accessPlaceId(b, id, places, true);
						place == null ? null : {
							localId: TypedExprId.NONE,
							place: place,
							nonNullType: element,
							stable: b.exprStableFlowAt(id)
						};
					default: null;
				}
		};
	}

	public static function accessPlaceId(b:TypedBodyBuilder, id:TypedExprId, places:FlowPlaces,
			create:Bool):Null<FlowPlace>
		return switch b.exprKindAt(id) {
			case KLocal: places.local(b.localAt(b.exprArg0At(id)), create);
			case KCaptured: places.capture(b.stringAt(b.exprArg0At(id)), create);
			case KStaticField: places.staticField(b.stringAt(b.exprArg0At(id)), b.stringAt(b.exprArg1At(id)), create);
			case KField:
				var parent = accessPlaceId(b, b.exprArg0At(id), places, create);
				parent == null ? null : parent.field(b.stringAt(b.exprArg1At(id)), create);
			case KIndex:
				var idxId:TypedExprId = b.exprArg1At(id);
				switch b.exprKindAt(idxId) {
					case KIntLiteral:
						var parent = accessPlaceId(b, b.exprArg0At(id), places, create);
						parent == null ? null : parent.arrayEntry(b.exprArg0At(idxId), create);
					default: null;
				}
			case KMapGet: mapEntryPlaceId(b, b.exprArg0At(id), b.exprArg1At(id), places, create);
			case KCast | KAbiCast | KToDynamic | KParameterConversion:
				accessPlaceId(b, b.exprArg0At(id), places, create);
			case KParameterOperation:
				var view = b.decisionViewAt(id);
				view < 0 ? null : accessPlaceId(b, view, places, create);
			default: null;
		};

	static function isNullValueId(b:TypedBodyBuilder, id:TypedExprId):Bool
		return switch b.exprKindAt(id) {
			case KNullLiteral: true;
			case KNullableWrap | KParameterConversion: isNullValueId(b, b.exprArg0At(id));
			case KParameterOperation:
				var view = b.decisionViewAt(id);
				view >= 0 && isNullValueId(b, view);
			default: false;
		};
}
