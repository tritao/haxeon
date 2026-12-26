package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.ScopeMetadata;

/** One `@:nullSafety(Off)` or `@:nullSafety(false)` annotation found by opt-in rule `no-null-safety-off`. */
typedef NoNullSafetyOff = {
	final start:Int;
	final form:String;
}

/**
 * Opt-in syntax/AST lint rule `no-null-safety-off`: flags `@:nullSafety(Off)` (and `@:nullSafety(false)` on
 * declarations) on classes, structs, interfaces, abstracts, enums, type aliases, fields, methods, parameters,
 * statements, and expressions.
 */
class NoNullSafetyOffLint {
	final findings:Array<NoNullSafetyOff> = [];

	function new() {}

	public static function find(path:String, source:String):Array<NoNullSafetyOff> {
		var program = UnwrapInTryLint.parseProgram(new SourceFile(path, source));
		return program == null ? [] : findInProgram(program);
	}

	public static function findInProgram(program:AstProgram):Array<NoNullSafetyOff> {
		var walker = new NoNullSafetyOffLint();
		walker.checkFields(program.fields);
		for (fn in program.functions)
			walker.checkFunction(fn);
		for (alias in program.aliases) {
			walker.checkMetadata(alias.metadata);
			walker.checkType(alias.type);
		}
		for (decl in program.classes) {
			walker.checkMetadata(decl.metadata);
			walker.checkFields(decl.fields);
			for (fn in decl.methods)
				walker.checkFunction(fn);
		}
		for (decl in program.interfaces) {
			walker.checkMetadata(decl.documentationMetadata);
			walker.checkFields(decl.fields);
			for (fn in decl.methods)
				walker.checkFunction(fn);
		}
		for (decl in program.abstracts) {
			walker.checkMetadata(decl.metadata);
			walker.checkFields(decl.fields);
			for (fn in decl.methods)
				walker.checkFunction(fn);
		}
		for (decl in program.enums) {
			walker.checkMetadata(decl.metadata);
			for (c in decl.cases) {
				walker.checkMetadata(c.metadata);
				if (c.constants != null)
					for (cv in c.constants)
						walker.walkExpr(cv.value);
			}
			if (decl.constants != null)
				for (c in decl.constants) {
					walker.checkMetadata(c.metadata);
					if (c.defaultValue != null)
						walker.walkExpr(c.defaultValue);
				}
			walker.checkFields(decl.fields);
			if (decl.methods != null)
				for (fn in decl.methods)
					walker.checkFunction(fn);
		}
		walker.findings.sort((a, b) -> a.start - b.start);
		return walker.findings;
	}

	function checkMetadata(metadata:Null<Array<AstMetadata>>):Void {
		if (metadata == null)
			return;
		for (entry in metadata) {
			if (entry.name != "nullSafety" || entry.arguments.length != 1)
				continue;
			var arg = entry.arguments[0];
			switch arg {
				case Variable("Off", _) | Variable("NullSafetyMode.Off", _)
					| Member(Variable("NullSafetyMode", _), "Off", _):
					findings.push({start: entry.span.start, form: "@:nullSafety(Off)"});
				case BoolLiteral(false, _):
					findings.push({start: entry.span.start, form: "@:nullSafety(false)"});
				default:
			}
		}
	}

	function checkFields(fields:Null<Array<AstField>>):Void {
		if (fields == null)
			return;
		for (field in fields) {
			checkMetadata(field.metadata);
			if (field.type != null)
				checkType(field.type);
			if (field.initializer != null)
				walkExpr(field.initializer);
		}
	}

	function checkFunction(fn:AstFunction):Void {
		checkMetadata(fn.metadata);
		for (arg in fn.arguments) {
			checkMetadata(arg.metadata);
			checkType(arg.type);
			if (arg.defaultValue != null)
				walkExpr(arg.defaultValue);
		}
		checkType(fn.result);
		walkStatements(fn.body.decode());
	}

	function checkType(type:AstType):Void {
		switch type {
			case AppliedType(_, args):
				for (a in args)
					checkType(a);
			case ArrayType(el) | NullableType(el):
				checkType(el);
			case MapType(k, v):
				checkType(k);
				checkType(v);
			case FunctionType(args, res, _):
				for (a in args)
					checkType(a);
				checkType(res);
			case AnonymousType(fields):
				for (f in fields) {
					checkMetadata(f.metadata);
					checkType(f.type);
				}
			case IntType | BoolType | FloatType | StringType | VoidType | InferredType | ErrorType(_)
				| NativeAbstractType(_, _) | NamedType(_):
		}
	}

	function walkStatements(stmts:Array<AstStatement>):Void {
		for (stmt in stmts)
			walkStmt(stmt);
	}

	function walkStmt(stmt:AstStatement):Void {
		switch stmt {
			case AnnotatedStatement(metadata, inner, span):
				if (metadata == ScopeMetadata.NullSafetyOff)
					findings.push({start: span.start, form: "@:nullSafety(Off)"});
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
			case AnnotatedExpression(metadata, inner, span):
				if (metadata == ScopeMetadata.NullSafetyOff)
					findings.push({start: span.start, form: "@:nullSafety(Off)"});
				walkExpr(inner);
			case Member(obj, _, _) | Negate(obj, _) | Not(obj, _) | ThrowExpression(obj, _) | Propagate(obj, _)
				| Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _) | IsType(obj, _, _) | SafeCast(obj, _,
				_) | TextOf(obj, _)
				| Spread(obj, _) | NamedArgument(_, obj, _) | PostfixIncrement(obj, _, _) | Capture(_, obj, _):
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
				for (arg in args) {
					checkMetadata(arg.metadata);
					if (arg.defaultValue != null)
						walkExpr(arg.defaultValue);
				}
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
