package compiler.types.typing.enums;

import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstEnumAbstractValue;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.InlineConstantEvaluator;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.Scope;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.MemberAccess;
import compiler.types.typing.TypingSession;

/** Constants keep their abstract identity; only declaration initializers read their raw storage. */
@:access(compiler.types.typing.BodyTyper)
@:nullSafety(Strict)
class EnumAbstractValues {
	public static function switchable(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TAbstract(name, _, representation) if (session.enumAbstractDecls.existsById(name.symbol)):
				switch representation {
					case TInt, TString: true;
					default: false;
				};
			default: false;
		};

	public static function raw(typer:BodyTyper, declaration:AstAbstract,
			value:AstEnumAbstractValue):TypedExpression {
		var session = typer.session,
			key = declaration.name + "." + value.name,
			known = session.constants.enumAbstractConstants.get(key);
		if (known != null)
			return known;
		if (session.constants.enumAbstractConstantsInProgress.exists(key))
			BodyTyper.fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Cyclic enum abstract constant "$key"', value.span);
		session.constants.enumAbstractConstantsInProgress.set(key, true);
		var previous = session.constants.enumAbstractConstantOwner;
		session.constants.enumAbstractConstantOwner = declaration.name;
		try {
			var storage = typer.lowerType(declaration.underlying, declaration.span);
			// The initializer is the abstract's own code, typed where a value is first used, which may be another class.
			var expression = MemberAccess.allowed(session,
				() -> typer.coerce(typer.typeExpression(value.value, new Scope(),
				storage), storage, 'enum abstract value "$key"', DiagnosticCode.ASSIGNMENT_OR_BINDING));
			session.constants.enumAbstractConstantOwner = previous;
			session.constants.enumAbstractConstantsInProgress.remove(key);
			session.constants.enumAbstractConstants.set(key, expression);
			return expression;
		} catch (error:haxe.Exception) {
			session.constants.enumAbstractConstantOwner = previous;
			session.constants.enumAbstractConstantsInProgress.remove(key);
			throw error;
		}
	}

	/** The value at a use site: the cached constant, typed as the abstract and located at `span`, where it is used. */
	public static function typed(typer:BodyTyper, declaration:AstAbstract, value:AstEnumAbstractValue,
			span:SourceSpan):TypedExpression {
		typer.recordEnumAbstractValue(declaration.name);
		var expression = InlineConstantEvaluator.locatedAt(raw(typer, declaration, value), span);
		return typer.session.constants.enumAbstractConstantOwner == declaration.name
			? new TypedExpression(expression.expression,
			expression.type,
			span) : new TypedExpression(TAbiCast(expression),
			TAbstract(DeclarationId.of(declaration.name), [], expression.type), span);
	}

	/** Columnar version of `typed`. */
	public static function typedId(typer:BodyTyper, b:TypedBodyBuilder, declaration:AstAbstract,
			value:AstEnumAbstractValue, span:SourceSpan):TypedExprId {
		typer.recordEnumAbstractValue(declaration.name);
		var expression = InlineConstantEvaluator.locatedAt(raw(typer, declaration, value), span),
			rawId = b.encodeExpr(expression);
		return typer.session.constants.enumAbstractConstantOwner == declaration.name
			? rawId : b.emitAbiCastId(rawId, TAbstract(DeclarationId.of(declaration.name), [], expression.type), span);
	}
}
