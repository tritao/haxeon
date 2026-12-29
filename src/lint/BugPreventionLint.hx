package lint;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.formatter.FormatScanner;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenKind;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstVisibility;
import compiler.syntax.Token.TokenKind;

/** One finding produced by a bug-prevention rule, with optional safe `--fix` replacement. */
typedef BugFinding = {
	final start:Int;
	final message:String;
	final ?replaceStart:Int;
	final ?replaceEnd:Int;
	final ?replacement:String;
}

/** One finding for `consistent-control-braces`, with optional safe `--fix` edits. */
typedef BraceFinding = {
	final start:Int;
	final message:String;
	final edits:Array<{start:Int, end:Int, text:String}>;
}

/**
 * Opt-in bug-prevention lint rules:
 * - `orphaned-doc-comment`: consecutive `/** ... *\/` doc comments with no declaration between them
 * - `unused-parameter`: unused parameters on static/module/private functions and standalone class methods
 * - `mutate-collection-during-iteration`: calling `.remove`/`.clear`/`.splice`/`.pop`/`.shift` on a collection while iterating it
 * - `identity-ternary`: tautological `x == c ? c : x` or `x != c ? x : c` (non-null `c`)
 * - `mixed-logical-operators`: unparenthesized `&&` mixed directly with `||`, or wrapped unparenthesized boolean ternary condition
 * - `consistent-control-braces`: unbraced control flow with nested control body, multiline body/header, or mixed braced `if`/`else`
 */
class BugPreventionLint {
	/** `orphaned-doc-comment`: flags consecutive `/** ... *\/` doc comments with no code between them. */
	public static function findOrphanedDocComments(path:String, source:String):Array<BugFinding> {
		var file = new SourceFile(path, source);
		var tokens:Null<Array<FormatToken>> = try new FormatScanner(file).scan() catch (_:haxe.Exception) null;
		if (tokens == null)
			return [];
		var found:Array<BugFinding> = [];
		var prevDocStart = -1;
		for (token in tokens) {
			switch token.kind {
				case FormatTokenKind.Whitespace | FormatTokenKind.Newline:
				case FormatTokenKind.DocComment:
					if (prevDocStart >= 0) {
						found.push({
							start: prevDocStart,
							message: "Orphaned doc comment followed immediately by another doc comment; move or remove it"
						});
					}
					prevDocStart = token.start;
				case FormatTokenKind.LineComment | FormatTokenKind.BlockComment:
				// Regular comment between two doc comments still leaves the first doc comment orphaned.
				default:
					prevDocStart = -1;
			}
		}
		return found;
	}

	/**
	 * `unused-parameter`: flags non-`_` parameters that are never referenced inside the function body.
	 * Skips `extern`, `abstract`, `override`, `@:keep`, empty/throw-only stubs, and public methods on subclasses or
	 * classes implementing interfaces (where signatures are externally constrained).
	 */
	public static function findUnusedParameters(program:AstProgram, ?file:SourceFile):Array<BugFinding> {
		var found:Array<BugFinding> = [];
		for (fn in program.functions)
			if (fn.isExtern != true)
				checkFunctionParams(fn, file, found);
		for (cls in program.classes) {
			if (cls.isExtern == true)
				continue;
			var constrainedPublic = cls.base != null || cls.interfaces.length > 0;
			for (method in cls.methods) {
				if (method.isExtern == true || method.isOverride == true || method.isAbstract == true
					|| method.isDynamic == true)
					continue;
				if (!method.isStatic && method.visibility == AstVisibility.Public && constrainedPublic)
					continue;
				checkFunctionParams(method, file, found);
			}
		}
		for (decl in program.enums)
			if (decl.methods != null)
				for (method in decl.methods)
					if (method.isExtern != true)
						checkFunctionParams(method, file, found);
		for (decl in program.abstracts)
			if (decl.methods != null)
				for (method in decl.methods)
					if (method.isExtern != true)
						checkFunctionParams(method, file, found);
		return found;
	}

	static function checkFunctionParams(fn:AstFunction, file:Null<SourceFile>, found:Array<BugFinding>):Void {
		if (fn.arguments.length == 0)
			return;
		var stmts = fn.body.decode();
		// Skip empty bodies and single-throw stubs (unimplemented overrides/placeholders).
		if (stmts.length == 0)
			return;
		if (stmts.length == 1)
			switch unwrapAnnotatedStmt(stmts[0]) {
				case Throw(_, _): return;
				default:
			}
		var refs:Map<String, Bool> = [];
		// Default argument expressions can reference earlier parameters.
		for (arg in fn.arguments)
			if (arg.defaultValue != null)
				collectIdentifiersExpr(arg.defaultValue, refs);
		collectIdentifiersStmts(stmts, refs);
		// If the function body contains conditional compilation (`#if`), scan raw identifier words
		// after the parameter list so parameters used only in inactive `#if` branches are not flagged.
		if (file != null) {
			var bodyStart = fn.arguments[fn.arguments.length - 1].span.end;
			var bodyEnd = fn.span.end;
			if (bodyStart >= 0 && bodyEnd > bodyStart && bodyEnd <= file.bytes.length) {
				var raw = file.slice(bodyStart, bodyEnd);
				if (raw.contains("#if"))
					collectRawIdentifiers(raw, refs);
			}
		}
		for (arg in fn.arguments) {
			if (StringTools.startsWith(arg.name, "_"))
				continue;
			if (!refs.exists(arg.name)) {
				found.push({
					start: arg.span.start,
					message: 'Unused parameter "${arg.name}" in function "${fn.name}"; remove it or prefix with "_"'
				});
			}
		}
	}

	static function collectRawIdentifiers(text:String, refs:Map<String, Bool>):Void {
		var i = 0;
		var bytes = text.utf8Bytes();
		var len = bytes.length;
		while (i < len) {
			var c = bytes.get(i);
			if (isIdentStart(c)) {
				var start = i;
				i++;
				while (i < len && isIdentCont(bytes.get(i)))
					i++;
				refs.set(text.slice(bytes.textIndex(start), bytes.textIndex(i)), true);
			} else {
				i++;
			}
		}
	}

	static inline function isIdentStart(c:Int):Bool
		return (c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code) || c == "_".code;

	static inline function isIdentCont(c:Int):Bool
		return isIdentStart(c) || (c >= "0".code && c <= "9".code);

	static function addIdentName(name:String, refs:Map<String, Bool>):Void {
		refs.set(name, true);
		var parts = name.splitOnce(".");
		if (parts != null && !parts.before.isEmpty())
			refs.set(parts.before, true);
	}

	/** Runs AST-based bug-prevention rules in a single pass over `program`. */
	public static function findInProgram(file:SourceFile, program:AstProgram, checkMutateIter:Bool,
			checkIdentityTernary:Bool, checkMixedLogical:Bool):{
				mutateIter:Array<BugFinding>,
				identityTernary:Array<BugFinding>,
				mixedLogical:Array<BugFinding>
			} {
		var walker = new BugAstWalker(file, checkMutateIter, checkIdentityTernary, checkMixedLogical);
		for (fn in UnwrapInTryLint.functionsOf(program)) {
			for (arg in fn.arguments)
				if (arg.defaultValue != null)
					walker.walkExpr(arg.defaultValue);
			walker.walkStatements(fn.body.decode());
		}
		for (init in UnwrapInTryLint.initializersOf(program))
			walker.walkExpr(init);
		return {
			mutateIter: walker.mutateIter,
			identityTernary: walker.identityTernary,
			mixedLogical: walker.mixedLogical
		};
	}

	/**
	 * `consistent-control-braces`: flags unbraced `if`/`else`/`for`/`while` statements whose body is itself a
	 * control statement (except `else if`), whose header or body spans multiple lines, or whose `if`/`else` chain
	 * mixes braced and unbraced branches.
	 */
	public static function findConsistentControlBraces(code:Array<FormatToken>, source:String):Array<BraceFinding> {
		var bytes = haxe.io.Bytes.ofString(source);
		var found:Array<BraceFinding> = [];
		var i = 0;
		while (i < code.length) {
			var k = kindOf(code[i]);
			if ((k == TokenKind.If || k == TokenKind.For || k == TokenKind.While)
				&& i + 1 < code.length && kindOf(code[i + 1]) == TokenKind.LeftParen
				&& isControlStmtStart(code, i)) {
				var closeParen = matchClosing(code, i + 1, TokenKind.LeftParen, TokenKind.RightParen);
				if (closeParen > i + 1 && closeParen + 1 < code.length) {
					var bodyStart = closeParen + 1;
					var bk = kindOf(code[bodyStart]);
					// Skip `do { ... } while (...);` where `;` follows `)`.
					if (bk != TokenKind.Semicolon && bk != TokenKind.LeftBrace) {
						var headerMultiline = sliceBytes(bytes, code[i].start, code[closeParen].end).contains("\n");
						var nestedControl = bk == TokenKind.If || bk == TokenKind.For || bk == TokenKind.While
							|| bk == TokenKind.Switch || isTryCatchExpr(code, bodyStart);
						var stmtEnd = findUnbracedBodyEnd(code, bodyStart);
						if (stmtEnd >= bodyStart) {
							var bodyText = sliceBytes(bytes, code[bodyStart].start, code[stmtEnd].end);
							var bodyMultiline = bodyText.contains("\n");
							// Check if followed by a braced `else { ... }`.
							var mixedElseBrace = k == TokenKind.If && stmtEnd + 2 < code.length
								&& kindOf(code[stmtEnd + 1]) == TokenKind.Else
								&& kindOf(code[stmtEnd + 2]) == TokenKind.LeftBrace;
							if (nestedControl || headerMultiline || bodyMultiline || mixedElseBrace) {
								var reason = nestedControl
									? "nested control statement"
									: (mixedElseBrace ? "mixed braced/unbraced if/else" : "multiline header or body");
								var raw = sliceBytes(bytes, code[closeParen].end, code[stmtEnd].end);
								var indent = lineIndentAt(bytes, code[i].start);
								var replacement = if (!raw.contains("//") && !raw.contains("/*")) {
									var inner = StringTools.trim(bodyText);
									' {\n$indent\t$inner\n$indent}';
								} else {
									' {' + raw + '\n$indent}';
								};
								found.push({
									start: code[i].start,
									message: 'Unbraced "${code[i].text}" statement ($reason); wrap the body in "{ ... }"',
									edits: [{
										start: code[closeParen].end,
										end: code[stmtEnd].end,
										text: replacement
									}]
								});
							}
						}
					}
				}
			} else if (k == TokenKind.Else && i > 0 && kindOf(code[i - 1]) == TokenKind.RightBrace
				&& i + 1 < code.length && kindOf(code[i + 1]) != TokenKind.LeftBrace
				&& kindOf(code[i + 1]) != TokenKind.If) {
				// `} else singleStmt;` mixes braced `if` with unbraced `else`.
				var bodyStart = i + 1;
				var stmtEnd = findUnbracedBodyEnd(code, bodyStart);
				if (stmtEnd >= bodyStart) {
					var bodyText = sliceBytes(bytes, code[bodyStart].start, code[stmtEnd].end);
					var raw = sliceBytes(bytes, code[i].end, code[stmtEnd].end);
					var indent = lineIndentAt(bytes, code[i - 1].start);
					var replacement = if (!raw.contains("//") && !raw.contains("/*")) {
						var inner = StringTools.trim(bodyText);
						' {\n$indent\t$inner\n$indent}';
					} else {
						' {' + raw + '\n$indent}';
					};
					found.push({
						start: code[i].start,
						message: 'Unbraced "else" after braced "if" (mixed braced/unbraced if/else); wrap the body in "{ ... }"',
						edits: [{
							start: code[i].end,
							end: code[stmtEnd].end,
							text: replacement
						}]
					});
				}
			}
			i++;
		}
		return found;
	}

	static function isControlStmtStart(code:Array<FormatToken>, idx:Int):Bool {
		if (idx == 0)
			return true;
		return switch kindOf(code[idx - 1]) {
			case TokenKind.Semicolon | TokenKind.LeftBrace | TokenKind.RightBrace | TokenKind.Else | TokenKind.Colon:
				true;
			default:
				false;
		};
	}

	static function isTryCatchExpr(code:Array<FormatToken>, start:Int):Bool {
		if (kindOf(code[start]) != TokenKind.Try)
			return false;
		if (start + 1 < code.length && kindOf(code[start + 1]) == TokenKind.LeftBrace)
			return true;
		var depth = 0;
		for (j in start + 1...code.length) {
			var jk = kindOf(code[j]);
			if (jk == TokenKind.LeftParen || jk == TokenKind.LeftBrace || jk == TokenKind.LeftBracket)
				depth++;
			else if (jk == TokenKind.RightParen || jk == TokenKind.RightBrace || jk == TokenKind.RightBracket) {
				if (depth == 0)
					return false;
				depth--;
			} else if (depth == 0) {
				if (jk == TokenKind.Catch)
					return true;
				if (jk == TokenKind.Semicolon || jk == TokenKind.Else)
					return false;
			}
		}
		return false;
	}

	static function consumeCatches(code:Array<FormatToken>, end:Int):Int {
		while (end + 2 < code.length && kindOf(code[end + 1]) == TokenKind.Catch) {
			var c = end + 2;
			if (kindOf(code[c]) == TokenKind.LeftParen) {
				var ccp = matchClosing(code, c, TokenKind.LeftParen, TokenKind.RightParen);
				if (ccp < 0 || ccp + 1 >= code.length)
					return -1;
				c = ccp + 1;
			}
			if (kindOf(code[c]) == TokenKind.LeftBrace)
				end = matchClosing(code, c, TokenKind.LeftBrace, TokenKind.RightBrace);
			else
				end = findUnbracedBodyEnd(code, c);
			if (end < 0)
				return -1;
		}
		return end;
	}

	static function findUnbracedBodyEnd(code:Array<FormatToken>, start:Int):Int {
		var k = kindOf(code[start]);
		if (k == TokenKind.If || k == TokenKind.For || k == TokenKind.While) {
			if (start + 1 < code.length && kindOf(code[start + 1]) == TokenKind.LeftParen) {
				var cp = matchClosing(code, start + 1, TokenKind.LeftParen, TokenKind.RightParen);
				if (cp > start + 1 && cp + 1 < code.length) {
					var bodyEnd = if (kindOf(code[cp + 1]) == TokenKind.LeftBrace)
						matchClosing(code, cp + 1, TokenKind.LeftBrace, TokenKind.RightBrace)
						else findUnbracedBodyEnd(code, cp + 1);
					if (bodyEnd < 0)
						return -1;
					if (k == TokenKind.If && bodyEnd + 2 < code.length && kindOf(code[bodyEnd + 1]) == TokenKind.Else) {
						return if (kindOf(code[bodyEnd + 2]) == TokenKind.LeftBrace)
							matchClosing(code, bodyEnd + 2, TokenKind.LeftBrace, TokenKind.RightBrace)
							else findUnbracedBodyEnd(code, bodyEnd + 2);
					}
					return bodyEnd;
				}
			}
			return -1;
		}
		if (k == TokenKind.Switch) {
			var j = start + 1;
			var depth = 0;
			while (j < code.length) {
				var jk = kindOf(code[j]);
				if (jk == TokenKind.LeftParen || jk == TokenKind.LeftBracket)
					depth++;
				else if (jk == TokenKind.RightParen || jk == TokenKind.RightBracket)
					depth--;
				else if (jk == TokenKind.LeftBrace && depth == 0)
					return matchClosing(code, j, TokenKind.LeftBrace, TokenKind.RightBrace);
				j++;
			}
			return -1;
		}
		if (k == TokenKind.Try) {
			if (start + 1 < code.length && kindOf(code[start + 1]) == TokenKind.LeftBrace) {
				var end = matchClosing(code, start + 1, TokenKind.LeftBrace, TokenKind.RightBrace);
				return end < 0 ? -1 : consumeCatches(code, end);
			}
			var depth = 0;
			for (j in start + 1...code.length) {
				var jk = kindOf(code[j]);
				if (jk == TokenKind.LeftParen || jk == TokenKind.LeftBrace || jk == TokenKind.LeftBracket)
					depth++;
				else if (jk == TokenKind.RightParen || jk == TokenKind.RightBrace || jk == TokenKind.RightBracket) {
					if (depth == 0)
						return -1;
					depth--;
				} else if (depth == 0) {
					if (jk == TokenKind.Catch)
						return consumeCatches(code, j - 1);
					if (jk == TokenKind.Semicolon)
						return j;
					if (jk == TokenKind.Else)
						return -1;
				}
			}
			return -1;
		}
		if (k == TokenKind.Return && start + 1 < code.length && kindOf(code[start + 1]) == TokenKind.Switch) {
			var swEnd = findUnbracedBodyEnd(code, start + 1);
			if (swEnd < 0)
				return -1;
			if (swEnd + 1 < code.length && kindOf(code[swEnd + 1]) == TokenKind.Semicolon)
				return swEnd + 1;
			return swEnd;
		}
		var allowComma = k == TokenKind.Var || k == TokenKind.Final;
		var depth = 0;
		for (j in start...code.length) {
			var jk = kindOf(code[j]);
			if (jk == TokenKind.LeftParen || jk == TokenKind.LeftBrace || jk == TokenKind.LeftBracket)
				depth++;
			else if (jk == TokenKind.RightParen || jk == TokenKind.RightBrace || jk == TokenKind.RightBracket) {
				if (depth == 0)
					return -1;
				depth--;
			} else if (depth == 0) {
				if (jk == TokenKind.Semicolon)
					return j;
				if (jk == TokenKind.Else || (!allowComma && jk == TokenKind.Comma))
					return -1;
			}
		}
		return -1;
	}

	static function matchClosing(code:Array<FormatToken>, open:Int, openKind:TokenKind, closeKind:TokenKind):Int {
		var depth = 0;
		for (idx in open...code.length) {
			var k = kindOf(code[idx]);
			if (k == openKind)
				depth++;
			else if (k == closeKind) {
				depth--;
				if (depth == 0)
					return idx;
			}
		}
		return -1;
	}

	static function lineIndentAt(bytes:haxe.io.Bytes, offset:Int):String {
		var lineStart = offset;
		while (lineStart > 0 && bytes.get(lineStart - 1) != "\n".code)
			lineStart--;
		var end = lineStart;
		while (end < offset && (bytes.get(end) == " ".code || bytes.get(end) == "\t".code))
			end++;
		return end > lineStart ? bytes.getString(lineStart, end - lineStart) : "";
	}

	static function sliceBytes(bytes:haxe.io.Bytes, start:Int, end:Int):String
		return end > start && start >= 0 && end <= bytes.length ? bytes.getString(start, end - start) : "";

	static function kindOf(token:FormatToken):Null<TokenKind>
		return FormatTokenTools.codeKind(token);

	static function unwrapAnnotatedStmt(stmt:AstStatement):AstStatement {
		var cur = stmt;
		while (true)
			switch cur {
				case AnnotatedStatement(_, inner, _): cur = inner;
				default: return cur;
			}
	}

	static function collectIdentifiersStmts(stmts:Array<AstStatement>, refs:Map<String, Bool>):Void {
		for (stmt in stmts)
			collectIdentifiersStmt(stmt, refs);
	}

	static function collectIdentifiersStmt(stmt:AstStatement, refs:Map<String, Bool>):Void {
		switch stmt {
			case AnnotatedStatement(_, inner, _):
				collectIdentifiersStmt(inner, refs);
			case VarDeclaration(_, _, init, _, _) | ScopedDeclaration(_, _, init, _, _)
				| TemporaryDeclaration(_, _, init, _):
				collectIdentifiersExpr(init, refs);
			case Assignment(name, expr, _, _, _):
				addIdentName(name, refs);
				collectIdentifiersExpr(expr, refs);
			case TemporaryAssignment(_, expr, _):
				collectIdentifiersExpr(expr, refs);
			case DeclaredAssignment(name, _, expr, _):
				addIdentName(name, refs);
				collectIdentifiersExpr(expr, refs);
			case Increment(name, _, _, _):
				addIdentName(name, refs);
			case IndexAssignment(arr, idx, expr, _):
				collectIdentifiersExpr(arr, refs);
				collectIdentifiersExpr(idx, refs);
				collectIdentifiersExpr(expr, refs);
			case FieldAssignment(obj, _, expr, _):
				collectIdentifiersExpr(obj, refs);
				collectIdentifiersExpr(expr, refs);
			case Return(expr, _) | Throw(expr, _) | Expression(expr, _):
				collectIdentifiersExpr(expr, refs);
			case Defer(body, _):
				collectIdentifiersStmts(body, refs);
			case Try(tryBranch, catches, _):
				collectIdentifiersStmts(tryBranch, refs);
				for (c in catches)
					collectIdentifiersStmts(c.statements, refs);
			case If(cond, thenBranch, elseBranch, _):
				collectIdentifiersExpr(cond, refs);
				collectIdentifiersStmts(thenBranch, refs);
				collectIdentifiersStmts(elseBranch, refs);
			case While(cond, body, _):
				collectIdentifiersExpr(cond, refs);
				collectIdentifiersStmts(body, refs);
			case DoWhile(body, cond, _):
				collectIdentifiersStmts(body, refs);
				collectIdentifiersExpr(cond, refs);
			case ForIn(_, _, iterable, body, _, _, _):
				collectIdentifiersExpr(iterable, refs);
				collectIdentifiersStmts(body, refs);
			case Switch(expr, cases, defaultBranch, _, _):
				collectIdentifiersExpr(expr, refs);
				for (c in cases) {
					for (p in c.patterns)
						collectIdentifiersExpr(p, refs);
					if (c.guard != null)
						collectIdentifiersExpr(c.guard, refs);
					collectIdentifiersStmts(c.statements, refs);
				}
				collectIdentifiersStmts(defaultBranch, refs);
			case ErrorStatement(_) | UninitializedDeclaration(_, _, _, _) | ReturnVoid(_) | Break(_) | Continue(_):
		}
	}

	static function collectIdentifiersExpr(expr:AstExpression, refs:Map<String, Bool>):Void {
		switch expr {
			case Variable(name, _, _):
				refs.set(name, true);
				var parts = name.splitOnce(".");
				if (parts != null && !parts.before.isEmpty())
					refs.set(parts.before, true);
			case DeclaredVariable(name, _, _):
				refs.set(name, true);
			case Call(name, args, _, _):
				refs.set(name, true);
				var parts = name.splitOnce(".");
				if (parts != null && !parts.before.isEmpty())
					refs.set(parts.before, true);
				for (a in args)
					collectIdentifiersExpr(a, refs);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _)
				| IsType(obj, _, _) | SafeCast(obj, _, _) | TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _)
				| PostfixIncrement(obj, _, _) | Capture(_, obj, _):
				collectIdentifiersExpr(obj, refs);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | Equal(l, r, _) | NotEqual(l, r, _) | And(l, r, _) | Or(l, r, _)
				| Range(l, r, _) | Index(l, r, _) | Extractor(l, r, _):
				collectIdentifiersExpr(l, refs);
				collectIdentifiersExpr(r, refs);
			case Conditional(c, t, f, _):
				collectIdentifiersExpr(c, refs);
				collectIdentifiersExpr(t, refs);
				collectIdentifiersExpr(f, refs);
			case BlockExpression(stmts, res, _):
				collectIdentifiersStmts(stmts, refs);
				collectIdentifiersExpr(res, refs);
			case SwitchExpression(subject, cases, defaultExpr, _):
				collectIdentifiersExpr(subject, refs);
				for (c in cases) {
					for (p in c.patterns)
						collectIdentifiersExpr(p, refs);
					if (c.guard != null)
						collectIdentifiersExpr(c.guard, refs);
					collectIdentifiersExpr(c.result, refs);
				}
				if (defaultExpr != null)
					collectIdentifiersExpr(defaultExpr, refs);
			case ObjectLiteral(fields, _):
				for (f in fields)
					collectIdentifiersExpr(f.value, refs);
			case ArrayLiteral(values, _):
				for (v in values)
					collectIdentifiersExpr(v, refs);
			case MapLiteral(entries, _):
				for (e in entries) {
					collectIdentifiersExpr(e.key, refs);
					collectIdentifiersExpr(e.value, refs);
				}
			case ArrayComprehension(_, _, iter, cond, val, _, _, _, _):
				collectIdentifiersExpr(iter, refs);
				if (cond != null)
					collectIdentifiersExpr(cond, refs);
				collectIdentifiersExpr(val, refs);
			case MapComprehension(_, _, iter, cond, key, val, _, _, _):
				collectIdentifiersExpr(iter, refs);
				if (cond != null)
					collectIdentifiersExpr(cond, refs);
				collectIdentifiersExpr(key, refs);
				collectIdentifiersExpr(val, refs);
			case New(_, args, _) | NewGeneric(_, _, args, _):
				for (a in args)
					collectIdentifiersExpr(a, refs);
			case ClosureCall(callee, args, _):
				collectIdentifiersExpr(callee, refs);
				for (a in args)
					collectIdentifiersExpr(a, refs);
			case MethodCall(obj, _, args, _):
				collectIdentifiersExpr(obj, refs);
				for (a in args)
					collectIdentifiersExpr(a, refs);
			case GenericCall(inner, _, _):
				collectIdentifiersExpr(inner, refs);
			case ObjectInitializer(target, fields, _):
				collectIdentifiersExpr(target, refs);
				for (f in fields)
					collectIdentifiersExpr(f.value, refs);
			case NewArray(_, len, _):
				collectIdentifiersExpr(len, refs);
			case AssignmentValue(stmt, _):
				collectIdentifiersStmt(stmt, refs);
			case Lambda(args, stmts, _, _, _, _, _, _):
				for (arg in args)
					if (arg.defaultValue != null)
						collectIdentifiersExpr(arg.defaultValue, refs);
				collectIdentifiersStmts(stmts, refs);
			case IntegerLiteral(_, _) | HexBitsLiteral(_, _) | Int64Literal(_, _) | FloatLiteral(_, _)
				| QuantityLiteral(_, _, _) | StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Unreachable(_)
				| EmptyExpression(_) | ErrorExpression(_) | TemporaryVariable(_, _) | DefaultArgument(_)
				| BreakExpression(_) | ContinueExpression(_) | NativeLayoutQuery(_, _, _, _) | KeyPathLiteral(_, _, _)
				| NewMap(_, _, _):
		}
	}
}

private class BugAstWalker {
	final file:SourceFile;
	final checkMutateIter:Bool;
	final checkIdentityTernary:Bool;
	final checkMixedLogical:Bool;
	final activeIterated:Array<String> = [];

	public final mutateIter:Array<BugFinding> = [];
	public final identityTernary:Array<BugFinding> = [];
	public final mixedLogical:Array<BugFinding> = [];

	public function new(file:SourceFile, checkMutateIter:Bool, checkIdentityTernary:Bool, checkMixedLogical:Bool) {
		this.file = file;
		this.checkMutateIter = checkMutateIter;
		this.checkIdentityTernary = checkIdentityTernary;
		this.checkMixedLogical = checkMixedLogical;
	}

	public function walkStatements(stmts:Array<AstStatement>):Void {
		for (idx in 0...stmts.length) {
			var exitsNext = idx + 1 < stmts.length && isImmediateExit(stmts[idx + 1]);
			walkStmt(stmts[idx], exitsNext);
		}
	}

	static function isImmediateExit(stmt:AstStatement):Bool
		return switch stmt {
			case AnnotatedStatement(_, inner, _): isImmediateExit(inner);
			case Return(_, _) | ReturnVoid(_) | Throw(_, _) | Break(_): true;
			default: false;
		};

	function walkStmt(stmt:AstStatement, exitsImmediately:Bool = false):Void {
		switch stmt {
			case AnnotatedStatement(_, inner, _):
				walkStmt(inner, exitsImmediately);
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
			case Return(expr, _) | Throw(expr, _):
				walkExpr(expr, true);
			case Expression(expr, _):
				walkExpr(expr, exitsImmediately);
			case Defer(body, _):
				walkStatements(body);
			case Try(tryBranch, catches, _):
				walkStatements(tryBranch);
				for (c in catches)
					walkStatements(c.statements);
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
				var iteratedTarget = checkMutateIter ? extractIteratedCollection(iterable) : null;
				if (iteratedTarget != null)
					activeIterated.push(iteratedTarget);
				walkStatements(body);
				if (iteratedTarget != null)
					activeIterated.pop();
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

	public function walkExpr(expr:AstExpression, exitsImmediately:Bool = false):Void {
		switch expr {
			case MethodCall(obj, method, args, span):
				if (checkMutateIter && !exitsImmediately && activeIterated.length > 0 && isMutatingMethod(method)) {
					var target = simplePath(obj);
					if (target != null && activeIterated.indexOf(target) >= 0) {
						mutateIter.push({
							start: span.start,
							message: 'Mutating collection "$target" via ".$method(...)" while iterating over it; snapshot keys/items first'
						});
					}
				}
				walkExpr(obj);
				for (a in args)
					walkExpr(a);
			case Conditional(c, t, f, span):
				if (checkIdentityTernary)
					checkIdentityTernaryExpr(c, t, f, span);
				if (checkMixedLogical)
					checkWrappedTernaryCondition(c, span);
				walkExpr(c);
				walkExpr(t);
				walkExpr(f);
			case Or(l, r, span):
				if (checkMixedLogical) {
					checkMixedLogicalChild(l, true, span);
					checkMixedLogicalChild(r, true, span);
				}
				walkExpr(l);
				walkExpr(r);
			case And(l, r, span):
				if (checkMixedLogical) {
					checkMixedLogicalChild(l, false, span);
					checkMixedLogicalChild(r, false, span);
				}
				walkExpr(l);
				walkExpr(r);
			case BlockExpression(stmts, res, _):
				// Skip synthetic blocks emitted by parser desugaring of `??` / `?.`.
				if (stmts.length == 1)
					switch stmts[0] {
						case TemporaryDeclaration(_, _, init, _):
							walkExpr(init);
							return;
						default:
					}
				walkStatements(stmts);
				walkExpr(res);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _)
				| IsType(obj, _, _) | SafeCast(obj, _, _) | TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _)
				| PostfixIncrement(obj, _, _) | Capture(_, obj, _):
				walkExpr(obj);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | Equal(l, r, _) | NotEqual(l, r, _) | Range(l, r, _) | Index(l, r, _)
				| Extractor(l, r, _):
				walkExpr(l);
				walkExpr(r);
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
			case Call(callee, args, span, _):
				if (checkMutateIter && !exitsImmediately && activeIterated.length > 0) {
					var parts = callee.splitOnceLast(".");
					if (parts != null && !parts.before.isEmpty()) {
						var target = parts.before;
						var method = parts.after;
						if (isMutatingMethod(method) && activeIterated.indexOf(target) >= 0) {
							mutateIter.push({
								start: span.start,
								message: 'Mutating collection "$target" via ".$method(...)" while iterating over it; snapshot keys/items first'
							});
						}
					}
				}
				for (a in args)
					walkExpr(a);
			case New(_, args, _) | NewGeneric(_, _, args, _):
				for (a in args)
					walkExpr(a);
			case ClosureCall(callee, args, _):
				walkExpr(callee);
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

	function checkIdentityTernaryExpr(c:AstExpression, t:AstExpression, f:AstExpression, span:SourceSpan):Void {
		var raw = slice(span.start, span.end);
		if (StringTools.startsWith(raw, "if") || !raw.contains("?") || !raw.contains(":"))
			return;
		switch unwrapAnnotatedExpr(c) {
			case Equal(l, r, _):
				// `x == const ? const : x` (non-null const)
				var lp = simplePath(l), rp = simplePath(r);
				if (lp != null && isNonNullConst(r) && sameLiteral(r, t) && simplePath(f) == lp)
					identityTernary.push({
						start: span.start,
						message: 'Tautological ternary "$raw" always evaluates to "$lp"'
					});
				else if (rp != null && isNonNullConst(l) && sameLiteral(l, t) && simplePath(f) == rp)
					identityTernary.push({
						start: span.start,
						message: 'Tautological ternary "$raw" always evaluates to "$rp"'
					});
			case NotEqual(l, r, _):
				// `x != const ? x : const` (non-null const)
				var lp = simplePath(l), rp = simplePath(r);
				if (lp != null && isNonNullConst(r) && simplePath(t) == lp && sameLiteral(r, f))
					identityTernary.push({
						start: span.start,
						message: 'Tautological ternary "$raw" always evaluates to "$lp"'
					});
				else if (rp != null && isNonNullConst(l) && simplePath(t) == rp && sameLiteral(l, f))
					identityTernary.push({
						start: span.start,
						message: 'Tautological ternary "$raw" always evaluates to "$rp"'
					});
			default:
		}
	}

	function checkMixedLogicalChild(child:AstExpression, parentIsOr:Bool, parentSpan:SourceSpan):Void {
		var inner = unwrapAnnotatedExpr(child);
		var isOpposite = parentIsOr ? switch inner {
			case And(_, _, _): true;
			default: false;
		} : switch inner {
			case Or(_, _, _): true;
			default: false;
		};
		if (!isOpposite)
			return;
		var childSpan = exprSpan(inner);
		var balanced = NullIdiomsLint.expandBalancedSpan(file, childSpan.start, childSpan.end, 0, file.bytes.length);
		var s = balanced != null ? balanced.start : childSpan.start;
		var e = balanced != null ? balanced.end : childSpan.end;
		// Check whether `s..e` is enclosed in parentheses in the source.
		if (isParenthesizedRange(s, e))
			return;
		var text = slice(s, e);
		var canFix = balanced != null && !text.isEmpty() && !text.contains("//") && !text.contains("/*");
		mixedLogical.push({
			start: s,
			message: 'Unparenthesized mix of "&&" and "||"; add parentheses to clarify operator precedence',
			replaceStart: canFix ? s : null,
			replaceEnd: canFix ? e : null,
			replacement: canFix ? '($text)' : null
		});
	}

	function checkWrappedTernaryCondition(cond:AstExpression, ternarySpan:SourceSpan):Void {
		var inner = unwrapAnnotatedExpr(cond);
		switch inner {
			case And(_, _, _) | Or(_, _, _):
				var raw = slice(ternarySpan.start, ternarySpan.end);
				if (StringTools.startsWith(raw, "if") || !raw.contains("?"))
					return;
				var condSpan = exprSpan(inner);
				var balanced = NullIdiomsLint.expandBalancedSpan(file, condSpan.start, condSpan.end, 0,
					file.bytes.length);
				var s = balanced != null ? balanced.start : condSpan.start;
				var e = balanced != null ? balanced.end : condSpan.end;
				var text = slice(s, e);
				if (text.contains("\n") && !isParenthesizedRange(s, e)) {
					var canFix = balanced != null && !text.isEmpty() && !text.contains("//")
						&& !text.contains("/*");
					mixedLogical.push({
						start: s,
						message: 'Multiline compound condition in ternary lacks parentheses; wrap condition in "(...)"',
						replaceStart: canFix ? s : null,
						replaceEnd: canFix ? e : null,
						replacement: canFix ? '($text)' : null
					});
				}
			default:
		}
	}

	function isParenthesizedRange(start:Int, end:Int):Bool {
		var raw = StringTools.trim(slice(start, end));
		if (StringTools.startsWith(raw, "(") && StringTools.endsWith(raw, ")")) {
			// Verify the opening `(` matches the final `)`, not `(a) && (b)`.
			var depth = 0;
			var closedEarly = false;
			var bytes = raw.utf8Bytes();
			for (i in 0...bytes.length) {
				var c = bytes.get(i);
				if (c == "(".code) depth++;
				else if (c == ")".code) {
					depth--;
					if (depth == 0 && i < bytes.length - 1) {
						closedEarly = true;
						break;
					}
				}
			}
			if (!closedEarly && depth == 0)
				return true;
		}
		// Also check immediately surrounding `(` and `)` in `file.bytes` (since parser spans exclude outer parens).
		var left = start - 1;
		while (left >= 0 && isSpace(file.bytes.get(left)))
			left--;
		var right = end;
		while (right < file.bytes.length && isSpace(file.bytes.get(right)))
			right++;
		return left >= 0 && right < file.bytes.length && file.bytes.get(left) == "(".code
			&& file.bytes.get(right) == ")".code;
	}

	static function isSpace(code:Int):Bool
		return code == " ".code || code == "\t".code || code == "\r".code || code == "\n".code;

	static function extractIteratedCollection(iterable:AstExpression):Null<String>
		return switch unwrapAnnotatedExpr(iterable) {
			case MethodCall(obj, "keys" | "iterator" | "keyValueIterator", args, _) if (args.length == 0):
				simplePath(obj);
			case Call(callee, args, _, _) if (args.length == 0):
				if (StringTools.endsWith(callee, ".keys"))
					callee.removeSuffix(".keys");
				else if (StringTools.endsWith(callee, ".iterator"))
					callee.removeSuffix(".iterator");
				else if (StringTools.endsWith(callee, ".keyValueIterator"))
					callee.removeSuffix(".keyValueIterator");
				else
					null;
			default:
				simplePath(iterable);
		};

	static function isMutatingMethod(method:String):Bool
		return method == "remove" || method == "clear" || method == "splice" || method == "pop" || method == "shift"
			|| method == "truncate";

	static function isNonNullConst(expr:AstExpression):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case IntegerLiteral(_, _) | Negate(IntegerLiteral(_, _), _) | StringLiteral(_, _) | BoolLiteral(_, _):
				true;
			// Exclude 0.0: `x == 0.0 ? 0.0 : x` is the standard IEEE-754 `-0.0` canonicalization idiom.
			case FloatLiteral(v, _) | Negate(FloatLiteral(v, _), _):
				v != 0.0;
			default:
				false;
		};

	static function sameLiteral(a:AstExpression, b:AstExpression):Bool
		return switch [unwrapAnnotatedExpr(a), unwrapAnnotatedExpr(b)] {
			case [IntegerLiteral(x, _), IntegerLiteral(y, _)]: x == y;
			case [Negate(IntegerLiteral(x, _), _), Negate(IntegerLiteral(y, _), _)]: x == y;
			case [FloatLiteral(x, _), FloatLiteral(y, _)]: x == y;
			case [Negate(FloatLiteral(x, _), _), Negate(FloatLiteral(y, _), _)]: x == y;
			case [StringLiteral(x, _), StringLiteral(y, _)]: x == y;
			case [BoolLiteral(x, _), BoolLiteral(y, _)]: x == y;
			default: false;
		};

	static function simplePath(expr:AstExpression):Null<String>
		return switch unwrapAnnotatedExpr(expr) {
			case Variable(name, _, _): name;
			case Member(obj, name, _):
				var p = simplePath(obj);
				p == null ? null : '$p.$name';
			default: null;
		};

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
}
