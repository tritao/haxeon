package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstTypeConstraint;

/** One explicit `Dynamic` type annotation found by opt-in rule `no-dynamic`. */
typedef NoDynamic = {
	final start:Int;
}

/**
 * Opt-in syntax/AST lint rule `no-dynamic`: flags explicit `Dynamic` type annotations (e.g. `:Dynamic`,
 * `Array<Dynamic>`, `Map<String, Dynamic>`, `Null<Dynamic>`, typedef fields, catches, casts).
 */
class NoDynamicLint {
	final findings:Array<NoDynamic> = [];

	function new() {}

	public static function find(path:String, source:String):Array<NoDynamic> {
		var program = UnwrapInTryLint.parseProgram(new SourceFile(path, source));
		return program == null ? [] : findInProgram(program);
	}

	public static function findInProgram(program:AstProgram):Array<NoDynamic> {
		var walker = new NoDynamicLint();
		walker.walkFields(program.fields);
		for (fn in program.functions)
			walker.walkFunction(fn);
		for (alias in program.aliases) {
			walker.walkConstraints(alias.typeConstraints);
			walker.walkType(alias.type, alias.span.start);
		}
		for (decl in program.classes) {
			walker.walkConstraints(decl.typeConstraints);
			if (decl.base != null)
				walker.walkType(decl.base, decl.span.start);
			for (iface in decl.interfaces)
				walker.walkType(iface, decl.span.start);
			walker.walkFields(decl.fields);
			for (fn in decl.methods)
				walker.walkFunction(fn);
		}
		for (decl in program.interfaces) {
			walker.walkConstraints(decl.typeConstraints);
			for (base in decl.bases)
				walker.walkType(base, decl.span.start);
			walker.walkFields(decl.fields);
			for (fn in decl.methods)
				walker.walkFunction(fn);
		}
		for (decl in program.abstracts) {
			walker.walkConstraints(decl.typeConstraints);
			if (decl.conformances != null)
				for (c in decl.conformances)
					walker.walkType(c, decl.span.start);
			walker.walkType(decl.underlying, decl.span.start);
			for (t in decl.fromTypes)
				walker.walkType(t, decl.span.start);
			for (t in decl.toTypes)
				walker.walkType(t, decl.span.start);
			walker.walkFields(decl.fields);
			for (fn in decl.methods)
				walker.walkFunction(fn);
		}
		for (decl in program.enums) {
			walker.walkConstraints(decl.typeConstraints);
			if (decl.conformances != null)
				for (c in decl.conformances)
					walker.walkType(c, decl.span.start);
			for (c in decl.cases) {
				for (p in c.params)
					walker.walkType(p.type, p.span.start);
				if (c.constants != null)
					for (cv in c.constants)
						walker.walkExpr(cv.value);
			}
			if (decl.constants != null)
				for (c in decl.constants) {
					walker.walkType(c.type, c.span.start);
					if (c.defaultValue != null)
						walker.walkExpr(c.defaultValue);
				}
			walker.walkFields(decl.fields);
			if (decl.methods != null)
				for (fn in decl.methods)
					walker.walkFunction(fn);
		}
		return walker.findings;
	}

	function walkConstraints(constraints:Null<Array<AstTypeConstraint>>):Void {
		if (constraints != null)
			for (c in constraints)
				walkType(c.type, c.span.start);
	}

	function walkFields(fields:Null<Array<AstField>>):Void {
		if (fields != null)
			for (field in fields) {
				if (field.type != null)
					walkType(field.type, (field.declarationSpan ?? field.span).start);
				if (field.initializer != null)
					walkExpr(field.initializer);
			}
	}

	function walkFunction(fn:AstFunction):Void {
		walkConstraints(fn.typeConstraints);
		for (arg in fn.arguments) {
			walkType(arg.type, arg.span.start);
			if (arg.defaultValue != null)
				walkExpr(arg.defaultValue);
		}
		walkType(fn.result, (fn.nameSpan ?? fn.span).start);
		walkStatements(fn.body.decode());
	}

	function walkType(type:AstType, start:Int):Void {
		switch type {
			case NamedType(name):
				if (name == "Dynamic")
					findings.push({start: start});
			case AppliedType(name, args):
				if (name == "Dynamic")
					findings.push({start: start});
				for (arg in args)
					walkType(arg, start);
			case ArrayType(element) | NullableType(element):
				walkType(element, start);
			case MapType(key, value):
				walkType(key, start);
				walkType(value, start);
			case FunctionType(args, result, _):
				for (arg in args)
					walkType(arg, start);
				walkType(result, start);
			case AnonymousType(fields):
				for (f in fields)
					walkType(f.type, f.span.start);
			case IntType | BoolType | FloatType | StringType | VoidType | InferredType | ErrorType(_)
				| NativeAbstractType(_, _):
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
			case UninitializedDeclaration(_, type, span, _):
				walkType(type, span.start);
			case VarDeclaration(_, type, init, span, _) | ScopedDeclaration(_, type, init, span, _)
				| TemporaryDeclaration(_, type, init, span):
				if (type != null)
					walkType(type, span.start);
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
				for (clause in catches) {
					walkType(clause.type, clause.span.start);
					walkStatements(clause.statements);
				}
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
			case ErrorStatement(_) | ReturnVoid(_) | Break(_) | Continue(_) | Increment(_, _, _, _):
		}
	}

	function walkExpr(expr:AstExpression):Void {
		switch expr {
			case Cast(obj, target, span):
				walkExpr(obj);
				if (target != null)
					walkType(target, span.start);
			case CheckType(obj, type, span) | IsType(obj, type, span) | SafeCast(obj, type, span):
				walkExpr(obj);
				walkType(type, span.start);
			case GenericCall(inner, typeArgs, span):
				walkExpr(inner);
				for (t in typeArgs)
					walkType(t, span.start);
			case NewGeneric(_, typeArgs, args, span):
				for (t in typeArgs)
					walkType(t, span.start);
				for (a in args)
					walkExpr(a);
			case NewArray(element, len, span):
				walkType(element, span.start);
				walkExpr(len);
			case NewMap(key, value, span):
				walkType(key, span.start);
				walkType(value, span.start);
			case NativeLayoutQuery(_, type, _, span):
				walkType(type, span.start);
			case KeyPathLiteral(root, _, span):
				walkType(root, span.start);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | TextOf(obj, _) | Spread(obj, _)
				| NamedArgument(_, obj, _) | PostfixIncrement(obj, _, _) | Capture(_, obj, _):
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
			case Call(_, args, _) | New(_, args, _):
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
			case ObjectInitializer(target, fields, _):
				walkExpr(target);
				for (f in fields)
					walkExpr(f.value);
			case AssignmentValue(stmt, _):
				walkStmt(stmt);
			case Lambda(args, stmts, _, _, _, _, generic, _):
				if (generic != null)
					walkConstraints(generic.constraints);
				for (arg in args) {
					walkType(arg.type, arg.span.start);
					if (arg.defaultValue != null)
						walkExpr(arg.defaultValue);
				}
				walkStatements(stmts);
			case IntegerLiteral(_, _) | HexBitsLiteral(_, _) | Int64Literal(_, _) | FloatLiteral(_, _)
				| QuantityLiteral(_, _, _)
				| StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Unreachable(_) | EmptyExpression(_)
				| ErrorExpression(_) | Variable(_, _, _) | TemporaryVariable(_, _) | DeclaredVariable(_, _, _)
				| DefaultArgument(_) | BreakExpression(_) | ContinueExpression(_):
		}
	}
}
