package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Token.TokenKind;

/** One finding produced by an opt-in policy or maintainability rule. */
typedef PolicyFinding = {
	final start:Int;
	final message:String;
	final ?replaceStart:Int;
	final ?replaceEnd:Int;
	final ?replacement:String;
}

/**
 * Opt-in policy and maintainability lint rules:
 *
 * Policy rules (promoted from repo-level scripts):
 * - `no-private-access`: flags `@:privateAccess`
 * - `no-access-escape`: flags `@:access(...)`
 * - `no-unwrap`: flags zero-argument `.unwrap()` calls
 * - `no-checked-cast`: flags `cast(expr, Type)` (advise `expr as? Type` or `case x is Type:`)
 *
 * Maintainability rules:
 * - `no-nested-ternary`: flags nested/chained ternary expressions
 * - `no-wildcard-import`: flags `import a.b.*;`
 * - `no-chained-assignment`: flags `a = b = ...`
 * - `max-parameters`: flags non-extern functions with >= 8 parameters
 * - `sentinel-extrema-literal`: flags magic extrema floats (`1e300`, `1e30`, `1e18`, etc. / negated) in favor of `Math.POSITIVE_INFINITY`
 */
class PolicyAndMaintainabilityLint {
	public static inline final DEFAULT_MAX_PARAMETERS = 8;

	/** `no-private-access`: flags `@:privateAccess` in code tokens (ignoring comments and strings). */
	public static function findNoPrivateAccess(code:Array<FormatToken>):Array<PolicyFinding> {
		var found:Array<PolicyFinding> = [];
		var i = 0;
		while (i + 2 < code.length) {
			if (kindOf(code[i]) == TokenKind.At && kindOf(code[i + 1]) == TokenKind.Colon
				&& kindOf(code[i + 2]) == TokenKind.Identifier && code[i + 2].text == "privateAccess") {
				found.push({
					start: code[i].start,
					message: 'Avoid @:privateAccess in production code; use "internal" visibility or typed accessors instead'
				});
				i += 3;
				continue;
			}
			i++;
		}
		return found;
	}

	/** `no-access-escape`: flags `@:access(...)` in code tokens (ignoring comments and strings). */
	public static function findNoAccessEscape(code:Array<FormatToken>):Array<PolicyFinding> {
		var found:Array<PolicyFinding> = [];
		var i = 0;
		while (i + 3 < code.length) {
			if (kindOf(code[i]) == TokenKind.At && kindOf(code[i + 1]) == TokenKind.Colon
				&& kindOf(code[i + 2]) == TokenKind.Identifier && code[i + 2].text == "access"
				&& kindOf(code[i + 3]) == TokenKind.LeftParen) {
				found.push({
					start: code[i].start,
					message: 'Avoid @:access(...) in production code; use "internal" visibility or typed public APIs instead'
				});
				i += 4;
				continue;
			}
			i++;
		}
		return found;
	}

	/** `no-wildcard-import`: flags `import a.b.*;`. */
	public static function findNoWildcardImport(code:Array<FormatToken>):Array<PolicyFinding> {
		var found:Array<PolicyFinding> = [];
		var i = 0;
		while (i < code.length) {
			var k = kindOf(code[i]);
			if (k == TokenKind.Import) {
				var startOffset = code[i].start;
				var j = i + 1;
				var hasStar = false;
				while (j < code.length && kindOf(code[j]) != TokenKind.Semicolon) {
					if (kindOf(code[j]) == TokenKind.Star)
						hasStar = true;
					j++;
				}
				if (hasStar) {
					found.push({
						start: startOffset,
						message: "Avoid wildcard imports (import pkg.*); import explicit types instead"
					});
				}
				i = j + 1;
				continue;
			}
			if (k == TokenKind.Class || k == TokenKind.Interface || k == TokenKind.Enum
				|| k == TokenKind.Typedef || k == TokenKind.Struct || k == TokenKind.Function) {
				break;
			}
			i++;
		}
		return found;
	}

	/** Runs AST-based policy and maintainability checks in a single walk over `program`. */
	public static function findInProgram(file:SourceFile, program:AstProgram, checkUnwrap:Bool,
			checkCheckedCast:Bool, checkNestedTernary:Bool, checkChainedAssign:Bool, checkMaxParams:Bool,
			checkSentinelExtrema:Bool):PolicyAstWalker {
		var walker = new PolicyAstWalker(file, checkUnwrap, checkCheckedCast, checkNestedTernary, checkChainedAssign,
			checkSentinelExtrema);
		for (fn in UnwrapInTryLint.functionsOf(program)) {
			if (checkMaxParams && fn.isExtern != true && fn.arguments.length >= DEFAULT_MAX_PARAMETERS) {
				walker.maxParams.push({
					start: fn.span.start,
					message: 'Function "${fn.name}" has ${fn.arguments.length} parameters (limit $DEFAULT_MAX_PARAMETERS); group related parameters into an options struct or typedef'
				});
			}
			for (arg in fn.arguments)
				if (arg.defaultValue != null)
					walker.walkExpr(arg.defaultValue, false);
			walker.walkStatements(fn.body.decode());
		}
		for (init in UnwrapInTryLint.initializersOf(program))
			walker.walkExpr(init, false);
		return walker;
	}

	static function kindOf(token:FormatToken):Null<TokenKind>
		return FormatTokenTools.codeKind(token);
}

class PolicyAstWalker {
	final file:SourceFile;
	final checkUnwrap:Bool;
	final checkCheckedCast:Bool;
	final checkNestedTernary:Bool;
	final checkChainedAssign:Bool;
	final checkSentinelExtrema:Bool;

	public final unwraps:Array<PolicyFinding> = [];
	public final checkedCasts:Array<PolicyFinding> = [];
	public final nestedTernaries:Array<PolicyFinding> = [];
	public final chainedAssigns:Array<PolicyFinding> = [];
	public final maxParams:Array<PolicyFinding> = [];
	public final sentinelExtremas:Array<PolicyFinding> = [];

	public function new(file:SourceFile, checkUnwrap:Bool, checkCheckedCast:Bool, checkNestedTernary:Bool,
			checkChainedAssign:Bool, checkSentinelExtrema:Bool) {
		this.file = file;
		this.checkUnwrap = checkUnwrap;
		this.checkCheckedCast = checkCheckedCast;
		this.checkNestedTernary = checkNestedTernary;
		this.checkChainedAssign = checkChainedAssign;
		this.checkSentinelExtrema = checkSentinelExtrema;
	}

	public function walkStatements(stmts:Array<AstStatement>):Void {
		for (stmt in stmts)
			walkStmt(stmt);
	}

	function walkStmt(stmt:AstStatement):Void {
		switch stmt {
			case AnnotatedStatement(_, inner, _):
				walkStmt(inner);
			case VarDeclaration(_, _, init, _, _) | ScopedDeclaration(_, _, init, _, _)
				| TemporaryDeclaration(_, _, init, _):
				walkExpr(init, false);
			case Assignment(_, expr, span, _, _):
				if (checkChainedAssign && isAssignmentValue(expr))
					recordChainedAssignment(stmt, span);
				walkExpr(expr, false);
			case TemporaryAssignment(_, expr, _) | DeclaredAssignment(_, _, expr, _):
				walkExpr(expr, false);
			case IndexAssignment(arr, idx, expr, span):
				if (checkChainedAssign && isAssignmentValue(expr))
					recordChainedAssignment(stmt, span);
				walkExpr(arr, false);
				walkExpr(idx, false);
				walkExpr(expr, false);
			case FieldAssignment(obj, _, expr, span):
				if (checkChainedAssign && isAssignmentValue(expr))
					recordChainedAssignment(stmt, span);
				walkExpr(obj, false);
				walkExpr(expr, false);
			case Return(expr, _) | Throw(expr, _) | Expression(expr, _):
				walkExpr(expr, false);
			case Defer(body, _):
				walkStatements(body);
			case Try(tryBranch, catches, _):
				walkStatements(tryBranch);
				for (c in catches)
					walkStatements(c.statements);
			case If(cond, thenBranch, elseBranch, _):
				walkExpr(cond, false);
				walkStatements(thenBranch);
				walkStatements(elseBranch);
			case While(cond, body, _):
				walkExpr(cond, false);
				walkStatements(body);
			case DoWhile(body, cond, _):
				walkStatements(body);
				walkExpr(cond, false);
			case ForIn(_, _, iterable, body, _, _, _):
				walkExpr(iterable, false);
				walkStatements(body);
			case Switch(expr, cases, defaultBranch, _, _):
				walkExpr(expr, false);
				for (c in cases) {
					for (p in c.patterns)
						walkExpr(p, false);
					if (c.guard != null)
						walkExpr(c.guard, false);
					walkStatements(c.statements);
				}
				walkStatements(defaultBranch);
			case ErrorStatement(_) | UninitializedDeclaration(_, _, _, _) | ReturnVoid(_) | Break(_) | Continue(_)
				| Increment(_, _, _, _):
		}
	}

	public function walkExpr(expr:AstExpression, insideTernary:Bool):Void {
		switch expr {
			case MethodCall(obj, method, args, span):
				if (checkUnwrap && method == "unwrap" && args.length == 0)
					unwraps.push({
						start: span.start,
						message: 'Avoid calling ".unwrap()" in production code; propagate with "try" / "?" or match the Result instead'
					});
				walkExpr(obj, insideTernary);
				for (a in args)
					walkExpr(a, false);
			case Cast(inner, targetType, span):
				if (checkCheckedCast && targetType != null)
					checkedCasts.push({
						start: span.start,
						message: 'Avoid "cast(expr, Type)" in production code; use typed abstractions, "expr as? Type", or "is" pattern matching instead'
					});
				walkExpr(inner, insideTernary);
			case Conditional(c, t, f, span):
				var authored = isAuthoredTernary(span);
				if (checkNestedTernary && authored && insideTernary)
					nestedTernaries.push({
						start: span.start,
						message: "Avoid nested ternary expressions; use if/else, switch, or ??"
					});
				var childFlag = authored || insideTernary;
				walkExpr(c, childFlag);
				walkExpr(t, childFlag);
				walkExpr(f, childFlag);
			case FloatLiteral(value, span):
				if (checkSentinelExtrema && isSentinelExtrema(value, span))
					sentinelExtremas.push({
						start: span.start,
						message: 'Avoid magic extrema literal "${slice(span.start, span.end)}"; use Math.POSITIVE_INFINITY / Math.NEGATIVE_INFINITY'
					});
			case Negate(inner, span):
				switch inner {
					case FloatLiteral(value, fSpan) if (checkSentinelExtrema && isSentinelExtrema(value, fSpan)):
						sentinelExtremas.push({
							start: span.start,
							message: 'Avoid magic extrema literal "${slice(span.start, span.end)}"; use Math.NEGATIVE_INFINITY'
						});
					default:
						walkExpr(inner, insideTernary);
				}
			case BlockExpression(stmts, res, _):
				// Skip synthetic `??`/`?.` blocks from nested-ternary flagging.
				if (stmts.length == 1)
					switch stmts[0] {
						case TemporaryDeclaration(_, _, init, _):
							walkExpr(init, false);
							switch res {
								case Conditional(_, t, _, _): walkExpr(t, false);
								default:
							}
							return;
						case VarDeclaration(name, _, init, _, _) if (StringTools.startsWith(name, "__")):
							walkExpr(init, false);
							return;
						default:
					}
				walkStatements(stmts);
				walkExpr(res, false);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Not(obj, _) | ThrowExpression(obj, _)
				| Propagate(obj, _) | Await(obj, _) | CheckType(obj, _, _) | IsType(obj, _, _) | SafeCast(obj, _, _)
				| TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _) | PostfixIncrement(obj, _, _)
				| Capture(_, obj, _):
				walkExpr(obj, insideTernary);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | Equal(l, r, _) | NotEqual(l, r, _) | And(l, r, _) | Or(l, r, _)
				| Range(l, r, _) | Index(l, r, _) | Extractor(l, r, _):
				walkExpr(l, insideTernary);
				walkExpr(r, insideTernary);
			case SwitchExpression(subject, cases, defaultExpr, _):
				walkExpr(subject, false);
				for (c in cases) {
					for (p in c.patterns)
						walkExpr(p, false);
					if (c.guard != null)
						walkExpr(c.guard, false);
					walkExpr(c.result, false);
				}
				if (defaultExpr != null)
					walkExpr(defaultExpr, false);
			case ObjectLiteral(fields, _):
				for (f in fields)
					walkExpr(f.value, false);
			case ArrayLiteral(values, _):
				for (v in values)
					walkExpr(v, false);
			case MapLiteral(entries, _):
				for (e in entries) {
					walkExpr(e.key, false);
					walkExpr(e.value, false);
				}
			case ArrayComprehension(_, _, iter, cond, val, _, _, _, _):
				walkExpr(iter, false);
				if (cond != null)
					walkExpr(cond, false);
				walkExpr(val, false);
			case MapComprehension(_, _, iter, cond, key, val, _, _, _):
				walkExpr(iter, false);
				if (cond != null)
					walkExpr(cond, false);
				walkExpr(key, false);
				walkExpr(val, false);
			case Call(callee, args, span, _):
				if (checkUnwrap && args.length == 0 && StringTools.endsWith(callee, ".unwrap"))
					unwraps.push({
						start: span.start,
						message: 'Avoid calling ".unwrap()" in production code; propagate with "try" / "?" or match the Result instead'
					});
				for (a in args)
					walkExpr(a, false);
			case New(_, args, _) | NewGeneric(_, _, args, _):
				for (a in args)
					walkExpr(a, false);
			case ClosureCall(callee, args, _):
				walkExpr(callee, false);
				for (a in args)
					walkExpr(a, false);
			case GenericCall(inner, _, _):
				walkExpr(inner, false);
			case ObjectInitializer(target, fields, _):
				walkExpr(target, false);
				for (f in fields)
					walkExpr(f.value, false);
			case NewArray(_, len, _):
				walkExpr(len, false);
			case AssignmentValue(stmt, _):
				// Inner chained assignment is already reported as part of the outermost chain.
				switch stmt {
					case Assignment(_, e, _, _, _) | FieldAssignment(_, _, e, _) | IndexAssignment(_, _, e, _):
						walkExpr(e, false);
					default:
						walkStmt(stmt);
				}
			case Lambda(args, stmts, _, _, _, _, _, _):
				for (arg in args)
					if (arg.defaultValue != null)
						walkExpr(arg.defaultValue, false);
				walkStatements(stmts);
			case IntegerLiteral(_, _) | HexBitsLiteral(_, _) | Int64Literal(_, _) | QuantityLiteral(_, _, _)
				| StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Unreachable(_) | EmptyExpression(_)
				| ErrorExpression(_) | Variable(_, _, _) | TemporaryVariable(_, _) | DeclaredVariable(_, _, _)
				| DefaultArgument(_) | BreakExpression(_) | ContinueExpression(_) | NativeLayoutQuery(_, _, _, _)
				| KeyPathLiteral(_, _, _) | NewMap(_, _, _):
		}
	}

	function isAuthoredTernary(span:SourceSpan):Bool {
		var raw = slice(span.start, span.end);
		return !StringTools.startsWith(raw, "if") && raw.indexOf("?") >= 0 && raw.indexOf(":") >= 0;
	}

	function isSentinelExtrema(value:Float, span:SourceSpan):Bool {
		if (value != 1e300 && value != 1e100 && value != 1e38 && value != 1e30 && value != 1e18)
			return false;
		var raw = slice(span.start, span.end).toLowerCase();
		return raw == "1e300" || raw == "1e100" || raw == "1e38" || raw == "1e30" || raw == "1e18";
	}

	function recordChainedAssignment(rootStmt:AstStatement, span:SourceSpan):Void {
		var targets:Array<String> = [];
		var cur:AstStatement = rootStmt;
		var finalRhs:Null<AstExpression> = null;
		var valid = true;
		while (true) {
			switch cur {
				case AnnotatedStatement(_, inner, _):
					cur = inner;
					continue;
				case Assignment(name, expr, _, compound, _):
					if (compound == true) {
						valid = false;
						break;
					}
					targets.push(name);
					switch unwrapAnnotatedExpr(expr) {
						case AssignmentValue(innerStmt, _): cur = innerStmt;
						default:
							finalRhs = expr;
							break;
					}
				case FieldAssignment(obj, field, expr, _):
					var objText = simplePath(obj);
					if (objText == null) {
						valid = false;
						break;
					}
					targets.push('$objText.$field');
					switch unwrapAnnotatedExpr(expr) {
						case AssignmentValue(innerStmt, _): cur = innerStmt;
						default:
							finalRhs = expr;
							break;
					}
				default:
					valid = false;
					break;
			}
		}
		var replaceStart:Null<Int> = null;
		var replaceEnd:Null<Int> = null;
		var replacement:Null<String> = null;
		if (valid && targets.length >= 2 && finalRhs != null && isPureFixRhs(finalRhs)) {
			var end = span.end;
			// Only replace statement-level `a = b = val;` when ended cleanly by `;` and free of comments.
			if (end < file.bytes.length && file.bytes.get(end) == ";".code)
				end++;
			var raw = slice(span.start, end);
			if (StringTools.endsWith(raw, ";") && raw.indexOf("//") < 0 && raw.indexOf("/*") < 0) {
				var rhsSpan = exprSpan(finalRhs);
				var rhsText = StringTools.trim(slice(rhsSpan.start, rhsSpan.end));
				if (rhsText.length > 0 && targets.indexOf(rhsText) < 0) {
					var indent = lineIndentAt(span.start);
					var lines = [for (t in targets) '$t = $rhsText;'];
					replaceStart = span.start;
					replaceEnd = end;
					if (isAfterUnbracedControl(span.start))
						replacement = '{\n$indent\t' + lines.join('\n$indent\t') + '\n$indent}';
					else
						replacement = lines.join('\n$indent');
				}
			}
		}
		chainedAssigns.push({
			start: span.start,
			message: "Avoid chained assignments (a = b = value); write separate assignment statements",
			replaceStart: replaceStart,
			replaceEnd: replaceEnd,
			replacement: replacement
		});
	}

	function isAfterUnbracedControl(offset:Int):Bool {
		var p = offset - 1;
		while (p >= 0) {
			var b = file.bytes.get(p);
			if (b == " ".code || b == "\t".code || b == "\n".code || b == "\r".code) {
				p--;
				continue;
			}
			if (b == ")".code)
				return true;
			if (p >= 3 && file.slice(p - 3, p + 1) == "else") {
				var before = p == 3 ? 0 : file.bytes.get(p - 4);
				var isIdent = (before >= "a".code && before <= "z".code)
					|| (before >= "A".code && before <= "Z".code)
					|| (before >= "0".code && before <= "9".code) || before == "_".code;
				return !isIdent;
			}
			return false;
		}
		return false;
	}

	static function isPureFixRhs(expr:AstExpression):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case IntegerLiteral(_, _) | FloatLiteral(_, _) | Negate(IntegerLiteral(_, _), _)
				| Negate(FloatLiteral(_, _), _) | StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_):
				true;
			default:
				false;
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

	function lineIndentAt(offset:Int):String {
		var lineStart = offset;
		while (lineStart > 0 && file.bytes.get(lineStart - 1) != "\n".code)
			lineStart--;
		var end = lineStart;
		while (end < offset && (file.bytes.get(end) == " ".code || file.bytes.get(end) == "\t".code))
			end++;
		return end > lineStart ? file.slice(lineStart, end) : "";
	}

	static function isAssignmentValue(expr:AstExpression):Bool
		return switch expr {
			case AnnotatedExpression(_, inner, _): isAssignmentValue(inner);
			case AssignmentValue(_, _): true;
			default: false;
		};

	function slice(start:Int, end:Int):String
		return end > start && start >= 0 && end <= file.bytes.length ? file.slice(start, end) : "";
}
