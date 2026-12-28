package lint;

import compiler.core.Source.SourceFile;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;

/** One `== Math.NaN`, `!= Math.NaN`, or self-comparison (`x == x` / `x != x`) found by opt-in rule `nan-comparison`. */
typedef NanComparison = {
	final start:Int;
	final op:String;
	final ?selfName:String;
}

/**
 * Opt-in syntax/AST lint rule `nan-comparison`: flags `x == Math.NaN`, `x != Math.NaN`, `Math.NaN == x`, and
 * `Math.NaN != x` (since IEEE 754 `NaN` is never equal to anything, including itself).
 */
class NanComparisonLint {
	final findings:Array<NanComparison> = [];

	function new() {}

	/** What the rule says of a comparison it finds. */
	public static function message(item:NanComparison):String
		return item.selfName != null
			? 'Self-comparison "${item.selfName} ${item.op} ${item.selfName}" '
			+ '(if testing Float NaN, use ${item.op == "!=" ? '${item.selfName}.isNaN()' : '!${item.selfName}.isNaN()'} or .isFinite(); otherwise this is a bug)'
			: 'Comparing with Math.NaN using "${item.op}" is always ${item.op == "==" ? "false" : "true"}; use ${item.op == "==" ? "Math.isNaN(x)" : "!Math.isNaN(x)"} instead';

	public static function find(path:String, source:String):Array<NanComparison> {
		var program = UnwrapInTryLint.parseProgram(new SourceFile(path, source));
		return program == null ? [] : findInProgram(program);
	}

	public static function findInProgram(program:AstProgram):Array<NanComparison> {
		var walker = new NanComparisonLint();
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

	static function isMathNan(expr:AstExpression):Bool
		return switch expr {
			case AnnotatedExpression(_, inner, _):
				isMathNan(inner);
			case Variable("Math.NaN" | "std.Math.NaN", _, _):
				true;
			case Member(Variable("Math", _, _), "NaN", _):
				true;
			case Member(Variable("std.Math", _, _), "NaN", _):
				true;
			case Member(Member(Variable("std", _, _), "Math", _), "NaN", _):
				true;
			default:
				false;
		};

	static function simplePath(expr:AstExpression):Null<String>
		return switch expr {
			case AnnotatedExpression(_, inner, _):
				simplePath(inner);
			case Variable(name, _, _):
				name;
			case Member(obj, name, _):
				var prefix = simplePath(obj);
				prefix == null ? null : '$prefix.$name';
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
		switch expr {
			case Equal(l, r, span):
				if (isMathNan(l) || isMathNan(r))
					findings.push({start: span.start, op: "=="});
				else {
					var lp = simplePath(l);
					if (lp != null && lp == simplePath(r))
						findings.push({start: span.start, op: "==", selfName: lp});
				}
				walkExpr(l);
				walkExpr(r);
			case NotEqual(l, r, span):
				if (isMathNan(l) || isMathNan(r))
					findings.push({start: span.start, op: "!="});
				else {
					var lp = simplePath(l);
					if (lp != null && lp == simplePath(r))
						findings.push({start: span.start, op: "!=", selfName: lp});
				}
				walkExpr(l);
				walkExpr(r);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _)
				| IsType(obj, _, _) | SafeCast(obj, _, _) | TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _)
				| PostfixIncrement(obj, _, _) | Capture(_, obj, _):
				walkExpr(obj);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | And(l, r, _) | Or(l, r, _) | Range(l, r, _) | Index(l, r, _)
				| Extractor(l, r, _):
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
