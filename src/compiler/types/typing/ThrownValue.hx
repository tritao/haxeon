package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.semantic.SemanticSignature;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;

/** The value a `throw` throws. */
@:nullSafety(Strict)
class ThrownValue {
	public static function ofId(session:TypingSession, bodyTyper:BodyTyping, b:TypedBodyBuilder, valueId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var valueType = b.exprTypeAt(valueId);
		session.nullSafety.checkThrowId(b, valueId, span);
		if (!isException(session, valueType) && !inAbstractMethod(session))
			session.output.records.lintFacts().nonExceptionThrows.push({
				span: span,
				thrown: SemanticSignature.display(Monomorphs.follow(valueType)),
				unit: session.currentContext.name
			});
		return TypeRelations.equals(valueType, TNull) ? bodyTyper.coerceId(valueId, TDynamic, "thrown value",
			DiagnosticCode.COVERAGE_THROW_OR_EXTERN) : valueId;
	}
	/**
	 * `value` as `throw` at `span` throws it: `throw null` throws a null Dynamic, as in Haxe, where a catch of Dynamic (or Any) binds
	 * null, a catch of Exception a ValueException of null, and a catch of any other type lets it through. A value whose static
	 * type is not Exception or a subclass of it is recorded in the unit's lint facts (`UnitRecords.nonExceptionThrows`), which
	 * `haxeon lint --only throw-non-exception` reports.
	 */
	public static function of(session:TypingSession, bodyTyper:BodyTyping, value:TypedExpression,
			span:SourceSpan):TypedExpression {
		session.nullSafety.checkThrow(value, span);
		if (!isException(session, value.type) && !inAbstractMethod(session))
			session.output.records.lintFacts().nonExceptionThrows.push({
				span: span,
				thrown: SemanticSignature.display(Monomorphs.follow(value.type)),
				unit: session.currentContext.name
			});
		return TypeRelations.equals(value.type, TNull) ? bodyTyper.coerce(value, TDynamic, "thrown value",
			DiagnosticCode.COVERAGE_THROW_OR_EXTERN) : value;
	}

	/** Whether the body is an abstract method's, whose throw the parser wrote, not its author. */
	static function inAbstractMethod(session:TypingSession):Bool {
		var context = session.currentContext;
		var declared = context == null ? null : session.signatureOf(context.sourceFunctionName);
		return declared != null && declared.isAbstract == true;
	}

	/**
	 * Whether a value of `type` is statically Exception or a subclass of it, or never produced (a `throw` of a `throw`). A
	 * type variable nothing has filled yet is not: it settles to Dynamic or to what a later use gives it, which the throw does not see.
	 */
	static function isException(session:TypingSession, type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TNever: true;
			case TNullable(element): isException(session, element);
			case instance = TInstance(_, _, _): session.declarations.inheritance.project(instance,
				StdlibNames.EXCEPTION) != null;
			default: false;
		};
}
