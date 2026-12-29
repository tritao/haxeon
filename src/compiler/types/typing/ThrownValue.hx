package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.ScopeMetadata;
import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;

/** The value a `throw` throws. */
class ThrownValue {
	/**
	 * A `throw` of `value` the compiler writes for a program (`ScopeMetadata.Generated`): it throws what HashLink's runtime
	 * throws, outside the error policy, so it is neither `W1010` nor a `throw-non-exception` finding.
	 */
	public static function generated(value:AstExpression, span:SourceSpan):AstExpression
		return AnnotatedExpression(Generated, ThrowExpression(value, span), span);

	/** `generated` as a statement. */
	public static function generatedStatement(value:AstExpression, span:SourceSpan):AstStatement
		return AnnotatedStatement(Generated, Throw(value, span), span);

	public static function ofId(session:TypingSession, bodyTyper:BodyTyping, b:TypedBodyBuilder, valueId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var valueType = b.exprTypeAt(valueId);
		session.nullSafety.checkThrowId(b, valueId, span);
		// In pure Haxeon (outside `compat = ["haxe"]`), throwing a String lowers directly to `new Exception(expr)`
		// at the throw site: real stack trace, no `ValueException` double-wrapping, and no `W1010` warning.
		// When a dependency requires `compat = ["haxe"]` (e.g. `haxeon-compiler`), pure-Haxeon packages in the
		// same build keep String-to-Exception lowering so they do not spuriously emit `W1010`.
		final compatThrow = session.env.compatHaxe
			&& (session.declarations.sourcePackages.isCompatHaxe(span.file.physicalPath) ?? true);
		if (!compatThrow && isString(valueType) && session.hasClass(StdlibNames.EXCEPTION)
			&& !inAbstractMethod(session) && session.currentContext.generatedDepth == 0) {
			var constructor = session.signatureOf(StdlibNames.EXCEPTION + ".new");
			if (constructor != null && constructor.arguments.length >= 1) {
				var declared = bodyTyper.argumentTypesOf(constructor),
					exceptionType = CompilerTypes.bareInstance(NominalKind.Class,
						DeclarationId.of(StdlibNames.EXCEPTION)),
					args:Array<TypedExprId> = [
						bodyTyper.coerceArgumentId(valueId, declared[0], StdlibNames.EXCEPTION + ".new", 1)
					];
				for (i in 1...declared.length)
					args.push(bodyTyper.coerceId(b.emitNullLiteral(TNull, span), declared[i],
						'default argument ${i + 1} to "${StdlibNames.EXCEPTION}.new"'));
				return b.emitNewIds(StdlibNames.EXCEPTION, true, b.commitExprIds(args), args.length, exceptionType,
					span);
			}
		}
		if (!isException(session, valueType) && !inAbstractMethod(session)
			&& session.currentContext.generatedDepth == 0) {
			var thrown = SemanticSignature.display(Monomorphs.follow(valueType));
			session.output.records.lintFacts().nonExceptionThrows.push({
				span: span,
				thrown: thrown,
				unit: session.currentContext.name
			});
			// Strict code only, as W1009: code that is not strict keeps to Haxe, where throwing any value is usual.
			if (session.nullSafety.isStrictContext())
				session.warn(new Diagnostic(DiagnosticCode.THROW_NON_EXCEPTION,
					'Throwing a non-Exception value ($thrown); throw an Exception subclass instead (or use Result for expected failures)',
					span, Warning));
		}
		return TypeRelations.equals(valueType, TNull) ? bodyTyper.coerceId(valueId, TDynamic, "thrown value",
			DiagnosticCode.COVERAGE_THROW_OR_EXTERN) : valueId;
	}

	/** Whether `type` is statically a non-nullable `String`. */
	static function isString(type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TString: true;
			default: false;
		};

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
