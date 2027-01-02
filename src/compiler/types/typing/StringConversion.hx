package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.types.InlineConstantEvaluator;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.analysis.Scope;
import compiler.types.typing.enums.EnumTextGenerator;
import compiler.types.typing.enums.RawEnumGenerator;
import compiler.types.typing.generators.FlagsGenerator;
import runtime.ValueText;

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
class StringConversion {
	/** Whether a value of `type` is a String or converts to one implicitly. */
	public static function isStringConvertible(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TString: true;
			case TAbstract(_, _, _): session.relations.isAssignable(type, TString);
			default: false;
		};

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
			&& !methods.any(method -> method.name == "toString" && !method.isStatic && method.arguments.length == 0))
			return TypedExprId.NONE;
		var inner = Scope.open(scope);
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

	public static function convertValueId(session:TypingSession, valueId:TypedExprId,
			bodyTyper:BodyTyping):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var vt = b.exprTypeAt(valueId);
		var span = b.exprSpanAt(valueId);
		if (vt.match(TInt | TBool)) {
			switch b.exprKindAt(valueId) {
				case KIntLiteral:
					return b.emitStringLiteral(ValueText.of(b.exprArg0At(valueId)), TString, span);
				case KBoolLiteral:
					return b.emitStringLiteral(b.exprArg0At(valueId) != 0 ? "true" : "false", TString, span);
				case KLocal | KCaptured | KField | KStaticField | KCall | KMethodCall | KClosureCall | KIndex | KMapGet
					| KArrayLength | KStringLength | KPostfixLocal | KCollectionCall:
				default:
					var constant = InlineConstantEvaluator.textId(b, valueId);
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
			case TQuantity(_):
				valueId = b.emitCastId(valueId, TFloat, span);
				vt = TFloat;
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
		var nullableScalarText = switch vt {
			case TNullable(TInt): StdlibNames.VALUE_TEXT_OF_NULLABLE_INT;
			case TNullable(TInt64): StdlibNames.VALUE_TEXT_OF_NULLABLE_INT64;
			case TNullable(TFloat): StdlibNames.VALUE_TEXT_OF_NULLABLE_FLOAT;
			case TNullable(TBool): StdlibNames.VALUE_TEXT_OF_NULLABLE_BOOL;
			default: null;
		};
		if (nullableScalarText != null) {
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.VALUE_TEXT);
			var mark = b.markExprs();
			b.pushExpr(valueId);
			var argStart = b.commitExprs(mark);
			return b.emitCallIds(nullableScalarText, argStart, 1, TString, span);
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
}
