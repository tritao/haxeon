package lint;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;

/** One finding for `prefer-null-coalesce` or `prefer-safe-navigation`, with a safe auto-fix replacement. */
typedef NullIdiomFinding = {
	final start:Int;
	final replaceStart:Int;
	final replaceEnd:Int;
	final replacement:String;
	final message:String;
}

/**
 * Opt-in syntax/AST lint rules for idiomatic Haxeon null operators:
 * - `prefer-null-coalesce`: `x == null ? y : x` / `x != null ? x : y` -> `x ?? y`
 * - `prefer-safe-navigation`:
 *   - `x == null ? null : x.member` / `x != null ? x.member : null` -> `x?.member`
 *   - `x == null ? fallback : x.member` / `x != null ? x.member : fallback` -> `x?.member ?? fallback`
 *   - `if (x != null) x.method(args);` -> `x?.method(args);`
 *
 * Only rewrites when `x` is a simple pure identifier/field path (no calls/side effects, no TemporaryVariable from
 * already-desugared `??`/`?.`, and no comments inside the replaced span).
 */
class NullIdiomsLint {
	final file:SourceFile;
	final checkCoalesce:Bool;
	final checkSafeNav:Bool;
	public final coalesceFindings:Array<NullIdiomFinding> = [];
	public final safeNavFindings:Array<NullIdiomFinding> = [];

	function new(file:SourceFile, checkCoalesce:Bool, checkSafeNav:Bool) {
		this.file = file;
		this.checkCoalesce = checkCoalesce;
		this.checkSafeNav = checkSafeNav;
	}

	public static function findCoalesce(path:String, source:String):Array<NullIdiomFinding> {
		var file = new SourceFile(path, source);
		var program = UnwrapInTryLint.parseProgram(file);
		return program == null ? [] : findInProgram(file, program, true, false).coalesce;
	}

	public static function findSafeNav(path:String, source:String):Array<NullIdiomFinding> {
		var file = new SourceFile(path, source);
		var program = UnwrapInTryLint.parseProgram(file);
		return program == null ? [] : findInProgram(file, program, false, true).safeNav;
	}

	public static function findInProgram(file:SourceFile, program:AstProgram, checkCoalesce:Bool,
			checkSafeNav:Bool):{
				coalesce:Array<NullIdiomFinding>,
				safeNav:Array<NullIdiomFinding>
			} {
		var walker = new NullIdiomsLint(file, checkCoalesce, checkSafeNav);
		for (fn in UnwrapInTryLint.functionsOf(program)) {
			for (arg in fn.arguments)
				if (arg.defaultValue != null)
					walker.walkExpr(arg.defaultValue);
			walker.walkStatements(fn.body.decode());
		}
		for (init in UnwrapInTryLint.initializersOf(program))
			walker.walkExpr(init);
		return {coalesce: walker.coalesceFindings, safeNav: walker.safeNavFindings};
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
				for (clause in catches)
					walkStatements(clause.statements);
			case If(cond, thenBranch, elseBranch, span):
				if (checkSafeNav && elseBranch.length == 0 && thenBranch.length == 1
					&& tryStatementSafeNav(cond, thenBranch[0], span))
					return;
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

	function tryStatementSafeNav(cond:AstExpression, bodyStmt:AstStatement, span:SourceSpan):Bool {
		var nullCheck = extractNullCheck(cond);
		if (nullCheck == null || nullCheck.isEqual)
			return false;
		switch unwrapAnnotated(bodyStmt) {
			case Expression(expr, stmtSpan):
				var safeCall = rewriteSafeAccess(expr, nullCheck.path);
				if (safeCall == null)
					return false;
				var callArgs:Array<AstExpression> = switch unwrapAnnotatedExpr(expr) {
					case MethodCall(_, _, args, _) | Call(_, args, _, _): args;
					default: return false;
				};
				var raw = slice(span.start, span.end);
				// Only rewrite simple `if (x != null) x.m(...);` without braces, metadata, or comments.
				if (raw.contains("{") || raw.contains("@:") || hasComment(raw))
					return false;
				if (!StringTools.startsWith(raw, "if"))
					return false;
				var replaceEnd = stmtSpan.end;
				if (replaceEnd < file.bytes.length && file.bytes.get(replaceEnd) == ";".code)
					replaceEnd++;
				var replacement = safeCall + ";";
				safeNavFindings.push({
					start: span.start,
					replaceStart: span.start,
					replaceEnd: replaceEnd,
					replacement: replacement,
					message: 'null-guarded call can be written "$replacement"'
				});
				for (a in callArgs)
					walkExpr(a);
				return true;
			default:
				return false;
		}
	}

	function walkExpr(expr:AstExpression):Void {
		switch expr {
			case Conditional(cond, whenTrue, whenFalse, span):
				if (tryConditionalIdiom(cond, whenTrue, whenFalse, span))
					return;
				walkExpr(cond);
				walkExpr(whenTrue);
				walkExpr(whenFalse);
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
			case BlockExpression(stmts, res, _):
				// Skip synthetic blocks emitted by parser desugaring of `??` and `?.`.
				if (isSyntheticNullOpBlock(stmts))
					return;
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
				| QuantityLiteral(_, _, _) | StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Unreachable(_)
				| EmptyExpression(_) | ErrorExpression(_) | Variable(_, _, _) | TemporaryVariable(_, _)
				| DeclaredVariable(_, _, _) | DefaultArgument(_) | BreakExpression(_) | ContinueExpression(_)
				| NativeLayoutQuery(_, _, _, _) | KeyPathLiteral(_, _, _) | NewMap(_, _, _):
		}
	}

	function tryConditionalIdiom(cond:AstExpression, whenTrue:AstExpression, whenFalse:AstExpression,
			span:SourceSpan):Bool {
		var nullCheck = extractNullCheck(cond);
		if (nullCheck == null)
			return false;
		var outerRange = expandBalancedSpan(file, span.start, span.end, 0, file.bytes.length);
		if (outerRange == null)
			return false;
		var raw = slice(outerRange.start, outerRange.end);
		// Must be an authored ternary (`?` and `:`), not `if (...) ... else ...`, metadata, or desugared `??` / `?.`.
		if (StringTools.startsWith(raw, "if") || !raw.contains("?") || !raw.contains(":")
			|| raw.contains("@:") || hasComment(raw))
			return false;
		var nullBranch = nullCheck.isEqual ? whenTrue : whenFalse;
		var valueBranch = nullCheck.isEqual ? whenFalse : whenTrue;
		var path = nullCheck.path;

		// 1. `prefer-null-coalesce`: `x == null ? fallback : x` or `x != null ? x : fallback`
		if (checkCoalesce && simplePath(valueBranch) == path && !isNullLiteral(nullBranch)) {
			var fbSpan = exprSpan(nullBranch);
			var fbRange = expandBalancedSpan(file, fbSpan.start, fbSpan.end, outerRange.start, outerRange.end);
			var fbText = fbRange == null ? "" : StringTools.trim(slice(fbRange.start, fbRange.end));
			if (!fbText.isEmpty() && needsParensInCoalesce(nullBranch))
				fbText = '($fbText)';
			if (!fbText.isEmpty()) {
				var replacement = '$path ?? $fbText';
				coalesceFindings.push({
					start: outerRange.start,
					replaceStart: outerRange.start,
					replaceEnd: outerRange.end,
					replacement: replacement,
					message: 'null-check ternary can be written "$replacement"'
				});
				return true;
			}
		}

		// 2. `prefer-safe-navigation`: `x == null ? null : x.member` -> `x?.member`.
		// Only rewrite when the null branch is `null`; rewriting `x == null ? fallback : x.member` to
		// `x?.member ?? fallback` changes runtime semantics when `x != null` and `x.member` evaluates to `null`.
		if (checkSafeNav && isNullLiteral(nullBranch)) {
			var safeAccess = rewriteSafeAccess(valueBranch, path);
			if (safeAccess != null) {
				safeNavFindings.push({
					start: outerRange.start,
					replaceStart: outerRange.start,
					replaceEnd: outerRange.end,
					replacement: safeAccess,
					message: 'null-guarded member access can be written "$safeAccess"'
				});
				return true;
			}
		}
		return false;
	}

	/**
	 * If `expr` is `path.field` or `path.method(...)` (or a deeper member/call chain rooted at `path`),
	 * returns `path?.step1?.step2(...)` with `?.` at every step along the chain so strict null safety holds.
	 */
	function rewriteSafeAccess(expr:AstExpression, path:String):Null<String> {
		var result = rewriteSafeChain(expr, path);
		return result != null && result != path ? result : null;
	}

	function rewriteSafeChain(expr:AstExpression, path:String):Null<String> {
		var inner = unwrapAnnotatedExpr(expr);
		var sp = simplePath(inner);
		if (sp != null) {
			if (sp == path)
				return path;
			if (StringTools.startsWith(sp, path + ".")) {
				var rest = sp.removePrefix(path + ".");
				return path + "?." + rest.split(".").join("?.");
			}
			return null;
		}
		return switch inner {
			case Member(obj, field, _):
				var prefix = rewriteSafeChain(obj, path);
				prefix == null ? null : prefix + "?." + field;
			case MethodCall(obj, method, args, cs):
				var prefix = rewriteSafeChain(obj, path);
				if (prefix == null || argsReferencePath(args, path))
					return null;
				var objSpan = exprSpan(obj);
				var objRange = expandBalancedSpan(file, objSpan.start, objSpan.end, cs.start, cs.end);
				if (objRange == null)
					return null;
				var tail = slice(objRange.end, cs.end);
				var openParen = tail.find("(");
				if (openParen == null)
					return null;
				prefix + "?." + method + tail.slice(openParen);
			case Call(callee, args, cs, _):
				if (!StringTools.startsWith(callee, path + ".") || argsReferencePath(args, path))
					return null;
				var callText = slice(cs.start, cs.end);
				if (!StringTools.startsWith(callText, callee))
					return null;
				var rest = callee.removePrefix(path + ".");
				path + "?." + rest.split(".").join("?.") + callText.removePrefix(callee);
			default:
				null;
		};
	}

	/** Returns true if any expression inside `args` references `path` (which would lose flow-narrowing under `?.`). */
	function argsReferencePath(args:Array<AstExpression>, path:String):Bool {
		var root = path;
		var parts = path.splitOnce(".");
		if (parts != null && !parts.before.isEmpty())
			root = parts.before;
		for (arg in args) {
			var sp = exprSpan(arg);
			var range = expandBalancedSpan(file, sp.start, sp.end, 0, file.bytes.length);
			var text = range != null ? slice(range.start, range.end) : slice(sp.start, sp.end);
			if (containsIdentWord(text, root))
				return true;
		}
		return false;
	}

	static function containsIdentWord(text:String, ident:String):Bool {
		var i = 0;
		var bytes = text.utf8Bytes();
		var len = bytes.length;
		while (i < len) {
			var c = bytes.get(i);
			if ((c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code) || c == "_".code) {
				var start = i;
				i++;
				while (i < len) {
					var cc = bytes.get(i);
					if ((cc >= "a".code && cc <= "z".code) || (cc >= "A".code && cc <= "Z".code)
						|| (cc >= "0".code && cc <= "9".code) || cc == "_".code)
						i++;
					else
						break;
				}
				if (text.slice(bytes.textIndex(start), bytes.textIndex(i)) == ident)
					return true;
			} else {
				i++;
			}
		}
		return false;
	}

	static function extractNullCheck(cond:AstExpression):Null<{path:String, isEqual:Bool}> {
		return switch unwrapAnnotatedExpr(cond) {
			case Equal(l, r, _):
				if (isNullLiteral(r)) {
					var p = simplePath(l);
					p == null ? null : {path: p, isEqual: true};
				} else if (isNullLiteral(l)) {
					var p = simplePath(r);
					p == null ? null : {path: p, isEqual: true};
				} else
					null;
			case NotEqual(l, r, _):
				if (isNullLiteral(r)) {
					var p = simplePath(l);
					p == null ? null : {path: p, isEqual: false};
				} else if (isNullLiteral(l)) {
					var p = simplePath(r);
					p == null ? null : {path: p, isEqual: false};
				} else
					null;
			default:
				null;
		};
	}

	static function isNullLiteral(expr:AstExpression):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case NullLiteral(_): true;
			default: false;
		};

	static function isSyntheticNullOpBlock(stmts:Array<AstStatement>):Bool {
		for (stmt in stmts)
			switch stmt {
				case TemporaryDeclaration(_, _, _, _):
					return true;
				case VarDeclaration(name, _, _, _, _)
					if (StringTools.startsWith(name, "$") || StringTools.startsWith(name, "__")):
					return true;
				default:
			}
		return false;
	}

	static function needsParensInCoalesce(expr:AstExpression):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case Conditional(_, _, _, _) | AssignmentValue(_, _) | Lambda(_, _, _, _, _, _, _, _):
				true;
			default:
				false;
		};

	static function simplePath(expr:AstExpression):Null<String>
		return switch unwrapAnnotatedExpr(expr) {
			case Variable(name, _, _):
				if (name.isEmpty() || StringTools.startsWith(name, "$") || name.contains(":"))
					null;
				else
					name;
			case Member(obj, name, _):
				var prefix = simplePath(obj);
				prefix == null ? null : '$prefix.$name';
			default:
				null;
		};

	static function unwrapAnnotated(stmt:AstStatement):AstStatement {
		var cur = stmt;
		while (true)
			switch cur {
				case AnnotatedStatement(_, inner, _): cur = inner;
				default: return cur;
			}
	}

	static function unwrapAnnotatedExpr(expr:AstExpression):AstExpression {
		var cur = expr;
		while (true)
			switch cur {
				case AnnotatedExpression(_, inner, _): cur = inner;
				default: return cur;
			}
	}

	static function exprSpan(expr:AstExpression):SourceSpan
		return switch expr {
			case AnnotatedExpression(_, _, s) | IntegerLiteral(_, s) | HexBitsLiteral(_, s) | Int64Literal(_, s)
				| FloatLiteral(_, s) | QuantityLiteral(_, _, s) | StringLiteral(_, s) | BoolLiteral(_, s)
				| NullLiteral(s) | Unreachable(s) | EmptyExpression(s) | ErrorExpression(s) | Variable(_, s, _)
				| TemporaryVariable(_, s) | DeclaredVariable(_, _, s) | Member(_, _, s) | Add(_, _, s)
				| Sub(_, _, s) | Mul(_, _, s) | Div(_, _, s) | Mod(_, _, s) | BitAnd(_, _, s) | BitXor(_, _, s)
				| BitOr(_, _, s) | ShiftLeft(_, _, s) | ShiftRight(_, _, s) | UnsignedShiftRight(_, _, s)
				| Negate(_, s) | Less(_, _, s) | LessEqual(_, _, s) | Greater(_, _, s) | GreaterEqual(_, _, s)
				| Equal(_, _, s) | NotEqual(_, _, s) | Not(_, s) | And(_, _, s) | Or(_, _, s)
				| Conditional(_, _, _, s) | BlockExpression(_, _, s) | Capture(_, _, s) | Extractor(_, _, s)
				| Spread(_, s) | NamedArgument(_, _, s) | DefaultArgument(s) | ThrowExpression(_, s)
				| Propagate(_, s) | Await(_, s) | BreakExpression(s) | ContinueExpression(s) | Cast(_, _, s)
				| CheckType(_, _, s) | IsType(_, _, s) | SafeCast(_, _, s) | TextOf(_, s)
				| SwitchExpression(_, _, _, s) | ObjectLiteral(_, s) | ArrayLiteral(_, s) | MapLiteral(_, s)
				| ArrayComprehension(_, _, _, _, _, _, s, _, _) | MapComprehension(_, _, _, _, _, _, s, _, _)
				| Range(_, _, s) | Call(_, _, s, _) | NativeLayoutQuery(_, _, _, s) | KeyPathLiteral(_, _, s)
				| ClosureCall(_, _, s) | MethodCall(_, _, _, s) | GenericCall(_, _, s) | New(_, _, s)
				| NewGeneric(_, _, _, s) | ObjectInitializer(_, _, s) | NewArray(_, _, s) | NewMap(_, _, s)
				| Index(_, _, s) | PostfixIncrement(_, _, s) | AssignmentValue(_, s)
				| Lambda(_, _, _, s, _, _, _, _):
				s;
		};

	function slice(start:Int, end:Int):String
		return end > start && start >= 0 && end <= file.bytes.length ? file.slice(start, end) : "";

	/**
	 * Expands a parser expression span so any unmatched `(` or `)` caused by parenthesized
	 * sub-expressions (whose AST spans exclude their enclosing parentheses) are included.
	 * Returns `null` if the parentheses cannot be balanced within `[limitStart, limitEnd]`.
	 */
	public static function expandBalancedSpan(file:SourceFile, start:Int, end:Int, limitStart:Int,
			limitEnd:Int):Null<{
				start:Int,
				end:Int
			}> {
		if (start < 0 || end <= start || end > file.bytes.length)
			return null;
		var s = start;
		var e = end;
		var minStart = limitStart < 0 ? 0 : limitStart;
		var maxEnd = limitEnd > file.bytes.length ? file.bytes.length : limitEnd;
		var bytes = file.bytes;
		var depth = 0;
		var missingOpen = 0;
		var i = s;
		while (i < e) {
			var b = bytes.get(i);
			if (b == '"'.code || b == "'".code) {
				var quote = b;
				i++;
				while (i < e) {
					var c = bytes.get(i);
					if (c == "\\".code && i + 1 < e) {
						i += 2;
						continue;
					}
					if (c == quote) {
						i++;
						break;
					}
					i++;
				}
				continue;
			}
			if (b == "(".code) {
				depth++;
			} else if (b == ")".code) {
				if (depth > 0)
					depth--;
				else
					missingOpen++;
			}
			i++;
		}
		while (missingOpen > 0) {
			var j = s - 1;
			while (j >= minStart && isWsByte(bytes.get(j)))
				j--;
			if (j < minStart || bytes.get(j) != "(".code)
				return null;
			s = j;
			missingOpen--;
		}
		while (depth > 0) {
			var j = e;
			while (j < maxEnd && isWsByte(bytes.get(j)))
				j++;
			if (j >= maxEnd || bytes.get(j) != ")".code)
				return null;
			e = j + 1;
			depth--;
		}
		return {start: s, end: e};
	}

	static inline function isWsByte(b:Int):Bool
		return b == " ".code || b == "\t".code || b == "\r".code || b == "\n".code;

	static function hasComment(text:String):Bool
		return text.contains("//") || text.contains("/*");
}
