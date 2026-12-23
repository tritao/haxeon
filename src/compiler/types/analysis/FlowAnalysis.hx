package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.FlowPlace.FlowMapKey;
import compiler.types.analysis.FlowPlace.FlowPlaces;
import compiler.types.typing.TypingSession;

/** Applies branch-local type facts without owning declaration or body typing. */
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
			session:TypingSession):Scope {
		var result = new Scope(scope);
		applyConditionNarrowingId(result, b, condId, truthy, session);
		return result;
	}

	public static function refineAfterGuardId(scope:Scope, b:TypedBodyBuilder, condId:TypedExprId,
			session:TypingSession):Void
		applyConditionNarrowingId(scope, b, condId, false, session);

	static function applyConditionNarrowingId(scope:Scope, b:TypedBodyBuilder, condId:TypedExprId, truthy:Bool,
			session:TypingSession):Void {
		switch b.exprKindAt(condId) {
			case KAnd if (truthy):
				var leftId:TypedExprId = b.exprArg0At(condId), rightId:TypedExprId = b.exprArg1At(condId);
				applyConditionNarrowingId(scope, b, leftId, true, session);
				if (mayHaveEffectId(b, rightId, session.isPureCall))
					scope.invalidateAllExpressions();
				applyConditionNarrowingId(scope, b, rightId, true, session);
				return;
			case KOr if (!truthy):
				var leftId:TypedExprId = b.exprArg0At(condId), rightId:TypedExprId = b.exprArg1At(condId);
				applyConditionNarrowingId(scope, b, leftId, false, session);
				if (mayHaveEffectId(b, rightId, session.isPureCall))
					scope.invalidateAllExpressions();
				applyConditionNarrowingId(scope, b, rightId, false, session);
				return;
			default:
		}
		var mapEntry = mapExistenceId(b, condId, scope.places);
		if (mapEntry != null && truthy == mapEntry.existsWhenTrue) {
			scope.refineExpression(mapEntry.place, mapEntry.valueType,
				entryFactsSurviveCallsId(scope, b, mapEntry.mapId));
			return;
		}
		var tt = typeTestId(session, scope, b, condId);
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

	static function typeTestId(session:TypingSession, scope:Scope, b:TypedBodyBuilder, condId:TypedExprId):Null<{
		place:FlowPlace,
		valueId:TypedExprId,
		type:CompilerType,
		narrowsWhenTrue:Bool
	}> {
		return switch b.exprKindAt(condId) {
			case KTypeTest if (b.exprAuxAt(condId) == 0):
				var valueId:TypedExprId = b.exprArg0At(condId);
				var place = accessPlaceId(b, valueId, scope.places, true),
					target = b.typeAt(b.exprArg1At(condId)),
					type = place == null ? null : narrowedNumber(scope, b, unwrappedId(b, valueId), target)
						?? testedType(session, testedValueType(b, valueId), target);
				place == null || type == null ? null : {
					place: place,
					valueId: valueId,
					type: type,
					narrowsWhenTrue: true
				};
			case KNot:
				var nested = typeTestId(session, scope, b, b.exprArg0At(condId));
				nested == null ? null : {
					place: nested.place,
					valueId: nested.valueId,
					type: nested.type,
					narrowsWhenTrue: !nested.narrowsWhenTrue
				};
			default: null;
		};
	}

	/** The static type of the value a type test reads as a Dynamic: the innermost Dynamic view's, as flow has narrowed it. */
	static function testedValueType(b:TypedBodyBuilder, id:TypedExprId):CompilerType {
		var type = b.exprTypeAt(id);
		return switch b.exprKindAt(id) {
			case KCast | KAbiCast | KToDynamic | KParameterConversion if (type.match(TDynamic)):
				testedValueType(b, b.exprArg0At(id));
			case KParameterOperation if (type.match(TDynamic)):
				var view = b.decisionViewAt(id);
				view < 0 ? type : testedValueType(b, view);
			default: type;
		};
	}

	/**
	 * The number an earlier test proved the Dynamic `id` to be, where a test for `target` adds nothing: an `Int8` that is an
	 * `Int`, a `UInt32` that is an `Int64` or an Int that is a `Float`. A test reads the Dynamic itself (`narrowedSourceId`), and must not widen it.
	 */
	static function narrowedNumber(scope:Scope, b:TypedBodyBuilder, id:TypedExprId,
			target:CompilerType):Null<CompilerType> {
		var binding = scope.typedBindingId(b, id),
			known = binding == null ? scope.resolveAccessId(b, id) : scope.typeOf(binding);
		if (known == null || !isDynamicStorage(testedValueType(b, id)))
			return null;
		var holds = switch target {
			case TFloat: known.match(TInt | TInt64 | TNativeScalar(_));
			case TInt64: known.match(TInt | TNativeScalar(_));
			case TInt: known.match(TNativeScalar(_));
			default: false;
		};
		return holds ? known : null;
	}

	/**
	 * What a value of `declared` is once it tested as a `target`, or null when the test says nothing its type can. A test never
	 * widens: a `Child` that is a `Base` stays a `Child`, and an Int that is a `Float` an Int, each no longer null. Only a value
	 * whose representation is open (a Dynamic, a type parameter) becomes a number, which reading it unboxes.
	 */
	static function testedType(session:TypingSession, declared:CompilerType, target:CompilerType):Null<CompilerType> {
		var known = Monomorphs.follow(declared);
		known = switch known {
			case TNullable(element): Monomorphs.follow(element);
			default: known;
		};
		switch target {
			case TArray(_): return null;
			case TInstance(_, _, arguments) if (arguments.length > 0): return null;
			default:
		}
		return switch known {
			case TNull, TVoid, TNever: null;
			case TDynamic, TAbstract(_, _, TDynamic): target;
			case TTypeParameter(_, _): session.relations.isAssignable(known, target) ? known : target;
			case TString, TArray(_), TBytes, THlBytes, TInstance(NominalKind.Enum, _, _): known;
			case TAbstract(_, _, representation) if (TypeRelations.equals(representation, target)
				&& !isScalar(target)): target;
			case TAbstract(_, _, representation) if (isScalar(representation) || representation.match(TString)): known;
			case TAbstract(_, _, _): isScalar(target) ? known : target;
			default:
				Monomorphs.isUnbound(known) ? target : isScalar(known) || isScalar(target)
					|| session.relations.isAssignable(known, target) ? known : target;
		};
	}

	/** Whether a value of `type` is held unboxed: a number or a Bool. */
	static function isScalar(type:CompilerType):Bool
		return switch type {
			case TInt, TFloat, TInt64, TBool, TNativeScalar(_): true;
			default: false;
		};

	/**
	 * `id`, a read of a place stored as `stored`, as the `refined` type flow has proved. A number or Bool keeps what it was read
	 * from (`narrowedSourceId`).
	 */
	public static function refinedId(b:TypedBodyBuilder, id:TypedExprId, refined:CompilerType, span:SourceSpan,
			stable:Bool = false):TypedExprId {
		var stored = b.exprTypeAt(id);
		// The parameter may stand for a type that has no cast to `refined` (an Int to a String, where the test never holds), so
		// its value is read as the Dynamic that was tested.
		if (isTypeParameter(stored) && !isTypeParameter(refined)) {
			id = b.emitParameterConversionId(id, Coerce, TDynamic, span, stable);
			stored = TDynamic;
		}
		var castId = b.emitCastId(id, refined, span, false, stable);
		if (isScalar(refined) && isDynamicStorage(stored))
			b.attachExprExtra(castId, TypedExprId.NONE, stored);
		return castId;
	}

	/** Whether `type`, null aside, is a type parameter's. */
	public static function isTypeParameter(type:CompilerType):Bool
		return switch type {
			case TTypeParameter(_, _), TNullable(TTypeParameter(_, _)): true;
			default: false;
		};

	/** Whether a local stored as `stored` and read as the number or Bool `type` unboxes a Dynamic. */
	public static function unboxesDynamic(stored:CompilerType, type:CompilerType):Bool
		return isScalar(type) && isDynamicStorage(stored);

	/** Whether a place stored as `type` holds a Dynamic, a `Null<Any>` too. */
	public static function isDynamicStorage(type:CompilerType):Bool
		return switch type {
			case TDynamic, TAbstract(_, _, TDynamic), TNullable(TDynamic), TNullable(TAbstract(_, _, TDynamic)): true;
			default: false;
		};

	/**
	 * The Dynamic that `id` reads as the number or Bool a type test proved, or `NONE` when it reads none. Where the value goes
	 * back to a Dynamic, that one is passed on: an Int that tested as a `Float` still tests as an `Int`, and nothing is boxed.
	 */
	public static function narrowedSourceId(b:TypedBodyBuilder, id:TypedExprId):TypedExprId {
		var stored = b.exprStorageTypeAt(id);
		if (stored == null || !unboxesDynamic(stored, b.exprTypeAt(id)))
			return TypedExprId.NONE;
		var span = b.exprSpanAt(id), source = switch b.exprKindAt(id) {
			case KLocal: b.emitLocal(b.localAt(b.exprArg0At(id)), TDynamic, span);
			case KCaptured: b.emitCaptured(b.stringAt(b.exprArg0At(id)), TDynamic, span);
			case KCast: return dynamicViewId(b, b.exprArg0At(id), span);
			default: return TypedExprId.NONE;
		};
		b.attachExprExtra(source, TypedExprId.NONE, stored);
		return source;
	}

	static function dynamicViewId(b:TypedBodyBuilder, id:TypedExprId, span:SourceSpan):TypedExprId
		return b.exprTypeAt(id).match(TDynamic) ? id : b.emitAbiCastId(id, TDynamic, span);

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
