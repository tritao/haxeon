package lint;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.service.UnusedImports.ImportTarget;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstImport;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Token.TokenKind;
import std.bytes.Bytes;

/** One untyped `cast expr` found by opt-in rule `no-unsafe-cast`. */
typedef NoUnsafeCast = {
	final start:Int;

	/** Offset past the last token of what is cast. */
	final end:Int;

	/** The type written for the cast's value: around it, `(cast expr : T)`, or on the local it initializes, `var x:T = cast expr;`. */
	final written:Null<AstType>;

	/** The `(cast expr : T)` that writes the type; null for a local's. */
	final check:Null<SourceSpan>;
}

/** `expr as? T` in place of an unsafe cast (`NoUnsafeCastLint.fix`). */
typedef SafeCastFix = {
	final start:Int;
	final end:Int;
	final replacement:String;

	/** The type tested, as written. */
	final type:String;

	/** Whether the type written was `Null<T>` already, so the value's type stays what it was. */
	final wasNullable:Bool;
}

/**
 * Opt-in syntax/AST lint rule `no-unsafe-cast`: flags the untyped `cast expr` (`Cast(e, null, _)` in the AST), also where a
 * type is written around it, `(cast expr : Type)`: that type says what the cast makes, but the cast is as unchecked, and skips
 * null safety, as a bare one does.
 *
 * The typed cast `cast(expr, Type)`, the safe cast `expr as? Type` and a type check `(expr : Type)` are not flagged.
 */
class NoUnsafeCastLint {
	final findings:Array<NoUnsafeCast> = [];

	function new() {}

	public static function find(path:String, source:String):Array<NoUnsafeCast> {
		var program = UnwrapInTryLint.parseProgram(new SourceFile(path, source));
		return program == null ? [] : findInProgram(program);
	}

	public static function findInProgram(program:AstProgram):Array<NoUnsafeCast> {
		var walker = new NoUnsafeCastLint();
		for (fn in UnwrapInTryLint.functionsOf(program)) {
			for (arg in fn.arguments)
				if (arg.defaultValue != null)
					walker.walkExpr(arg.defaultValue);
			walker.walkStatements(fn.body.decode());
		}
		for (init in UnwrapInTryLint.initializersOf(program))
			walker.walkExpr(init);
		for (decl in program.enums) {
			if (decl.constants != null)
				for (c in decl.constants)
					if (c.defaultValue != null)
						walker.walkExpr(c.defaultValue);
			for (c in decl.cases)
				if (c.constants != null)
					for (cv in c.constants)
						walker.walkExpr(cv.value);
		}
		return walker.findings;
	}

	/**
	 * `item` as a safe cast, `(cast x : Foo)` as `x as? Foo`, or null where that does not say what the cast did or cannot
	 * compile. `code` is the file's code tokens and `source` its text.
	 *
	 * `as?` gives `Null<T>`. A type written as `Null<T>` keeps its value's type; for any other the caller must be told. So a local
	 * is only rewritten where it is declared `Null<T>`, and a cast with no type written never is. `as?` tests the type at run
	 * time: skipped are generic types, whose arguments it cannot see, `Dynamic` and `Any`, type parameters, and typedefs
	 * and abstracts of the file. `isTestable` can refuse a name for what is declared elsewhere. A cast with comments or
	 * directives in it is skipped.
	 */
	public static function fix(item:NoUnsafeCast, program:AstProgram, code:Array<FormatToken>, source:String,
			isTestable:(String) -> Bool):Null<SafeCastFix> {
		var wasNullable = false, name:Null<String> = switch item.written {
			case NamedType(name): name;
			case NullableType(NamedType(name)):
				wasNullable = true;
				name;
			default: null;
		};
		if (name == null || isErased(name, program) || !isTestable(name) || (item.check == null && !wasNullable))
			return null;
		var bytes = Bytes.ofString(source), first = 0;
		while (first < code.length && code[first].start < item.start)
			first++;
		if (first + 1 >= code.length || code[first].start != item.start || code[first].text != "cast")
			return null;
		var from = first, last:Int, to:Int, type:String, check = item.check;
		if (check == null) {
			// The local's statement ends the cast; a comma would start another local.
			var end = endOfInitializer(code, first + 1);
			if (end < 0)
				return null;
			last = to = end - 1;
			type = name;
		} else {
			from--;
			to = first;
			while (to < code.length && code[to].end < check.end)
				to++;
			if (from < 0 || code[from].start != check.start || to >= code.length || code[to].end != check.end)
				return null;
			// Backwards from the `)`: `: T` or `: Null<T>`.
			var typeEnd = wasNullable ? to - 2 : to - 1, typeStart = typeEnd;
			while (typeStart - 2 > first && kindOf(code[typeStart - 1]) == TokenKind.Dot)
				typeStart -= 2;
			type = bytes.getString(code[typeStart].start, code[typeEnd].end - code[typeStart].start);
			var colon = wasNullable ? typeStart - 3 : typeStart - 1;
			if (colon <= first + 1 || kindOf(code[colon]) != TokenKind.Colon
				|| (wasNullable && (code[typeStart - 2].text != "Null" || kindOf(code[to - 1]) != TokenKind.Greater)))
				return null;
			last = colon - 1;
		}
		if (last <= first || !FormatTokenTools.areAdjacent(code, from, to, bytes))
			return null;
		var operand = bytes.getString(code[first + 1].start, code[last].end - code[first + 1].start);
		if (ResultTryLint.needsParens(code, first + 1, last))
			operand = '($operand)';
		var replacement = '$operand as? $type';
		if (check != null && !standsAlone(code, from, to))
			replacement = '($replacement)';
		else if (from > 0 && code[from - 1].end == code[from].start && kindOf(code[from - 1]) == TokenKind.Return)
			replacement = ' $replacement';
		return {
			start: code[from].start,
			end: code[to].end,
			replacement: replacement,
			type: type,
			wasNullable: wasNullable
		};
	}

	/** Whether `name` is one no value can be tested against, as far as the file tells: see `fix`. */
	static function isErased(name:String, program:AstProgram):Bool {
		if (name == "Dynamic" || name == "Any" || name == "Void" || name == "EnumValue" || name.codePointCount() == 1)
			return true;
		for (alias in program.aliases)
			if (alias.name == name)
				return true;
		for (declaration in program.abstracts)
			if (declaration.name == name || declaration.typeParameters.contains(name))
				return true;
		for (declaration in program.classes)
			if (declaration.typeParameters.contains(name))
				return true;
		for (declaration in program.interfaces)
			if (declaration.typeParameters.contains(name))
				return true;
		for (declaration in program.enums)
			if (declaration.typeParameters.contains(name))
				return true;
		for (fn in UnwrapInTryLint.functionsOf(program))
			if (fn.typeParameters?.contains(name) == true)
				return true;
		return false;
	}

	/** The index of the `;` that ends the initializer at `start`, or -1 when a `,` or closing token comes first. */
	static function endOfInitializer(code:Array<FormatToken>, start:Int):Int {
		var depth = 0;
		for (index in start...code.length)
			switch kindOf(code[index]) {
				case TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.LeftBrace: depth++;
				case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
					if (depth-- == 0)
						return -1;
				case TokenKind.Semicolon if (depth == 0): return index;
				case TokenKind.Comma if (depth == 0): return -1;
				default:
			}
		return -1;
	}

	/** Whether the parentheses at `open` and `close` hold a whole value, so what replaces them needs none. */
	static function standsAlone(code:Array<FormatToken>, open:Int, close:Int):Bool {
		if (open == 0 || close + 1 >= code.length)
			return false;
		var before = switch kindOf(code[open - 1]) {
			case TokenKind.Assign | TokenKind.Return | TokenKind.LeftParen | TokenKind.LeftBracket
				| TokenKind.Comma: true;
			default: false;
		};
		return before && switch kindOf(code[close + 1]) {
			case TokenKind.Semicolon | TokenKind.RightParen | TokenKind.RightBracket | TokenKind.Comma: true;
			default: false;
		};
	}

	static function kindOf(token:FormatToken):TokenKind
		return FormatTokenTools.codeKind(token);

	function walkStatements(stmts:Array<AstStatement>):Void {
		for (stmt in stmts)
			walkStmt(stmt);
	}

	function walkStmt(stmt:AstStatement):Void {
		switch stmt {
			case AnnotatedStatement(_, inner, _):
				walkStmt(inner);
			case VarDeclaration(_, type, Cast(target, null, span), _, _):
				findings.push({start: span.start, end: span.end, written: type, check: null});
				walkExpr(target);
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
			case CheckType(Cast(target, null, span), type, check):
				findings.push({start: span.start, end: span.end, written: type, check: check});
				walkExpr(target);
			case CheckType(inner, _, _):
				walkExpr(inner);
			case Cast(target, null, span):
				findings.push({start: span.start, end: span.end, written: null, check: null});
				walkExpr(target);
			case Cast(target, _, _):
				walkExpr(target);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | IsType(obj, _, _) | SafeCast(obj, _, _)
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

	/** Whether an import brings in `name` as an abstract or typedef, which a value cannot be tested against at run time. */
	public static function importsErasedType(imports:Array<AstImport>, name:String,
			resolve:(String) -> Null<ImportTarget>):Bool {
		for (item in imports) {
			var parts = item.path.splitOnceLast(".");
			var last = parts != null ? parts.after : item.path;
			if ((item.alias ?? last) != name)
				continue;
			var target = resolve(item.path);
			if (target != null)
				for (declarations in [
					[for (alias in target.program.aliases) alias.name],
					[for (declaration in target.program.abstracts) declaration.name]
				])
					if (declarations.contains(last))
						return true;
		}
		return false;
	}
}
