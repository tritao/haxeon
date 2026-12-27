package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;

/** One 32-bit `Math.round`/`floor`/`ceil` overflow risk found by opt-in rule `math-round-overflow`. */
typedef MathRoundOverflow = {
	final start:Int;
	final message:String;
}

/**
 * Opt-in syntax/AST lint rule `math-round-overflow`: flags two common 32-bit `Int` truncation bugs:
 * 1. Scaled `Math.round(x * scale) / divisor` (or `Math.floor`/`Math.ceil`), which silently wraps above `2^31 - 1`
 *    even though the result is immediately promoted back to `Float` — recommend `Float.roundTo(places)` or `Math.fround(...)`.
 * 2. `Int64.fromFloat(Math.round(...))` (including `Math.max(..., Math.round(...))`), which truncates to 32-bit `Int`
 *    before widening to `Int64` — recommend `x.round().toInt64()`.
 */
class MathRoundOverflowLint {
	final findings:Array<MathRoundOverflow> = [];

	function new() {}

	public static function find(path:String, source:String):Array<MathRoundOverflow> {
		var program = UnwrapInTryLint.parseProgram(new SourceFile(path, source));
		return program == null ? [] : findInProgram(program);
	}

	public static function findInProgram(program:AstProgram):Array<MathRoundOverflow> {
		var walker = new MathRoundOverflowLint();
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

	static function isMathIntRoundName(name:String):Bool
		return name == "round" || name == "floor" || name == "ceil";

	static function isMathTarget(expr:AstExpression):Bool
		return switch expr {
			case AnnotatedExpression(_, inner, _):
				isMathTarget(inner);
			case Variable("Math" | "std.Math", _, _):
				true;
			case Member(Variable("std", _, _), "Math", _):
				true;
			default:
				false;
		};

	static function isInt64Target(expr:AstExpression):Bool
		return switch expr {
			case AnnotatedExpression(_, inner, _):
				isInt64Target(inner);
			case Variable("Int64" | "std.Int64" | "haxe.Int64", _, _):
				true;
			case Member(Variable("std" | "haxe", _, _), "Int64", _):
				true;
			default:
				false;
		};

	static function matchMathIntRoundCall(expr:AstExpression):Null<{name:String, arg:AstExpression, start:Int}>
		return switch expr {
			case AnnotatedExpression(_, inner, _):
				matchMathIntRoundCall(inner);
			case MethodCall(obj, name, args,
				span) if (isMathTarget(obj) && isMathIntRoundName(name) && args.length == 1):
				{name: name, arg: args[0], start: span.start};
			case Call(name, args, span)
				if (args.length == 1
				&& (name == "Math.round" || name == "Math.floor" || name == "Math.ceil"
				|| name == "std.Math.round" || name == "std.Math.floor" || name == "std.Math.ceil")):
				final dot = name.lastIndexOf(".");
				{name: dot >= 0 ? name.substr(dot + 1) : name, arg: args[0], start: span.start};
			default:
				null;
		};

	static function containsMultiplication(expr:AstExpression):Bool
		return switch expr {
			case AnnotatedExpression(_, inner, _):
				containsMultiplication(inner);
			case Mul(_, _, _):
				true;
			case Negate(inner, _):
				containsMultiplication(inner);
			case Add(l, r, _) | Sub(l, r, _):
				containsMultiplication(l) || containsMultiplication(r);
			default:
				false;
		};

	static function findNestedMathIntRound(expr:AstExpression):Null<{name:String, start:Int}> {
		final direct = matchMathIntRoundCall(expr);
		if (direct != null)
			return {name: direct.name, start: direct.start};
		return switch expr {
			case AnnotatedExpression(_, inner, _) | Negate(inner, _):
				findNestedMathIntRound(inner);
			case MethodCall(obj, "max" | "min", args, _) if (isMathTarget(obj)):
				for (a in args) {
					final hit = findNestedMathIntRound(a);
					if (hit != null)
						return hit;
				}
				null;
			case Call("Math.max" | "Math.min" | "std.Math.max" | "std.Math.min", args, _):
				for (a in args) {
					final hit = findNestedMathIntRound(a);
					if (hit != null)
						return hit;
				}
				null;
			default:
				null;
		};
	}

	static function isInt64FromFloat(expr:AstExpression):Null<AstExpression>
		return switch expr {
			case MethodCall(obj, "fromFloat", args, _) if (isInt64Target(obj) && args.length == 1):
				args[0];
			case Call("Int64.fromFloat" | "std.Int64.fromFloat" | "haxe.Int64.fromFloat", args,
				_) if (args.length == 1):
				args[0];
			default:
				null;
		};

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
		final int64Arg = isInt64FromFloat(expr);
		if (int64Arg != null) {
			final nested = findNestedMathIntRound(int64Arg);
			if (nested != null) {
				findings.push({
					start: nested.start,
					message: 'Math.${nested.name}() truncates to 32-bit Int before Int64.fromFloat (overflows past 2^31-1); use x.${nested.name}().toInt64() instead'
				});
			}
		}

		switch expr {
			case Div(l, r, _):
				final call = matchMathIntRoundCall(l);
				if (call != null && containsMultiplication(call.arg)) {
					final floatHelper = call.name == "round"
						? "Float.roundTo(places) or Math.fround(...)" : 'Math.f${call.name}(...)';
					findings.push({
						start: call.start,
						message: 'Scaled Math.${call.name}() returns a 32-bit Int and overflows past 2^31-1; use $floatHelper instead'
					});
				}
				walkExpr(l);
				walkExpr(r);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _)
				| IsType(obj, _, _) | SafeCast(obj, _, _) | TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _)
				| PostfixIncrement(obj, _, _) | Capture(_, obj, _):
				walkExpr(obj);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Equal(l, r, _) | NotEqual(l, r, _) | Less(l, r, _)
				| LessEqual(l, r, _) | Greater(l, r, _) | GreaterEqual(l, r, _) | And(l, r, _) | Or(l, r, _)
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
