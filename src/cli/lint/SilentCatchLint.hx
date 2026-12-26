package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.formatter.FormatScanner;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenKind;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Token.TokenKind;

/** One empty error-swallowing `catch (...) {}` clause found by opt-in rule `silent-catch`. */
typedef SilentCatch = {
	final start:Int;
}

/**
 * Opt-in syntax/AST lint rule `silent-catch`: flags empty `catch (...) {}` blocks that silently swallow exceptions.
 *
 * Excludes:
 * - Single best-effort cleanup calls in the `try` body (`.close()`, `.dispose()`, `.release()`, `.delete()`,
 *   `.remove()`, `.cancel()`, `.abort()`, `.stop()`, `.destroy()`).
 * - Empty `catch` blocks containing an explanatory comment (`// ...` or `/* ... * /`) or `#if` directive.
 * - `try ... catch (...) {}` in expression position where `{}` is an empty object literal value.
 */
class SilentCatchLint {
	static final CLEANUP_METHODS = [
		"close",
		"dispose",
		"release",
		"delete",
		"remove",
		"cancel",
		"abort",
		"stop",
		"destroy"
	];

	final file:SourceFile;
	var allTokens:Null<Array<FormatToken>>;
	final findings:Array<SilentCatch> = [];

	function new(file:SourceFile, ?allTokens:Array<FormatToken>) {
		this.file = file;
		this.allTokens = allTokens;
	}

	public static function find(path:String, source:String):Array<SilentCatch> {
		var file = new SourceFile(path, source);
		var program = UnwrapInTryLint.parseProgram(file);
		return program == null ? [] : findInProgram(file, program);
	}

	public static function findInProgram(file:SourceFile, program:AstProgram,
			?allTokens:Array<FormatToken>):Array<SilentCatch> {
		var walker = new SilentCatchLint(file, allTokens);
		for (fn in UnwrapInTryLint.functionsOf(program)) {
			for (arg in fn.arguments)
				if (arg.defaultValue != null)
					walker.walkExpr(arg.defaultValue);
			walker.walkStatements(fn.body.decode());
		}
		for (init in UnwrapInTryLint.initializersOf(program))
			walker.walkExpr(init);
		return walker.findings;
	}

	function tokens():Array<FormatToken> {
		if (allTokens == null)
			allTokens = new FormatScanner(file).scan();
		return allTokens;
	}

	function walkStatements(stmts:Array<AstStatement>):Void {
		for (stmt in stmts)
			walkStmt(stmt);
	}

	function walkStmt(stmt:AstStatement):Void {
		switch stmt {
			case AnnotatedStatement(_, inner, _):
				walkStmt(inner);
			case VarDeclaration(_, _, init, _, _) | ScopedDeclaration(_, _, init, _, _)
				| TemporaryDeclaration(_, _, init, _):
				walkExpr(init);
			case Assignment(_, expr, _, _, _) | TemporaryAssignment(_, expr, _) | DeclaredAssignment(_, _, expr, _):
				walkExpr(expr);
			case IndexAssignment(arr, idx, expr, _):
				walkExpr(arr);
				walkExpr(idx);
				walkExpr(expr);
			case FieldAssignment(obj, _, expr, _):
				walkExpr(obj);
				walkExpr(expr);
			case Return(expr, _) | Throw(expr, _) | Expression(expr, _):
				walkExpr(expr);
			case Defer(body, _):
				walkStatements(body);
			case Try(tryBranch, catches, _):
				walkStatements(tryBranch);
				var cleanupTry = isSingleCleanupCall(tryBranch);
				for (clause in catches) {
					if (clause.statements.length > 0) {
						walkStatements(clause.statements);
					} else if (!cleanupTry && !hasCommentOrDirectiveInCatchBody(clause.span)) {
						findings.push({start: clause.span.start});
					}
				}
			case If(cond, thenBranch, elseBranch, _):
				walkExpr(cond);
				walkStatements(thenBranch);
				walkStatements(elseBranch);
			case While(cond, body, _):
				walkExpr(cond);
				walkStatements(body);
			case DoWhile(body, cond, _):
				walkStatements(body);
				walkExpr(cond);
			case ForIn(_, _, iterable, body, _, _, _):
				walkExpr(iterable);
				walkStatements(body);
			case Switch(expr, cases, defaultBranch, _, _):
				walkExpr(expr);
				for (c in cases) {
					for (p in c.patterns)
						walkExpr(p);
					if (c.guard != null)
						walkExpr(c.guard);
					walkStatements(c.statements);
				}
				walkStatements(defaultBranch);
			case ErrorStatement(_) | UninitializedDeclaration(_, _, _, _) | ReturnVoid(_) | Break(_) | Continue(_)
				| Increment(_, _, _, _):
		}
	}

	function walkExpr(expr:AstExpression):Void {
		switch expr {
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _)
				| IsType(obj, _, _) | SafeCast(obj, _, _) | TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _)
				| PostfixIncrement(obj, _, _) | Capture(_, obj, _):
				walkExpr(obj);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | Equal(l, r, _) | NotEqual(l, r, _) | And(l, r, _) | Or(l, r, _)
				| Range(l, r, _) | Index(l, r, _) | Extractor(l, r, _):
				walkExpr(l);
				walkExpr(r);
			case Conditional(c, t, f, _):
				walkExpr(c);
				walkExpr(t);
				walkExpr(f);
			case BlockExpression(stmts, res, _):
				walkStatements(stmts);
				walkExpr(res);
			case SwitchExpression(subject, cases, defaultExpr, _):
				walkExpr(subject);
				for (c in cases) {
					for (p in c.patterns)
						walkExpr(p);
					if (c.guard != null)
						walkExpr(c.guard);
					walkExpr(c.result);
				}
				if (defaultExpr != null)
					walkExpr(defaultExpr);
			case ObjectLiteral(fields, _):
				for (f in fields)
					walkExpr(f.value);
			case ArrayLiteral(values, _):
				for (v in values)
					walkExpr(v);
			case MapLiteral(entries, _):
				for (e in entries) {
					walkExpr(e.key);
					walkExpr(e.value);
				}
			case ArrayComprehension(_, _, iter, cond, val, _, _, _, _):
				walkExpr(iter);
				if (cond != null)
					walkExpr(cond);
				walkExpr(val);
			case MapComprehension(_, _, iter, cond, key, val, _, _, _):
				walkExpr(iter);
				if (cond != null)
					walkExpr(cond);
				walkExpr(key);
				walkExpr(val);
			case Call(_, args, _) | New(_, args, _) | NewGeneric(_, _, args, _):
				for (a in args)
					walkExpr(a);
			case ClosureCall(callee, args, _):
				walkExpr(callee);
				for (a in args)
					walkExpr(a);
			case MethodCall(obj, _, args, _):
				walkExpr(obj);
				for (a in args)
					walkExpr(a);
			case GenericCall(inner, _, _):
				walkExpr(inner);
			case ObjectInitializer(target, fields, _):
				walkExpr(target);
				for (f in fields)
					walkExpr(f.value);
			case NewArray(_, len, _):
				walkExpr(len);
			case AssignmentValue(stmt, _):
				walkStmt(stmt);
			case Lambda(args, stmts, _, _, _, _, _, _):
				for (arg in args)
					if (arg.defaultValue != null)
						walkExpr(arg.defaultValue);
				walkStatements(stmts);
			case IntegerLiteral(_, _) | HexBitsLiteral(_, _) | Int64Literal(_, _) | FloatLiteral(_, _)
				| QuantityLiteral(_, _, _)
				| StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Unreachable(_) | EmptyExpression(_)
				| ErrorExpression(_) | Variable(_, _, _) | TemporaryVariable(_, _) | DeclaredVariable(_, _, _)
				| DefaultArgument(_) | BreakExpression(_) | ContinueExpression(_) | NativeLayoutQuery(_, _, _, _)
				| KeyPathLiteral(_, _, _) | NewMap(_, _, _):
		}
	}

	/** Whether `tryBranch` consists solely of a single best-effort cleanup call (e.g. `h.close()`, `h?.close()`, `Files.delete(p)`). */
	static function isSingleCleanupCall(tryBranch:Array<AstStatement>):Bool {
		if (tryBranch.length != 1)
			return false;
		var stmt = unwrapAnnotated(tryBranch[0]);
		return switch stmt {
			case Expression(expr, _):
				isCleanupCallExpr(expr);
			default:
				false;
		};
	}

	static function unwrapAnnotated(stmt:AstStatement):AstStatement {
		var current = stmt;
		while (true)
			switch current {
				case AnnotatedStatement(_, inner, _):
					current = inner;
				default:
					return current;
			}
	}

	static function isCleanupCallExpr(expr:AstExpression):Bool
		return switch expr {
			case AnnotatedExpression(_, inner, _):
				isCleanupCallExpr(inner);
			case MethodCall(_, name, _, _):
				CLEANUP_METHODS.indexOf(name) >= 0;
			case Call(name, _, _):
				var dot = name.lastIndexOf(".");
				var leaf = dot >= 0 ? name.substr(dot + 1) : name;
				CLEANUP_METHODS.indexOf(leaf) >= 0;
			case GenericCall(inner, _, _):
				isCleanupCallExpr(inner);
			case BlockExpression(stmts, res, _):
				if (stmts.length == 0)
					isCleanupCallExpr(res);
				else // Safe-navigation `h?.close()` lowers to a temp declaration + `tmp == null ? null : tmp.close()`.
					switch res {
						case Conditional(_, NullLiteral(_), whenFalse, _):
							isCleanupCallExpr(whenFalse);
						default:
							false;
					}
			default:
				false;
		};

	/**
	 * Whether the `{ ... }` body of a `catch` clause contains an explanatory comment (`// ...`, `/* ... * /`) or
	 * conditional compilation directive (`#if ...`), in which case it is intentionally non-silent.
	 */
	function hasCommentOrDirectiveInCatchBody(catchSpan:SourceSpan):Bool {
		var toks = tokens();
		// Advance past `catch (...)` header to locate the body's opening `{`.
		var parens = 0, seenHeaderClose = false, bodyStart = -1;
		for (token in toks) {
			if (token.end <= catchSpan.start)
				continue;
			if (token.start >= catchSpan.end)
				break;
			var k = FormatTokenTools.syntaxKind(token);
			if (!seenHeaderClose) {
				if (k == TokenKind.LeftParen)
					parens++;
				else if (k == TokenKind.RightParen) {
					parens--;
					if (parens == 0)
						seenHeaderClose = true;
				}
				continue;
			}
			if (bodyStart < 0) {
				if (k == TokenKind.LeftBrace) {
					bodyStart = token.end;
					continue;
				}
				// Comment between `)` and `{` or single-statement catch body.
				switch token.kind {
					case FormatTokenKind.LineComment | FormatTokenKind.BlockComment | FormatTokenKind.DocComment
						| FormatTokenKind.Directive | FormatTokenKind.FormatterOff:
						return true;
					default:
				}
			} else {
				if (k == TokenKind.RightBrace)
					break;
				switch token.kind {
					case FormatTokenKind.LineComment | FormatTokenKind.BlockComment | FormatTokenKind.DocComment
						| FormatTokenKind.Directive | FormatTokenKind.FormatterOff:
						return true;
					default:
				}
			}
		}
		return false;
	}
}
