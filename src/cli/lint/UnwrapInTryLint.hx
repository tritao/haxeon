package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;

/** One `.unwrap()` call directly inside a `try { ... } catch (...)` body found by opt-in rule `unwrap-in-try`. */
typedef UnwrapInTry = {
	final start:Int;
}

/**
 * Opt-in syntax/AST lint rule `unwrap-in-try`: flags `.unwrap()` calls directly inside the `try` body of a
 * `try { ... } catch (...)` (statement or expression form), where unwrapping a `Result` into an exception only to
 * immediately catch it defeats `Result<T, E>` error handling.
 *
 * Excludes:
 * - `.unwrap()` inside nested closures/lambdas/local functions inside the `try` body (not caught by the outer `try`).
 * - `try expr` Result propagation without `catch` (`Propagate` AST node).
 * - `.unwrap()` inside a `catch` handler (unless that handler contains its own nested `try/catch`).
 */
class UnwrapInTryLint {
	final findings:Array<UnwrapInTry> = [];
	var inTry = false;

	function new() {}

	public static function find(path:String, source:String):Array<UnwrapInTry> {
		var program = parseProgram(new SourceFile(path, source));
		return program == null ? [] : findInProgram(program);
	}

	public static function findInProgram(program:AstProgram):Array<UnwrapInTry> {
		var walker = new UnwrapInTryLint();
		for (fn in functionsOf(program)) {
			for (arg in fn.arguments)
				if (arg.defaultValue != null)
					walker.walkExpr(arg.defaultValue);
			walker.walkStatements(fn.body.decode());
		}
		for (init in initializersOf(program))
			walker.walkExpr(init);
		return walker.findings;
	}

	/** Parses `file` with empty conditional defines, returning `null` if it does not parse. */
	public static function parseProgram(file:SourceFile):Null<AstProgram>
		return try {
			var conditional = ConditionalCompilation.process(file, [], false);
			new Parser(new Lexer(file, conditional.text).tokenizeTable(), null, conditional.inactive).parseProgram();
		} catch (_:haxe.Exception) null;

	public static function functionsOf(program:AstProgram):Array<AstFunction> {
		var all = program.functions.copy();
		for (decl in program.classes)
			all = all.concat(decl.methods);
		for (decl in program.interfaces)
			all = all.concat(decl.methods);
		for (decl in program.abstracts)
			all = all.concat(decl.methods);
		for (decl in program.enums)
			if (decl.methods != null)
				all = all.concat(decl.methods);
		return all;
	}

	public static function initializersOf(program:AstProgram):Array<AstExpression> {
		var all:Array<AstExpression> = [];
		function add(fields:Null<Array<compiler.syntax.Ast.AstField>>):Void
			if (fields != null)
				for (field in fields)
					if (field.initializer != null)
						all.push(field.initializer);
		add(program.fields);
		for (decl in program.classes)
			add(decl.fields);
		for (decl in program.abstracts)
			add(decl.fields);
		for (decl in program.enums)
			add(decl.fields);
		return all;
	}

	/**
	 * Whether every `catch` clause simply rethrows the exact caught exception (e.g. manual cleanup-and-rethrow
	 * `catch (e) { cleanup(); throw e; }`), rather than catching/handling the exception.
	 */
	static function isPureRethrowTry(catches:Array<compiler.syntax.Ast.AstCatch>):Bool {
		for (clause in catches) {
			if (clause.name == "_" || clause.statements.length == 0)
				return false;
			var last = clause.statements[clause.statements.length - 1];
			while (true)
				switch last {
					case AnnotatedStatement(_, inner, _):
						last = inner;
					default:
						break;
				}
			switch last {
				case Throw(Variable(name, _, _), _) if (name == clause.name):
				default:
					return false;
			}
		}
		return true;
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
				var outerInTry = inTry;
				if (catches.length > 0 && !isPureRethrowTry(catches))
					inTry = true;
				walkStatements(tryBranch);
				inTry = outerInTry;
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
			case Call(name, args, span):
				for (a in args)
					walkExpr(a);
				if (inTry && args.length == 0 && StringTools.endsWith(name, ".unwrap"))
					findings.push({start: span.end > span.start ? span.end - 1 : span.start});
			case New(_, args, _) | NewGeneric(_, _, args, _):
				for (a in args)
					walkExpr(a);
			case ClosureCall(callee, args, _):
				walkExpr(callee);
				for (a in args)
					walkExpr(a);
			case MethodCall(obj, name, args, span):
				walkExpr(obj);
				for (a in args)
					walkExpr(a);
				if (inTry && name == "unwrap" && args.length == 0)
					findings.push({start: span.end > span.start ? span.end - 1 : span.start});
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
				var outerInTry = inTry;
				inTry = false;
				for (arg in args)
					if (arg.defaultValue != null)
						walkExpr(arg.defaultValue);
				walkStatements(stmts);
				inTry = outerInTry;
			case IntegerLiteral(_, _) | HexBitsLiteral(_, _) | Int64Literal(_, _) | FloatLiteral(_, _)
				| QuantityLiteral(_, _, _)
				| StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Unreachable(_) | EmptyExpression(_)
				| ErrorExpression(_) | Variable(_, _, _) | TemporaryVariable(_, _) | DeclaredVariable(_, _, _)
				| DefaultArgument(_) | BreakExpression(_) | ContinueExpression(_) | NativeLayoutQuery(_, _, _, _)
				| KeyPathLiteral(_, _, _) | NewMap(_, _, _):
		}
	}
}
