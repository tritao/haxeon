package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Monomorphs;
import compiler.types.NominalInheritance;

import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.semantic.SemanticSignature;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.IterationProtocol;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.types.typing.enums.EnumDynamicBox;
import compiler.types.typing.enums.EnumRuntimeType;
import compiler.types.typing.enums.EnumInterfaceAdapter;

/** Applies the conversion plan selected by the compilation's type relations. */
class ConversionResolver {
	final session:TypingSession;

	/** Calls the abstract instance method named on a value of the abstract: a `@:to` function's call (`CallResolver`). */
	final abstractMethodCallId:(receiverId:TypedExprId, method:String, span:SourceSpan) -> TypedExprId;

	final collectionMethodCallId:(b:TypedBodyBuilder, receiverId:TypedExprId, method:String) -> TypedExprId;

	final withBuilder:(b:TypedBodyBuilder, run:() -> TypedExprId) -> TypedExprId;

	public function new(session:TypingSession,
			@:escaping abstractMethodCallId:(receiverId:TypedExprId, method:String, span:SourceSpan) -> TypedExprId,
			@:escaping collectionMethodCallId:(b:TypedBodyBuilder, receiverId:TypedExprId,
		method:String) -> TypedExprId,
			@:escaping withBuilder:(b:TypedBodyBuilder, run:() -> TypedExprId) -> TypedExprId) {
		this.session = session;
		this.abstractMethodCallId = abstractMethodCallId;
		this.collectionMethodCallId = collectionMethodCallId;
		this.withBuilder = withBuilder;
	}

	/**
	 * `valueId` where Haxe needs a plain Int, Float, Bool or Int64 (an arithmetic, bitwise or ordering operand, a negation, a
	 * condition): a nullable of one reads as that type, null giving its default, so `total += stack.pop()` and `if (flag)` work
	 * on nullables as in Haxe. Anything else is returned as it is. Equality keeps the nullable, so `x == null` still sees null.
	 */
	public static function plainValueId(valueId:TypedExprId, bodyTyper:BodyTyping, ?use:NullSafetyUse):TypedExprId {
		var b = bodyTyper.activeBuilder;
		return switch b.exprTypeAt(valueId) {
			case TNullable(element) if (TypeRelations.hasNullDefault(element)):
				bodyTyper.coerceId(valueId, element, "operand", DiagnosticCode.VALUE_CONVERSION, use);
			default: valueId;
		};
	}

	public static function boolValueId(valueId:TypedExprId, bodyTyper:BodyTyping, ?use:NullSafetyUse):TypedExprId {
		var plainId = plainValueId(valueId, bodyTyper, use);
		var b = bodyTyper.activeBuilder;
		return b.exprTypeAt(plainId).match(TDynamic) ? bodyTyper.coerceId(plainId, TBool, "condition",
			DiagnosticCode.BOOLEAN_CONDITION, use) : plainId;
	}

	/** `valueId ?? default`: a nullable scalar read as its element type, null giving the type's Haxe default. Evaluates `valueId` once. */
	function nullableWithDefaultId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType, context:String,
			position:Int, code:DiagnosticCode):TypedExprId {
		warnNullDefaultType(b.exprTypeAt(valueId), b.exprSpanAt(valueId), expected);
		return readWithDefaultId(b, valueId, expected, context, position, code);
	}

	/** `valueId`, a nullable number, read as `expected`, with null read as the type's default (0, 0.0, false). */
	function readWithDefaultId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType, context:String,
			position:Int, code:DiagnosticCode):TypedExprId {
		var actual = b.exprTypeAt(valueId),
			span = b.exprSpanAt(valueId),
			element = switch actual {
				case TNullable(inner): inner;
				default: actual;
			};
		var id = new TypedLocal('$' + 'nullable-default-value:${session.currentContext.nullableDefaultTemporary++}');
		var stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(id, valueId, span));
		var stmtStart = b.commitStmts(stmtMark);
		var local = b.emitLocal(id, actual, span),
			nilValue = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), actual, span),
			isNull = b.emitBinary(KEqual, local, nilValue, TBool, span),
			present = convertId(b, b.emitCastId(local, element, span), expected, context, position, code),
			fallback = switch expected {
				case TFloat: b.emitFloatLiteral(0.0, TFloat, span);
				case TBool: b.emitBoolLiteral(false, TBool, span);
				case TInt64: b.emitIntToInt64Id(b.emitIntLiteral(0, TInt, span), span);
				default: b.emitIntLiteral(0, TInt, span);
			};
		return b.emitBlockExpr(stmtStart, 1, b.emitConditional(isNull, fallback, present, expected, span), expected,
			span);
	}

	/**
	 * W1001: a nullable read as its plain type turns null into a default silently, which hides a missing map entry or an
	 * empty pop. The fix writes the default out with `??`, which says it was meant and reads the same.
	 */
	function warnNullDefaultType(actual:CompilerType, span:SourceSpan, expected:CompilerType):Void {
		var defaultText = switch expected {
			case TFloat: "0.0";
			case TBool: "false";
			default: "0";
		};
		var fixes:Array<DiagnosticFix> = if (span.end > span.start) [
			{
				id: "explicit-null-default",
				title: 'Write the default: ?? $defaultText',
				edits: [{span: span, replacement: '(${span.file.slice(span.start, span.end)} ?? $defaultText)'}]
			}
		] else [];
		session.warn(new Diagnostic(DiagnosticCode.NULL_DEFAULT,
			'${SemanticSignature.display(actual)} is read as ${SemanticSignature.display(expected)}, so null becomes $defaultText; write "?? $defaultText" if that is meant',
			span, Warning, fixes));
	}

	/**
	 * `valueId` as an `expected`, `context` naming it in a mismatch. `use` is where the value meets the type, for the null-safety
	 * checker (`NullSafety.checkConversion`), which checks after the conversion has filled the type variables on either side.
	 */
	public function coerceId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType, context:String,
			code:DiagnosticCode = DiagnosticCode.VALUE_CONVERSION, ?use:NullSafetyUse):TypedExprId {
		var converted = convertId(b, valueId, expected, context, 0, code);
		if (use != null && session.nullSafety.active())
			session.nullSafety.checkConversionId(b, valueId, expected, use);
		return converted;
	}

	public function coerceArgumentId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType, callee:String,
			position:Int, ?use:NullSafetyUse):TypedExprId {
		var converted = convertId(b, valueId, expected, callee, position, DiagnosticCode.VALUE_CONVERSION);
		// Where the value came from is made only for one that is refused: nearly every argument is accepted.
		if (session.nullSafety.active() && !session.nullSafety.acceptsId(b, valueId, expected))
			session.nullSafety.checkConversionId(b, valueId, expected, use == null ? Argument(callee, position) : use);
		if (!(b.exprKindAt(converted) == KCast && b.exprArg1At(converted) != 0)
			&& session.nullSafety.requiresLegacyToStrictFunctionCheck(callee, expected, position))
			return b.emitCastId(converted, expected, b.exprSpanAt(converted), true);
		return converted;
	}

	function convertId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType, context:String, position:Int,
			code:DiagnosticCode):TypedExprId {
		if (expected.match(TDynamic)) {
			var source = FlowAnalysis.narrowedSourceId(b, valueId);
			if (source != TypedExprId.NONE)
				valueId = source;
		} else
			valueId = FlowAnalysis.convertibleViewId(b, valueId, expected, session.relations);
		var actual = b.exprTypeAt(valueId);
		expected = unifyAt(actual, expected);
		if (session.monomorphs.active() && Monomorphs.contains(actual)) {
			actual = Monomorphs.resolve(actual);
			b.setExprTypeAt(valueId, actual);
		}
		var span = b.exprSpanAt(valueId);
		var step = stepBetween(actual, expected, context, position, code, span);
		return switch step.kind {
			case AsNever:
				// It makes no value of `expected`, so nothing else asks for an enum specialization it names.
				session.enumRepresentations.discover(expected);
				neverAsId(b, valueId, expected);
			case ParameterConversion:
				b.emitParameterConversionId(valueId, Coerce, expected, span, b.exprStableFlowAt(valueId));
			case DynamicCast:
				// The cast reads the struct a Dynamic's box points to, which every holder of the box shares.
				ValueCopy.bindId(session, b, b.emitCastId(valueId, expected, span, step.flag), expected);
			case IterationAdapter:
				iterationAdapterId(b, valueId, expected);
			case NullableToInterface:
				var element = step.element, interfaceType = step.target;
				var id = new TypedLocal('$'
					+ 'nullable-interface-value:${session.currentContext.nullableInterfaceTemporary++}');
				var stmtMark = b.markStmts();
				b.pushStmt(b.emitVarId(id, valueId, span));
				var stmtStart = b.commitStmts(stmtMark);
				var local = b.emitLocal(id, actual, span),
					nilValue = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), actual, span),
					isNull = b.emitBinary(KEqual, local, nilValue, TBool, span),
					present = convertId(b, b.emitCastId(local, element, span), interfaceType, context, position, code),
					nilResult = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), expected, span),
					result = isNullable(expected) ? b.emitNullableWrapId(present, expected, span) : present;
				b.emitBlockExpr(stmtStart, 1, b.emitConditional(isNull, nilResult, result, expected, span), expected,
					span);
			case NullableUInt32ToDynamic:
				b.emitToDynamicId(valueId, span);
			case ConvertAndWrap:
				b.emitNullableWrapId(convertId(b, valueId, step.element, context, position, code), expected, span);
			case NullableAbstract:
				var element = step.element, target = step.target;
				var id = new TypedLocal('$'
					+ 'nullable-abstract-value:${session.currentContext.nullableAbstractTemporary++}');
				var stmtMark = b.markStmts();
				b.pushStmt(b.emitVarId(id, valueId, span));
				var stmtStart = b.commitStmts(stmtMark);
				var local = b.emitLocal(id, actual, span),
					nilValue = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), actual, span),
					isNull = b.emitBinary(KEqual, local, nilValue, TBool, span),
					present = convertId(b, b.emitCastId(local, element, span), target, context, position, code),
					nilResult = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), expected, span),
					result = b.emitNullableWrapId(present, expected, span);
				b.emitBlockExpr(stmtStart, 1, b.emitConditional(isNull, nilResult, result, expected, span), expected,
					span);
			case UnwrapToAbstract:
				convertId(b, b.emitCastId(valueId, step.element, span), expected, context, position, code);
			case Same:
				var rebuilt = step.flag ? enumSpecializationConversionId(b, valueId, expected,
					span) : TypedExprId.NONE;
				rebuilt != TypedExprId.NONE ? rebuilt : ValueCopy.bindId(session, b, valueId, expected);
			case IntToFloat:
				b.emitIntToFloatId(valueId, span);
			case IntToInt64:
				b.emitIntToInt64Id(valueId, span);
			case NarrowIntegerWidening:
				var integer = b.emitCastId(valueId, TInt, span);
				switch expected {
					case TInt64: b.emitIntToInt64Id(integer, span);
					case TFloat: b.emitIntToFloatId(integer, span);
					case TInt: integer;
					default: b.emitCastId(valueId, expected, span);
				}
			case PlainCast:
				b.emitCastId(valueId, expected, span);
			case ToDynamic:
				var owned = ValueCopy.bindId(session, b, valueId, actual);
				var enumType = EnumDynamicBox.enumType(actual);
				if (enumType != null)
					EnumDynamicBox.boxId(session, b, owned, enumType, span, expected);
				else switch actual {
					case TArray(element):
						var arrayEnum = EnumDynamicBox.enumType(element);
						if (arrayEnum == null)
							b.emitToDynamicId(owned, span, expected);
						else {
							var view = b.emitCastId(owned, CompilerTypes.ARRAY_DYNAMIC, span);
							b.emitToDynamicId(EnumDynamicBox.viewId(session, b, view, arrayEnum, span), span, expected);
						}
					default:
						b.emitToDynamicId(owned, span, expected);
				}
			case ToInterface:
				var converted = switch actual {
					case TInstance(NominalKind.Enum, _, _):
						var adapter = EnumInterfaceAdapter.request(session, actual, expected, span);
						var argMark = b.markExprs();
						b.pushExpr(valueId);
						var argsStart = b.commitExprs(argMark);
						b.emitNewIds(adapter, true, argsStart, 1,
							CompilerTypes.bareInstance(NominalKind.Class, DeclarationId.of(adapter)), span);
					default:
						ValueCopy.bindId(session, b, valueId, actual);
				};
				b.emitToInterfaceId(converted, step.name, expected, span);
			case WrapNullable:
				wrapNullableId(b, valueId, expected);
			case ReferenceCast:
				adaptFunctionId(b, valueId, expected, span);
			case AbstractCast:
				abstractCastId(b, valueId, expected, context, position, code);
			case NullableDefault:
				nullableWithDefaultId(b, valueId, expected, context, position, code);
		};
	}

	/**
	 * `expected` where a value of `actual` meets it: an empty type variable on either side takes the other's type, and a value
	 * that iterates meets an iteration structure element by element (an Array<String> fills `Iterable<?>`).
	 */
	function unifyAt(actual:CompilerType, expected:CompilerType):CompilerType {
		if (!session.monomorphs.active())
			return expected;
		Monomorphs.unify(actual, expected);
		expected = Monomorphs.resolve(expected);
		var protocol = IterationProtocol.name(expected);
		if (protocol != null) {
			var actualElement = IterationProtocol.protocolElement(session.declarations, actual, protocol),
				expectedElement = IterationProtocol.protocolElement(session.declarations, expected, protocol);
			if (actualElement != null && expectedElement != null) {
				Monomorphs.unify(actualElement, expectedElement);
				expected = Monomorphs.resolve(expected);
			}
		}
		return expected;
	}

	/**
	 * What converting a value of `actual` to `expected` makes, for the tree (`convert`) and the flat body (`convertId`) alike, so
	 * the two cannot disagree on a rule: each makes the step's code and nothing else. A mismatch fails here, naming `context`
	 * (argument `position` of it, when set) with `code`. Both types are resolved; an object literal's open structure gains the
	 * optional fields it lacks, and the structures the conversion opens are recorded.
	 */
	function stepBetween(actual:CompilerType, expected:CompilerType, context:String, position:Int, code:DiagnosticCode,
			span:SourceSpan):ConversionStep {
		var met = session.monomorphs.gain(actual, expected);
		if (met)
			recordOpeningsWhenClosed(actual, expected);
		if (actual.match(TNever))
			return new ConversionStep(AsNever);
		// Where a type parameter is on either side, what the conversion is physically depends on what the parameter stands for:
		// it is recorded, and the elaboration pass makes it for each representation (`GenericElaboration`).
		recordStructureOpenings(actual, expected);
		if (mentionsTypeParameter(actual, expected) && !isNullIntoNullable(actual, expected)
			&& !session.relations.conversion(actual, expected).match(Incompatible))
			return new ConversionStep(ParameterConversion);
		if (actual.match(TDynamic) && anonymousTarget(expected) != null)
			return new ConversionStep(DynamicCast, flag: requiresNonNullDynamicCast(expected));
		if (IterationProtocol.name(expected) != null && !actual.match(TNull)
			&& !TypeRelations.equals(actual, expected)) {
			if (!session.relations.isAssignable(actual, expected))
				fail(code,
					'Type mismatch for ${subject(context, position)}: iteration requires compatible iterator(), hasNext():Bool and next() methods',
					span);
			return new ConversionStep(IterationAdapter);
		}
		switch actual {
			// An optional enum needs its adapter, and an optional struct its box, only when present.
			case TNullable(element):
				var interfaceType = switch expected {
					case TInstance(NominalKind.Interface, _, _): expected;
					case TNullable(inner = TInstance(NominalKind.Interface, _, _)): inner;
					default: null;
				};
				if (interfaceType != null && isReifiedAs(element, interfaceType))
					return new ConversionStep(NullableToInterface, element, interfaceType);
			default:
		}
		switch actual {
			// A Null<UInt32> boxes as null or a UInt32 box, as a UInt32 does (IR generation makes the box): its Nullable(Int) holds
			// the bits, which a box of Int would read signed.
			case TNullable(TNativeScalar("u32")) if (TypeRelations.equals(expected, TDynamic)):
				return new ConversionStep(NullableUInt32ToDynamic);
			default:
		}
		switch expected {
			// A Dynamic converts to a nullable by one cast, below. Converting it to the element first would turn a null into a zero.
			case TNullable(element) if (!actual.match(TNull) && !actual.match(TDynamic) && !isNullable(actual)):
				return new ConversionStep(ConvertAndWrap, element);
			default:
		}
		switch [actual, expected] {
			// Null is kept while a present nullable element converts through the abstract's @:from.
			case [TNullable(element), TNullable(target)]
				if (target.match(TAbstract(_, _, _))
				&& session.relations.conversion(element, target).match(AbstractCast)):
				return new ConversionStep(NullableAbstract, element, target);
			// A nullable converts through the abstract's @:from function for its element, so it is unwrapped first, as Haxe does.
			case [TNullable(element), TAbstract(_, _, _)]
				if (session.relations.conversion(element, expected).match(AbstractCast)):
				return new ConversionStep(UnwrapToAbstract, element);
			default:
		}
		return switch session.relations.conversion(actual, expected) {
			// An object literal's structure that met another may still gain fields, after which this use views it as the other: the cast
			// is nothing if it closes to the other's fields (STRUCTURE_VALUES.md, slice 4).
			case Identity if (met): new ConversionStep(PlainCast);
			// Two instantiations of a generic enum are one type to the relation, two storages to the runtime.
			case Identity: new ConversionStep(Same, flag: isEnumInstantiationPair(actual, expected));
			case IntToFloat: new ConversionStep(IntToFloat);
			case IntToInt64: new ConversionStep(IntToInt64);
			case Float32ToFloat: new ConversionStep(PlainCast);
			// A narrow integer is an Int already, sign- or zero-extended; it widens from there.
			case IntegerWidening if (TypeRelations.narrowIntegerRange(actual) != null)
				: new ConversionStep(NarrowIntegerWidening);
			// A UInt32 or UInt64 widens as unsigned: zero-extended, or converted to a Float as unsigned.
			case IntegerWidening | UnwrapNullable: new ConversionStep(PlainCast);
			case FromDynamic: new ConversionStep(DynamicCast, flag: requiresNonNullDynamicCast(expected));
			case ToDynamic: new ConversionStep(ToDynamic);
			case ToInterface(name): new ConversionStep(ToInterface, name: name);
			case WrapNullable: new ConversionStep(WrapNullable);
			case ReferenceCast: new ConversionStep(ReferenceCast);
			case AbstractCast: new ConversionStep(AbstractCast);
			case UnwrapNullableDefault: new ConversionStep(NullableDefault);
			// A view of the same object (STRUCTURE_VALUES.md): IR generation retypes it (`ToVirtual`), or casts an array of them.
			case StructureView: new ConversionStep(PlainCast);
			case Incompatible:
				var closed = closedLiteralMismatch(actual, expected),
					mismatch =
						'Type mismatch for ${subject(context, position)}: expected ${SemanticSignature.display(expected)}, got ${SemanticSignature.display(actual)}',
					reason = genericInstanceMismatch(actual, expected) ?? structureMismatch(actual, expected);
				throw new CompileError(new Diagnostic(code,
					closed ?? (reason == null ? mismatch : '$mismatch; $reason'),
					span));
		};
	}

	/** Whether an `element`, which is no reference to an object, is made one to be an `interfaceType`: an enum's adapter, a struct's box. */
	function isReifiedAs(element:CompilerType, interfaceType:CompilerType):Bool
		return switch element {
			case TInstance(NominalKind.Enum, _, _): session.relations.satisfiesConstraint(element, interfaceType);
			default: session.relations.isValueClass(element)
				&& session.relations.conversion(element, interfaceType).match(ToInterface(_));
		};

	/** Whether `actual` and `expected` are instantiations of generic enums, which `enumSpecializationConversion` may rebuild. */
	static function isEnumInstantiationPair(actual:CompilerType, expected:CompilerType):Bool
		return switch [Monomorphs.follow(actual), Monomorphs.follow(expected)] {
			case [TInstance(NominalKind.Enum, _, actualArguments), TInstance(NominalKind.Enum, _, expectedArguments)]:
				actualArguments.length > 0 && expectedArguments.length > 0;
			default: false;
		};

	/** Whether a Dynamic cast to `expected` here rejects null (`NullSafety.checksDynamicCast`). */
	function requiresNonNullDynamicCast(expected:CompilerType):Bool
		return session.nullSafety.checksDynamicCast(expected);

	public function adaptFunctionId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType,
			span:SourceSpan, checkNonNull:Bool = true):TypedExprId {
		var actual = b.exprTypeAt(valueId);
		var converted = if (actual.match(TDynamic) && anonymousTarget(expected) != null)
			b.emitCastId(valueId, expected, span, checkNonNull && requiresNonNullDynamicCast(expected));
		else
			functionAdapterId(b, valueId, expected, span, checkNonNull);
		return switch [actual, expected] {
			case [TArray(element), TArray(TDynamic)]:
				var enumType = EnumDynamicBox.enumType(element);
				enumType == null ? converted : EnumDynamicBox.viewId(session, b, converted, enumType, span);
			default: converted;
		};
	}

	function functionAdapterId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType, span:SourceSpan,
			checkNonNull:Bool = true):TypedExprId {
		var actual = b.exprTypeAt(valueId);
		var sourceSignature = expectedFunctionType(actual),
			targetSignature = expectedFunctionType(expected);
		if (sourceSignature == null || targetSignature == null) {
			var rebuilt = enumSpecializationConversionId(b, valueId, expected, span);
			return rebuilt != TypedExprId.NONE ? rebuilt : b.emitCastId(valueId, expected, span,
				checkNonNull && actual.match(TDynamic) && requiresNonNullDynamicCast(expected));
		}
		var sourceArguments = sourceSignature.arguments,
			sourceResult = sourceSignature.result,
			targetArguments = targetSignature.arguments,
			targetResult = targetSignature.result;
		if (sourceArguments.length != targetArguments.length
			|| sameFunctionSignatureAbi(sourceArguments, sourceResult, targetArguments, targetResult))
			return TypeRelations.equals(actual, expected) ? valueId : b.emitCastId(valueId, expected, span);
		if (isNullable(actual)) {
			var localName = new TypedLocal(session.temporaryName('$' + 'nullable-function-adapter:'));
			var stmtMark = b.markStmts();
			b.pushStmt(b.emitVarId(localName, valueId, span));
			var stmtStart = b.commitStmts(stmtMark);
			var local = b.emitLocal(localName, actual, span),
				sourceType = TFunction(sourceArguments, sourceResult, []),
				nonNull = b.emitCastId(local, sourceType, span),
				adapted = functionAdapterId(b, nonNull, expected, span, false),
				nullValue = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), actual, span),
				condition = b.emitBinary(KEqual, local, nullValue, TBool, span),
				nullResult = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), expected, span),
				result = b.emitConditional(condition, nullResult, adapted, expected, span);
			return b.emitBlockExpr(stmtStart, 1, result, expected, span);
		}
		if (!targetResult.match(TVoid) && sourceResult.match(TVoid))
			return b.emitCastId(valueId, expected, span);
		var contextName = session.currentContext.name,
			captureName = '__adapted_callable',
			captureLocal = new TypedLocal(captureName),
			sourceType = TFunction(sourceArguments, sourceResult, []),
			targetType = TFunction(targetArguments, targetResult, []),
			cacheKey = functionAdapterCacheKey(contextName, sourceType, targetType);
		if (cacheKey != null) {
			var cachedId = session.counters.cachedFunctionAdapter(cacheKey);
			if (cachedId != null) {
				var cachedAdapterName = '$' + 'function-adapter:$contextName:$cachedId',
					cachedEnvironmentName = compiler.semantic.LambdaName.ADAPTER_ENVIRONMENT_PREFIX
						+ '$contextName:$cachedId';
				return b.emitLambdaCaptureExprId(cachedAdapterName, cachedEnvironmentName, captureName, captureLocal,
					sourceType, sourceType, valueId, expected, span);
			}
		}
		var adapterId = session.counters.nextFunctionAdapter(contextName);
		if (cacheKey != null)
			session.counters.cacheFunctionAdapter(cacheKey, adapterId);
		var adapterName = '$' + 'function-adapter:$contextName:$adapterId',
			environmentName = compiler.semantic.LambdaName.ADAPTER_ENVIRONMENT_PREFIX + '$contextName:$adapterId',
			arguments:Array<TypedArgument> = [for (index in 0...targetArguments.length)
				{
					local: new TypedLocal('$' + 'adapter_arg_$index'),
					type: targetArguments[index]
				}],
			envCaptures:Array<TypedCapture> = [
				{
					field: captureName,
					local: captureLocal,
					type: sourceType,
					storageType: sourceType,
					source: CaptureLocal(captureLocal)
				}
			];
		var ab = new TypedBodyBuilder();
		ab.begin();
		var callableId = ab.emitCaptured(captureName, sourceType, span);
		ab.attachExprExtra(callableId, TypedExprId.NONE, sourceType);
		var argMark = ab.markExprs();
		for (index in 0...arguments.length)
			ab.pushExpr(adaptFunctionValueId(ab, ab.emitLocal(arguments[index].local, arguments[index].type, span),
				sourceArguments[index], span));
		var argStart = ab.commitExprs(argMark);
		var callId = ab.emitClosureCallIds(callableId, argStart, arguments.length, sourceResult, span);
		var rootMark = ab.markStmts();
		var rootCount = 0;
		if (targetResult.match(TVoid)) {
			ab.pushStmt(ab.emitExpressionStmtId(callId, span));
			ab.pushStmt(ab.emitReturnVoid(span));
			rootCount = 2;
		} else {
			ab.pushStmt(ab.emitReturnId(adaptFunctionValueId(ab, callId, targetResult, span), span));
			rootCount = 1;
		}
		var rootStart = ab.commitStmts(rootMark);
		var compactBody = ab.finishDirect(rootStart, rootCount);
		session.closureConversion.addEnvironment(environmentName, envCaptures);
		session.closureConversion.addFunction({
			name: adapterName, role: OtherFunction,
			origin: contextName,
			originKind: compiler.types.TypedAst.FunctionOriginKind.Helper,
			owner: environmentName,
			isStatic: false,
			isConstructor: false,
			arguments: arguments,
			result: targetResult,
			body: compactBody,
			cells: [],
			cellCaptures: [],
			span: span
		});
		return b.emitLambdaCaptureExprId(adapterName, environmentName, captureName, captureLocal, sourceType,
			sourceType, valueId, expected, span);
	}

	/** Whether two function signatures share the exact same runtime ABI across HL, wasm32, and wasm-gc. */
	function sameFunctionSignatureAbi(sourceArguments:Array<CompilerType>, sourceResult:CompilerType,
			targetArguments:Array<CompilerType>, targetResult:CompilerType):Bool {
		if (sourceArguments.length != targetArguments.length || !sameRuntimeAbi(sourceResult, targetResult))
			return false;
		for (index in 0...sourceArguments.length)
			if (!sameRuntimeAbi(targetArguments[index], sourceArguments[index]))
				return false;
		return true;
	}

	/** Whether `left` and `right` lower to the exact same runtime ABI so no conversion is required. */
	function sameRuntimeAbi(left:CompilerType, right:CompilerType):Bool {
		left = Monomorphs.follow(left);
		right = Monomorphs.follow(right);
		if (TypeRelations.equals(left, right))
			return true;
		return switch [left, right] {
			case [TFunction(leftArguments, leftResult, _), TFunction(rightArguments, rightResult, _)]:
				sameFunctionSignatureAbi(leftArguments, leftResult, rightArguments, rightResult);
			case [TNullable(leftElement), TNullable(rightElement)]:
				sameRuntimeAbi(leftElement, rightElement);
			case [TNullable(leftElement), _] if (isUnboxedReferenceAbi(leftElement)):
				sameRuntimeAbi(leftElement, right);
			case [_, TNullable(rightElement)] if (isUnboxedReferenceAbi(rightElement)):
				sameRuntimeAbi(left, rightElement);
			case [TInstance(NominalKind.Class, leftName, _), TInstance(NominalKind.Class, rightName, _)]
				if (leftName == rightName && isNonGenericClass(leftName)):
				true;
			case [TInstance(NominalKind.Interface, leftName, _), TInstance(NominalKind.Interface, rightName, _)]
				if (leftName == rightName):
				true;
			case [TInstance(NominalKind.Enum, leftName, _), TInstance(NominalKind.Enum, rightName, _)]
				if (leftName == rightName && EnumRuntimeType.name(left) == EnumRuntimeType.name(right)):
				true;
			case [TKeyPath(leftRoot, leftValue, _), TKeyPath(rightRoot, rightValue, _)]:
				TypeRelations.equals(leftRoot, rightRoot) && TypeRelations.equals(leftValue, rightValue);
			default:
				false;
		};
	}

	function isNonGenericClass(name:DeclarationId):Bool {
		var declaration = session.classDecls.headerById(name.symbol);
		return declaration != null && !compiler.semantic.GenericSpecializationPolicy.isGeneric(declaration);
	}

	function isUnboxedReferenceAbi(type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TString | TBytes | THlBytes | TFunction(_, _, _) | TArray(_) | TIterator(_) | TMap(_, _)
				| TKeyPath(_, _, _) | TInstance(NominalKind.Interface, _, _):
				true;
			case TInstance(NominalKind.Class, _, _):
				!session.relations.isValueClass(type);
			default:
				false;
		};

	static function functionAdapterCacheKey(contextName:String, sourceType:CompilerType,
			targetType:CompilerType):Null<String> {
		if (!isCacheableAdapterType(sourceType) || !isCacheableAdapterType(targetType))
			return null;
		return contextName + "\n" + SemanticSignature.type(sourceType) + "\n" + SemanticSignature.type(targetType);
	}

	static function isCacheableAdapterType(type:CompilerType,
			?visiting:Array<Array<compiler.types.Type.AnonymousField>>):Bool {
		type = Monomorphs.follow(type);
		return switch type {
			case TMonomorph(_) | TTypeParameter(_, _):
				false;
			case TNullable(element) | TArray(element) | TIterator(element):
				isCacheableAdapterType(element, visiting);
			case TMap(key, value):
				isCacheableAdapterType(key, visiting) && isCacheableAdapterType(value, visiting);
			case TKeyPath(root, value, _):
				isCacheableAdapterType(root, visiting) && isCacheableAdapterType(value, visiting);
			case TFunction(arguments, result, _):
				if (!isCacheableAdapterType(result, visiting))
					return false;
				for (argument in arguments)
					if (!isCacheableAdapterType(argument, visiting))
						return false;
				true;
			case TInstance(_, _, arguments) | TAbstract(_, arguments, _):
				for (argument in arguments)
					if (!isCacheableAdapterType(argument, visiting))
						return false;
				true;
			case TAnonymous(name, fields):
				if (Monomorphs.isOpenStructureName(name))
					return false;
				var seen = visiting == null ? [] : visiting;
				for (existing in seen)
					if (existing == fields)
						return true;
				seen.push(fields);
				for (field in fields)
					if (!isCacheableAdapterType(field.type, seen))
						return false;
				true;
			default:
				true;
		};
	}

	function adaptFunctionValueId(b:TypedBodyBuilder, valueId:TypedExprId, target:CompilerType,
			span:SourceSpan):TypedExprId {
		var actual = b.exprTypeAt(valueId);
		if (TypeRelations.equals(actual, target))
			return valueId;
		if (functionSignaturesDiffer(actual, target))
			return functionAdapterId(b, valueId, target, span, false);
		if (session.relations.conversion(actual, target).match(UnwrapNullableDefault))
			return readWithDefaultId(b, valueId, target, "function value", 0, DiagnosticCode.ASSIGNMENT_OR_BINDING);
		if (actual.match(TInt) && target.match(TFloat))
			return b.emitIntToFloatId(valueId, span);
		if (actual.match(TInt) && target.match(TInt64))
			return b.emitIntToInt64Id(valueId, span);
		if (actual.match(TFloat) && target.match(TInt))
			return b.emitFloatToIntId(valueId, span);
		var rebuilt = enumSpecializationConversionId(b, valueId, target, span);
		if (rebuilt != TypedExprId.NONE)
			return rebuilt;
		return b.emitCastId(valueId, target, span);
	}

	public function enumSpecializationConversionId(b:TypedBodyBuilder, valueId:TypedExprId, target:CompilerType,
			span:SourceSpan):TypedExprId {
		var sourceType = Monomorphs.follow(b.exprTypeAt(valueId)), targetType = Monomorphs.follow(target);
		var enumId = switch [sourceType, targetType] {
			case [TInstance(NominalKind.Enum, from, fromArguments), TInstance(NominalKind.Enum, to, toArguments)]
				if (from == to && fromArguments.length > 0 && toArguments.length > 0):
				from;
			default: null;
		};
		if (enumId == null || EnumRuntimeType.name(sourceType) == EnumRuntimeType.name(targetType))
			return TypedExprId.NONE;
		var declaration = session.enumDecls.getById(enumId.symbol);
		if (declaration == null)
			return TypedExprId.NONE;
		var name = enumId.name;
		if (session.enumRepresentations.isRecursive(name))
			throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'Converting the recursive generic enum "$name" between instantiations is not supported yet ('
				+ SemanticSignature.display(sourceType) + ' to ' + SemanticSignature.display(targetType) + ')', span));
		var representation = session.representation,
			localName = new TypedLocal(session.temporaryName('$' + 'enum-conversion:'));
		var rebuilt:TypedExprId = TypedExprId.NONE;
		for (offset in 0...declaration.cases.length) {
			var caseIndex = declaration.cases.length - 1 - offset,
				parameters = declaration.cases[caseIndex].params;
			var argIds:Array<TypedExprId> = [];
			for (fieldIndex in 0...parameters.length) {
				var parameter = parameters[fieldIndex],
					localId = b.emitLocal(localName, sourceType, span),
					fieldId = b.emitEnumFieldId(localId, caseIndex, fieldIndex,
						representation.enumStorageType(declaration.typeParameters, parameter, sourceType), span),
					read = representation.boundaryCastId(b, fieldId,
						representation.enumParameterType(declaration.typeParameters, parameter, sourceType)),
					converted = adaptFunctionValueId(b, read,
						representation.enumParameterType(declaration.typeParameters, parameter, targetType), span);
				argIds.push(representation.boundaryCastId(b, converted,
					representation.enumStorageType(declaration.typeParameters, parameter, targetType)));
			}
			var argsStart = 0;
			if (argIds.length > 0) {
				var argMark = b.markExprs();
				for (argId in argIds)
					b.pushExpr(argId);
				argsStart = b.commitExprs(argMark);
			}
			var constructed = b.emitEnumConstructIds(name, caseIndex, argsStart, argIds.length, targetType, span);
			rebuilt = rebuilt == TypedExprId.NONE ? constructed
				: b.emitConditional(b.emitBinary(KEqual,
				b.emitEnumIndexId(b.emitLocal(localName, sourceType, span), span),
				b.emitIntLiteral(caseIndex, TInt, span), TBool, span), constructed, rebuilt, targetType, span);
		}
		if (rebuilt == TypedExprId.NONE)
			return TypedExprId.NONE;
		var stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(localName, valueId, span));
		var stmtStart = b.commitStmts(stmtMark);
		return b.emitBlockExpr(stmtStart, 1, rebuilt, targetType, span);
	}

	function iterationAdapterId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType):TypedExprId {
		var fields = switch expected {
			case TAnonymous(_, fields): fields;
			default: throw new InternalError("Expected iteration contract");
		};
		var actual = b.exprTypeAt(valueId),
			span = b.exprSpanAt(valueId),
			context = session.currentContext.name;
		var id = session.counters.nextFunctionAdapter(context);
		var localName = new TypedLocal("$iteration-source:" + context + ":" + id);
		var boundId = ValueCopy.bindId(session, b, valueId, actual);
		var stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(localName, boundId, span));
		var stmtStart = b.commitStmts(stmtMark);
		var fieldNames:Array<String> = [];
		var fieldValIds:Array<TypedExprId> = [];
		for (field in fields) {
			var functionName = "$iteration-adapter:" + context + ":" + id + ":" + field.name;
			var environment = functionName + ":env";
			var captures:Array<TypedCapture> = [
				{
					field: "source",
					local: localName,
					type: actual,
					storageType: actual,
					source: CaptureLocal(localName)
				}
			];
			var result = switch field.type {
				case TFunction([], result, _): result;
				default: throw new InternalError("Expected protocol method");
			};
			var fb = new TypedBodyBuilder();
			fb.begin();
			var capturedId = fb.emitCaptured("source", actual, span);
			fb.attachExprExtra(capturedId, TypedExprId.NONE, actual);
			var convertedId = withBuilder(fb, () -> {
				var callId = switch actual {
					case TArray(_), TMap(_, _) if (field.name == "keyValueIterator"):
						collectionMethodCallId(fb, capturedId, field.name);
					default: IterationProtocol.callId(session, fb, capturedId, field.name);
				};
				return coerceId(fb, callId, result, "iteration method result");
			});
			var rootMark = fb.markStmts();
			fb.pushStmt(fb.emitReturnId(convertedId, span));
			var rootCount = fb.stmtStack.length - rootMark,
				compactBody = fb.finishDirect(fb.commitStmts(rootMark), rootCount);
			session.closureConversion.addEnvironment(environment, captures);
			session.closureConversion.addFunction({
				name: functionName, role: IterationFunction,
				origin: context,
				originKind: compiler.types.TypedAst.FunctionOriginKind.Helper,
				owner: environment,
				isStatic: false,
				isConstructor: false,
				arguments: [],
				result: result,
				body: compactBody,
				cells: [],
				cellCaptures: [],
				span: span
			});
			var localId = b.emitLocal(localName, actual, span);
			fieldNames.push(field.name);
			fieldValIds.push(b.emitLambdaCaptureExprId(functionName, environment, "source", localName, actual, actual,
				localId, field.type, span));
		}
		var valMark = b.markExprs();
		for (valId in fieldValIds)
			b.pushExpr(valId);
		var fieldValsStart = b.commitExprs(valMark);
		new AnonymousTypeRegistry(session).register(expected);
		var name = switch expected {
			case TAnonymous(name, _): name;
			default: "";
		};
		var objId = b.emitObjectLiteralIds(name, fieldNames, fieldValsStart, false, expected, span);
		return b.emitBlockExpr(stmtStart, 1, objId, expected, span);
	}

	function abstractCastId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType, context:String,
			position:Int, code:DiagnosticCode):TypedExprId {
		var actual = b.exprTypeAt(valueId),
			span = b.exprSpanAt(valueId);
		if (session.relations.isQuantityAbstractConversion(actual, expected))
			return session.representation.boundaryCastId(b, valueId, expected);
		var route = session.declarations.conversions.route(actual, expected);
		return switch route {
			case FromFunction(name, argument):
				var argId = convertId(b, valueId, argument, context, position, code);
				var argMark = b.markExprs();
				b.pushExpr(argId);
				var argsStart = b.commitExprs(argMark);
				b.emitCallIds(name, argsStart, 1, expected, span);
			case FromType(declared):
				var converted = TypeRelations.equals(actual, declared) ? valueId : convertId(b, valueId, declared,
					context, position, code);
				session.representation.boundaryCastId(b, converted, expected);
			case ToFunction(method, _):
				var call = abstractMethodCallId(valueId, method, span);
				convertId(b, call, expected, context, position, code);
			case ToType(declared):
				var converted = session.representation.boundaryCastId(b, valueId, declared);
				TypeRelations.equals(declared, expected) ? converted : convertId(b, converted, expected, context,
					position, code);
			case null:
				throw new InternalError("An abstract cast has no conversion route");
		};
	}

	/** Types `valueId`, which never makes a value, as `expected`, with every branch it ends in: none may stay `Never` for lowering. */
	static function neverAsId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType):TypedExprId {
		switch b.exprKindAt(valueId) {
			case KBlockExpression if (b.exprTypeAt(b.exprAuxAt(valueId)).match(TNever)):
				neverAsId(b, b.exprAuxAt(valueId), expected);
			case KConditional:
				neverAsId(b, b.exprArg1At(valueId), expected);
				neverAsId(b, b.exprAuxAt(valueId), expected);
			case KSwitchExpression:
				b.forEachSwitchResult(valueId, resultId -> neverAsId(b, resultId, expected));
			default:
		}
		b.setExprTypeAt(valueId, expected);
		return valueId;
	}

	static function wrapNullableId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType):TypedExprId {
		return switch b.exprKindAt(valueId) {
			case KBlockExpression if (b.exprTypeAt(b.exprAuxAt(valueId)).match(TNull)):
				var wrappedResult = wrapNullableId(b, b.exprAuxAt(valueId), expected);
				b.emitBlockExpr(b.exprArg0At(valueId), b.exprArg1At(valueId), wrappedResult, expected,
					b.exprSpanAt(valueId));
			case KConditional if (b.exprTypeAt(valueId).match(TNull)):
				var wrappedYes = wrapNullableId(b, b.exprArg1At(valueId), expected);
				var wrappedNo = wrapNullableId(b, b.exprAuxAt(valueId), expected);
				b.emitConditional(b.exprArg0At(valueId), wrappedYes, wrappedNo, expected, b.exprSpanAt(valueId));
			default:
				b.emitNullableWrapId(valueId, expected, b.exprSpanAt(valueId));
		};
	}

	/** What a mismatch names: `context`, or, with `position` set, that argument of a call to `context`. */
	static function subject(context:String, position:Int):String
		return position == 0 ? context : 'argument $position to "$context"';

	/**
	 * Why a structure that comes from an object literal of another unit does not convert to `expected`, when gaining optional fields
	 * would have made it convert: the literal's structure closed with the unit of the unannotated declaration that returned or held
	 * it, so it no longer gains fields, where Haxe keeps it open (docs/design/STRUCTURE_VALUES.md, decision 3). Null otherwise.
	 */
	function closedLiteralMismatch(actual:CompilerType, expected:CompilerType):Null<String> {
		var actualFields = ExpressionTyper.anonymousFields(nonNullable(actual)),
			expectedFields = ExpressionTyper.anonymousFields(nonNullable(expected));
		if (actualFields == null || expectedFields == null)
			return null;
		var origin = session.monomorphs.literalOrigin(actualFields);
		if (origin == null)
			return null;
		var missing:Array<String> = [];
		for (field in expectedFields) {
			var own = ExpressionTyper.anonymousField(actualFields, field.name);
			if (own == null) {
				if (!field.optional)
					return null;
				missing.push(field.name);
			} else if (own.optional != field.optional || !TypeRelations.equals(own.type, field.type))
				return null;
		}
		if (missing.length == 0 || actualFields.length + missing.length != expectedFields.length)
			return null;
		var spelled =
			'{${[for (field in actualFields) (field.optional ? "?" : "") + field.name + " : " + SemanticSignature.display(field.type)].join(", ")}}',
			annotate = origin.isField
				? 'the type of field "${origin.declaration}"' : 'the result of "${origin.declaration}"';
		return '$spelled has no field ${missing[0]}; the structure comes from a literal in "${origin.declaration}", which closed its type; annotate $annotate';
	}

	/** Why `actual` (or an array of it) does not stand for the structure `expected` (`StructureRelations.explain`), or null. */
	function structureMismatch(actual:CompilerType, expected:CompilerType):Null<String>
		return switch [nonNullable(actual), nonNullable(expected)] {
			case [TArray(actualElement), TArray(expectedElement)]:
				session.relations.structureMismatch(nonNullable(actualElement), nonNullable(expectedElement));
			case [source, target]: session.relations.structureMismatch(source, target);
		};

	/**
	 * Why `actual` does not convert to `expected` when it would for a class without `@:generic`: `expected` is an instance of a
	 * `@:generic` class with a `Dynamic` argument that `actual`'s instance of the class does not have. Each instance of the class is a
	 * class of its own, so `Dynamic` does not stand for another argument there (`NominalInheritance.isGenericClass`). Null otherwise.
	 */
	function genericInstanceMismatch(actual:CompilerType, expected:CompilerType):Null<String> {
		var inheritance = session.declarations.inheritance;
		expected = nonNullable(expected);
		if (!inheritance.isGenericClass(expected))
			return null;
		var name = NominalInheritance.name(expected);
		if (name == null)
			return null;
		var instance = inheritance.project(nonNullable(actual), name);
		if (instance == null || !TypeRelations.equalsWithDynamicArguments(instance, expected))
			return null;
		return '$name is @:generic, so each of its instances is a class of its own and a Dynamic type argument does not stand for '
			+ 'another one; use an interface the class implements, or Dynamic';
	}

	/**
	 * Whether `id` is a null literal, through the casts a `cast null` makes of it (`ExpressionTyper.typeCast`): a cast of
	 * null opens no structure (ADR 0040), since null is no shape's foreign object.
	 */
	public static function isNullValueId(b:TypedBodyBuilder, id:TypedExprId):Bool
		return switch b.exprKindAt(id) {
			case KNullLiteral: true;
			case KCast | KToDynamic | KNullableWrap | KParameterConversion: isNullValueId(b, b.exprArg0At(id));
			default: false;
		};

	/** A null literal made a nullable's null, which is the same for every representation. */
	static function isNullIntoNullable(actual:CompilerType, expected:CompilerType):Bool
		return actual.match(TNull) && expected.match(TNullable(_));

	static function mentionsTypeParameter(actual:CompilerType, expected:CompilerType):Bool
		return TypeRepresentation.mentionsTypeParameter(actual) || TypeRepresentation.mentionsTypeParameter(expected);

	public static function nonNullable(type:CompilerType):CompilerType
		return switch type {
			case TNullable(element): nonNullable(element);
			default: type;
		};

	public static inline final TYPE_PARAM_PREFIX = "$tparam:";
	public static inline final TYPE_INST_PREFIX = "$tinst:";
	public static inline final TYPE_FLOW_PREFIX = "$tflow:";

	/**
	 * Records structure shapes passed as type arguments to a non-extern generic function or class (`$tinst:owner:param:shape`),
	 * so if the generic body opens that type parameter from `Dynamic`, the instantiated shape is opened too (ADR 0040). A type
	 * argument that is a type parameter of the caller records the flow instead (`$tflow:owner:param` from the caller's), and a
	 * class also instantiates the type parameters of what it extends and implements.
	 */
	public static function recordTypeParameterInstantiations(session:TypingSession, owner:String,
			parameters:Array<String>, substitutions:Map<String, CompilerType>):Void {
		for (parameter in parameters) {
			var concrete = substitutions.get(parameter);
			if (concrete == null)
				continue;
			recordInstantiatedStructures(session, owner, parameter, concrete, null);
		}
		if (session.hasClass(owner))
			recordSupertypeInstantiations(session, owner, substitutions);
	}

	static function recordSupertypeInstantiations(session:TypingSession, owner:String,
			substitutions:Map<String, CompilerType>):Void {
		var classDecl = session.classDecls.header(owner);
		if (classDecl != null) {
			var base = classDecl.base;
			if (base != null)
				recordSupertypeInstantiation(session,
					session.declarations.resolve(base, classDecl.span, substitutions));
			for (implemented in classDecl.interfaces)
				recordSupertypeInstantiation(session,
					session.declarations.resolve(implemented, classDecl.span, substitutions));
			return;
		}
		var interfaceDecl = session.interfaceDecls.get(owner);
		if (interfaceDecl != null)
			for (base in interfaceDecl.bases)
				recordSupertypeInstantiation(session,
					session.declarations.resolve(base, interfaceDecl.span, substitutions));
	}

	static function recordSupertypeInstantiation(session:TypingSession, type:CompilerType):Void {
		switch type {
			case TInstance(_, declaration, arguments):
				var name = declaration.name, classDecl = session.classDecls.header(name), parameters:Array<String> = [];
				if (classDecl != null)
					parameters = classDecl.typeParameters;
				else {
					var interfaceDecl = session.interfaceDecls.get(name);
					if (interfaceDecl != null)
						parameters = interfaceDecl.typeParameters;
				}
				var substitutions:Map<String, CompilerType> = [];
				for (index in 0...arguments.length)
					if (index < parameters.length) {
						substitutions.set(parameters[index], arguments[index]);
						recordInstantiatedStructures(session, name, parameters[index], arguments[index], null);
					}
				recordSupertypeInstantiations(session, name, substitutions);
			default:
		}
	}

	static inline function isTrustedRuntimeUnit(unit:String):Bool
		return unit == ""
			|| unit.startsWith("runtime.")
			|| unit.startsWith("$generic:runtime.")
			|| unit.startsWith("$generic:$owner:runtime.");

	static function recordInstantiatedStructures(session:TypingSession, owner:String, parameter:String,
			type:CompilerType, visited:Null<Map<String, Bool>>):Null<Map<String, Bool>> {
		while (true) {
			switch type {
				case TNullable(inner): type = inner;
					continue;
				case TAbstract(_, _, rep): type = rep;
					continue;
				case TMonomorph(cell) if (cell.bound != null): type = cell.bound;
					continue;
				default: break;
			}
		}
		switch type {
			case TAnonymous(name, fields):
				var unit = session.currentContext.name;
				if (isTrustedRuntimeUnit(unit) || compiler.types.Monomorphs.isOpenStructureName(name))
					return visited;
				if (visited == null)
					visited = [];
				if (visited.exists(name))
					return visited;
				visited.set(name, true);
				session.output.records.recordOpenedStructure(unit,
					TYPE_INST_PREFIX + owner + ":" + parameter + "\u0001" + name);
				for (field in fields)
					visited = recordInstantiatedStructures(session, owner, parameter, field.type, visited);
			case TTypeParameter(callerOwner, callerName):
				var unit = session.currentContext.name;
				if (!isTrustedRuntimeUnit(unit) && (callerOwner.name != owner || callerName != parameter))
					session.output.records.recordOpenedStructure(unit,
						TYPE_FLOW_PREFIX + owner + ":" + parameter + "\u0001" + callerOwner.name + ":" + callerName);
			case TArray(inner) | TIterator(inner):
				visited = recordInstantiatedStructures(session, owner, parameter, inner, visited);
			case TMap(key, value):
				visited = recordInstantiatedStructures(session, owner, parameter, key, visited);
				visited = recordInstantiatedStructures(session, owner, parameter, value, visited);
			case TKeyPath(root, value, _):
				visited = recordInstantiatedStructures(session, owner, parameter, root, visited);
				visited = recordInstantiatedStructures(session, owner, parameter, value, visited);
			case TInstance(_, _, arguments) if (arguments.length > 0):
				for (argument in arguments)
					visited = recordInstantiatedStructures(session, owner, parameter, argument, visited);
			case TFunction(arguments, result, _):
				for (argument in arguments)
					visited = recordInstantiatedStructures(session, owner, parameter, argument, visited);
				visited = recordInstantiatedStructures(session, owner, parameter, result, visited);
			default:
		}
		return visited;
	}

	/**
	 * Records any structure shape (or generic type parameter) opened by converting `source` to `target` (ADR 0040): conversions
	 * from `Dynamic` or another type open the target shape and any structure reachable inside its fields. The `runtime` package is
	 * trusted.
	 */
	public function recordStructureOpenings(source:CompilerType, target:CompilerType):Void
		walkOpenings(source, target, false);

	/** A mutable generic argument needs both directions. Carry that through matching containers
	 * once, splitting into directed conversions only where their shapes differ. */
	function walkOpenings(source:CompilerType, target:CompilerType, both:Bool):Void {
		while (true) {
			switch target {
				case TNullable(inner): target = inner;
					continue;
				case TAbstract(_, _, rep): target = rep;
					continue;
				case TMonomorph(cell) if (cell.bound != null): target = cell.bound;
					continue;
				default: break;
			}
		}
		// A function value held as `Dynamic` can be called with any value, which the call converts to its parameter types.
		if (target.match(TDynamic))
			openCallParameters(source);
		// Fast exit: targets that cannot hold a structure shape or type parameter at all (the vast majority of conversions).
		switch target {
			case TAnonymous(_, _), TTypeParameter(_, _), TArray(_), TIterator(_), TMap(_, _), TKeyPath(_, _, _),
				TFunction(_, _, _):
			case TInstance(_, _, args) if (args.length > 0):
			default:
				if (both)
					recordStructureOpenings(target, source);
				return;
		}
		while (true) {
			switch source {
				case TNullable(inner): source = inner;
					continue;
				case TAbstract(_, _, rep): source = rep;
					continue;
				case TMonomorph(cell) if (cell.bound != null): source = cell.bound;
					continue;
				default: break;
			}
		}
		switch [source, target] {
			case [TArray(a), TArray(b)], [TIterator(a), TIterator(b)]:
				walkOpenings(a, b, both);
			case [TMap(kA, vA), TMap(kB, vB)]:
				walkOpenings(kA, kB, both);
				walkOpenings(vA, vB, both);
			case [TKeyPath(rA, vA, _), TKeyPath(rB, vB, _)]:
				walkOpenings(rA, rB, both);
				walkOpenings(vA, vB, both);
			// The converted instance is the same object, so what is written through it as the target reaches the source's fields
			// too: a `Box<Dynamic>` view of a `Box<S>` (or of a `Derived<S>`) lets any value into `S`'s slots.
			case [TInstance(_, nameA, argsA), TInstance(_, nameB, argsB)]
				if (nameA.name == nameB.name && argsA.length == argsB.length):
				for (index in 0...argsA.length)
					walkOpenings(argsA[index], argsB[index], true);
			case [TFunction(argsA, resA, _), TFunction(argsB, resB, _)] if (argsA.length == argsB.length):
				for (index in 0...argsA.length)
					walkOpenings(argsB[index], argsA[index], both);
				walkOpenings(resA, resB, both);
			case [TAnonymous(nameA, _), TAnonymous(nameB, fields)]
				if (nameA != nameB && !compiler.types.Monomorphs.isOpenStructureName(nameA)):
				viewOpenings(source, target, fields, both);
			case [TInstance(NominalKind.Class | NominalKind.Interface, _, _), TAnonymous(_, fields)]:
				viewOpenings(source, target, fields, both);
			default:
				directedOpenings(source, target);
				if (both)
					recordStructureOpenings(target, source);
		}
	}

	function openCallParameters(type:CompilerType):Void
		switch type {
			case TNullable(inner): openCallParameters(inner);
			case TAbstract(_, _, representation): openCallParameters(representation);
			case TMonomorph(cell) if (cell.bound != null): openCallParameters(cell.bound);
			case TFunction(arguments, _, _):
				for (argument in arguments)
					markOpenedStructures(argument, null);
			default:
		}

	/**
	 * Records the structures converting `actual` to `expected` opens once the object literals' structures it reaches are closed:
	 * until then, whether the conversion is a view of another record is not known (ADR 0040).
	 */
	function recordOpeningsWhenClosed(actual:CompilerType, expected:CompilerType):Void {
		var monomorphs = session.monomorphs;
		monomorphs.whenKnown(monomorphs.mentionsOpen(actual) ? actual : expected, () -> {
			var closedActual = monomorphs.settled(actual), closedExpected = monomorphs.settled(expected);
			if (monomorphs.depth() > 0
				&& (monomorphs.mentionsOpen(closedActual) || monomorphs.mentionsOpen(closedExpected)))
				recordOpeningsWhenClosed(closedActual, closedExpected);
			else
				recordStructureOpenings(closedActual, closedExpected);
		});
	}

	/**
	 * A view of `source` as the structure `target` (STRUCTURE_VALUES.md, slice 4) opens the target; what is written through a
	 * writable field of the view reaches the source's field, so a field whose type differs opens the source's too.
	 */
	function viewOpenings(source:CompilerType, target:CompilerType,
			targetFields:Array<compiler.types.Type.AnonymousField>,
			both:Bool):Void {
		directedOpenings(source, target);
		for (field in targetFields)
			if (StructureProperties.canWrite(field)) {
				var own = session.relations.structureFieldOf(source, field.name);
				if (own != null && !TypeRelations.equals(own.type, field.type))
					recordStructureOpenings(field.type, own.type);
			}
		if (both)
			recordStructureOpenings(target, source);
	}

	/** Different representations, structural iteration protocols and casts have directional rules. */
	function directedOpenings(source:CompilerType, target:CompilerType):Void {
		if (source.match(TNull) || source.match(TNever))
			return;
		if (source.match(TDynamic)) {
			markOpenedStructures(target, null);
			return;
		}
		var protocol = IterationProtocol.name(target);
		if (protocol != null && session.relations.isAssignable(source, target)) {
			var srcElement = IterationProtocol.protocolElement(session.declarations, source, protocol),
				dstElement = IterationProtocol.protocolElement(session.declarations, target, protocol);
			if (srcElement != null && dstElement != null) {
				recordStructureOpenings(srcElement, dstElement);
				return;
			}
		}
		switch [source, target] {
			case [TInstance(_, _, argsA), TInstance(_, _, argsB)]:
				if (session.relations.isAssignable(source, target)) {
					if (containsDynamicTypeArg(argsA))
						markOpenedStructures(target, null);
					if (containsDynamicTypeArg(argsB))
						markOpenedStructures(source, null);
				} else
					markOpenedStructures(target, null);
			case [TAnonymous(nameA, _), TAnonymous(nameB, _)]
				if (nameA == nameB || compiler.types.Monomorphs.isOpenStructureName(nameA)):
			case [TTypeParameter(ownerA, nameA), TTypeParameter(ownerB, nameB)]
				if (ownerA.name == ownerB.name && nameA == nameB):
			default:
				markOpenedStructures(target, null);
		}
	}

	static function containsDynamicTypeArg(args:Array<CompilerType>):Bool {
		for (arg in args)
			if (isOrWrapsDynamic(arg))
				return true;
		return false;
	}

	static function isOrWrapsDynamic(type:CompilerType):Bool
		return switch type {
			case TDynamic: true;
			case TNullable(inner) | TArray(inner) | TIterator(inner): isOrWrapsDynamic(inner);
			case TAbstract(_, _, rep): isOrWrapsDynamic(rep);
			case TMonomorph(cell) if (cell.bound != null): isOrWrapsDynamic(cell.bound);
			case TMap(k, v): isOrWrapsDynamic(k) || isOrWrapsDynamic(v);
			case TKeyPath(r, v, _): isOrWrapsDynamic(r) || isOrWrapsDynamic(v);
			case TInstance(_, _, args): containsDynamicTypeArg(args);
			case TFunction(args, res, _): containsDynamicTypeArg(args) || isOrWrapsDynamic(res);
			default: false;
		};

	function markOpenedStructures(type:CompilerType, visited:Null<Map<String, Bool>>):Null<Map<String, Bool>> {
		switch type {
			case TAnonymous(name, fields):
				var unit = session.currentContext.name;
				if (isTrustedRuntimeUnit(unit) || compiler.types.Monomorphs.isOpenStructureName(name))
					return visited;
				if (visited == null)
					visited = [];
				if (visited.exists(name))
					return visited;
				visited.set(name, true);
				session.output.records.recordOpenedStructure(unit, name);
				for (field in fields)
					visited = markOpenedStructures(field.type, visited);
			case TTypeParameter(owner, paramName):
				var unit = session.currentContext.name;
				if (isTrustedRuntimeUnit(unit))
					return visited;
				session.output.records.recordOpenedStructure(unit, TYPE_PARAM_PREFIX + owner.name + ":" + paramName);
			case TNullable(inner) | TArray(inner) | TIterator(inner):
				visited = markOpenedStructures(inner, visited);
			case TMap(key, value):
				visited = markOpenedStructures(key, visited);
				visited = markOpenedStructures(value, visited);
			case TKeyPath(root, value, _):
				visited = markOpenedStructures(root, visited);
				visited = markOpenedStructures(value, visited);
			case TAbstract(_, _, representation):
				visited = markOpenedStructures(representation, visited);
			case TMonomorph(cell) if (cell.bound != null):
				visited = markOpenedStructures(cell.bound, visited);
			case TInstance(_, _, arguments):
				for (argument in arguments)
					visited = markOpenedStructures(argument, visited);
			case TFunction(arguments, result, _):
				for (argument in arguments)
					visited = markOpenedStructures(argument, visited);
				visited = markOpenedStructures(result, visited);
			default:
		}
		return visited;
	}

	static function anonymousTarget(type:CompilerType):Null<CompilerType>
		return switch type {
			case TAnonymous(_, _): type;
			case TNullable(element): anonymousTarget(element);
			default: null;
		};

	/** A callable's argument/result ABI needs an adapter even when both values are references. */
	public static function functionSignaturesDiffer(actual:CompilerType, expected:CompilerType):Bool {
		var source = expectedFunctionType(actual),
			target = expectedFunctionType(expected);
		return source != null
			&& target != null
			&& !TypeRelations.equals(TFunction(source.arguments, source.result, []),
			TFunction(target.arguments, target.result, []));
	}

	static function expectedFunctionType(type:Null<CompilerType>):Null<{
		arguments:Array<CompilerType>,
		result:CompilerType
	}> {
		if (type == null)
			return null;
		return switch type {
			case TFunction(arguments, result, _): {arguments: arguments, result: result};
			case TNullable(inner): expectedFunctionType(inner);
			default: null;
		};
	}

	static function isNullable(type:CompilerType):Bool
		return switch type {
			case TNullable(_): true;
			default: false;
		};

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}

/**
 * What a conversion makes of a value (`ConversionResolver.stepBetween`): chosen from the two types once, made by the tree and the
 * flat body alike. The relation's plans (`TypeRelations.conversion`) appear here as the code each makes. A value and not an enum with
 * payloads, as every conversion a body has asks for one and drops it.
 */
private struct ConversionStep {
	public final kind:ConversionKind;

	/** What the value holds where it is a nullable, or is wrapped as one. */
	public final element:CompilerType = TVoid;

	/** What `element` becomes where that is not the expected type itself. */
	public final target:CompilerType = TVoid;

	/** For `DynamicCast`, whether it rejects null (ADR 0041, boundary 3); for `Same`, whether both are instantiations of an enum. */
	public final flag:Bool = false;

	/** The interface `ToInterface` makes. */
	public final name:String = "";
}

private enum abstract ConversionKind(Int) {
	/** A Never value takes the expected type. */
	var AsNever;

	/** A type parameter on either side: recorded, and made by the elaboration pass for what the parameter stands for. */
	var ParameterConversion;

	/** A Dynamic cast to the expected type. */
	var DynamicCast;

	/** A value that iterates, as an iteration structure of closures over it. */
	var IterationAdapter;

	/** An optional enum or struct as the interface `target` its `element` satisfies: adapted or boxed when present, null otherwise. */
	var NullableToInterface;

	/** A Null<UInt32> boxed as null or a UInt32 box. */
	var NullableUInt32ToDynamic;

	/** A value that is not nullable as a nullable: converted to its `element`, then wrapped. */
	var ConvertAndWrap;

	/** A nullable as a nullable abstract `target` its `element` converts to by @:from: converted when present. */
	var NullableAbstract;

	/** A nullable as an abstract its `element` converts to: unwrapped first. */
	var UnwrapToAbstract;

	/** The value as it is, copied where it is a value type; two instantiations of an enum may need it rebuilt case by case. */
	var Same;

	var IntToFloat;
	var IntToInt64;

	/** A narrow integer widened from the Int it is. */
	var NarrowIntegerWidening;

	/** A cast with no other work: a Float32 or unsigned integer widened, or a nullable unwrapped. */
	var PlainCast;

	var ToDynamic;
	var ToInterface;
	var WrapNullable;

	/** A reference cast, through an adapter where the two function types differ. */
	var ReferenceCast;

	/** An abstract's implicit conversion. */
	var AbstractCast;

	/** A nullable number read as the plain type, null giving its default (W1001). */
	var NullableDefault;
}
