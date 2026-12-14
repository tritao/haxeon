package compiler.types.analysis;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.FlowPlace.FlowMapKey;
import compiler.types.analysis.FlowPlace.FlowPlaces;

/** Applies branch-local type facts without owning declaration or body typing. */
@:nullSafety(Strict)
class FlowAnalysis {
	/** `isPureCall` decides which calls inside the condition keep earlier mutable facts. */
	public static function narrowedScope(scope:Scope, condition:TypedExpression, truthy:Bool,
			isPureCall:String->Bool):Scope {
		var result = new Scope(scope);
		applyConditionNarrowing(result, condition, truthy, isPureCall);
		return result;
	}

	public static function refineAfterGuard(scope:Scope, condition:TypedExpression, isPureCall:String->Bool):Void
		applyConditionNarrowing(scope, condition, false, isPureCall);

	static function applyConditionNarrowing(scope:Scope, condition:TypedExpression, truthy:Bool,
			isPureCall:String->Bool):Void {
		switch condition.expression {
			// Facts from the left operand hold after the right one only when it cannot mutate state.
			case TAnd(left, right) if (truthy):
				applyConditionNarrowing(scope, left, true, isPureCall);
				if (mayHaveEffect(right, isPureCall))
					scope.invalidateAllExpressions();
				applyConditionNarrowing(scope, right, true, isPureCall);
				return;
			case TOr(left, right) if (!truthy):
				applyConditionNarrowing(scope, left, false, isPureCall);
				if (mayHaveEffect(right, isPureCall))
					scope.invalidateAllExpressions();
				applyConditionNarrowing(scope, right, false, isPureCall);
				return;
			default:
		}
		var mapEntry = mapExistence(condition, scope.places);
		if (mapEntry != null && truthy == mapEntry.existsWhenTrue) {
			scope.refineExpression(mapEntry.place, mapEntry.valueType, entryFactsSurviveCalls(scope, mapEntry.map));
			return;
		}
		var typeTest = typeTest(condition, scope.places);
		if (typeTest != null && truthy == typeTest.narrowsWhenTrue) {
			refinePlace(scope, typeTest.place, typeTest.value, typeTest.type);
			return;
		}
		var comparison = nullComparison(condition, scope.places);
		if (comparison != null) {
			var nonNull = truthy == comparison.nonNullWhenTrue,
				refined = nonNull ? comparison.nonNullType : TNull,
				local = comparison.local,
				place = comparison.place;
			if (local != null)
				refineTyped(scope, local, refined);
			else if (place != null)
				scope.refineExpression(place, refined, comparison.stable);
		}
	}

	/** Conservative: only expression kinds known not to write state, and pure calls, are effect-free. */
	public static function mayHaveEffect(expression:TypedExpression, isPureCall:String->Bool):Bool {
		return switch expression.expression {
			case TIntLiteral(_), TInt64Literal(_, _), TFloatLiteral(_), TStringLiteral(_), TRuntimeDataAddress(_),
				TBoolLiteral(_),
				TEnumLiteral(_, _), TNullLiteral, TVoidLiteral,
				TLocal(_), TCaptured(_), TClassRef(_), TStaticField(_, _),
				TFunctionRef(_), TLambda(_, _, _),
				TNewMap(_, _):
				false;
			case TCopy(value, _), TEnumIndex(value), TEnumField(value, _, _), TNullableWrap(value), TIntToFloat(value),
				TIntToInt64(value),
				TFloatToInt(value), TToDynamic(value), TTypeTest(value, _, _), TNegate(value), TNot(value),
				TCast(value),
				TAbiCast(value), TParameterConversion(value, _),
				TToInterface(value, _),
				TArrayLength(value), TStringLength(value), TStringFromCharCode(value), TNewArray(_, value),
				TMethodRef(value, _), TField(value, _):
				mayHaveEffect(value, isPureCall);
			case TAdd(left, right), TSub(left, right), TMul(left, right), TDiv(left, right), TMod(left, right),
				TBitAnd(left, right), TBitXor(left, right),
				TBitOr(left, right), TShiftLeft(left, right), TShiftRight(left, right),
				TUnsignedShiftRight(left, right), TLess(left, right),
				TLessEqual(left, right), TEqual(left, right), TAnd(left, right), TOr(left, right), TIndex(left, right),
				TMapGet(left, right),
				TStringIndexOf(left, right), TStringCharAt(left, right), TStringCharCodeAt(left, right),
				TRange(left, right): mayHaveEffect(left,
				isPureCall) || mayHaveEffect(right, isPureCall);
			case TStringSubstring(value, start, end): mayHaveEffect(value,
				isPureCall) || mayHaveEffect(start, isPureCall) || (end != null && mayHaveEffect(end, isPureCall));
			case TConditional(test, yes, no): mayHaveEffect(test, isPureCall) || mayHaveEffect(yes, isPureCall)
				|| mayHaveEffect(no, isPureCall);
			case TEnumConstruct(_, _, values), TArrayLiteral(values), TTuple(values): anyEffect(values, isPureCall);
			case TEnumDynamicBox(_, _), TEnumDynamicView(_, _): true;
			case TCall(name, arguments): !isPureCall(name) || anyEffect(arguments, isPureCall);
			case TMethodCall(object, name, arguments): !isPureCall(name) || mayHaveEffect(object, isPureCall)
				|| anyEffect(arguments, isPureCall);
			case TCollectionCall(receiver, operation, arguments):
				switch operation {
					case "exists" | "index_of" | "copy" | "slice" | "join" | "keys" | "keyArray" | "valueArray":
						mayHaveEffect(receiver, isPureCall)
							|| anyEffect(arguments, isPureCall);
					default: true;
				}
			default: true;
		};
	}

	static function anyEffect(values:Array<TypedExpression>, isPureCall:String->Bool):Bool {
		for (value in values)
			if (mayHaveEffect(value, isPureCall))
				return true;
		return false;
	}

	static function typeTest(condition:TypedExpression,
			places:FlowPlaces):Null<{
				place:FlowPlace,
				value:TypedExpression,
				type:CompilerType,
				narrowsWhenTrue:Bool
			}> {
		return switch condition.expression {
			case TTypeTest(value, target, Instance):
				// A runtime test proves the nominal declaration, not generic arguments or array elements.
				// Narrowing to Dynamic arguments would permit incompatible typed reads and writes.
				switch target {
					case TArray(_): null;
					// A number test passes every number that widens to it without loss (an Int is a Float): narrowing would
					// convert the value where it is read and box it again at the tested type, so it is no longer what it was.
					case TInt | TFloat | TInt64 | TNativeScalar(_): null;
					case TInstance(_, _, arguments) if (arguments.length > 0): null;
					default:
						var place = accessPlace(value, places, true);
						place == null ? null : {place: place, value: value, type: target, narrowsWhenTrue: true};
				}
			case TNot(value):
				var nested = typeTest(value, places);
				nested == null ? null : {
					place: nested.place,
					value: nested.value,
					type: nested.type,
					narrowsWhenTrue: !nested.narrowsWhenTrue
				};
			default: null;
		};
	}

	/** Facts about entries of a map that calls cannot reach stay true across calls. */
	public static function entryFactsSurviveCalls(scope:Scope, map:TypedExpression):Bool
		return switch map.expression {
			case TLocal(local):
				var binding = scope.localBinding(local);
				binding != null && scope.isPrivateMap(binding);
			default: false;
		};

	/** Refines the local or capture a typed node names (`Scope.typedBinding`). */
	static function refineTyped(scope:Scope, node:TypedExpression, type:CompilerType):Void {
		var binding = scope.typedBinding(node);
		if (binding != null)
			scope.refineBinding(binding, type);
	}

	/**
	 * Narrows what a type test proved of `tested`, the node reading `place`: a local or capture's binding, or a place read
	 * through a field. An entry reached without a field is not narrowed.
	 */
	static function refinePlace(scope:Scope, place:FlowPlace, tested:TypedExpression, type:CompilerType):Void
		switch place.step {
			case LocalRoot(_), CapturedRoot(_):
				refineTyped(scope, unwrapped(tested), type);
			default:
				if (place.readsAnyField())
					scope.refineExpression(place, type);
		}

	/** `expression` without the casts and conversions `accessPlace` reads through. */
	static function unwrapped(expression:TypedExpression):TypedExpression
		return switch expression.expression {
			case TCast(value), TAbiCast(value), TToDynamic(value), TParameterConversion(value, _),
				TParameterOperation(Represented(_), [value]): unwrapped(value);
			default: expression;
		};

	static function mapExistence(condition:TypedExpression, places:FlowPlaces):Null<{
		place:FlowPlace,
		valueType:CompilerType,
		existsWhenTrue:Bool,
		map:TypedExpression
	}> {
		return switch condition.expression {
			case TCollectionCall(receiver, "exists", [key]):
				var place = mapEntryPlace(receiver, key, places, true);
				switch receiver.type {
					case TMap(_, valueType) if (place != null): {
						place: place,
						valueType: valueType,
						existsWhenTrue: true,
						map: receiver
					};
					default: null;
				}
			case TNot(value):
				var existence = mapExistence(value, places);
				existence == null ? null : {
					place: existence.place,
					valueType: existence.valueType,
					existsWhenTrue: !existence.existsWhenTrue,
					map: existence.map
				};
			default: null;
		};
	}

	/** The entry of `map` at `key`, when both are places or the key a constant; with `create` false, null when never named. */
	public static function mapEntryPlace(map:TypedExpression, key:TypedExpression, places:FlowPlaces,
			create:Bool):Null<FlowPlace> {
		var mapPlace = accessPlace(map, places, create);
		if (mapPlace == null)
			return null;
		var keyPlace = accessPlace(key, places, create);
		if (keyPlace != null)
			return mapPlace.mapEntry(KeyPlace(keyPlace), create);
		return switch key.expression {
			case TStringLiteral(value): mapPlace.mapEntry(KeyString(value), create);
			case TIntLiteral(value): mapPlace.mapEntry(KeyInt(value), create);
			default: null;
		};
	}

	static function nullComparison(condition:TypedExpression, places:FlowPlaces):Null<{
		local:Null<TypedExpression>,
		place:Null<FlowPlace>,
		nonNullType:CompilerType,
		stable:Bool,
		nonNullWhenTrue:Bool
	}> {
		return switch condition.expression {
			case TEqual(left, right): var access = nullableAccess(left, places),
				other = isNullValue(right) ? true : false;
				if (access == null) {
					access = nullableAccess(right, places);
					other = isNullValue(left);
				}
				access == null || !other ? null : {
					local: access.local,
					place: access.place,
					nonNullType: access.nonNullType,
					stable: access.stable,
					nonNullWhenTrue: false
				};
			case TNot(value):
				var comparison = nullComparison(value, places);
				comparison == null ? null : {
					local: comparison.local,
					place: comparison.place,
					nonNullType: comparison.nonNullType,
					stable: comparison.stable,
					nonNullWhenTrue: !comparison.nonNullWhenTrue
				};
			default: null;
		};
	}

	/** A nullable local or capture (`local`), or a nullable place an expression reads (`place`), that a null test narrows. */
	static function nullableAccess(expression:TypedExpression, places:FlowPlaces):Null<{
		local:Null<TypedExpression>,
		place:Null<FlowPlace>,
		nonNullType:CompilerType,
		stable:Bool
	}> {
		return switch expression.expression {
			case TLocal(_), TCaptured(_): switch expression.type {
					case TNullable(element): {
						local: expression,
						place: null,
						nonNullType: element,
						stable: false
					};
					default: null;
				};
			default:
				switch expression.type {
					case TNullable(element):
						var place = accessPlace(expression, places, true);
						place == null ? null : {
							local: null,
							place: place,
							nonNullType: element,
							stable: expression.stableFlowValue
						};
					default: null;
				}
		};
	}

	/**
	 * The place `expression` reads, through casts and conversions: a local, a capture, a static field, or a field, a constant
	 * array index or a map entry below one; null for anything else. With `create` false, also null for a place never named,
	 * which no fact can be about.
	 */
	public static function accessPlace(expression:TypedExpression, places:FlowPlaces, create:Bool):Null<FlowPlace>
		return switch expression.expression {
			case TLocal(local): places.local(local, create);
			case TCaptured(name): places.capture(name, create);
			case TStaticField(owner, name): places.staticField(owner, name, create);
			case TField(object, name):
				var parent = accessPlace(object, places, create);
				parent == null ? null : parent.field(name, create);
			case TIndex(array, index):
				switch index.expression {
					case TIntLiteral(value):
						var parent = accessPlace(array, places, create);
						parent == null ? null : parent.arrayEntry(value, create);
					default: null;
				}
			case TMapGet(map, key): mapEntryPlace(map, key, places, create);
			case TCast(value), TAbiCast(value), TToDynamic(value), TParameterConversion(value, _),
				TParameterOperation(Represented(_), [value]):
				accessPlace(value, places, create);
			default: null;
		};

	public static function mapKeySource(expression:TypedExpression, scope:Scope):Null<TypedExpression> {
		return switch expression.expression {
			case TLocal(_), TCaptured(_):
				var binding = scope.typedBinding(expression),
					source = binding == null ? null : scope.mapKeySourceOf(binding);
				source == null ? expression.mapKeySource : source;
			case TCast(value), TAbiCast(value), TToDynamic(value), TParameterConversion(value, _),
				TParameterOperation(Represented(_), [value]): mapKeySource(value, scope);
			default: expression.mapKeySource;
		};
	}

	/** Columnar version of `mapKeySource`: returns the builder `TypedExprId` if present, or a scope-held `TypedExpression`. */
	public static function mapKeySourceId(b:TypedBodyBuilder, id:TypedExprId,
			scope:Scope):Null<{id:TypedExprId, expr:Null<TypedExpression>}> {
		return switch b.exprKindAt(id) {
			case KLocal | KCaptured:
				var binding = scope.typedBindingId(b, id),
					source = binding == null ? null : scope.mapKeySourceOf(binding);
				if (source != null)
					{id: TypedExprId.NONE, expr: source};
				else {
					var mks = b.exprMapKeySourceAt(id);
					mks == TypedExprId.NONE ? null : {id: mks, expr: null};
				}
			case KCast | KAbiCast | KToDynamic | KParameterConversion:
				mapKeySourceId(b, b.exprArg0At(id), scope);
			case KParameterOperation:
				var res = mapKeySource(b.decodeExpr(id), scope);
				res == null ? null : {id: TypedExprId.NONE, expr: res};
			default:
				var mks = b.exprMapKeySourceAt(id);
				mks == TypedExprId.NONE ? null : {id: mks, expr: null};
		};
	}

	static function isNullValue(expression:TypedExpression):Bool
		return switch expression.expression {
			case TNullLiteral: true;
			case TNullableWrap(value), TParameterConversion(value, _), TParameterOperation(Represented(_), [value]):
				isNullValue(value);
			default: false;
		};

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
