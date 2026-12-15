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
import compiler.types.IterationProtocol;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.types.typing.enums.EnumDynamicBox;
import compiler.types.typing.enums.EnumRuntimeType;
import compiler.types.typing.enums.EnumInterfaceAdapter;

/** Applies the conversion plan selected by the compilation's type relations. */
@:nullSafety(Strict)
class ConversionResolver {
	final session:TypingSession;

	/** Calls the abstract instance method named on a value of the abstract: a `@:to` function's call (`CallResolver`). */
	final abstractMethodCall:(receiver:TypedExpression, method:String, span:SourceSpan) -> TypedExpression;

	final collectionMethodCall:(receiver:TypedExpression, method:String) -> TypedExpression;

	public function new(session:TypingSession,
			@:escaping abstractMethodCall:(receiver:TypedExpression, method:String, span:SourceSpan) -> TypedExpression,
			@:escaping collectionMethodCall:(receiver:TypedExpression, method:String) -> TypedExpression) {
		this.session = session;
		this.abstractMethodCall = abstractMethodCall;
		this.collectionMethodCall = collectionMethodCall;
	}

	/** A Never value takes the expected type; a block's value is its result, so the result takes it too. */
	static function neverAs(value:TypedExpression, expected:CompilerType):TypedExpression
		return switch value.expression {
			case TBlockExpression(statements, result) if ((switch (result.type) {
				case TNever: true;
				default: false;
			})): new TypedExpression(TBlockExpression(statements, neverAs(result, expected)), expected, value.span);
			default:
				new TypedExpression(value.expression, expected, value.span);
		};

	/**
	 * `value` as the nullable `expected`. A null is wrapped where it is written: a block's value is its result, and a
	 * conditional's each branch, so a null at the end of either is wrapped there, as one typed against `expected` would be.
	 */
	static function wrapNullable(value:TypedExpression, expected:CompilerType):TypedExpression
		return switch value.expression {
			case TBlockExpression(statements, result) if (result.type.match(TNull)):
				new TypedExpression(TBlockExpression(statements, wrapNullable(result, expected)), expected, value.span);
			case TConditional(condition, yes, no) if (value.type.match(TNull)):
				new TypedExpression(TConditional(condition, wrapNullable(yes, expected), wrapNullable(no, expected)),
					expected, value.span);
			default:
				new TypedExpression(TNullableWrap(value), expected, value.span);
		};

	/**
	 * `value` where Haxe needs a plain Int, Float, Bool or Int64 (an arithmetic, bitwise or ordering operand, a negation, a
	 * condition): a nullable of one reads as that type, null giving its default, so `total += stack.pop()` and `if (flag)` work
	 * on nullables as in Haxe. Anything else is returned as it is. Equality keeps the nullable, so `x == null` still sees null.
	 */
	public static function plainValue(value:TypedExpression, bodyTyper:BodyTyping,
			?use:NullSafetyUse):TypedExpression
		return switch value.type {
			case TNullable(element) if (TypeRelations.hasNullDefault(element)): bodyTyper.coerce(value, element,
				"operand",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, use);
			default: value;
		};

	/**
	 * `value` where Haxe needs a Bool (a condition, the operand of `!`, `&&` or `||`): `plainValue`, and a Dynamic value read as
	 * a Bool, as Haxe reads `if (json.ok)`. Anything else is returned as it is, for the caller's own message.
	 */
	public static function boolValue(value:TypedExpression, bodyTyper:BodyTyping, ?use:NullSafetyUse):TypedExpression {
		var plain = plainValue(value, bodyTyper, use);
		return plain.type.match(TDynamic) ? bodyTyper.coerce(plain, TBool, "condition",
			DiagnosticCode.BOOLEAN_CONDITION, use) : plain;
	}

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

	/** `value ?? default`: a nullable scalar read as its element type, null giving the type's Haxe default. Evaluates `value` once. */
	function nullableWithDefault(value:TypedExpression, expected:CompilerType, context:String, position:Int,
			code:DiagnosticCode):TypedExpression {
		warnNullDefaultType(value.type, value.span, expected);
		return readWithDefault(value, expected, context, position, code);
	}

	function nullableWithDefaultId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType, context:String,
			position:Int, code:DiagnosticCode):TypedExprId {
		warnNullDefaultType(b.exprTypeAt(valueId), b.exprSpanAt(valueId), expected);
		return readWithDefaultId(b, valueId, expected, context, position, code);
	}

	/** `value`, a nullable number, read as `expected`, with null read as the type's default (0, 0.0, false). */
	function readWithDefault(value:TypedExpression, expected:CompilerType, context:String, position:Int,
			code:DiagnosticCode):TypedExpression {
		var element = switch value.type {
			case TNullable(inner): inner;
			default: value.type;
		};
		var span = value.span,
			id = new TypedLocal('$' + 'nullable-default-value:${session.currentContext.nullableDefaultTemporary++}'),
			local = new TypedExpression(TLocal(id), value.type, span),
			nilValue = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), value.type,
				span),
			isNull = new TypedExpression(TEqual(local, nilValue), TBool, span),
			present = convert(new TypedExpression(TCast(local), element, span), expected, context, position, code),
			fallback = switch expected {
				case TFloat: new TypedExpression(TFloatLiteral(0.0), TFloat, span);
				case TBool: new TypedExpression(TBoolLiteral(false), TBool, span);
				case TInt64: new TypedExpression(TIntToInt64(new TypedExpression(TIntLiteral(0), TInt, span)), TInt64,
					span);
				default: new TypedExpression(TIntLiteral(0), TInt, span);
			};
		return new TypedExpression(TBlockExpression([TVar(id, value, span)],
			new TypedExpression(TConditional(isNull, fallback, present), expected, span)),
			expected, span);
	}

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
		var fixes:Array<DiagnosticFix> = if (span.end > span.start)[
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
	 * `value` as an `expected`, `context` naming it in a mismatch. `use` is where the value meets the type, for the null-safety
	 * checker (`NullSafety.checkConversion`), which checks after the conversion has filled the type variables on either side.
	 */
	public function coerce(value:TypedExpression, expected:CompilerType, context:String, ?code:DiagnosticCode,
			?use:NullSafetyUse):TypedExpression {
		var converted = convert(value, expected, context, 0, code == null ? DiagnosticCode.VALUE_CONVERSION : code);
		if (use != null)
			session.nullSafety.checkConversion(value, expected, use);
		return converted;
	}

	/**
	 * `value` as argument `position` (from 1) of a call to `callee`. A call coerces every argument, and the message's
	 * `argument N to "callee"` is spelled only when one does not convert.
	 */
	public function coerceArgument(value:TypedExpression, expected:CompilerType, callee:String, position:Int,
			?use:NullSafetyUse):TypedExpression {
		var converted = convert(value, expected, callee, position, DiagnosticCode.VALUE_CONVERSION);
		// The use is made only where the checker looks: a call coerces every argument of every body.
		if (session.nullSafety.active())
			session.nullSafety.checkConversion(value, expected, use == null ? Argument(callee, position) : use);
		if (!converted.nonNullCast
			&& session.nullSafety.requiresLegacyToStrictFunctionCheck(callee, expected, position))
			return new TypedExpression(TCast(converted), expected, converted.span, false, null, null, null, null, true);
		return converted;
	}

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
		if (session.nullSafety.active())
			session.nullSafety.checkConversionId(b, valueId, expected, use == null ? Argument(callee, position) : use);
		if (!(b.exprKindAt(converted) == KCast && b.exprArg1At(converted) != 0)
			&& session.nullSafety.requiresLegacyToStrictFunctionCheck(callee, expected, position))
			return b.emitCastId(converted, expected, b.exprSpanAt(converted), true);
		return converted;
	}

	function convertId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType, context:String, position:Int,
			code:DiagnosticCode):TypedExprId {
		var actual = b.exprTypeAt(valueId);
		if (session.monomorphs.active()) {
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
			if (Monomorphs.contains(actual)) {
				actual = Monomorphs.resolve(actual);
				b.setExprTypeAt(valueId, actual);
			}
		}
		session.monomorphs.gain(actual, expected);
		if (actual.match(TNever))
			return neverAsId(b, valueId, expected);
		recordStructureOpenings(actual, expected);
		if (mentionsTypeParameter(actual, expected) && !isNullIntoNullable(actual, expected)
			&& !session.relations.conversion(actual, expected).match(Incompatible))
			return b.emitParameterConversionId(valueId, Coerce, expected, b.exprSpanAt(valueId),
				b.exprStableFlowAt(valueId));
		if (actual.match(TDynamic) && anonymousTarget(expected) != null)
			return b.emitCastId(valueId, expected, b.exprSpanAt(valueId), requiresNonNullDynamicCast(expected));
		if (IterationProtocol.name(expected) != null && !actual.match(TNull)
			&& !TypeRelations.equals(actual, expected)) {
			if (!session.relations.isAssignable(actual, expected))
				fail(code,
					'Type mismatch for ${subject(context, position)}: iteration requires compatible iterator(), hasNext():Bool and next() methods',
					b.exprSpanAt(valueId));
			return iterationAdapterId(b, valueId, expected);
		}
		switch actual {
			case TNullable(TInstance(NominalKind.Enum, enumName, enumArguments)):
				var element:CompilerType = CompilerTypes.instance(NominalKind.Enum, enumName, enumArguments);
				var interfaceType = switch expected {
					case TInstance(NominalKind.Interface, _, _): expected;
					case TNullable(TInstance(NominalKind.Interface, interfaceName, interfaceArguments)):
						CompilerTypes.instance(NominalKind.Interface, interfaceName, interfaceArguments);
					default: null;
				};
				if (interfaceType != null && session.relations.satisfiesConstraint(element, interfaceType)) {
					var span = b.exprSpanAt(valueId),
						id = new TypedLocal('$'
							+ 'enum-interface-value:${session.currentContext.enumInterfaceTemporary++}');
					var stmtMark = b.markStmts();
					b.pushStmt(b.emitVarId(id, valueId, span));
					var stmtStart = b.commitStmts(stmtMark);
					var local = b.emitLocal(id, actual, span),
						nilValue = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), actual, span),
						isNull = b.emitBinary(KEqual, local, nilValue, TBool, span),
						present = convertId(b, b.emitCastId(local, element, span), interfaceType, context, position,
							code),
						nilResult = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), expected, span),
						result = switch expected {
							case TNullable(_): b.emitNullableWrapId(present, expected, span);
							default: present;
						};
					return b.emitBlockExpr(stmtStart, 1, b.emitConditional(isNull, nilResult, result, expected, span),
						expected, span);
				}
			case TNullable(TNativeScalar("u32")) if (TypeRelations.equals(expected, TDynamic)):
				return b.emitToDynamicId(valueId, b.exprSpanAt(valueId));
			default:
		}
		switch expected {
			case TNullable(element) if (!actual.match(TNull) && !actual.match(TDynamic) && !isNullable(actual)):
				var converted = convertId(b, valueId, element, context, position, code);
				return b.emitNullableWrapId(converted, expected, b.exprSpanAt(valueId));
			default:
		}
		switch [actual, expected] {
			case [TNullable(element), TNullable(target)]
				if (target.match(TAbstract(_, _, _))
				&& session.relations.conversion(element, target).match(AbstractCast)):
				var span = b.exprSpanAt(valueId),
					id = new TypedLocal('$'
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
				return b.emitBlockExpr(stmtStart, 1, b.emitConditional(isNull, nilResult, result, expected, span),
					expected, span);
			case [TNullable(element), TAbstract(_, _, _)]
				if (session.relations.conversion(element, expected).match(AbstractCast)):
				return convertId(b, b.emitCastId(valueId, element, b.exprSpanAt(valueId)), expected, context, position,
					code);
			default:
		}
		return switch session.relations.conversion(actual, expected) {
			case Identity:
				switch expected {
					case TNullable(element) if (!actual.match(TNull) && !actual.match(TDynamic) && !isNullable(actual)):
						var converted = convertId(b, valueId, element, context, position, code);
						return b.emitNullableWrapId(converted, expected, b.exprSpanAt(valueId));
					default:
				}
				switch [actual, expected] {
					case [TInstance(NominalKind.Enum, _, aArgs), TInstance(NominalKind.Enum, _, eArgs)]
						if (aArgs.length > 0 || eArgs.length > 0):
						var rebuilt = enumSpecializationConversionId(b, valueId, expected, b.exprSpanAt(valueId));
						rebuilt != TypedExprId.NONE ? rebuilt : ValueCopy.bindId(session, b, valueId, expected);
					default:
						ValueCopy.bindId(session, b, valueId, expected);
				}
			case IntToFloat:
				b.emitIntToFloatId(valueId, b.exprSpanAt(valueId));
			case IntToInt64:
				b.emitIntToInt64Id(valueId, b.exprSpanAt(valueId));
			case Float32ToFloat:
				b.emitCastId(valueId, TFloat, b.exprSpanAt(valueId));
			case IntegerWidening if (TypeRelations.narrowIntegerRange(actual) != null):
				var span = b.exprSpanAt(valueId);
				var integer = b.emitCastId(valueId, TInt, span);
				switch expected {
					case TInt64: b.emitIntToInt64Id(integer, span);
					case TFloat: b.emitIntToFloatId(integer, span);
					case TInt: integer;
					default: b.emitCastId(valueId, expected, span);
				}
			case FromDynamic:
				b.emitCastId(valueId, expected, b.exprSpanAt(valueId), requiresNonNullDynamicCast(expected));
			case IntegerWidening | UnwrapNullable:
				b.emitCastId(valueId, expected, b.exprSpanAt(valueId));
			case ToDynamic:
				var span = b.exprSpanAt(valueId);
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
			case ToInterface(name):
				var span = b.exprSpanAt(valueId);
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
				b.emitToInterfaceId(converted, name, expected, span);
			case WrapNullable:
				wrapNullableId(b, valueId, expected);
			case ReferenceCast:
				adaptFunctionId(b, valueId, expected, b.exprSpanAt(valueId));
			case AbstractCast:
				abstractCastId(b, valueId, expected, context, position, code);
			case UnwrapNullableDefault:
				nullableWithDefaultId(b, valueId, expected, context, position, code);
			case Incompatible:
				var closed = closedLiteralMismatch(actual, expected),
					mismatch =
						'Type mismatch for ${subject(context, position)}: expected ${SemanticSignature.display(expected)}, got ${SemanticSignature.display(actual)}',
					generic = genericInstanceMismatch(actual, expected);
				fail(code, closed ?? (generic == null ? mismatch : '$mismatch; $generic'), b.exprSpanAt(valueId));
				valueId;
		};
	}

	function requiresNonNullDynamicCast(expected:CompilerType):Bool
		return session.nullSafety.isStrictContext() && !session.nullSafety.hasNaturalDefault(expected);

	/**
	 * `value`, a Dynamic, cast to `expected`; in strict code the cast rejects null where `expected` does not take it (ADR 0041,
	 * boundary 3), as `convertId` marks its casts. The IR trusts declared non-null arguments, fields and returns, so an unmarked
	 * cast would let null reach a dereference whose check was dropped.
	 */
	function dynamicCast(value:TypedExpression, expected:CompilerType, span:SourceSpan,
			checkNonNull = true):TypedExpression
		return new TypedExpression(TCast(value), expected, span, false, null, null, null, null,
			checkNonNull && requiresNonNullDynamicCast(expected));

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
		if (isNullable(actual) && functionSignaturesDiffer(actual, expected)) {
			var contextName = session.currentContext.name,
				adapterId = session.counters.peekFunctionAdapter(contextName),
				localName = new TypedLocal('$' + 'nullable-function-adapter:$contextName:$adapterId');
			var stmtMark = b.markStmts();
			b.pushStmt(b.emitVarId(localName, valueId, span));
			var stmtStart = b.commitStmts(stmtMark);
			var local = b.emitLocal(localName, actual, span),
				sourceType = TFunction(sourceSignature.arguments, sourceSignature.result, []),
				nonNull = b.emitCastId(local, sourceType, span),
				adapted = functionAdapterId(b, nonNull, expected, span, false),
				nullValue = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), actual, span),
				condition = b.emitBinary(KEqual, local, nullValue, TBool, span),
				nullResult = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), expected, span),
				result = b.emitConditional(condition, nullResult, adapted, expected, span);
			return b.emitBlockExpr(stmtStart, 1, result, expected, span);
		}
		var sourceArguments = sourceSignature.arguments,
			sourceResult = sourceSignature.result,
			targetArguments = targetSignature.arguments,
			targetResult = targetSignature.result;
		if (sourceArguments.length != targetArguments.length || TypeRelations.equals(actual, expected))
			return b.emitCastId(valueId, expected, span);
		var contextName = session.currentContext.name,
			adapterId = session.counters.nextFunctionAdapter(contextName);
		var adapterName = '$' + 'function-adapter:$contextName:$adapterId',
			environmentName = '$' + 'function-adapter-env:$contextName:$adapterId',
			captureName = '__adapted_callable',
			captureLocal = new TypedLocal(captureName),
			arguments:Array<TypedArgument> = [for (index in 0...targetArguments.length)
				{
					local: new TypedLocal('$' + 'adapter_arg_$index'),
					type: targetArguments[index]
				}],
			envCaptures:Array<TypedCapture> = [
				{
					field: captureName,
					local: captureLocal,
					type: actual,
					storageType: actual,
					source: CaptureLocal(captureLocal)
				}
			],
			callable = new TypedExpression(TCaptured(captureName), actual, span, false, null, actual),
			callArguments = [
				for (index in 0...arguments.length)
					adaptFunctionValue(new TypedExpression(TLocal(arguments[index].local),
					arguments[index].type, span), sourceArguments[index], span)
			],
			call = new TypedExpression(TClosureCall(callable, callArguments), sourceResult, span),
			statements:Array<TypedStatement> = [];
		if (targetResult.match(TVoid)) {
			statements.push(TExpression(call, span));
			statements.push(TReturnVoid(span));
		} else if (!sourceResult.match(TVoid))
			statements.push(TReturn(adaptFunctionValue(call, targetResult, span), span));
		else
			return b.emitCastId(valueId, expected, span);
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
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: span
		});
		return b.emitLambdaCaptureExprId(adapterName, environmentName, captureName, captureLocal, actual, actual,
			valueId, expected, span);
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
		var localExpr = new TypedExpression(TLocal(localName), actual, span);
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
					source: CaptureExpression(localExpr)
				}
			];
			var captured = new TypedExpression(TCaptured("source"), actual, span, false, null, actual);
			var result = switch field.type {
				case TFunction([], result, _): result;
				default: throw new InternalError("Expected protocol method");
			};
			var call = switch (captured.type) {
				case TArray(_), TMap(_, _) if (field.name == "keyValueIterator"):
					collectionMethodCall(captured, field.name);
				default: IterationProtocol.call(session, captured, field.name);
			};
			var converted = coerce(call, result, "iteration method result");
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
				statements: [TReturn(converted, span)],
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
			span = b.exprSpanAt(valueId),
			route = session.declarations.conversions.route(actual, expected);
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
				var call = b.encodeExpr(abstractMethodCall(b.decodeExpr(valueId), method, span));
				convertId(b, call, expected, context, position, code);
			case ToType(declared):
				var converted = session.representation.boundaryCastId(b, valueId, declared);
				TypeRelations.equals(declared, expected) ? converted : convertId(b, converted, expected, context,
					position, code);
			case null:
				throw new InternalError("An abstract cast has no conversion route");
		};
	}

	static function neverAsId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType):TypedExprId {
		if (b.exprKindAt(valueId) == KBlockExpression && b.exprTypeAt(b.exprAuxAt(valueId)).match(TNever))
			neverAsId(b, b.exprAuxAt(valueId), expected);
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

	function convert(value:TypedExpression, expected:CompilerType, context:String, position:Int,
			code:DiagnosticCode):TypedExpression {
		// Where a value meets the type it must have, an empty type variable on either side takes the other's type.
		if (session.monomorphs.active()) {
			Monomorphs.unify(value.type, expected);
			expected = Monomorphs.resolve(expected);
			// A value that iterates meets an iteration structure element by element: an Array<String> fills `Iterable<?>`.
			var protocol = IterationProtocol.name(expected);
			if (protocol != null) {
				var actualElement = IterationProtocol.protocolElement(session.declarations, value.type, protocol),
					expectedElement = IterationProtocol.protocolElement(session.declarations, expected, protocol);
				if (actualElement != null && expectedElement != null) {
					Monomorphs.unify(actualElement, expectedElement);
					expected = Monomorphs.resolve(expected);
				}
			}
			if (Monomorphs.contains(value.type))
				value = new TypedExpression(value.expression, Monomorphs.resolve(value.type), value.span,
					value.stableFlowValue,
					value.mapKeySource, value.storageType, value.semanticReference);
		}
		// An object literal's open structure meeting a structure gains the optional fields it lacks, in place (MonomorphFrames).
		session.monomorphs.gain(value.type, expected);
		if ((switch (value.type) {
			case TNever: true;
			default: false;
		}))
			return neverAs(value, expected);
		// Where a type parameter is on either side, what the conversion is physically depends on what the parameter stands for:
		// it is recorded, and the elaboration pass makes it for each representation (`GenericElaboration`).
		recordStructureOpenings(value.type, expected);
		if (mentionsTypeParameter(value.type, expected) && !isNullIntoNullable(value.type, expected)
			&& !session.relations.conversion(value.type, expected).match(Incompatible))
			return new TypedExpression(TParameterConversion(value, Coerce), expected, value.span,
				value.stableFlowValue);
		if ((switch (value.type) {
			case TDynamic: true;
			default: false;
		}) && anonymousTarget(expected) != null)
			return dynamicCast(value, expected, value.span);
		if (IterationProtocol.name(expected) != null && (switch (value.type) {
			case TNull: false;
			default: true;
		}) && !TypeRelations.equals(value.type, expected)) {
			if (!session.relations.isAssignable(value.type, expected))
				fail(code,
					'Type mismatch for ${subject(context, position)}: iteration requires compatible iterator(), hasNext():Bool and next() methods',
					value.span);
			return iterationAdapter(value, expected);
		}
		// An optional enum needs an adapter only when present. Bind its expression once before the presence check.
		switch value.type {
			case TNullable(TInstance(NominalKind.Enum, enumName, enumArguments)):
				var element:CompilerType = CompilerTypes.instance(NominalKind.Enum, enumName, enumArguments);
				var interfaceType = switch expected {
					case TInstance(NominalKind.Interface, _, _): expected;
					case TNullable(TInstance(NominalKind.Interface, interfaceName, interfaceArguments)):
						CompilerTypes.instance(NominalKind.Interface, interfaceName, interfaceArguments);
					default: null;
				};
				if (interfaceType != null && session.relations.satisfiesConstraint(element, interfaceType)) {
					var span = value.span,
						id = new TypedLocal('$'
							+ 'enum-interface-value:${session.currentContext.enumInterfaceTemporary++}'),
						local = new TypedExpression(TLocal(id), value.type, span),
						nilValue = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)),
							value.type, span),
						isNull = new TypedExpression(TEqual(local, nilValue), TBool, span),
						present = convert(new TypedExpression(TCast(local), element, span), interfaceType, context,
							position,
							code),
						nilResult = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)),
							expected, span),
						result = (switch expected {
							case TNullable(_): new TypedExpression(TNullableWrap(present), expected, span);
							default: present;
						});
					return new TypedExpression(TBlockExpression([TVar(id, value, span)],
						new TypedExpression(TConditional(isNull, nilResult, result), expected, span)), expected, span);
				}
			default:
		}
		switch expected {
			// A Dynamic converts to a nullable by one cast, below. Converting it to the element first would turn a null into a zero.
			case TNullable(element) if ((switch (value.type) {
				case TNull: false;
				default: true;
			}) && (switch (value.type) {
				case TDynamic: false;
				default: true;
			}) && !isNullable(value.type)): var converted = convert(value, element, context, position, code);
			return new TypedExpression(TNullableWrap(converted), expected, value.span);
			default:
		}
		// Preserve null while converting a present nullable element through the abstract's @:from.
		switch [value.type, expected] {
			case [TNullable(element), TNullable(target)] if ((switch (target) {
				case TAbstract(_, _, _): true;
				default: false;
			}) && (switch (session.relations.conversion(element, target)) {
				case AbstractCast: true;
				default: false;
			})): var span = value.span,
				id =
				new TypedLocal('$' + 'nullable-abstract-value:${session.currentContext.nullableAbstractTemporary++}'),
				local = new TypedExpression(TLocal(id), value.type, span),
				nilValue = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)),
				value.type, span),
				isNull = new TypedExpression(TEqual(local, nilValue), TBool, span),
				present = convert(new TypedExpression(TCast(local), element, span), target, context, position, code),
				nilResult = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), expected,
				span),
				result = new TypedExpression(TNullableWrap(present), expected, span);
			return new TypedExpression(TBlockExpression([TVar(id, value, span)],
				new TypedExpression(TConditional(isNull, nilResult, result), expected, span)), expected, span);
			default:
		}
		// A nullable converts through the abstract's @:from function for its element, so unwrap it first, as Haxe does.
		switch [value.type, expected] {
			case [TNullable(element),
				TAbstract(_, _, _)] if ((switch (session.relations.conversion(element, expected)) {
					case AbstractCast: true;
					default: false;
				})): return convert(new TypedExpression(TCast(value), element, value.span), expected, context, position,
					code);
			default:
		}
		// A Null<UInt32> boxes as null or a UInt32 box, as a UInt32 does (IR generation makes the box): its Nullable(Int) holds
		// the bits, which a box of Int would read signed.
		if (value.type.match(TNullable(TNativeScalar("u32"))) && TypeRelations.equals(expected, TDynamic))
			return new TypedExpression(TToDynamic(value), expected, value.span);
		return switch session.relations.conversion(value.type, expected) {
			// Two instantiations of a generic enum are one type to the relation, two storages to the runtime.
			case Identity:
				var rebuilt = enumSpecializationConversion(value, expected, value.span);
				rebuilt != null ? rebuilt : ValueCopy.bind(session, value, expected);
			case IntToFloat:
				new TypedExpression(TIntToFloat(value), TFloat, value.span);
			case IntToInt64:
				new TypedExpression(TIntToInt64(value), TInt64, value.span);
			case Float32ToFloat:
				new TypedExpression(TCast(value), TFloat, value.span);
			case IntegerWidening if (TypeRelations.narrowIntegerRange(value.type) != null):
				// A narrow integer is an Int already, sign- or zero-extended; it widens from there.
				var integer = new TypedExpression(TCast(value), TInt, value.span);
				switch expected {
					case TInt64: new TypedExpression(TIntToInt64(integer), TInt64, value.span);
					case TFloat: new TypedExpression(TIntToFloat(integer), TFloat, value.span);
					case TInt: integer;
					default: new TypedExpression(TCast(value), expected, value.span);
				}
			// A UInt32 or UInt64 widens as unsigned: zero-extended, or converted to a Float as unsigned.
			case IntegerWidening:
				new TypedExpression(TCast(value), expected, value.span);
			case FromDynamic:
				dynamicCast(value, expected, value.span);
			case ReferenceCast:
				adaptFunction(value, expected, value.span);
			case AbstractCast:
				abstractCast(value, expected, context, position, code);
			case ToDynamic:
				// A dynamic box stores a pointer, not an inline copy. Own a value-class payload before boxing it.
				var owned = ValueCopy.bind(session, value, value.type), enumType = EnumDynamicBox.enumType(value.type);
				if (enumType != null) EnumDynamicBox.box(session, owned, enumType, value.span, expected);
				else switch value.type {
					case TArray(element):
						var arrayEnum = EnumDynamicBox.enumType(element);
						if (arrayEnum == null) new TypedExpression(TToDynamic(owned), expected, value.span);
						else {
							var view = new TypedExpression(TCast(owned), CompilerTypes.ARRAY_DYNAMIC, value.span);
							new TypedExpression(TToDynamic(EnumDynamicBox.view(session, view, arrayEnum, value.span)),
								expected, value.span);
						}
					default: new TypedExpression(TToDynamic(owned), expected, value.span);
				};
			case ToInterface(name):
				// The interface value owns a boxed copy of a struct, not the source place.
				var converted = switch value.type {
					case TInstance(NominalKind.Enum, _, _):
						var adapter = EnumInterfaceAdapter.request(session, value.type, expected, value.span);
						new TypedExpression(TNew(adapter, [value], true),
							CompilerTypes.bareInstance(NominalKind.Class, DeclarationId.of(adapter)),
							value.span);
					default: ValueCopy.bind(session, value, value.type);
				};
				new TypedExpression(TToInterface(converted, name), expected, value.span);
			case WrapNullable:
				wrapNullable(value, expected);
			case UnwrapNullable:
				new TypedExpression(TCast(value), expected, value.span);
			case UnwrapNullableDefault:
				nullableWithDefault(value, expected, context, position, code);
			case Incompatible:
				var closed = closedLiteralMismatch(value.type, expected),
					mismatch =
						'Type mismatch for ${subject(context, position)}: expected ${SemanticSignature.display(expected)}, got ${SemanticSignature.display(value.type)}',
					generic = genericInstanceMismatch(value.type, expected);
				fail(code, closed ?? (generic == null ? mismatch : '$mismatch; $generic'), value.span);
				value;
		};
	}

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
	 * Whether `value` is a null literal, through the casts a `cast null` makes of it (`ExpressionTyper.typeCast`): a cast of
	 * null opens no structure (ADR 0040), since null is no shape's foreign object.
	 */
	public static function isNullValue(value:TypedExpression):Bool
		return switch value.expression {
			case TNullLiteral: true;
			case TCast(inner) | TToDynamic(inner) | TNullableWrap(inner): isNullValue(inner);
			case TParameterConversion(inner, _): isNullValue(inner);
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

	/**
	 * Records structure shapes passed as type arguments to a non-extern generic function or class (`$tinst:owner:param:shape`),
	 * so if the generic body opens that type parameter from `Dynamic`, the instantiated shape is opened too (ADR 0040).
	 */
	public static function recordTypeParameterInstantiations(session:TypingSession, owner:String,
			parameters:Array<String>, substitutions:Map<String, CompilerType>):Void {
		if (parameters.length == 0)
			return;
		for (parameter in parameters) {
			var concrete = substitutions.get(parameter);
			if (concrete == null)
				continue;
			recordInstantiatedStructures(session, owner, parameter, concrete, null);
		}
	}

	static inline function isTrustedRuntimeUnit(unit:String):Bool
		return unit == ""
			|| StringTools.startsWith(unit, "runtime.")
			|| StringTools.startsWith(unit, "$generic:runtime.")
			|| StringTools.startsWith(unit, "$generic:$owner:runtime.");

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
			default:
				directedOpenings(source, target);
				if (both)
					recordStructureOpenings(target, source);
		}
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

	/** Reify an explicitly erased structural contract once at the boundary, never inside a loop. */
	function iterationAdapter(value:TypedExpression, expected:CompilerType):TypedExpression {
		var fields = switch expected {
			case TAnonymous(_, fields): fields;
			default: throw new InternalError("Expected iteration contract");
		};
		var span = value.span, context = session.currentContext.name;
		var id = session.counters.nextFunctionAdapter(context);
		var localName = new TypedLocal("$iteration-source:" + context + ":" + id);
		var local = new TypedExpression(TLocal(localName), value.type, span);
		var output:Array<compiler.types.TypedAst.TypedObjectField> = [];
		for (field in fields) {
			var functionName = "$iteration-adapter:" + context + ":" + id + ":" + field.name;
			var environment = functionName + ":env";
			var captures:Array<TypedCapture> = [
				{
					field: "source",
					local: localName,
					type: value.type,
					storageType: value.type,
					source: CaptureExpression(local)
				}
			];
			var captured = new TypedExpression(TCaptured("source"), value.type, span, false, null, value.type);
			var result = switch field.type {
				case TFunction([], result, _): result;
				default: throw new InternalError("Expected protocol method");
			};
			var call = switch (captured.type) {
				case TArray(_), TMap(_, _) if (field.name == "keyValueIterator"):
					collectionMethodCall(captured, field.name);
				default: IterationProtocol.call(session, captured, field.name);
			};
			var converted = coerce(call, result, "iteration method result");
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
				statements: [TReturn(converted, span)],
				cells: [],
				cellCaptures: [],
				span: span
			});
			output.push({
				name: field.name,
				value: new TypedExpression(TLambda(functionName, environment, captures), field.type, span)
			});
		}
		new AnonymousTypeRegistry(session).register(expected);
		var name = switch expected {
			case TAnonymous(name, _): name;
			default: "";
		};
		return new TypedExpression(TBlockExpression([TVar(localName, ValueCopy.bind(session, value, value.type), span)],
			new TypedExpression(TObjectLiteral(name, output, false), expected, span)),
			expected, span);
	}

	/** `value` as an `expected` by an abstract's implicit conversion: the route `AbstractConversionGraph.route` finds. */
	function abstractCast(value:TypedExpression, expected:CompilerType, context:String, position:Int,
			code:DiagnosticCode):TypedExpression {
		var route = session.declarations.conversions.route(value.type, expected);
		return switch route {
			case FromFunction(name, argument):
				new TypedExpression(TCall(name, [convert(value, argument, context, position, code)]), expected,
					value.span);
			// A value of the very type the abstract converts from or to is the abstract's as it is.
			case FromType(declared):
				var converted = TypeRelations.equals(value.type, declared) ? value : convert(value, declared, context,
					position,
					code);
				session.representation.boundaryCast(converted, expected);
			case ToFunction(method, _):
				var call = abstractMethodCall(value, method, value.span);
				convert(call, expected, context, position, code);
			case ToType(declared):
				var converted = session.representation.boundaryCast(value, declared);
				TypeRelations.equals(declared, expected) ? converted : convert(converted, expected, context, position,
					code);
			case null:
				throw new InternalError("An abstract cast has no conversion route");
		};
	}

	public function adaptFunction(value:TypedExpression, expected:CompilerType, span:SourceSpan,
			checkNonNull:Bool = true):TypedExpression {
		var converted = (switch (value.type) {
			case TDynamic: true;
			default: false;
		})
			&& anonymousTarget(expected) != null ? dynamicCast(value, expected, span,
			checkNonNull) : functionAdapter(value,
			expected, span, checkNonNull);
		return switch [value.type, expected] {
			case [TArray(element), TArray(TDynamic)]:
				var enumType = EnumDynamicBox.enumType(element);
				enumType == null ? converted : EnumDynamicBox.view(session, converted, enumType, span);
			default: converted;
		};
	}

	/** A callable's argument/result ABI needs an adapter even when both values are references. */
	public static function functionSignaturesDiffer(actual:CompilerType, expected:CompilerType):Bool {
		var source = expectedFunctionType(actual),
			target = expectedFunctionType(expected);
		return source != null
			&& target != null
			&& !TypeRelations.equals(TFunction(source.arguments, source.result, []),
			TFunction(target.arguments, target.result, []));
	}

	function functionAdapter(value:TypedExpression, expected:CompilerType, span:SourceSpan,
			checkNonNull:Bool = true):TypedExpression {
		var sourceSignature = expectedFunctionType(value.type),
			targetSignature = expectedFunctionType(expected);
		if (sourceSignature == null || targetSignature == null) {
			var rebuilt = enumSpecializationConversion(value, expected, span);
			return rebuilt != null ? rebuilt : value.type.match(TDynamic) ? dynamicCast(value, expected, span,
				checkNonNull) : new TypedExpression(TCast(value), expected, span);
		}
		if (isNullable(value.type) && functionSignaturesDiffer(value.type, expected)) {
			// Evaluate the callable once and retain null as null rather than creating
			// a non-null wrapper which would call a missing function later.
			var contextName = session.currentContext.name,
				adapterId = session.counters.peekFunctionAdapter(contextName),
				localName = new TypedLocal('$' + 'nullable-function-adapter:$contextName:$adapterId'),
				local = new TypedExpression(TLocal(localName), value.type, span),
				sourceType = TFunction(sourceSignature.arguments, sourceSignature.result, []),
				nonNull = new TypedExpression(TCast(local), sourceType, span),
				adapted = functionAdapter(nonNull, expected, span, false),
				nullValue = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)),
					value.type, span),
				condition = new TypedExpression(TEqual(local, nullValue), TBool, span),
				result = new TypedExpression(TConditional(condition,
					new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), expected, span),
					adapted),
					expected, span);
			return new TypedExpression(TBlockExpression([TVar(localName, value, span)], result), expected, span);
		}
		var sourceArguments = sourceSignature.arguments,
			sourceResult = sourceSignature.result,
			targetArguments = targetSignature.arguments,
			targetResult = targetSignature.result;
		if (sourceArguments.length != targetArguments.length || TypeRelations.equals(value.type, expected))
			return new TypedExpression(TCast(value), expected, span);
		var contextName = session.currentContext.name,
			adapterId = session.counters.nextFunctionAdapter(contextName);
		var adapterName = '$' + 'function-adapter:$contextName:$adapterId',
			environmentName = '$' + 'function-adapter-env:$contextName:$adapterId',
			captureName = '__adapted_callable',
			arguments:Array<TypedArgument> = [for (index in 0...targetArguments.length)
				{
					local: new TypedLocal('$' + 'adapter_arg_$index'),
					type: targetArguments[index]
				}],
			captures:Array<TypedCapture> = [
				{
					field: captureName,
					local: new TypedLocal(captureName),
					type: value.type,
					storageType: value.type,
					source: CaptureExpression(value)
				}
			],
			callable = new TypedExpression(TCaptured(captureName), value.type, span, false, null, value.type),
			callArguments = [
				for (index in 0...arguments.length)
					adaptFunctionValue(new TypedExpression(TLocal(arguments[index].local),
					arguments[index].type,
					span), sourceArguments[index], span)
			],
			call = new TypedExpression(TClosureCall(callable, callArguments), sourceResult, span),
			statements:Array<TypedStatement> = [];
		if ((switch (targetResult) {
			case TVoid: true;
			default: false;
		})) {
			statements.push(TExpression(call, span));
			statements.push(TReturnVoid(span));
		} else if ((switch (sourceResult) {
			case TVoid: false;
			default: true;
		}))
			statements.push(TReturn(adaptFunctionValue(call, targetResult, span), span));
		else
			return new TypedExpression(TCast(value), expected, span);
		session.closureConversion.addEnvironment(environmentName, captures);
		session.closureConversion.addFunction({
			name: adapterName, role: OtherFunction,
			origin: contextName,
			originKind: compiler.types.TypedAst.FunctionOriginKind.Helper,
			owner: environmentName,
			isStatic: false,
			isConstructor: false,
			arguments: arguments,
			result: targetResult,
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: span
		});
		return new TypedExpression(TLambda(adapterName, environmentName, captures), expected, span);
	}

	function adaptFunctionValue(value:TypedExpression, target:CompilerType, span:SourceSpan):TypedExpression {
		if (TypeRelations.equals(value.type, target))
			return value;
		if (functionSignaturesDiffer(value.type, target))
			return functionAdapter(value, target, span, false);
		// A null passed to or returned by the adapted function reads as the number's default, as on Haxe's HashLink target,
		// without W1001: no expression here takes the `??` it suggests.
		if (session.relations.conversion(value.type, target).match(UnwrapNullableDefault))
			return readWithDefault(value, target, "function value", 0, DiagnosticCode.ASSIGNMENT_OR_BINDING);
		if ((switch (value.type) {
			case TInt: true;
			default: false;
		}) && (switch (target) {
			case TFloat: true;
			default: false;
		}))
			return new TypedExpression(TIntToFloat(value), TFloat, span);
		if ((switch (value.type) {
			case TInt: true;
			default: false;
		}) && (switch (target) {
			case TInt64: true;
			default: false;
		}))
			return new TypedExpression(TIntToInt64(value), TInt64, span);
		if ((switch (value.type) {
			case TFloat: true;
			default: false;
		}) && (switch (target) {
			case TInt: true;
			default: false;
		}))
			return new TypedExpression(TFloatToInt(value), TInt, span);
		var rebuilt = enumSpecializationConversion(value, target, span);
		if (rebuilt != null)
			return rebuilt;
		return new TypedExpression(TCast(value), target, span);
	}

	/**
	 * `value`, one instantiation of a generic enum, as another of the same enum, or null when the two are not that.
	 * Two instantiations' specializations store their payloads as different types (`Result<Dynamic, E>` where erased
	 * generic code made the value, `Result<Result<A, R>, E>` where its caller knows the arguments), so no cast turns
	 * one into the other: each case is rebuilt, its payload read from the source's storage, converted to the target's
	 * field type, and stored as the target stores it.
	 */
	public function enumSpecializationConversion(value:TypedExpression, target:CompilerType,
			span:SourceSpan):Null<TypedExpression> {
		var sourceType = Monomorphs.follow(value.type), targetType = Monomorphs.follow(target);
		var enumId = switch [sourceType, targetType] {
			case [TInstance(NominalKind.Enum, from, fromArguments), TInstance(NominalKind.Enum, to, toArguments)]
				if (from == to && fromArguments.length > 0 && toArguments.length > 0):
				from;
			default: null;
		};
		if (enumId == null || EnumRuntimeType.name(sourceType) == EnumRuntimeType.name(targetType))
			return null;
		var declaration = session.enumDecls.getById(enumId.symbol);
		if (declaration == null)
			return null;
		var name = enumId.name;
		// A recursive enum's payload holds the enum again, which would rebuild without end at compile time.
		if (session.enumRepresentations.isRecursive(name))
			throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
				'Converting the recursive generic enum "$name" between instantiations is not supported yet ('
				+ SemanticSignature.display(sourceType) + ' to ' + SemanticSignature.display(targetType) + ')', span));
		var representation = session.representation,
			localName = new TypedLocal(session.temporaryName('$' + 'enum-conversion:')),
			local = new TypedExpression(TLocal(localName), sourceType, span);
		var rebuilt:Null<TypedExpression> = null;
		for (offset in 0...declaration.cases.length) {
			var caseIndex = declaration.cases.length - 1 - offset,
				parameters = declaration.cases[caseIndex].params;
			var arguments = [for (fieldIndex in 0...parameters.length) {
				var parameter = parameters[fieldIndex],
					read = representation.boundaryCast(new TypedExpression(TEnumField(local, caseIndex, fieldIndex),
						representation.enumStorageType(declaration.typeParameters, parameter, sourceType), span),
						representation.enumParameterType(declaration.typeParameters, parameter, sourceType)),
					converted = adaptFunctionValue(read,
						representation.enumParameterType(declaration.typeParameters, parameter, targetType), span);
				representation.boundaryCast(converted,
					representation.enumStorageType(declaration.typeParameters, parameter, targetType));
			}];
			var constructed = new TypedExpression(TEnumConstruct(name, caseIndex, arguments), targetType, span);
			rebuilt = rebuilt == null ? constructed
				: new TypedExpression(TConditional(new TypedExpression(TEqual(new TypedExpression(TEnumIndex(local),
				TInt, span), new TypedExpression(TIntLiteral(caseIndex), TInt, span)), TBool, span), constructed,
				rebuilt),
				targetType, span);
		}
		if (rebuilt == null)
			return null;
		return new TypedExpression(TBlockExpression([TVar(localName, value, span)], rebuilt), targetType, span);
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
