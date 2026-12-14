package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.syntax.AstBody;
import compiler.syntax.Ast.AstCatch;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstSwitchCase;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstFunctions;

/** Recasts an abstract constructor as an ordinary function returning its representation. */
@:nullSafety(Strict)
class AbstractConstructorNormalizer {
	public static final RESULT_PREFIX = '$' + 'abstract-constructor-result';

	public static function normalize(constructor:AstFunction, representation:AstType):AstFunction {
		var resultName = uniqueResultName(constructor),
			statements = [UninitializedDeclaration(resultName, representation, constructor.span, constructor.span)];
		for (statement in constructor.body.decode())
			statements.push(rewriteStatement(statement, resultName));
		if (!alwaysExits(constructor.body.decode()))
			statements.push(Return(Variable(resultName, constructor.span), constructor.span));
		return AstFunctions.copy(constructor, constructor.name, true, constructor.metadata,
			constructor.typeParameters == null ? [] : constructor.typeParameters, constructor.typeConstraints,
			constructor.arguments, representation,
			AstBody.encode(statements), constructor.span);
	}

	/**
	 * `error`, which typing the normalized constructor `constructorName` failed with, in the constructor's own terms: its result
	 * local is `this`.
	 */
	public static function constructorError(error:CompileError, constructorName:String):CompileError {
		var diagnostic = error.diagnostic, message = diagnostic.message;
		if (StringTools.startsWith(message, 'Type mismatch for local "' + RESULT_PREFIX))
			return new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
				'Type mismatch for abstract constructor "$constructorName"',
				diagnostic.span));
		if (StringTools.startsWith(message, 'Local "' + RESULT_PREFIX)
			&& message.indexOf("may be used before assignment") >= 0)
			return new CompileError(new Diagnostic(DiagnosticCode.DEFINITE_ASSIGNMENT,
				'Abstract constructor "$constructorName" does not initialize this on every path', diagnostic.span));
		return error;
	}

	static function rewriteStatement(statement:AstStatement, resultName:String):AstStatement
		return switch statement {
			case AnnotatedStatement(metadata, inner, span): AnnotatedStatement(metadata,
				rewriteStatement(inner, resultName), span);
			case Assignment("this", expression, span): Assignment(resultName, expression, span);
			case Return(_, span): throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
				"Abstract constructors cannot return a value", span));
			case ReturnVoid(span): Return(Variable(resultName, span), span);
			case If(predicate, yes, no, span):
				If(predicate, rewriteStatements(yes, resultName), rewriteStatements(no, resultName), span);
			case While(predicate, body, span): While(predicate, rewriteStatements(body, resultName), span);
			case DoWhile(body, predicate, span): DoWhile(rewriteStatements(body, resultName), predicate, span);
			case ForIn(key, value, iterable, body, span, keySpan, valueSpan): ForIn(key, value, iterable,
				rewriteStatements(body, resultName), span, keySpan, valueSpan);
			case Try(body, catches, span):
				Try(rewriteStatements(body, resultName), [for (entry in catches) rewriteCatch(entry, resultName)],
					span);
			case Switch(expression, cases, fallback, hasDefault, span):
				Switch(expression, [for (entry in cases) rewriteCase(entry, resultName)],
					rewriteStatements(fallback, resultName), hasDefault, span);
			default: statement;
		};

	static function rewriteStatements(statements:Array<AstStatement>, resultName:String):Array<AstStatement>
		return [for (statement in statements) rewriteStatement(statement, resultName)];

	static function rewriteCatch(entry:AstCatch, resultName:String):AstCatch
		return {
			name: entry.name,
			nameSpan: entry.nameSpan,
			type: entry.type,
			statements: rewriteStatements(entry.statements, resultName),
			span: entry.span
		};

	static function rewriteCase(entry:AstSwitchCase, resultName:String):AstSwitchCase
		return {
			patterns: entry.patterns,
			guard: entry.guard,
			statements: rewriteStatements(entry.statements, resultName),
			span: entry.span
		};

	static function uniqueResultName(constructor:AstFunction):String {
		var used:Map<String, Bool> = [];
		for (argument in constructor.arguments)
			used.set(argument.name, true);
		collectDeclarations(constructor.body.decode(), used);
		var name = RESULT_PREFIX, suffix = 0;
		while (used.exists(name)) {
			suffix++;
			name = '$' + 'abstract-constructor-result-$suffix';
		}
		return name;
	}

	static function collectDeclarations(statements:Array<AstStatement>, used:Map<String, Bool>):Void
		for (statement in statements)
			switch statement {
				case AnnotatedStatement(_, inner, _):
					collectDeclarations([inner], used);
				case UninitializedDeclaration(name, _, _, _), VarDeclaration(name, _, _, _, _):
					used.set(name, true);
				case If(_, yes, no, _):
					collectDeclarations(yes, used);
					collectDeclarations(no, used);
				case While(_, body, _), DoWhile(body, _, _), ForIn(_, _, _, body, _, _, _):
					collectDeclarations(body, used);
				case Try(body, catches, _):
					collectDeclarations(body, used);
					for (entry in catches)
						collectDeclarations(entry.statements, used);
				case Switch(_, cases, fallback, _, _):
					for (entry in cases)
						collectDeclarations(entry.statements, used);
					collectDeclarations(fallback, used);
				default:
			}

	static function alwaysExits(statements:Array<AstStatement>):Bool {
		for (statement in statements)
			if (statementAlwaysExits(statement))
				return true;
		return false;
	}

	static function statementAlwaysExits(statement:AstStatement):Bool
		return switch statement {
			case AnnotatedStatement(_, inner, _): statementAlwaysExits(inner);
			case Return(_, _), ReturnVoid(_), Throw(_, _): true;
			case If(_, yes, no, _): no.length > 0 && alwaysExits(yes) && alwaysExits(no);
			case Try(body, catches, _):
				var exits = alwaysExits(body);
				for (entry in catches)
					if (!alwaysExits(entry.statements))
						exits = false;
				exits;
			case Switch(_, cases, fallback, hasDefault, _):
				var exits = hasDefault && alwaysExits(fallback);
				for (entry in cases)
					if (!alwaysExits(entry.statements))
						exits = false;
				exits;
			default: false;
		};
}
