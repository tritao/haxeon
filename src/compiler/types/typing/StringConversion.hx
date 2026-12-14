package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.types.InlineConstantEvaluator;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.analysis.Scope;
import compiler.types.typing.enums.EnumAbstractValues;
import compiler.types.typing.enums.EnumTextGenerator;
import compiler.types.typing.enums.RawEnumGenerator;
import compiler.types.typing.generators.FlagsGenerator;

/**
 * The one rule for turning a typed value into a String. Concatenation (`"a" + value`), string interpolation, `print` and
 * `trace` all use it, so a value prints the same way through each:
 * - an abstract or an enum with a `toString()` method, where its type is known (not through a type parameter), calls it,
 *   private or not, and a nullable one that holds null is `null`, as Haxe does for an abstract;
 * - a map calls its `toString()`, through a type parameter too, since a native map handle does not keep its key and value
 *   types for the runtime to print them;
 * - an enum abstract that names its values (a raw-value enum, `Flags`) prints its name, and a nullable one `null`;
 * - a String, or an abstract that converts to one, is itself;
 * - an enum value whose enum is known, and that declares no `toString()` or is converted through a type parameter, prints
 *   as the runtime prints it, through a helper of its type (`EnumTextGenerator`), so printing it does not put it in `Dynamic`;
 * - an Int or Bool constant (a literal, an inline field, an operation on them) is its text, so `"n=" + COUNT` is a constant
 *   String, an inline field's initializer included;
 * - Float and Dynamic values go through `runtime.ValueText.of`, and everything else through the runtime's boxed
 *   conversion.
 */
@:nullSafety(Strict)
class StringConversion {
	/** Whether a value of `type` is a String or converts to one implicitly. */
	public static function isStringConvertible(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TString: true;
			case TAbstract(_, _, _): session.relations.isAssignable(type, TString);
			default: false;
		};

	public static function convert(session:TypingSession, value:TypedExpression, bodyTyper:BodyTyping,
			scope:Scope):TypedExpression {
		// A type parameter's value converts as its representation does: the elaboration pass chooses how (`GenericElaboration`).
		if (TypeRepresentation.mentionsTypeParameter(value.type))
			return new TypedExpression(TParameterOperation(ToString, [value]), TString, value.span);
		var called = declaredToString(session, value, bodyTyper, scope);
		return called != null ? called : convertValue(session, value, bodyTyper);
	}

	public static function convertId(session:TypingSession, valueId:TypedExprId, bodyTyper:BodyTyping,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var vt = b.exprTypeAt(valueId);
		if (TypeRepresentation.mentionsTypeParameter(vt)) {
			var mark = b.markExprs();
			b.pushExpr(valueId);
			var argStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(ToString, argStart, 1, TString, b.exprSpanAt(valueId));
		}
		var called = declaredToStringId(session, valueId, bodyTyper, scope);
		return called != TypedExprId.NONE ? called : convertValueId(session, valueId, bodyTyper);
	}

	static function declaredToStringId(session:TypingSession, valueId:TypedExprId, bodyTyper:BodyTyping,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var vt = b.exprTypeAt(valueId);
		var span = b.exprSpanAt(valueId), nullable = false, abstractType = vt;
		switch vt {
			case TNullable(inner = TAbstract(_, _, _) | TInstance(NominalKind.Enum, _, _) | TMap(_, _)):
				nullable = true;
				abstractType = inner;
			default:
		}
		var methods = switch abstractType {
			case TMap(_, _): null;
			case TAbstract(name, _, _):
				var declaration = session.declarations.abstracts.getById(name.symbol);
				if (declaration == null)
					return TypedExprId.NONE;
				declaration.methods;
			case TInstance(NominalKind.Enum, name, _):
				var declaration = session.declarations.enums.getById(name.symbol);
				if (declaration == null)
					return TypedExprId.NONE;
				declaration.methods;
			default:
				return TypedExprId.NONE;
		};
		if (methods != null
			&& !Lambda.exists(methods,
			method -> method.name == "toString" && !method.isStatic && method.arguments.length == 0))
			return TypedExprId.NONE;
		var inner = new Scope(scope);
		function hold(name:String, heldId:TypedExprId):{
			stmtId:compiler.types.TypedBody.TypedStmtId,
			localId:TypedExprId,
			temporary:TemporaryLocal
		} {
			var heldType = b.exprTypeAt(heldId);
			var temporary = session.numberedTemporary(name),
				binding = inner.define(temporary.name, heldType, span, true, null, false, null, temporary);
			bodyTyper.bindCell(binding, heldType);
			return {
				stmtId: b.emitVarId(binding.local, heldId, span),
				localId: b.emitLocal(binding.local, heldType, span),
				temporary: temporary
			};
		}
		var whole = hold("__haxeon_string_held", valueId),
			present = nullable ? hold("__haxeon_string_present", b.emitCastId(whole.localId, abstractType,
				span)) : whole,
			callId =
				bodyTyper.coerceId(bodyTyper.typeExpressionId(AnnotatedExpression(PrivateAccess,
				MethodCall(TemporaryVariable(present.temporary,
				span), "toString", [], span), span), inner, TString), TString, "string conversion",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		if (!nullable) {
			var mark = b.markStmts();
			b.pushStmt(whole.stmtId);
			var start = b.commitStmts(mark);
			return b.emitBlockExpr(start, 1, callId, TString, span);
		}
		var absent = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), vt, span),
			isAbsent = b.emitBinary(KEqual, whole.localId, absent, TBool, span);
		var pMark = b.markStmts();
		b.pushStmt(present.stmtId);
		var pStart = b.commitStmts(pMark);
		var presentBlock = b.emitBlockExpr(pStart, 1, callId, TString, span);
		var cond = b.emitConditional(isAbsent, b.emitStringLiteral("null", TString, span), presentBlock, TString,
			span);
		var wMark = b.markStmts();
		b.pushStmt(whole.stmtId);
		var wStart = b.commitStmts(wMark);
		return b.emitBlockExpr(wStart, 1, cond, TString, span);
	}

	static function convertValueId(session:TypingSession, valueId:TypedExprId, bodyTyper:BodyTyping):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var vt = b.exprTypeAt(valueId);
		var span = b.exprSpanAt(valueId);
		if (vt.match(TInt | TBool)) {
			switch b.exprKindAt(valueId) {
				case KIntLiteral:
					return b.emitStringLiteral(Std.string(b.exprArg0At(valueId)), TString, span);
				case KBoolLiteral:
					return b.emitStringLiteral(b.exprArg0At(valueId) != 0 ? "true" : "false", TString, span);
				case KLocal | KCaptured | KField | KStaticField | KCall | KMethodCall | KClosureCall | KIndex | KMapGet
					| KArrayLength | KStringLength | KPostfixLocal | KCollectionCall:
				default:
					var constant = InlineConstantEvaluator.text(b.decodeExpr(valueId));
					if (constant != null)
						return b.emitStringLiteral(constant, TString, span);
			}
		}
		switch vt {
			case TMap(_, _) | TNullable(TMap(_, _)):
				var converted = declaredToStringId(session, valueId, bodyTyper, new Scope());
				if (converted == TypedExprId.NONE)
					throw new InternalError("Expected declaredToString for Map");
				return converted;
			default:
		}
		var named = nameId(session, b, valueId);
		if (named != TypedExprId.NONE)
			return named;
		if (EnumTextGenerator.prints(session, vt))
			return EnumTextGenerator.callId(session, b, valueId);
		if (isStringConvertible(session, vt))
			return bodyTyper.coerceId(valueId, TString, "string conversion",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		switch vt {
			// A Null<String> is the same reference as a String; conversion itself writes null as "null".
			case TNullable(inner) if (TypeRelations.equals(inner, TString)):
				return b.emitCastId(valueId, TString, span);
			default:
		}
		// A UInt64 prints unsigned; the 64 bits of one past 2^63 are a negative Int64.
		var unsignedText = switch vt {
			case TNativeScalar("u64"): {name: StdlibNames.VALUE_TEXT_OF_UNSIGNED, bits: TInt64};
			case TNullable(TNativeScalar("u64")): {
				name: StdlibNames.VALUE_TEXT_OF_NULLABLE_UNSIGNED,
				bits: TNullable(TInt64)
			};
			default: null;
		};
		if (unsignedText != null) {
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.VALUE_TEXT);
			var mark = b.markExprs();
			b.pushExpr(b.emitCastId(valueId, unsignedText.bits, span));
			var argStart = b.commitExprs(mark);
			return b.emitCallIds(unsignedText.name, argStart, 1, TString, span);
		}
		var dynamicValueId = bodyTyper.coerceId(valueId, TDynamic, "string conversion",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		var mark = b.markExprs();
		b.pushExpr(dynamicValueId);
		var argStart = b.commitExprs(mark);
		if (TypeRelations.equals(vt, TFloat) || TypeRelations.equals(vt, TDynamic)) {
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.VALUE_TEXT);
			return b.emitCallIds(StdlibNames.VALUE_TEXT_OF, argStart, 1, TString, span);
		}
		return b.emitCallIds("__std_string", argStart, 1, TString, span);
	}

	static function enumAbstractNameOfId(session:TypingSession, b:TypedBodyBuilder, valueId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var owner = switch b.exprTypeAt(valueId) {
			case TAbstract(name, _, _): name;
			default: return TypedExprId.NONE;
		};
		var declaration = session.enumAbstractDecls.getById(owner.symbol);
		if (declaration == null)
			return TypedExprId.NONE;
		if (FlagsGenerator.conforms(session, declaration)) {
			var mark = b.markExprs();
			b.pushExpr(valueId);
			var argStart = b.commitExprs(mark);
			return b.emitCallIds(FlagsGenerator.request(session, owner.name, "toString", span), argStart, 1, TString,
				span);
		}
		if (RawEnumGenerator.conforms(session, declaration)) {
			var mark = b.markExprs();
			b.pushExpr(valueId);
			var argStart = b.commitExprs(mark);
			return b.emitCallIds(RawEnumGenerator.request(session, owner.name, "toString", span), argStart, 1, TString,
				span);
		}
		return TypedExprId.NONE;
	}

	static function nameId(session:TypingSession, b:TypedBodyBuilder, valueId:TypedExprId):TypedExprId {
		var span = b.exprSpanAt(valueId);
		var vt = b.exprTypeAt(valueId);
		switch vt {
			case TNullable(inner = TAbstract(_, _, _)):
				var present = enumAbstractNameOfId(session, b, b.emitCastId(valueId, inner, span), span);
				if (present == TypedExprId.NONE)
					return TypedExprId.NONE;
				var absent = b.emitNullableWrapId(b.emitNullLiteral(TNull, span), vt, span),
					isAbsent = b.emitBinary(KEqual, valueId, absent, TBool, span);
				return b.emitConditional(isAbsent, b.emitStringLiteral("null", TString, span), present, TString, span);
			case TNullable(_):
				return TypedExprId.NONE;
			default:
				return enumAbstractNameOfId(session, b, valueId, span);
		}
	}

	/**
	 * `value.toString()` for a map, or a value of an abstract or an enum that declares an instance `toString` taking no
	 * arguments, or null. A nullable value is held once and tested for null first. The call is made only where the type is the static
	 * one, as Haxe does for an abstract: a value converted through a type parameter or `Dynamic` prints its underlying
	 * value, and an enum value its case.
	 */
	static function declaredToString(session:TypingSession, value:TypedExpression, bodyTyper:BodyTyping,
			scope:Scope):Null<TypedExpression> {
		var span = value.span, nullable = false, abstractType = value.type;
		switch value.type {
			case TNullable(inner = TAbstract(_, _, _) | TInstance(NominalKind.Enum, _, _) | TMap(_, _)):
				nullable = true;
				abstractType = inner;
			default:
		}
		var methods = switch abstractType {
			case TMap(_, _): null;
			case TAbstract(name, _, _):
				var declaration = session.declarations.abstracts.getById(name.symbol);
				if (declaration == null)
					return null;
				declaration.methods;
			case TInstance(NominalKind.Enum, name, _):
				var declaration = session.declarations.enums.getById(name.symbol);
				if (declaration == null)
					return null;
				declaration.methods;
			default:
				return null;
		};
		if (methods != null
			&& !Lambda.exists(methods,
			method -> method.name == "toString" && !method.isStatic && method.arguments.length == 0))
			return null;
		var inner = new Scope(scope);
		function hold(name:String, held:TypedExpression):{
			statement:compiler.types.TypedAst.TypedStatement,
			local:TypedExpression,
			temporary:TemporaryLocal
		} {
			var temporary = session.numberedTemporary(name),
				binding = inner.define(temporary.name, held.type, span, true, null, false, null, temporary);
			bodyTyper.bindCell(binding, held.type);
			return {
				statement: TVar(binding.local, held, span),
				local: new TypedExpression(TLocal(binding.local), held.type, span),
				temporary: temporary
			};
		}
		var whole = hold("__haxeon_string_held", value),
			present = nullable ? hold("__haxeon_string_present", new TypedExpression(TCast(whole.local), abstractType,
				span)) : whole,
			call =
				bodyTyper.coerce(bodyTyper.typeExpression(AnnotatedExpression(PrivateAccess,
				MethodCall(TemporaryVariable(present.temporary,
				span), "toString", [], span), span), inner, TString), TString, "string conversion",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		if (!nullable)
			return new TypedExpression(TBlockExpression([whole.statement], call), TString, span);
		var absent = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), value.type,
			span),
			isAbsent = new TypedExpression(TEqual(whole.local, absent), TBool, span);
		return new TypedExpression(TBlockExpression([whole.statement],
			new TypedExpression(TConditional(isAbsent, new TypedExpression(TStringLiteral("null"), TString, span),
			new TypedExpression(TBlockExpression([present.statement], call), TString, span)), TString, span)),
			TString, span);
	}

	/** `value`, whose type mentions no type parameter, as a String. */
	public static function convertValue(session:TypingSession, value:TypedExpression,
			bodyTyper:BodyTyping):TypedExpression {
		var constant = InlineConstantEvaluator.text(value);
		if (constant != null)
			return new TypedExpression(TStringLiteral(constant), TString, value.span);
		switch value.type {
			case TMap(_, _) | TNullable(TMap(_, _)):
				var converted = declaredToString(session, value, bodyTyper, new Scope());
				if (converted == null)
					throw new InternalError("Expected declaredToString for Map");
				return converted;
			default:
		}
		var named = name(session, value);
		if (named != null)
			return named;
		if (EnumTextGenerator.prints(session, value.type))
			return EnumTextGenerator.call(session, value);
		if (isStringConvertible(session, value.type))
			return bodyTyper.coerce(value, TString, "string conversion", DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		switch value.type {
			// A Null<String> is the same reference as a String; conversion itself writes null as "null".
			case TNullable(inner) if (TypeRelations.equals(inner, TString)):
				return new TypedExpression(TCast(value), TString, value.span);
			default:
		}
		// A UInt64 prints unsigned; the 64 bits of one past 2^63 are a negative Int64.
		var unsignedText = switch value.type {
			case TNativeScalar("u64"): {name: StdlibNames.VALUE_TEXT_OF_UNSIGNED, bits: TInt64};
			case TNullable(TNativeScalar("u64")): {
				name: StdlibNames.VALUE_TEXT_OF_NULLABLE_UNSIGNED,
				bits: TNullable(TInt64)
			};
			default: null;
		};
		if (unsignedText != null) {
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.VALUE_TEXT);
			return new TypedExpression(TCall(unsignedText.name, [
				new TypedExpression(TCast(value), unsignedText.bits, value.span)
			]), TString, value.span);
		}
		var dynamicValue = bodyTyper.coerce(value, TDynamic, "string conversion",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		if (TypeRelations.equals(value.type, TFloat) || TypeRelations.equals(value.type, TDynamic)) {
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.VALUE_TEXT);
			return new TypedExpression(TCall(StdlibNames.VALUE_TEXT_OF, [dynamicValue]), TString, value.span);
		}
		return new TypedExpression(TCall("__std_string", [dynamicValue]), TString, value.span);
	}

	/** The name of a naming enum abstract value, or `null` for a nullable one that holds none; null for other types. */
	static function name(session:TypingSession, value:TypedExpression):Null<TypedExpression> {
		var span = value.span;
		switch value.type {
			case TNullable(inner = TAbstract(_, _, _)):
				var present = EnumAbstractValues.nameOf(session, new TypedExpression(TCast(value), inner, span), span);
				if (present == null)
					return null;
				var absent = new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)),
					value.type, span),
					isAbsent = new TypedExpression(TEqual(value, absent), TBool, span);
				return new TypedExpression(TConditional(isAbsent,
					new TypedExpression(TStringLiteral("null"), TString, span), present), TString, span);
			case TNullable(_):
				return null;
			default:
				return EnumAbstractValues.nameOf(session, value, span);
		}
	}
}
