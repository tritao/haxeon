package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.types.CompilerTypes;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.FlowPlace.FlowMapKey;
import compiler.types.analysis.FlowPlace.FlowRegion;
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
		var result = Scope.open(scope);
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
				applyOperandEffects(scope, b, condId, rightId, session);
				applyConditionNarrowingId(scope, b, rightId, true, session);
				return;
			case KOr if (!truthy):
				var leftId:TypedExprId = b.exprArg0At(condId), rightId:TypedExprId = b.exprArg1At(condId);
				applyConditionNarrowingId(scope, b, leftId, false, session);
				applyOperandEffects(scope, b, condId, rightId, session);
				applyConditionNarrowingId(scope, b, rightId, false, session);
				return;
			default:
		}
		var mapEntry = mapExistenceId(b, condId, scope);
		if (mapEntry != null && truthy == mapEntry.existsWhenTrue) {
			scope.refineExpression(mapEntry.place, mapEntry.valueType,
				entryFactsSurviveCallsId(scope, b, mapEntry.mapId, mapEntry.keyId));
			return;
		}
		var tt = typeTestId(session, scope, b, condId);
		if (tt != null && truthy == tt.narrowsWhenTrue) {
			refinePlaceId(scope, tt.place, b, tt.valueId, tt.type, tt.views);
			return;
		}
		var comparison = nullComparisonId(b, condId, scope);
		if (comparison != null) {
			var nonNull = truthy == comparison.nonNullWhenTrue,
				refined = nonNull ? comparison.nonNullType : TNull,
				localId = comparison.localId,
				place = comparison.place;
			if (localId != TypedExprId.NONE)
				refineTypedId(scope, b, localId, refined);
			else if (place != null) {
				if (!nonNull)
					place.knowsEntryValue = true;
				scope.refineExpression(place, refined, comparison.stable);
			}
		}
	}

	/** Forgets in `scope`, which holds what the left operand of `condId` proved, what evaluating the right one after it falsifies. */
	static function applyOperandEffects(scope:Scope, b:TypedBodyBuilder, condId:TypedExprId, rightId:TypedExprId,
			session:TypingSession):Void {
		var effects = b.operandEffectsAt(condId),
			mayHaveEffect = mayHaveEffectId(b, rightId, session.isPureCall);
		if (effects == null) {
			if (mayHaveEffect)
				session.invalidateUnknownCall(scope);
			return;
		}
		// What typing recorded names the locals written. Typing a string conversion records nothing, though it may run a `toString`.
		scope.applyInvalidations(effects);
		if (mayHaveEffect)
			scope.invalidateAllExpressions();
	}

	public static function mayHaveEffectId(b:TypedBodyBuilder, id:TypedExprId, isPureCall:(String) -> Bool):Bool {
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

	static function anyEffectPool(b:TypedBodyBuilder, start:Int, count:Int, isPureCall:(String) -> Bool):Bool {
		for (i in 0...count)
			if (mayHaveEffectId(b, b.poolAt(start + i), isPureCall))
				return true;
		return false;
	}

	static function typeTestId(session:TypingSession, scope:Scope, b:TypedBodyBuilder, condId:TypedExprId):Null<{
		place:FlowPlace,
		valueId:TypedExprId,
		type:CompilerType,
		views:Null<Array<CompilerType>>,
		narrowsWhenTrue:Bool
	}> {
		return switch b.exprKindAt(condId) {
			case KTypeTest if (b.exprAuxAt(condId) == 0):
				var valueId:TypedExprId = b.exprArg0At(condId);
				var place = accessPlaceId(b, valueId, scope, true),
					tested = place == null ? null : testedTypes(session, scope, b, valueId,
						b.typeAt(b.exprArg1At(condId)));
				place == null || tested == null ? null : {
					place: place,
					valueId: valueId,
					type: tested.type,
					views: tested.views,
					narrowsWhenTrue: true
				};
			case KNot:
				var nested = typeTestId(session, scope, b, b.exprArg0At(condId));
				nested == null ? null : {
					place: nested.place,
					valueId: nested.valueId,
					type: nested.type,
					views: nested.views,
					narrowsWhenTrue: !nested.narrowsWhenTrue
				};
			default: null;
		};
	}

	/** The value a type test reads as a Dynamic: the innermost Dynamic view's, whose static type is what flow has narrowed it to. */
	static function testedValueId(b:TypedBodyBuilder, id:TypedExprId):TypedExprId {
		if (!b.exprTypeAt(id).match(TDynamic))
			return id;
		return switch b.exprKindAt(id) {
			case KCast | KAbiCast | KToDynamic | KParameterConversion: testedValueId(b, b.exprArg0At(id));
			case KParameterOperation:
				var view = b.decisionViewAt(id);
				view < 0 ? id : testedValueId(b, view);
			default: id;
		};
	}

	/**
	 * What the value that the test of `testedId` reads is once it tested as a `target`: the type it reads as from there (`testedType`), and its views,
	 * the types it had before that the new one does not say. A `Base` that is a `Named` has the members of both and converts to
	 * both, whichever of the two is a class, since the value's own class can be one that is both.
	 *
	 * Only a flow fact has several types. A declaration's type, inferred or written, is one of them, so nothing past typing knows
	 * of the others: reading a view reads the place as that type (`viewId`).
	 */
	static function testedTypes(session:TypingSession, scope:Scope, b:TypedBodyBuilder, testedId:TypedExprId,
			target:CompilerType):Null<{
				type:CompilerType,
				views:Null<Array<CompilerType>>
			}> {
		var readId = unwrappedId(b, testedId), number = narrowedNumber(scope, b, readId, target);
		if (number != null)
			return {type: number, views: null};
		var id = testedValueId(b, testedId), known = b.exprViewsAt(id);
		// What an earlier test proved already says it.
		if (known != null && Lambda.exists(known, view -> session.relations.isAssignable(view, target)))
			return {type: b.exprTypeAt(id), views: known};
		var type = testedType(session, b.exprTypeAt(id), target);
		if (type == null)
			return null;
		var views = viewsBeside(session, type, b, id), binding = scope.typedBindingId(b, readId);
		// `this` keeps its class, by which the members written without it are found.
		if (views != null && binding != null && binding == scope.receiverBinding()) {
			var own = b.exprTypeAt(id);
			if (own.match(TInstance(_, _, _)) && TypeRelations.equals(views[0], own))
				return {type: own, views: [type].concat(views.slice(1))};
		}
		return {type: type, views: views};
	}

	/** The types the value `id` reads has, null aside, that its being a `type` does not say; null for none. */
	public static function viewsBeside(session:TypingSession, type:CompilerType, b:TypedBodyBuilder,
			id:TypedExprId):Null<Array<CompilerType>> {
		var own = Monomorphs.follow(b.exprTypeAt(id)),
			known = b.exprViewsAt(id),
			views:Array<CompilerType> = [];
		own = switch own {
			case TNullable(element): Monomorphs.follow(element);
			default: own;
		};
		var had = known == null ? [own] : [own].concat(known);
		for (view in had)
			if (isView(view) && !says(session, type, view))
				views.push(view);
		return views.length == 0 ? null : views;
	}

	/** Whether a value that is a `type` needs no view to be a `view` too. */
	static function says(session:TypingSession, type:CompilerType, view:CompilerType):Bool
		return switch view {
			// Another type converts to an abstract, but has none of its members.
			case TAbstract(_, _, _): TypeRelations.equals(type, view);
			default: session.relations.isAssignable(type, view);
		};

	/** Whether a value keeps being a `type` when a test proves it is something else: a reference, or a type parameter's value. */
	static function isView(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class | NominalKind.Interface, _, _), TAnonymous(_, _),
				TTypeParameter(_, _): true;
			case TAbstract(_, _, representation): isView(representation);
			default: false;
		};

	/**
	 * The number an earlier test proved the Dynamic `id` to be, where a test for `target` adds nothing: an `Int8` that is an
	 * `Int`, a `UInt32` that is an `Int64` or an Int that is a `Float`. A test reads the Dynamic itself (`narrowedSourceId`), and must not widen it.
	 */
	static function narrowedNumber(scope:Scope, b:TypedBodyBuilder, id:TypedExprId,
			target:CompilerType):Null<CompilerType> {
		var binding = scope.typedBindingId(b, id),
			known = binding == null ? scope.resolveAccessId(b, id) : scope.typeOf(binding);
		if (known == null || !isDynamicStorage(b.exprTypeAt(testedValueId(b, id))))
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
				Monomorphs.isUnbound(known) ? target : (isScalar(known) || isScalar(target)
					|| session.relations.isAssignable(known, target)) ? known : target;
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

	/** `id`, a read of a place, as what flow has proved of the place in `scope`, its views included. */
	public static function refinedAccessId(b:TypedBodyBuilder, scope:Scope, id:TypedExprId):TypedExprId {
		var refined = scope.resolveAccessId(b, id);
		if (refined == null)
			return id;
		var stored = b.exprTypeAt(id),
			span = b.exprSpanAt(id),
			stable = b.exprStableFlowAt(id);
		// A place proved null has no value of its own to read.
		if (refined.match(TNull) && stored.match(TNullable(_)))
			return b.emitNullableWrapId(b.emitNullLiteral(TNull, span), stored, span, stable);
		return TypeRelations.equals(stored, refined) ? id : withViewsId(b, scope,
			accessPlaceId(b, id, scope, false), refinedId(b, id, refined, span, stable));
	}

	/** The entry of `keyId` in the map `mapId`, whose values are `value`s, as flow has proved it in `scope`; a `Null<V>` otherwise. */
	public static function mapReadId(b:TypedBodyBuilder, scope:Scope, mapId:TypedExprId, keyId:TypedExprId,
			value:CompilerType, span:SourceSpan):TypedExprId {
		var entry = mapEntryPlaceId(b, mapId, keyId, scope, false),
			refined = entry == null ? null : scope.resolveExpression(entry);
		// An entry proved null has no value of its own to read.
		return withViewsId(b, scope, entry, b.emitMapGetIds(mapId, keyId, (refined == null
			|| refined.match(TNull)) ? CompilerTypes.nullable(value) : refined, span));
	}

	/** `id`, a read of `place`, with the views flow has proved of the place in `scope`. */
	public static function withViewsId(b:TypedBodyBuilder, scope:Scope, place:Null<FlowPlace>,
			id:TypedExprId):TypedExprId {
		var views = place == null ? null : scope.expressionViews(place);
		if (views != null)
			b.setExprViews(id, views);
		return id;
	}

	/** The value `id` reads as its view `view` (`TypedBodyBuilder.exprViewsAt`): a read of the same place, stored as it is, as that type. */
	public static function viewId(b:TypedBodyBuilder, id:TypedExprId, view:CompilerType):TypedExprId {
		var source = unwrappedId(b, id);
		if (TypeRelations.equals(b.exprTypeAt(source), view))
			return source;
		var span = b.exprSpanAt(id), read = switch b.exprKindAt(source) {
			case KLocal: b.emitLocal(b.localAt(b.exprArg0At(source)), view, span);
			case KCaptured: b.emitCaptured(b.stringAt(b.exprArg0At(source)), view, span);
			default: return refinedId(b, source, view, span, b.exprStableFlowAt(id));
		};
		b.attachExprExtra(read, b.exprMapKeySourceAt(source), b.exprStorageTypeAt(source));
		return read;
	}

	/**
	 * `id` where an `expected` is wanted: its first view that converts to it, when the type it reads as does not. A value with one
	 * type is itself.
	 */
	public static function convertibleViewId(b:TypedBodyBuilder, id:TypedExprId, expected:CompilerType,
			relations:TypeRelations):TypedExprId {
		var views = b.exprViewsAt(id);
		if (views == null || !relations.conversion(b.exprTypeAt(id), expected).match(Incompatible))
			return id;
		for (view in views)
			if (!relations.conversion(view, expected).match(Incompatible))
				return viewId(b, id, view);
		return id;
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

	/** Whether what is known of the entry of `keyId` in the map `mapId` holds after a call: none can reach the map or change the key. */
	public static function entryFactsSurviveCallsId(scope:Scope, b:TypedBodyBuilder, mapId:TypedExprId,
			keyId:TypedExprId):Bool
		return switch b.exprKindAt(mapId) {
			case KLocal:
				var binding = scope.localBinding(b.localAt(b.exprArg0At(mapId)));
				binding != null && scope.isPrivateMap(binding) && isStableKeyId(b, keyId);
			default: false;
		};

	/** Whether no call changes the value of the key `id`; a local one may write is forgotten with what mentions it. */
	static function isStableKeyId(b:TypedBodyBuilder, id:TypedExprId):Bool
		return switch b.exprKindAt(id) {
			case KStringLiteral | KIntLiteral | KLocal | KCaptured: true;
			case KCast | KAbiCast | KParameterConversion: isStableKeyId(b, b.exprArg0At(id));
			default: b.exprStableFlowAt(id);
		};

	/**
	 * Records in `scope` a store of a `value` to the entry of `keyId` in the map `mapId`: the entry is there now, and the store
	 * may have replaced what was known of any other a key that is equal, or another name of the map, reaches.
	 */
	public static function entryStoredId(scope:Scope, b:TypedBodyBuilder, mapId:TypedExprId, keyId:TypedExprId,
			value:CompilerType):Void {
		var entry = mapEntryPlaceId(b, mapId, keyId, scope, true);
		scope.eraseRegion(FlowRegion.StoredEntry(entry, value.match(TNullable(_)) || isDynamicStorage(value)));
		if (entry != null)
			scope.refineExpression(entry, value, entryFactsSurviveCallsId(scope, b, mapId, keyId));
	}

	/**
	 * Forgets in `scope` what a store to an element of the array `arrayId`, or an operation that moves its elements, falsifies:
	 * what is known of any element, as another name may be the same array, or for the slot of an `async` local, which has no
	 * other name, of the local alone. There a value of type `stored` that is not null is known not to be.
	 */
	public static function elementsStoredId(scope:Scope, b:TypedBodyBuilder, arrayId:TypedExprId,
			?stored:CompilerType):Void {
		var slot = slotLocalId(b, arrayId, scope);
		if (slot == null) {
			scope.invalidateRegion(FlowRegion.ArrayEntries);
			return;
		}
		scope.invalidateLocalPaths(slot);
		if (stored == null || stored.match(TNull | TNullable(_) | TDynamic))
			return;
		switch b.exprTypeAt(arrayId) {
			case TArray(TNullable(element)):
				var place = slotPlace(scope, slot, true);
				if (place != null)
					scope.refineExpression(place, element, scope.places.ownsSlot(slot));
			default:
		}
	}

	/** The lifted local of an `async` body whose slot `id` reads, or null. */
	static function slotLocalId(b:TypedBodyBuilder, id:TypedExprId, scope:Scope):Null<TypedLocal> {
		var local = switch b.exprKindAt(id) {
			case KLocal: b.localAt(b.exprArg0At(id));
			case KCaptured:
				var binding = scope.captureBinding(b.stringAt(b.exprArg0At(id)));
				binding == null ? null : binding.local;
			default: null;
		};
		return local == null || local.asyncSlot == null ? null : local;
	}

	static function slotPlace(scope:Scope, slot:TypedLocal, create:Bool):Null<FlowPlace> {
		var root = scope.places.local(slot, create);
		return root == null ? null : root.slotValue(create);
	}

	/** Whether `arrayId[_]` reads a lifted local that no call writes, as it does a local a body keeps to itself. */
	public static function readsOwnSlotId(b:TypedBodyBuilder, arrayId:TypedExprId, scope:Scope):Bool {
		var slot = slotLocalId(b, arrayId, scope);
		return slot != null && scope.places.ownsSlot(slot);
	}

	static function refineTypedId(scope:Scope, b:TypedBodyBuilder, id:TypedExprId, type:CompilerType,
			?views:Array<CompilerType>):Void {
		var binding = scope.typedBindingId(b, id);
		if (binding != null)
			scope.refineBinding(binding, type, views);
	}

	static function refinePlaceId(scope:Scope, place:FlowPlace, b:TypedBodyBuilder, testedId:TypedExprId,
			type:CompilerType, views:Null<Array<CompilerType>>):Void
		switch place.step {
			case LocalRoot(_), CapturedRoot(_):
				refineTypedId(scope, b, unwrappedId(b, testedId), type, views);
			default:
				place.knowsEntryValue = true;
				scope.refineExpression(place, type, b.exprStableFlowAt(unwrappedId(b, testedId)), views);
		}

	static function unwrappedId(b:TypedBodyBuilder, id:TypedExprId):TypedExprId
		return switch b.exprKindAt(id) {
			case KCast | KAbiCast | KToDynamic | KParameterConversion: unwrappedId(b, b.exprArg0At(id));
			case KParameterOperation:
				var view = b.decisionViewAt(id);
				view < 0 ? id : unwrappedId(b, view);
			default: id;
		};

	static function mapExistenceId(b:TypedBodyBuilder, condId:TypedExprId, scope:Scope):Null<{
		place:FlowPlace,
		valueType:CompilerType,
		existsWhenTrue:Bool,
		mapId:TypedExprId,
		keyId:TypedExprId
	}> {
		return switch b.exprKindAt(condId) {
			case KCollectionCall if (b.stringAt(b.exprArg1At(condId)) == "exists"):
				var meta = b.exprAuxAt(condId);
				if (meta < 0 || b.poolAt(meta + 1) != 1)
					return null;
				var recvId:TypedExprId = b.exprArg0At(condId);
				var keyId:TypedExprId = b.poolAt(b.poolAt(meta));
				var place = mapEntryPlaceId(b, recvId, keyId, scope, true);
				switch b.exprTypeAt(recvId) {
					case TMap(_, valueType) if (place != null): {
						place: place,
						valueType: valueType,
						existsWhenTrue: true,
						mapId: recvId,
						keyId: keyId
					};
					default: null;
				}
			case KNot:
				var existence = mapExistenceId(b, b.exprArg0At(condId), scope);
				existence == null ? null : {
					place: existence.place,
					valueType: existence.valueType,
					existsWhenTrue: !existence.existsWhenTrue,
					mapId: existence.mapId,
					keyId: existence.keyId
				};
			default: null;
		};
	}

	public static function mapEntryPlaceId(b:TypedBodyBuilder, mapId:TypedExprId, keyId:TypedExprId, scope:Scope,
			create:Bool):Null<FlowPlace> {
		var mapPlace = accessPlaceId(b, mapId, scope, create);
		if (mapPlace == null)
			return null;
		var keyPlace = accessPlaceId(b, keyId, scope, create);
		if (keyPlace != null)
			return mapPlace.mapEntry(KeyPlace(keyPlace), create);
		return switch b.exprKindAt(keyId) {
			case KStringLiteral: mapPlace.mapEntry(KeyString(b.stringAt(b.exprArg0At(keyId))), create);
			case KIntLiteral: mapPlace.mapEntry(KeyInt(b.exprArg0At(keyId)), create);
			default: null;
		};
	}

	static function nullComparisonId(b:TypedBodyBuilder, condId:TypedExprId, scope:Scope):Null<{
		localId:TypedExprId,
		place:Null<FlowPlace>,
		nonNullType:CompilerType,
		stable:Bool,
		nonNullWhenTrue:Bool
	}> {
		return switch b.exprKindAt(condId) {
			case KEqual:
				var leftId:TypedExprId = b.exprArg0At(condId), rightId:TypedExprId = b.exprArg1At(condId);
				var access = nullableAccessId(b, leftId, scope),
					other = isNullValueId(b, rightId);
				if (access == null) {
					access = nullableAccessId(b, rightId, scope);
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
				var comparison = nullComparisonId(b, b.exprArg0At(condId), scope);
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

	static function nullableAccessId(b:TypedBodyBuilder, id:TypedExprId, scope:Scope):Null<{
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
						var place = accessPlaceId(b, id, scope, true);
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

	public static function accessPlaceId(b:TypedBodyBuilder, id:TypedExprId, scope:Scope,
			create:Bool):Null<FlowPlace>
		return switch b.exprKindAt(id) {
			case KLocal: scope.places.local(b.localAt(b.exprArg0At(id)), create);
			case KCaptured:
				// The local a lambda captures is the one it is outside, so what forgets the facts about that finds these.
				var field = b.stringAt(b.exprArg0At(id)), binding = scope.captureBinding(field);
				binding == null ? scope.places.capture(field, create) : scope.places.local(binding.local, create);
			case KStaticField: scope.places.staticField(b.stringAt(b.exprArg0At(id)), b.stringAt(b.exprArg1At(id)),
				create);
			case KField:
				var parent = accessPlaceId(b, b.exprArg0At(id), scope, create);
				parent == null ? null : parent.field(b.stringAt(b.exprArg1At(id)), create);
			case KIndex:
				var arrayId:TypedExprId = b.exprArg0At(id),
					indexId:TypedExprId = b.exprArg1At(id),
					slot = slotLocalId(b, arrayId, scope);
				if (slot != null)
					return slotPlace(scope, slot, create);
				var array = accessPlaceId(b, arrayId, scope, create);
				if (array == null)
					return null;
				if (b.exprKindAt(indexId) == KIntLiteral)
					return array.arrayEntry(b.exprArg0At(indexId), create);
				var index = accessPlaceId(b, indexId, scope, create);
				index == null ? null : array.arrayEntryAt(index, create);
			case KMapGet: mapEntryPlaceId(b, b.exprArg0At(id), b.exprArg1At(id), scope, create);
			case KCast | KAbiCast | KToDynamic | KParameterConversion:
				accessPlaceId(b, b.exprArg0At(id), scope, create);
			case KParameterOperation:
				var view = b.decisionViewAt(id);
				view < 0 ? null : accessPlaceId(b, view, scope, create);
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
