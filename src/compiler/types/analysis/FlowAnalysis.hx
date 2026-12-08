package compiler.types.analysis;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.analysis.FlowPlace.FlowMapKey;
import compiler.types.analysis.FlowPlace.FlowPlaces;

/** Applies branch-local type facts without owning declaration or body typing. */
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
			case TCast(value), TAbiCast(value), TToDynamic(value), TParameterConversion(value, _): unwrapped(value);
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

	/** The text a local or a capture is known by: a local's identity, a capture's field. */
	public static function localText(expression:TypedExpression):String
		return switch expression.expression {
			case TLocal(local): local.text;
			case TCaptured(name): name;
			default: throw new compiler.core.InternalError("Not a local or a capture");
		};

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
			case TCast(value), TAbiCast(value), TToDynamic(value), TParameterConversion(value, _):
				accessPlace(value, places, create);
			default: null;
		};

	public static function mapKeySource(expression:TypedExpression, scope:Scope):Null<TypedExpression> {
		return switch expression.expression {
			case TLocal(_), TCaptured(_):
				var binding = scope.typedBinding(expression),
					source = binding == null ? null : scope.mapKeySourceOf(binding);
				source == null ? expression.mapKeySource : source;
			case TCast(value), TAbiCast(value), TToDynamic(value),
				TParameterConversion(value, _): mapKeySource(value, scope);
			default: expression.mapKeySource;
		};
	}

	static function isNullValue(expression:TypedExpression):Bool
		return switch expression.expression {
			case TNullLiteral: true;
			case TNullableWrap(value), TParameterConversion(value, _): isNullValue(value);
			default: false;
		};
}
