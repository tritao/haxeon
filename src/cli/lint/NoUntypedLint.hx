package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Token.TokenKind;

/** One `untyped` expression or `Reflect` import/usage found by opt-in rule `no-untyped`. */
typedef NoUntyped = {
	final start:Int;
	final message:String;
}

/**
 * Opt-in syntax/AST lint rule `no-untyped`: flags `untyped` expressions (via code tokens, since Haxeon's AST has no
 * `EUntyped` node) as well as `import Reflect;`, `using Reflect;`, and `Reflect.*` calls/accesses.
 */
class NoUntypedLint {
	final findings:Array<NoUntyped> = [];

	function new() {}

	public static function find(path:String, source:String, ?program:AstProgram,
			?code:Array<FormatToken>):Array<NoUntyped> {
		var walker = new NoUntypedLint();
		var tokens:Null<Array<FormatToken>> = code != null
			? code : (try FormatTokenTools.code(path, source) catch (_:haxe.Exception) null);
		if (tokens != null)
			walker.scanUntypedTokens(tokens);
		var ast:Null<AstProgram> = program != null
			? program : UnwrapInTryLint.parseProgram(new SourceFile(path, source));
		if (ast != null) {
			walker.walkProgram(ast);
		} else if (tokens != null) {
			// Fallback when `untyped` syntax prevents AST parsing: still report `import Reflect` / `Reflect.*`.
			walker.scanReflectTokens(tokens);
		}
		walker.findings.sort((a, b) -> a.start - b.start);
		return walker.findings;
	}

	function scanUntypedTokens(code:Array<FormatToken>):Void {
		for (i in 0...code.length) {
			var tok = code[i];
			if (FormatTokenTools.syntaxKind(tok) != TokenKind.Identifier || tok.text != "untyped")
				continue;
			var prev = i > 0 ? code[i - 1] : null;
			var prevKind = prev != null ? FormatTokenTools.syntaxKind(prev) : null;
			// Exclude field accesses (`.untyped`, `?.untyped`) and declarations (`var untyped`, `final untyped`, `function untyped`).
			if (prevKind == TokenKind.Dot || prevKind == TokenKind.QuestionDot || prevKind == TokenKind.Var
				|| prevKind == TokenKind.Final || prevKind == TokenKind.Function || prevKind == TokenKind.Class
				|| prevKind == TokenKind.Interface || prevKind == TokenKind.Enum || prevKind == TokenKind.Typedef
				|| prevKind == TokenKind.New || prevKind == TokenKind.Catch || prevKind == TokenKind.For
				|| prevKind == TokenKind.Import || prevKind == TokenKind.Package)
				continue;
			if (prev != null && prevKind == TokenKind.Identifier
				&& (prev.text == "abstract" || prev.text == "using" || prev.text == "override"))
				continue;
			if (i + 1 >= code.length)
				continue;
			var next = code[i + 1];
			var nextKind = FormatTokenTools.syntaxKind(next);
			if (isUntypedBodyStart(nextKind, next.text))
				findings.push({
					start: tok.start,
					message: "Avoid untyped expression; use typed APIs instead"
				});
		}
	}

	static function isUntypedBodyStart(kind:Null<TokenKind>, text:String):Bool
		return switch kind {
			case TokenKind.Identifier | TokenKind.LeftParen | TokenKind.LeftBrace | TokenKind.LeftBracket
				| TokenKind.Integer | TokenKind.Float | TokenKind.QuantityLiteral | TokenKind.StringLiteral
				| TokenKind.BoolTrue
				| TokenKind.BoolFalse | TokenKind.This | TokenKind.New | TokenKind.If | TokenKind.Switch
				| TokenKind.Try | TokenKind.Throw | TokenKind.Not | TokenKind.Minus | TokenKind.BitNot
				| TokenKind.Increment | TokenKind.Decrement:
				true;
			default:
				text == "null" || text == "super";
		};

	function scanReflectTokens(code:Array<FormatToken>):Void {
		for (i in 0...code.length) {
			var tok = code[i];
			var kind = FormatTokenTools.syntaxKind(tok);
			if (kind == TokenKind.Import && i + 1 < code.length && code[i + 1].text == "Reflect") {
				findings.push({
					start: tok.start,
					message: 'Avoid importing Reflect; use typed access or interfaces instead'
				});
				continue;
			}
			if (kind == TokenKind.Identifier && tok.text == "using" && i + 1 < code.length
				&& code[i + 1].text == "Reflect") {
				findings.push({
					start: tok.start,
					message: 'Avoid "using Reflect"; use typed access or interfaces instead'
				});
				continue;
			}
			if (kind == TokenKind.Identifier && tok.text == "Reflect" && i + 2 < code.length
				&& FormatTokenTools.syntaxKind(code[i + 1]) == TokenKind.Dot
				&& FormatTokenTools.syntaxKind(code[i + 2]) == TokenKind.Identifier) {
				var prev = i > 0 ? code[i - 1] : null;
				var prevKind = prev != null ? FormatTokenTools.syntaxKind(prev) : null;
				if (prevKind == TokenKind.Dot || prevKind == TokenKind.Import || prevKind == TokenKind.Package
					|| (prev != null && prevKind == TokenKind.Identifier && prev.text == "using"))
					continue;
				var member = code[i + 2].text;
				findings.push({
					start: tok.start,
					message: 'Avoid "Reflect.$member"; use typed access or interfaces instead'
				});
			}
		}
	}

	function walkProgram(program:AstProgram):Void {
		var usingEnds:Map<Int, Bool> = [];
		if (program.usings != null)
			for (u in program.usings)
				if (u.path == "Reflect") {
					usingEnds.set(u.span.end, true);
					findings.push({
						start: u.span.start,
						message: 'Avoid "using Reflect"; use typed access or interfaces instead'
					});
				}
		for (imp in program.imports)
			if (imp.path == "Reflect" || StringTools.startsWith(imp.path, "Reflect.")) {
				var start = imp.span != null ? imp.span.start : 0;
				// Haxeon's parser also records `using Reflect;` in `program.imports` with the same `span.end`.
				if (imp.span == null || !usingEnds.exists(imp.span.end))
					findings.push({
						start: start,
						message: 'Avoid importing "${imp.path}"; use typed access or interfaces instead'
					});
			}
		for (fn in UnwrapInTryLint.functionsOf(program)) {
			for (arg in fn.arguments)
				if (arg.defaultValue != null)
					walkExpr(arg.defaultValue);
			walkStatements(fn.body.decode());
		}
		for (init in UnwrapInTryLint.initializersOf(program))
			walkExpr(init);
		for (decl in program.enums) {
			if (decl.constants != null)
				for (c in decl.constants)
					if (c.defaultValue != null)
						walkExpr(c.defaultValue);
			for (c in decl.cases)
				if (c.constants != null)
					for (cv in c.constants)
						walkExpr(cv.value);
		}
	}

	static function unwrapAnnotated(expr:AstExpression):AstExpression {
		var current = expr;
		while (true)
			switch current {
				case AnnotatedExpression(_, inner, _):
					current = inner;
				default:
					return current;
			}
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
			case Call(name, args, span):
				if (StringTools.startsWith(name, "Reflect."))
					findings.push({
						start: span.start,
						message: 'Avoid "$name"; use typed access or interfaces instead'
					});
				for (a in args)
					walkExpr(a);
			case MethodCall(obj, name, args, span):
				switch unwrapAnnotated(obj) {
					case Variable("Reflect", _, _):
						findings.push({
							start: span.start,
							message: 'Avoid "Reflect.$name"; use typed access or interfaces instead'
						});
					default:
						walkExpr(obj);
				}
				for (a in args)
					walkExpr(a);
			case Member(obj, name, span):
				switch unwrapAnnotated(obj) {
					case Variable("Reflect", _, _):
						findings.push({
							start: span.start,
							message: 'Avoid "Reflect.$name"; use typed access or interfaces instead'
						});
					default:
						walkExpr(obj);
				}
			case AnnotatedExpression(_, obj, _) | Negate(obj, _) | Not(obj, _) | ThrowExpression(obj, _)
				| Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _) | IsType(obj, _,
				_) | SafeCast(obj, _, _)
				| TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _) | PostfixIncrement(obj, _, _)
				| Capture(_, obj, _):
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
				| QuantityLiteral(_, _, _)
				| StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Unreachable(_) | EmptyExpression(_)
				| ErrorExpression(_) | Variable(_, _, _) | TemporaryVariable(_, _) | DeclaredVariable(_, _, _)
				| DefaultArgument(_) | BreakExpression(_) | ContinueExpression(_) | NativeLayoutQuery(_, _, _, _)
				| KeyPathLiteral(_, _, _) | NewMap(_, _, _):
		}
	}
}
