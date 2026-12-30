package lint;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import std.regex.Regex;
import std.text.TextCursor;

/** One manual unconditional cleanup-and-rethrow `try/catch` found by opt-in rule `catch-cleanup-defer`. */
typedef CatchCleanupDefer = {
	final start:Int;
	final preview:String;
}

/**
 * Opt-in syntax/AST lint rule `catch-cleanup-defer`: detects manual RAII cleanup-and-rethrow patterns where the exact
 * same cleanup statement(s) run unconditionally on both the success path and the error path (before `throw e;` of the
 * exact caught variable), which can be simplified with `defer`:
 *
 * Pattern A (cleanup immediately following `try/catch`):
 *   try { ... } catch (e:Exception) { handle.close(); throw e; }
 *   handle.close();
 *
 * Pattern B (cleanup at the tail of `try`, either right before `return` or at the end of `try`):
 *   try { ...; handle.close(); return result; } catch (e:Exception) { handle.close(); throw e; }
 *   try { ...; a.dispose(); b.dispose(); } catch (e:Exception) { a.dispose(); b.dispose(); throw e; }
 *
 * Error-only rollbacks (e.g. `try { ...; return resource; } catch (e) { resource.close(); throw e; }`) are NOT flagged
 * because cleanup does not run on the success path.
 */
class CatchCleanupDeferLint {
	static final CLEANUP_METHODS = [
		"close",
		"dispose",
		"release",
		"unlock",
		"delete",
		"remove",
		"destroy",
		"free",
		"cancel",
		"abort",
		"stop",
		"end",
		"finish",
		"pop",
		"restore",
		"reset",
		"unbind",
		"detach",
		"disconnect",
		"shutdown",
		"cleanup",
		"clear"
	];

	final file:SourceFile;
	final findings:Array<CatchCleanupDefer> = [];

	function new(file:SourceFile)
		this.file = file;

	public static function find(path:String, source:String):Array<CatchCleanupDefer> {
		var file = new SourceFile(path, source);
		var program = UnwrapInTryLint.parseProgram(file);
		return program == null ? [] : findInProgram(file, program);
	}

	public static function findInProgram(file:SourceFile, program:AstProgram):Array<CatchCleanupDefer> {
		var walker = new CatchCleanupDeferLint(file);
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

	function walkStatements(stmts:Array<AstStatement>):Void {
		for (i in 0...stmts.length) {
			var unwrapped = unwrapAnnotated(stmts[i]);
			switch unwrapped {
				case Try(tryBranch, catches, span):
					checkTry(stmts, i, tryBranch, catches, span);
				default:
			}
			walkStmt(stmts[i]);
		}
	}

	function checkTry(parentStmts:Array<AstStatement>, tryIdx:Int, tryBranch:Array<AstStatement>,
			catches:Array<compiler.syntax.Ast.AstCatch>, span:SourceSpan):Void {
		if (catches.length != 1)
			return;
		var clause = catches[0];
		if (clause.name == "_" || clause.statements.length < 2)
			return;
		// Catch block must end with `throw <caughtVar>;`.
		var lastCatch = unwrapAnnotated(clause.statements[clause.statements.length - 1]);
		switch lastCatch {
			case Throw(Variable(name, _, _), _) if (name == clause.name):
			default:
				return;
		}
		var cleanup = clause.statements.slice(0, clause.statements.length - 1);
		for (stmt in cleanup)
			if (!isCleanupStatement(stmt) || stmtMentionsVar(stmt, clause.name))
				return;

		var k = cleanup.length;
		var matched = false;

		// Pattern A: identical cleanup statements immediately follow `try/catch`, and `try` has no early exit jump.
		if (tryIdx + k < parentStmts.length
			&& stmtListsEqual(parentStmts.slice(tryIdx + 1, tryIdx + 1 + k), cleanup)
			&& !containsExitingJump(tryBranch, 0)) {
			matched = true;
		}

		// Pattern B1: identical cleanup statements immediately precede a final `return` in `try`, with no earlier jumps.
		if (!matched && tryBranch.length >= k + 1 && isReturnStmt(tryBranch[tryBranch.length - 1])
			&& stmtListsEqual(tryBranch.slice(tryBranch.length - 1 - k, tryBranch.length - 1), cleanup)
			&& !containsExitingJump(tryBranch.slice(0, tryBranch.length - 1 - k), 0)) {
			matched = true;
		}

		// Pattern B2: identical cleanup statements sit at the very end of `try`, with no earlier jumps.
		if (!matched && tryBranch.length >= k
			&& stmtListsEqual(tryBranch.slice(tryBranch.length - k, tryBranch.length), cleanup)
			&& !containsExitingJump(tryBranch.slice(0, tryBranch.length - k), 0)) {
			matched = true;
		}

		if (matched)
			findings.push({start: span.start, preview: previewCleanup(cleanup)});
	}

	function previewCleanup(cleanup:Array<AstStatement>):String {
		var span = stmtSpan(cleanup[0]);
		var text = file.slice(span.start, span.end).trim();
		text = Regex.compile("\\s+").unwrap().replace(text, " ");
		// The preview is cut by UTF-16 units, without splitting a code point.
		var cursor = new TextCursor(text), start = cursor.index(), cut = start, units = 0;
		while (!cursor.atEnd()) {
			units += cursor.advance() > 0xFFFF ? 2 : 1;
			if (units <= 45)
				cut = cursor.index();
		}
		if (units > 48)
			text = text.slice(start, cut) + "...";
		if (cleanup.length > 1)
			return text.endsWith(";") ? '$text ...' : '$text; ...';
		return text;
	}

	static function stmtSpan(stmt:AstStatement):SourceSpan
		return switch stmt {
			case AnnotatedStatement(_, _, s) | ErrorStatement(s) | UninitializedDeclaration(_, _, s, _)
				| VarDeclaration(_, _, _, s, _) | ScopedDeclaration(_, _, _, s, _) | Assignment(_, _, s, _, _)
				| TemporaryDeclaration(_, _, _, s) | TemporaryAssignment(_, _, s) | DeclaredAssignment(_, _, _, s)
				| IndexAssignment(_, _, _, s) | FieldAssignment(_, _, _, s) | Return(_, s) | ReturnVoid(s)
				| Throw(_, s) | Defer(_, s) | Try(_, _, s) | If(_, _, _, s) | While(_, _, s) | DoWhile(_, _, s)
				| ForIn(_, _, _, _, s, _, _) | Break(s) | Continue(s) | Switch(_, _, _, _, s) | Increment(_, _, s, _)
				| Expression(_, s):
				s;
		};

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

	static function isReturnStmt(stmt:AstStatement):Bool
		return switch unwrapAnnotated(stmt) {
			case Return(_, _) | ReturnVoid(_): true;
			default: false;
		};

	static function isCleanupStatement(stmt:AstStatement):Bool
		return switch unwrapAnnotated(stmt) {
			case Expression(expr, _):
				isCleanupCallExpr(expr);
			case If(_, thenBranch, elseBranch, _):
				elseBranch.length == 0 && thenBranch.length > 0 && allCleanupStatements(thenBranch);
			case ForIn(_, _, _, body, _, _, _):
				body.length > 0 && allCleanupStatements(body);
			case Try(tryBranch, catches, _):
				tryBranch.length > 0 && allCleanupStatements(tryBranch) && allEmptyCatches(catches);
			default:
				false;
		};

	static function allCleanupStatements(stmts:Array<AstStatement>):Bool {
		for (s in stmts)
			if (!isCleanupStatement(s))
				return false;
		return true;
	}

	static function allEmptyCatches(catches:Array<compiler.syntax.Ast.AstCatch>):Bool {
		for (c in catches)
			if (c.statements.length != 0)
				return false;
		return true;
	}

	static function isCleanupCallExpr(expr:AstExpression):Bool
		return switch expr {
			case AnnotatedExpression(_, inner, _):
				isCleanupCallExpr(inner);
			case MethodCall(_, name, _, _):
				CLEANUP_METHODS.indexOf(name) >= 0;
			case Call(name, _, _):
				var parts = name.splitOnceLast(".");
				var leaf = parts != null ? parts.after : name;
				CLEANUP_METHODS.indexOf(leaf) >= 0;
			case GenericCall(inner, _, _):
				isCleanupCallExpr(inner);
			case BlockExpression(stmts, res, _):
				if (stmts.length == 0)
					isCleanupCallExpr(res);
				else
					switch res {
						case Conditional(_, NullLiteral(_), whenFalse, _):
							isCleanupCallExpr(whenFalse);
						default:
							false;
					}
			default:
				false;
		};

	/** Whether `stmts` contains a `return`, or a `break`/`continue` that exits past `loopDepth == 0` (outside lambdas). */
	static function containsExitingJump(stmts:Array<AstStatement>, loopDepth:Int):Bool {
		for (stmt in stmts)
			if (stmtContainsExitingJump(stmt, loopDepth))
				return true;
		return false;
	}

	static function stmtContainsExitingJump(stmt:AstStatement, loopDepth:Int):Bool
		return switch stmt {
			case AnnotatedStatement(_, inner, _):
				stmtContainsExitingJump(inner, loopDepth);
			case Return(_, _) | ReturnVoid(_):
				true;
			case Break(_) | Continue(_):
				loopDepth == 0;
			case If(_, thenBranch, elseBranch, _):
				containsExitingJump(thenBranch, loopDepth) || containsExitingJump(elseBranch, loopDepth);
			case While(_, body, _) | DoWhile(body, _, _) | ForIn(_, _, _, body, _, _, _):
				containsExitingJump(body, loopDepth + 1);
			case Switch(_, cases, defaultBranch, _, _):
				var found = containsExitingJump(defaultBranch, loopDepth);
				if (!found)
					for (c in cases)
						if (containsExitingJump(c.statements, loopDepth)) {
							found = true;
							break;
						}
				found;
			case Try(tryBranch, catches, _):
				var found = containsExitingJump(tryBranch, loopDepth);
				if (!found)
					for (c in catches)
						if (containsExitingJump(c.statements, loopDepth)) {
							found = true;
							break;
						}
				found;
			case Defer(body, _):
				containsExitingJump(body, loopDepth);
			default:
				false;
		};

	static function stmtMentionsVar(stmt:AstStatement, name:String):Bool
		return switch stmt {
			case AnnotatedStatement(_, inner, _):
				stmtMentionsVar(inner, name);
			case VarDeclaration(_, _, init, _, _) | ScopedDeclaration(_, _, init, _, _)
				| TemporaryDeclaration(_, _, init, _):
				exprMentionsVar(init, name);
			case Assignment(target, expr, _, _, _):
				isVarOrRoot(target, name) || exprMentionsVar(expr, name);
			case TemporaryAssignment(_, expr, _) | DeclaredAssignment(_, _, expr, _) | Return(expr, _)
				| Throw(expr, _) | Expression(expr, _):
				exprMentionsVar(expr, name);
			case IndexAssignment(arr, idx, expr, _):
				exprMentionsVar(arr, name) || exprMentionsVar(idx, name) || exprMentionsVar(expr, name);
			case FieldAssignment(obj, _, expr, _):
				exprMentionsVar(obj, name) || exprMentionsVar(expr, name);
			case If(cond, thenBranch, elseBranch, _):
				exprMentionsVar(cond, name) || stmtsMentionVar(thenBranch, name) || stmtsMentionVar(elseBranch, name);
			case While(cond, body, _) | DoWhile(body, cond, _):
				exprMentionsVar(cond, name) || stmtsMentionVar(body, name);
			case ForIn(_, _, iter, body, _, _, _):
				exprMentionsVar(iter, name) || stmtsMentionVar(body, name);
			case Try(tryBranch, catches, _):
				stmtsMentionVar(tryBranch, name) || {
					var found = false;
					for (c in catches)
						if (c.name != name && stmtsMentionVar(c.statements, name)) {
							found = true;
							break;
						}
					found;
				};
			case Defer(body, _):
				stmtsMentionVar(body, name);
			case Switch(expr, cases, defaultBranch, _, _):
				exprMentionsVar(expr, name) || stmtsMentionVar(defaultBranch, name) || {
					var found = false;
					for (c in cases)
						if ((c.guard != null && exprMentionsVar(c.guard, name))
							|| stmtsMentionVar(c.statements, name)) {
							found = true;
							break;
						}
					found;
				};
			case Increment(target, _, _, _):
				isVarOrRoot(target, name);
			case ErrorStatement(_) | UninitializedDeclaration(_, _, _, _) | ReturnVoid(_) | Break(_) | Continue(_):
				false;
		};

	static function stmtsMentionVar(stmts:Array<AstStatement>, name:String):Bool {
		for (s in stmts)
			if (stmtMentionsVar(s, name))
				return true;
		return false;
	}

	static function isVarOrRoot(ident:String, name:String):Bool
		return ident == name || ident.startsWith(name + ".");

	static function exprMentionsVar(expr:AstExpression, name:String):Bool
		return switch expr {
			case Variable(v, _, _):
				isVarOrRoot(v, name);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _)
				| IsType(obj, _, _) | SafeCast(obj, _, _) | TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _)
				| PostfixIncrement(obj, _, _) | Capture(_, obj, _):
				exprMentionsVar(obj, name);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | Equal(l, r, _) | NotEqual(l, r, _) | And(l, r, _) | Or(l, r, _)
				| Range(l, r, _) | Index(l, r, _) | Extractor(l, r, _):
				exprMentionsVar(l, name) || exprMentionsVar(r, name);
			case Conditional(c, t, f, _):
				exprMentionsVar(c, name) || exprMentionsVar(t, name) || exprMentionsVar(f, name);
			case BlockExpression(stmts, res, _):
				stmtsMentionVar(stmts, name) || exprMentionsVar(res, name);
			case MethodCall(obj, _, args, _):
				exprMentionsVar(obj, name) || exprsMentionVar(args, name);
			case Call(callee, args, _):
				isVarOrRoot(callee, name) || exprsMentionVar(args, name);
			case ClosureCall(callee, args, _):
				exprMentionsVar(callee, name) || exprsMentionVar(args, name);
			case GenericCall(inner, _, _):
				exprMentionsVar(inner, name);
			case New(_, args, _) | NewGeneric(_, _, args, _) | ArrayLiteral(args, _):
				exprsMentionVar(args, name);
			case ObjectLiteral(fields, _):
				var found = false;
				for (f in fields)
					if (exprMentionsVar(f.value, name)) {
						found = true;
						break;
					}
				found;
			case ObjectInitializer(target, fields, _):
				exprMentionsVar(target, name) || {
					var found = false;
					for (f in fields)
						if (exprMentionsVar(f.value, name)) {
							found = true;
							break;
						}
					found;
				};
			case MapLiteral(entries, _):
				var found = false;
				for (e in entries)
					if (exprMentionsVar(e.key, name) || exprMentionsVar(e.value, name)) {
						found = true;
						break;
					}
				found;
			case NewArray(_, len, _):
				exprMentionsVar(len, name);
			case AssignmentValue(stmt, _):
				stmtMentionsVar(stmt, name);
			case Lambda(_, stmts, _, _, _, _, _, _):
				stmtsMentionVar(stmts, name);
			case SwitchExpression(subject, cases, defaultExpr, _):
				exprMentionsVar(subject, name) || (defaultExpr != null && exprMentionsVar(defaultExpr, name)) || {
					var found = false;
					for (c in cases)
						if ((c.guard != null && exprMentionsVar(c.guard, name)) || exprMentionsVar(c.result, name)) {
							found = true;
							break;
						}
					found;
				};
			case ArrayComprehension(_, _, iter, cond, val, _, _, _, _):
				exprMentionsVar(iter, name) || (cond != null && exprMentionsVar(cond, name))
					|| exprMentionsVar(val, name);
			case MapComprehension(_, _, iter, cond, key, val, _, _, _):
				exprMentionsVar(iter, name) || (cond != null && exprMentionsVar(cond, name))
					|| exprMentionsVar(key, name) || exprMentionsVar(val, name);
			default:
				false;
		};

	static function exprsMentionVar(exprs:Array<AstExpression>, name:String):Bool {
		for (e in exprs)
			if (exprMentionsVar(e, name))
				return true;
		return false;
	}

	/** Structural equality on statement lists, ignoring source spans. */
	static function stmtListsEqual(a:Array<AstStatement>, b:Array<AstStatement>):Bool {
		if (a.length != b.length)
			return false;
		for (i in 0...a.length)
			if (!stmtEquals(a[i], b[i]))
				return false;
		return true;
	}

	static function stmtEquals(a:AstStatement, b:AstStatement):Bool
		return switch [unwrapAnnotated(a), unwrapAnnotated(b)] {
			case [Expression(e1, _), Expression(e2, _)]:
				exprEquals(e1, e2);
			case [If(c1, t1, el1, _), If(c2, t2, el2, _)]:
				exprEquals(c1, c2) && stmtListsEqual(t1, t2) && stmtListsEqual(el1, el2);
			case [ForIn(k1, v1, it1, b1, _, _, _), ForIn(k2, v2, it2, b2, _, _, _)]:
				k1 == k2 && v1 == v2 && exprEquals(it1, it2) && stmtListsEqual(b1, b2);
			case [Try(tb1, cs1, _), Try(tb2, cs2, _)]:
				stmtListsEqual(tb1, tb2) && cs1.length == cs2.length && {
					var ok = true;
					for (i in 0...cs1.length)
						if (!stmtListsEqual(cs1[i].statements, cs2[i].statements)) {
							ok = false;
							break;
						}
					ok;
				};
			default:
				false;
		};

	static function exprEquals(a:AstExpression, b:AstExpression):Bool
		return switch [a, b] {
			case [Variable(n1, _, _), Variable(n2, _, _)]:
				n1 == n2;
			case [Member(o1, f1, _), Member(o2, f2, _)]:
				f1 == f2 && exprEquals(o1, o2);
			case [MethodCall(o1, n1, args1, _), MethodCall(o2, n2, args2, _)]:
				n1 == n2 && exprEquals(o1, o2) && exprListsEqual(args1, args2);
			case [Call(n1, args1, _), Call(n2, args2, _)]:
				n1 == n2 && exprListsEqual(args1, args2);
			case [GenericCall(c1, _, _), GenericCall(c2, _, _)]:
				exprEquals(c1, c2);
			case [Index(a1, i1, _), Index(a2, i2, _)]:
				exprEquals(a1, a2) && exprEquals(i1, i2);
			case [IntegerLiteral(v1, _), IntegerLiteral(v2, _)]:
				v1 == v2;
			case [FloatLiteral(v1, _), FloatLiteral(v2, _)]:
				v1 == v2;
			case [QuantityLiteral(s1, u1, _), QuantityLiteral(s2, u2, _)]:
				s1 == s2 && u1 == u2;
			case [StringLiteral(v1, _), StringLiteral(v2, _)]:
				v1 == v2;
			case [BoolLiteral(v1, _), BoolLiteral(v2, _)]:
				v1 == v2;
			case [NullLiteral(_), NullLiteral(_)]:
				true;
			case [Not(e1, _), Not(e2, _)]:
				exprEquals(e1, e2);
			case [Equal(l1, r1, _), Equal(l2, r2, _)]:
				exprEquals(l1, l2) && exprEquals(r1, r2);
			case [NotEqual(l1, r1, _), NotEqual(l2, r2, _)]:
				exprEquals(l1, l2) && exprEquals(r1, r2);
			case [And(l1, r1, _), And(l2, r2, _)]:
				exprEquals(l1, l2) && exprEquals(r1, r2);
			case [Or(l1, r1, _), Or(l2, r2, _)]:
				exprEquals(l1, l2) && exprEquals(r1, r2);
			case [NamedArgument(n1, v1, _), NamedArgument(n2, v2, _)]:
				n1 == n2 && exprEquals(v1, v2);
			case [
				BlockExpression([VarDeclaration(_, _, init1, _, _)],
					Conditional(_, NullLiteral(_), MethodCall(_, m1, args1, _), _), _),
				BlockExpression([VarDeclaration(_, _, init2, _, _)],
					Conditional(_, NullLiteral(_), MethodCall(_, m2, args2, _), _), _)
			]:
				// Matches safe-navigation calls like `h?.close()` despite distinct generated temp names.
				m1 == m2 && exprEquals(init1, init2) && exprListsEqual(args1, args2);
			default:
				false;
		};

	static function exprListsEqual(a:Array<AstExpression>, b:Array<AstExpression>):Bool {
		if (a.length != b.length)
			return false;
		for (i in 0...a.length)
			if (!exprEquals(a[i], b[i]))
				return false;
		return true;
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
				for (clause in catches)
					walkStatements(clause.statements);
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
}
