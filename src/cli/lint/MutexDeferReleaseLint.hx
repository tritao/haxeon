package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;

/** One `<receiver>.acquire()` call without a matching `<receiver>.release()` in the same function/block. */
typedef MutexDeferRelease = {
	final start:Int;
	final receiver:String;
}

/**
 * Opt-in syntax/AST lint rule `mutex-defer-release`: flags zero-argument `<receiver>.acquire()` calls on simple
 * identifier/field paths (e.g. `lock.acquire()`, `this.mutex.acquire()`) when the enclosing function/lambda scope
 * contains no matching `<receiver>.release()` call (in a `defer`, cleanup, or body).
 */
class MutexDeferReleaseLint {
	final findings:Array<MutexDeferRelease> = [];

	function new() {}

	public static function find(path:String, source:String):Array<MutexDeferRelease> {
		var program = UnwrapInTryLint.parseProgram(new SourceFile(path, source));
		return program == null ? [] : findInProgram(program);
	}

	public static function findInProgram(program:AstProgram):Array<MutexDeferRelease> {
		var walker = new MutexDeferReleaseLint();
		for (fn in UnwrapInTryLint.functionsOf(program)) {
			for (arg in fn.arguments)
				if (arg.defaultValue != null)
					walker.checkScope([], [arg.defaultValue]);
			walker.checkScope(fn.body.decode(), []);
		}
		for (init in UnwrapInTryLint.initializersOf(program))
			walker.checkScope([], [init]);
		walker.findings.sort((a, b) -> a.start - b.start);
		return walker.findings;
	}

	function checkScope(stmts:Array<AstStatement>, exprs:Array<AstExpression>):Void {
		var released:Map<String, Bool> = [];
		for (stmt in stmts)
			collectReleasesStmt(stmt, released);
		for (expr in exprs)
			collectReleasesExpr(expr, released);
		for (stmt in stmts)
			walkStmt(stmt, released);
		for (expr in exprs)
			walkExpr(expr, released);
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

	static function simplePath(expr:AstExpression):Null<String>
		return switch unwrapAnnotated(expr) {
			case Variable(name, _, _):
				name;
			case Member(obj, name, _):
				var prefix = simplePath(obj);
				prefix == null ? null : '$prefix.$name';
			default:
				null;
		};

	static function dottedReceiver(callName:String, suffix:String):Null<String> {
		if (!StringTools.endsWith(callName, suffix))
			return null;
		var receiver = callName.substr(0, callName.length - suffix.length);
		return receiver.length > 0 ? receiver : null;
	}

	function collectReleasesStmt(stmt:AstStatement, released:Map<String, Bool>):Void {
		switch stmt {
			case AnnotatedStatement(_, inner, _):
				collectReleasesStmt(inner, released);
			case VarDeclaration(_, _, init, _, _) | ScopedDeclaration(_, _, init, _, _)
				| TemporaryDeclaration(_, _, init, _):
				collectReleasesExpr(init, released);
			case Assignment(_, expr, _, _, _) | TemporaryAssignment(_, expr, _) | DeclaredAssignment(_, _, expr, _):
				collectReleasesExpr(expr, released);
			case IndexAssignment(arr, idx, expr, _):
				collectReleasesExpr(arr, released);
				collectReleasesExpr(idx, released);
				collectReleasesExpr(expr, released);
			case FieldAssignment(obj, _, expr, _):
				collectReleasesExpr(obj, released);
				collectReleasesExpr(expr, released);
			case Return(expr, _) | Throw(expr, _) | Expression(expr, _):
				collectReleasesExpr(expr, released);
			case Defer(body, _):
				for (s in body)
					collectReleasesStmt(s, released);
			case Try(tryBranch, catches, _):
				for (s in tryBranch)
					collectReleasesStmt(s, released);
				for (clause in catches)
					for (s in clause.statements)
						collectReleasesStmt(s, released);
			case If(cond, thenBranch, elseBranch, _):
				collectReleasesExpr(cond, released);
				for (s in thenBranch)
					collectReleasesStmt(s, released);
				for (s in elseBranch)
					collectReleasesStmt(s, released);
			case While(cond, body, _):
				collectReleasesExpr(cond, released);
				for (s in body)
					collectReleasesStmt(s, released);
			case DoWhile(body, cond, _):
				for (s in body)
					collectReleasesStmt(s, released);
				collectReleasesExpr(cond, released);
			case ForIn(_, _, iterable, body, _, _, _):
				collectReleasesExpr(iterable, released);
				for (s in body)
					collectReleasesStmt(s, released);
			case Switch(expr, cases, defaultBranch, _, _):
				collectReleasesExpr(expr, released);
				for (c in cases) {
					for (p in c.patterns)
						collectReleasesExpr(p, released);
					if (c.guard != null)
						collectReleasesExpr(c.guard, released);
					for (s in c.statements)
						collectReleasesStmt(s, released);
				}
				for (s in defaultBranch)
					collectReleasesStmt(s, released);
			case ErrorStatement(_) | UninitializedDeclaration(_, _, _, _) | ReturnVoid(_) | Break(_) | Continue(_)
				| Increment(_, _, _, _):
		}
	}

	function collectReleasesExpr(expr:AstExpression, released:Map<String, Bool>):Void {
		switch expr {
			case MethodCall(obj, "release", args, _):
				if (args.length == 0) {
					var recv = simplePath(obj);
					if (recv != null)
						released.set(recv, true);
				}
				collectReleasesExpr(obj, released);
				for (a in args)
					collectReleasesExpr(a, released);
			case Call(name, args, _):
				if (args.length == 0) {
					var recv = dottedReceiver(name, ".release");
					if (recv != null)
						released.set(recv, true);
				}
				for (a in args)
					collectReleasesExpr(a, released);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _)
				| IsType(obj, _, _) | TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _)
				| PostfixIncrement(obj, _, _) | Capture(_, obj, _):
				collectReleasesExpr(obj, released);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | Equal(l, r, _) | NotEqual(l, r, _) | And(l, r, _) | Or(l, r, _)
				| Range(l, r, _) | Index(l, r, _) | Extractor(l, r, _):
				collectReleasesExpr(l, released);
				collectReleasesExpr(r, released);
			case Conditional(c, t, f, _):
				collectReleasesExpr(c, released);
				collectReleasesExpr(t, released);
				collectReleasesExpr(f, released);
			case BlockExpression(stmts, res, _):
				for (s in stmts)
					collectReleasesStmt(s, released);
				collectReleasesExpr(res, released);
			case SwitchExpression(subject, cases, defaultExpr, _):
				collectReleasesExpr(subject, released);
				for (c in cases) {
					for (p in c.patterns)
						collectReleasesExpr(p, released);
					if (c.guard != null)
						collectReleasesExpr(c.guard, released);
					collectReleasesExpr(c.result, released);
				}
				if (defaultExpr != null)
					collectReleasesExpr(defaultExpr, released);
			case ObjectLiteral(fields, _):
				for (f in fields)
					collectReleasesExpr(f.value, released);
			case ArrayLiteral(values, _):
				for (v in values)
					collectReleasesExpr(v, released);
			case MapLiteral(entries, _):
				for (e in entries) {
					collectReleasesExpr(e.key, released);
					collectReleasesExpr(e.value, released);
				}
			case ArrayComprehension(_, _, iter, cond, val, _, _, _, _):
				collectReleasesExpr(iter, released);
				if (cond != null)
					collectReleasesExpr(cond, released);
				collectReleasesExpr(val, released);
			case MapComprehension(_, _, iter, cond, key, val, _, _, _):
				collectReleasesExpr(iter, released);
				if (cond != null)
					collectReleasesExpr(cond, released);
				collectReleasesExpr(key, released);
				collectReleasesExpr(val, released);
			case New(_, args, _) | NewGeneric(_, _, args, _):
				for (a in args)
					collectReleasesExpr(a, released);
			case ClosureCall(callee, args, _):
				collectReleasesExpr(callee, released);
				for (a in args)
					collectReleasesExpr(a, released);
			case MethodCall(obj, _, args, _):
				collectReleasesExpr(obj, released);
				for (a in args)
					collectReleasesExpr(a, released);
			case GenericCall(inner, _, _):
				collectReleasesExpr(inner, released);
			case ObjectInitializer(target, fields, _):
				collectReleasesExpr(target, released);
				for (f in fields)
					collectReleasesExpr(f.value, released);
			case NewArray(_, len, _):
				collectReleasesExpr(len, released);
			case AssignmentValue(stmt, _):
				collectReleasesStmt(stmt, released);
			case Lambda(_, _, _, _, _, _, _, _):
				// A release inside a nested lambda does not release the outer scope's lock on exit.
			case IntegerLiteral(_, _) | HexBitsLiteral(_, _) | Int64Literal(_, _) | FloatLiteral(_, _)
				| StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Unreachable(_) | EmptyExpression(_)
				| ErrorExpression(_) | Variable(_, _, _) | TemporaryVariable(_, _) | DeclaredVariable(_, _, _)
				| DefaultArgument(_) | BreakExpression(_) | ContinueExpression(_) | NativeLayoutQuery(_, _, _, _)
				| KeyPathLiteral(_, _, _) | NewMap(_, _, _):
		}
	}

	function walkStmt(stmt:AstStatement, released:Map<String, Bool>):Void {
		switch stmt {
			case AnnotatedStatement(_, inner, _):
				walkStmt(inner, released);
			case VarDeclaration(_, _, init, _, _) | ScopedDeclaration(_, _, init, _, _)
				| TemporaryDeclaration(_, _, init, _):
				walkExpr(init, released);
			case Assignment(_, expr, _, _, _) | TemporaryAssignment(_, expr, _) | DeclaredAssignment(_, _, expr, _):
				walkExpr(expr, released);
			case IndexAssignment(arr, idx, expr, _):
				walkExpr(arr, released);
				walkExpr(idx, released);
				walkExpr(expr, released);
			case FieldAssignment(obj, _, expr, _):
				walkExpr(obj, released);
				walkExpr(expr, released);
			case Return(expr, _) | Throw(expr, _) | Expression(expr, _):
				walkExpr(expr, released);
			case Defer(body, _):
				for (s in body)
					walkStmt(s, released);
			case Try(tryBranch, catches, _):
				for (s in tryBranch)
					walkStmt(s, released);
				for (clause in catches)
					for (s in clause.statements)
						walkStmt(s, released);
			case If(cond, thenBranch, elseBranch, _):
				walkExpr(cond, released);
				for (s in thenBranch)
					walkStmt(s, released);
				for (s in elseBranch)
					walkStmt(s, released);
			case While(cond, body, _):
				walkExpr(cond, released);
				for (s in body)
					walkStmt(s, released);
			case DoWhile(body, cond, _):
				for (s in body)
					walkStmt(s, released);
				walkExpr(cond, released);
			case ForIn(_, _, iterable, body, _, _, _):
				walkExpr(iterable, released);
				for (s in body)
					walkStmt(s, released);
			case Switch(expr, cases, defaultBranch, _, _):
				walkExpr(expr, released);
				for (c in cases) {
					for (p in c.patterns)
						walkExpr(p, released);
					if (c.guard != null)
						walkExpr(c.guard, released);
					for (s in c.statements)
						walkStmt(s, released);
				}
				for (s in defaultBranch)
					walkStmt(s, released);
			case ErrorStatement(_) | UninitializedDeclaration(_, _, _, _) | ReturnVoid(_) | Break(_) | Continue(_)
				| Increment(_, _, _, _):
		}
	}

	function walkExpr(expr:AstExpression, released:Map<String, Bool>):Void {
		switch expr {
			case MethodCall(obj, "acquire", args, span):
				if (args.length == 0) {
					var recv = simplePath(obj);
					if (recv != null && !released.exists(recv))
						findings.push({start: span.start, receiver: recv});
				}
				walkExpr(obj, released);
				for (a in args)
					walkExpr(a, released);
			case Call(name, args, span):
				if (args.length == 0) {
					var recv = dottedReceiver(name, ".acquire");
					if (recv != null && !released.exists(recv))
						findings.push({start: span.start, receiver: recv});
				}
				for (a in args)
					walkExpr(a, released);
			case Lambda(args, stmts, _, _, _, _, _, _):
				var defaults:Array<AstExpression> = [];
				for (arg in args)
					if (arg.defaultValue != null)
						defaults.push(arg.defaultValue);
				checkScope(stmts, defaults);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _)
				| IsType(obj, _, _) | TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _)
				| PostfixIncrement(obj, _, _) | Capture(_, obj, _):
				walkExpr(obj, released);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | Equal(l, r, _) | NotEqual(l, r, _) | And(l, r, _) | Or(l, r, _)
				| Range(l, r, _) | Index(l, r, _) | Extractor(l, r, _):
				walkExpr(l, released);
				walkExpr(r, released);
			case Conditional(c, t, f, _):
				walkExpr(c, released);
				walkExpr(t, released);
				walkExpr(f, released);
			case BlockExpression(stmts, res, _):
				for (s in stmts)
					walkStmt(s, released);
				walkExpr(res, released);
			case SwitchExpression(subject, cases, defaultExpr, _):
				walkExpr(subject, released);
				for (c in cases) {
					for (p in c.patterns)
						walkExpr(p, released);
					if (c.guard != null)
						walkExpr(c.guard, released);
					walkExpr(c.result, released);
				}
				if (defaultExpr != null)
					walkExpr(defaultExpr, released);
			case ObjectLiteral(fields, _):
				for (f in fields)
					walkExpr(f.value, released);
			case ArrayLiteral(values, _):
				for (v in values)
					walkExpr(v, released);
			case MapLiteral(entries, _):
				for (e in entries) {
					walkExpr(e.key, released);
					walkExpr(e.value, released);
				}
			case ArrayComprehension(_, _, iter, cond, val, _, _, _, _):
				walkExpr(iter, released);
				if (cond != null)
					walkExpr(cond, released);
				walkExpr(val, released);
			case MapComprehension(_, _, iter, cond, key, val, _, _, _):
				walkExpr(iter, released);
				if (cond != null)
					walkExpr(cond, released);
				walkExpr(key, released);
				walkExpr(val, released);
			case New(_, args, _) | NewGeneric(_, _, args, _):
				for (a in args)
					walkExpr(a, released);
			case ClosureCall(callee, args, _):
				walkExpr(callee, released);
				for (a in args)
					walkExpr(a, released);
			case MethodCall(obj, _, args, _):
				walkExpr(obj, released);
				for (a in args)
					walkExpr(a, released);
			case GenericCall(inner, _, _):
				walkExpr(inner, released);
			case ObjectInitializer(target, fields, _):
				walkExpr(target, released);
				for (f in fields)
					walkExpr(f.value, released);
			case NewArray(_, len, _):
				walkExpr(len, released);
			case AssignmentValue(stmt, _):
				walkStmt(stmt, released);
			case IntegerLiteral(_, _) | HexBitsLiteral(_, _) | Int64Literal(_, _) | FloatLiteral(_, _)
				| StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Unreachable(_) | EmptyExpression(_)
				| ErrorExpression(_) | Variable(_, _, _) | TemporaryVariable(_, _) | DeclaredVariable(_, _, _)
				| DefaultArgument(_) | BreakExpression(_) | ContinueExpression(_) | NativeLayoutQuery(_, _, _, _)
				| KeyPathLiteral(_, _, _) | NewMap(_, _, _):
		}
	}
}
