package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstStmtId;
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
		var body = constructor.body,
			resultName = uniqueResultName(constructor),
			statements = [UninitializedDeclaration(resultName, representation, constructor.span, constructor.span)];
		for (statement in body.decode())
			statements.push(rewriteStatement(statement, resultName));
		if (!alwaysExitsBody(body, body.rootStart, body.rootCount))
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
		var body = constructor.body;
		collectDeclarationsBody(body, body.rootStart, body.rootCount, used);
		var name = RESULT_PREFIX, suffix = 0;
		while (used.exists(name)) {
			suffix++;
			name = '$' + 'abstract-constructor-result-$suffix';
		}
		return name;
	}

	static function collectDeclarationsBody(body:AstBody, start:Int, count:Int, used:Map<String, Bool>):Void
		for (i in 0...count)
			collectDeclarationStmt(body, body.poolAt(start + i), used);

	static function collectDeclarationStmt(body:AstBody, id:AstStmtId, used:Map<String, Bool>):Void
		switch body.stmtKindAt(id) {
			case SAnnotatedStatement:
				collectDeclarationStmt(body, body.stmtArg1At(id), used);
			case SUninitializedDeclaration | SVarDeclaration:
				used.set(body.strings[body.stmtArg0At(id)], true);
			case SIf:
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0) {
					collectDeclarationsBody(body, body.stmtArg1At(id), arg2, used);
				} else {
					var meta = body.stmtArg1At(id);
					collectDeclarationsBody(body, body.poolAt(meta), body.poolAt(meta + 1), used);
					collectDeclarationsBody(body, body.poolAt(meta + 2), body.poolAt(meta + 3), used);
				}
			case SWhile | SDoWhile:
				collectDeclarationsBody(body, body.stmtArg1At(id), body.stmtArg2At(id), used);
			case SForIn:
				var meta = body.stmtArg1At(id);
				collectDeclarationsBody(body, body.poolAt(meta + 4), body.poolAt(meta + 5), used);
			case STry:
				collectDeclarationsBody(body, body.stmtArg0At(id), body.stmtArg1At(id), used);
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (j in 0...cCount) {
							var entry = catchTable[cStart + j];
							collectDeclarationsBody(body, entry.stmtsStart, entry.stmtsCount, used);
						}
				}
			case SSwitch:
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (j in 0...cCount) {
						var entry = caseTable[cStart + j];
						collectDeclarationsBody(body, entry.stmtsStart, entry.stmtsCount, used);
					}
				collectDeclarationsBody(body, body.poolAt(meta + 2), body.poolAt(meta + 3), used);
			default:
		}

	static function alwaysExitsBody(body:AstBody, start:Int, count:Int):Bool {
		for (i in 0...count)
			if (statementAlwaysExitsBody(body, body.poolAt(start + i)))
				return true;
		return false;
	}

	static function statementAlwaysExitsBody(body:AstBody, id:AstStmtId):Bool
		return switch body.stmtKindAt(id) {
			case SAnnotatedStatement: statementAlwaysExitsBody(body, body.stmtArg1At(id));
			case SReturn | SReturnVoid | SThrow: true;
			case SIf:
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0)
					false;
				else {
					var meta = body.stmtArg1At(id);
					var noCount = body.poolAt(meta + 3);
					noCount > 0 && alwaysExitsBody(body, body.poolAt(meta), body.poolAt(meta + 1))
						&& alwaysExitsBody(body, body.poolAt(meta + 2), noCount);
				}
			case STry:
				var exits = alwaysExitsBody(body, body.stmtArg0At(id), body.stmtArg1At(id));
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (j in 0...cCount) {
							var entry = catchTable[cStart + j];
							if (!alwaysExitsBody(body, entry.stmtsStart, entry.stmtsCount))
								exits = false;
						}
				}
				exits;
			case SSwitch:
				var meta = body.stmtArg1At(id);
				var hasDefault = body.stmtArg2At(id) != 0;
				var exits = hasDefault && alwaysExitsBody(body, body.poolAt(meta + 2), body.poolAt(meta + 3));
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (j in 0...cCount) {
						var entry = caseTable[cStart + j];
						if (!alwaysExitsBody(body, entry.stmtsStart, entry.stmtsCount))
							exits = false;
					}
				exits;
			default: false;
		};
}
