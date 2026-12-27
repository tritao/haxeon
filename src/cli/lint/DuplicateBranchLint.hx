package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;

/** One duplicate condition, duplicate branch body, or self-assignment found by opt-in rule `duplicate-branch`. */
typedef DuplicateBranch = {
	final start:Int;
	final message:String;
}

/**
 * Opt-in syntax/AST lint rule `duplicate-branch`: flags:
 * - identical `if` / `else if` conditions (when the condition has no calls or assignments),
 * - identical `if` / `else` branch bodies, and
 * - self-assignments `a = a` / `this.a = this.a` / `a.b = a.b` for simple identifier/field paths.
 */
class DuplicateBranchLint {
	final findings:Array<DuplicateBranch> = [];

	function new() {}

	public static function find(path:String, source:String):Array<DuplicateBranch> {
		var program = UnwrapInTryLint.parseProgram(new SourceFile(path, source));
		return program == null ? [] : findInProgram(program);
	}

	public static function findInProgram(program:AstProgram):Array<DuplicateBranch> {
		var walker = new DuplicateBranchLint();
		for (fn in UnwrapInTryLint.functionsOf(program)) {
			for (arg in fn.arguments)
				if (arg.defaultValue != null)
					walker.walkExpr(arg.defaultValue);
			walker.walkStatements(fn.body.decode());
		}
		for (init in UnwrapInTryLint.initializersOf(program))
			walker.walkExpr(init);
		return walker.findings;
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
			case Assignment(name, expr, span, compound, _):
				if (compound != true) {
					switch unwrapAnnotatedExpr(expr) {
						case Variable(rhsName, _, _) if (rhsName == name):
							findings.push({
								start: span.start,
								message: 'Self-assignment "$name = $name" has no effect'
							});
						default:
					}
				}
				walkExpr(expr);
			case TemporaryAssignment(_, expr, _) | DeclaredAssignment(_, _, expr, _):
				walkExpr(expr);
			case IndexAssignment(arr, idx, expr, _):
				walkExpr(arr);
				walkExpr(idx);
				walkExpr(expr);
			case FieldAssignment(obj, field, expr, span):
				var lhsPath = simplePath(obj);
				if (lhsPath != null) {
					switch unwrapAnnotatedExpr(expr) {
						case Member(rhsObj, rhsField, _) if (rhsField == field && simplePath(rhsObj) == lhsPath):
							findings.push({
								start: span.start,
								message: 'Self-assignment "$lhsPath.$field = $lhsPath.$field" has no effect'
							});
						default:
					}
				}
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
			case If(_, _, _, _):
				checkIfChain(stmt);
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

	function checkIfChain(first:AstStatement):Void {
		var seenConditions:Map<String, Bool> = [];
		var bodies:Array<{key:String, span:SourceSpan}> = [];
		var current:Null<AstStatement> = first;
		var isSingleIfElse = false;
		var branchCount = 0;
		var hasElse = false;
		while (current != null) {
			switch unwrapAnnotatedStmt(current) {
				case If(cond, thenBranch, elseBranch, span):
					branchCount++;
					if (isPureExpr(cond)) {
						var condKey = exprKey(cond);
						if (condKey != null) {
							if (seenConditions.exists(condKey))
								findings.push({
									start: exprSpan(cond).start,
									message: "Duplicate condition in if/else-if chain"
								});
							else
								seenConditions.set(condKey, true);
						}
					}
					walkExpr(cond);
					walkStatements(thenBranch);
					var thenKey = stmtListKey(thenBranch);
					if (thenKey != null)
						bodies.push({key: thenKey, span: span});

					if (elseBranch.length == 1 && isIfStmt(elseBranch[0])) {
						current = elseBranch[0];
					} else {
						if (elseBranch.length > 0) {
							hasElse = true;
							isSingleIfElse = branchCount == 1;
							walkStatements(elseBranch);
							var elseKey = stmtListKey(elseBranch);
							if (elseKey != null)
								bodies.push({key: elseKey, span: stmtSpan(elseBranch[0])});
						}
						current = null;
					}
				default:
					current = null;
			}
		}
		if (isSingleIfElse && hasElse && bodies.length == 2 && bodies[0].key == bodies[1].key) {
			findings.push({
				start: bodies[1].span.start,
				message: "Duplicate branch body in if/else statement"
			});
		}
	}

	static function isIfStmt(stmt:AstStatement):Bool
		return switch unwrapAnnotatedStmt(stmt) {
			case If(_, _, _, _): true;
			default: false;
		};

	static function unwrapAnnotatedStmt(stmt:AstStatement):AstStatement {
		var current = stmt;
		while (true)
			switch current {
				case AnnotatedStatement(_, inner, _):
					current = inner;
				default:
					return current;
			}
	}

	static function unwrapAnnotatedExpr(expr:AstExpression):AstExpression {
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
		return switch unwrapAnnotatedExpr(expr) {
			case Variable(name, _, _):
				name;
			case Member(obj, name, _):
				var prefix = simplePath(obj);
				prefix == null ? null : '$prefix.$name';
			default:
				null;
		};

	/** For `x == const` or `const == x`, returns the scrutinee path `x`; otherwise null. */
	static function eqScrutinee(expr:AstExpression):Null<String>
		return switch unwrapAnnotatedExpr(expr) {
			case Equal(l, r, _):
				var lp = simplePath(l);
				if (lp != null && isConstExpr(r))
					lp;
				else {
					var rp = simplePath(r);
					rp != null && isConstExpr(l) ? rp : null;
				}
			default:
				null;
		};

	static function isConstExpr(expr:AstExpression):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case IntegerLiteral(_, _) | FloatLiteral(_, _) | StringLiteral(_, _) | BoolLiteral(_, _)
				| NullLiteral(_):
				true;
			default:
				false;
		};

	static function isPureExpr(expr:AstExpression):Bool
		return switch expr {
			case AnnotatedExpression(_, inner, _) | Member(inner, _, _) | Negate(inner, _) | Not(inner, _)
				| Cast(inner, _, _) | CheckType(inner, _, _) | IsType(inner, _, _) | SafeCast(inner, _,
				_) | TextOf(inner, _):
				isPureExpr(inner);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | Equal(l, r, _) | NotEqual(l, r, _) | And(l, r, _) | Or(l, r, _)
				| Index(l, r, _):
				isPureExpr(l) && isPureExpr(r);
			case Conditional(c, t, f, _):
				isPureExpr(c) && isPureExpr(t) && isPureExpr(f);
			case IntegerLiteral(_, _) | HexBitsLiteral(_, _) | Int64Literal(_, _) | FloatLiteral(_, _)
				| QuantityLiteral(_, _, _)
				| StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Variable(_, _, _)
				| TemporaryVariable(_, _) | DeclaredVariable(_, _, _):
				true;
			default:
				false;
		};

	static function stmtSpan(stmt:AstStatement):SourceSpan
		return switch stmt {
			case AnnotatedStatement(_, _, s) | ErrorStatement(s) | UninitializedDeclaration(_, _, s, _)
				| VarDeclaration(_, _, _, s, _) | ScopedDeclaration(_, _, _, s, _) | Assignment(_, _, s, _, _)
				| TemporaryDeclaration(_, _, _, s) | TemporaryAssignment(_, _, s) | DeclaredAssignment(_, _, _, s)
				| IndexAssignment(_, _, _, s) | FieldAssignment(_, _, _, s) | Return(_, s) | ReturnVoid(s)
				| Throw(_, s) | Defer(_, s) | Try(_, _, s) | If(_, _, _, s) | While(_, _, s) | DoWhile(_, _, s)
				| ForIn(_, _, _, _, s, _, _) | Break(s) | Continue(s) | Switch(_, _, _, _, s) | Increment(_, _, s, _)
				| Expression(_, s):
				s;
		};

	static function exprSpan(expr:AstExpression):SourceSpan
		return switch expr {
			case AnnotatedExpression(_, _, s) | IntegerLiteral(_, s) | HexBitsLiteral(_, s) | Int64Literal(_, s)
				| FloatLiteral(_, s) | QuantityLiteral(_, _, s) | StringLiteral(_, s) | BoolLiteral(_,
				s) | NullLiteral(s) | Unreachable(s)
				| EmptyExpression(s) | ErrorExpression(s) | Variable(_, s, _) | TemporaryVariable(_, s)
				| DeclaredVariable(_, _, s) | Member(_, _, s) | Add(_, _, s) | Sub(_, _, s) | Mul(_, _, s)
				| Div(_, _, s) | Mod(_, _, s) | BitAnd(_, _, s) | BitXor(_, _, s) | BitOr(_, _, s)
				| ShiftLeft(_, _, s) | ShiftRight(_, _, s) | UnsignedShiftRight(_, _, s) | Negate(_, s)
				| Less(_, _, s) | LessEqual(_, _, s) | Greater(_, _, s) | GreaterEqual(_, _, s) | Equal(_, _, s)
				| NotEqual(_, _, s) | Not(_, s) | And(_, _, s) | Or(_, _, s) | Conditional(_, _, _, s)
				| BlockExpression(_, _, s) | Capture(_, _, s) | Extractor(_, _, s) | Spread(_, s)
				| NamedArgument(_, _, s) | DefaultArgument(s) | ThrowExpression(_, s) | Propagate(_, s) | Await(_, s)
				| BreakExpression(s) | ContinueExpression(s) | Cast(_, _, s) | CheckType(_, _, s) | IsType(_, _,
				s) | SafeCast(_, _, s)
				| TextOf(_, s) | SwitchExpression(_, _, _, s) | ObjectLiteral(_, s) | ArrayLiteral(_, s)
				| MapLiteral(_, s) | ArrayComprehension(_, _, _, _, _, _, s, _, _)
				| MapComprehension(_, _, _, _, _, _, s, _, _) | Range(_, _, s) | Call(_, _, s, _)
				| NativeLayoutQuery(_, _, _, s) | KeyPathLiteral(_, _, s) | ClosureCall(_, _, s)
				| MethodCall(_, _, _, s) | GenericCall(_, _, s) | New(_, _, s) | NewGeneric(_, _, _, s)
				| ObjectInitializer(_, _, s) | NewArray(_, _, s) | NewMap(_, _, s) | Index(_, _, s)
				| PostfixIncrement(_, _, s) | AssignmentValue(_, s) | Lambda(_, _, _, s, _, _, _, _):
				s;
		};

	static function stmtListKey(stmts:Array<AstStatement>):Null<String> {
		if (stmts.length == 0)
			return null;
		var parts:Array<String> = [];
		for (s in stmts) {
			var k = stmtKey(s);
			if (k == null)
				return null;
			parts.push(k);
		}
		return parts.join(";");
	}

	static function stmtKey(stmt:AstStatement):Null<String>
		return switch stmt {
			case ErrorStatement(_):
				null;
			case AnnotatedStatement(meta, inner, _):
				var k = stmtKey(inner);
				k == null ? null : 'ann($meta,$k)';
			case UninitializedDeclaration(name, type, _, _):
				'uvar($name,${typeKey(type)})';
			case VarDeclaration(name, type, init, _, _):
				var ik = exprKey(init);
				ik == null ? null : 'var($name,${type == null ? "" : typeKey(type)},$ik)';
			case ScopedDeclaration(name, type, init, _, _):
				var ik = exprKey(init);
				ik == null ? null : 'svar($name,${type == null ? "" : typeKey(type)},$ik)';
			case TemporaryDeclaration(_, _, _, _) | TemporaryAssignment(_, _, _) | DeclaredAssignment(_, _, _, _):
				null;
			case Assignment(name, expr, _, compound, _):
				var ek = exprKey(expr);
				ek == null ? null : 'assign($name,${compound == true},$ek)';
			case IndexAssignment(arr, idx, expr, _):
				var ak = exprKey(arr), ik = exprKey(idx), ek = exprKey(expr);
				ak == null || ik == null || ek == null ? null : 'iassign($ak,$ik,$ek)';
			case FieldAssignment(obj, field, expr, _):
				var ok = exprKey(obj), ek = exprKey(expr);
				ok == null || ek == null ? null : 'fassign($ok,$field,$ek)';
			case Return(expr, _):
				var ek = exprKey(expr);
				ek == null ? null : 'ret($ek)';
			case ReturnVoid(_):
				"retv";
			case Throw(expr, _):
				var ek = exprKey(expr);
				ek == null ? null : 'throw($ek)';
			case Defer(body, _):
				var bk = stmtListKey(body);
				bk == null ? null : 'defer($bk)';
			case Try(tryBranch, catches, _):
				var tk = stmtListKey(tryBranch);
				if (tk == null)
					return null;
				var ck:Array<String> = [];
				for (c in catches) {
					var bk = stmtListKey(c.statements);
					if (bk == null)
						return null;
					ck.push('${c.name}:${typeKey(c.type)}:$bk');
				}
				'try($tk,[${ck.join(",")}])';
			case If(cond, thenBranch, elseBranch, _):
				var ck = exprKey(cond), tk = stmtListKey(thenBranch);
				var ek = elseBranch.length == 0 ? "" : stmtListKey(elseBranch);
				ck == null || tk == null || ek == null ? null : 'if($ck,$tk,$ek)';
			case While(cond, body, _):
				var ck = exprKey(cond), bk = stmtListKey(body);
				ck == null || bk == null ? null : 'while($ck,$bk)';
			case DoWhile(body, cond, _):
				var ck = exprKey(cond), bk = stmtListKey(body);
				ck == null || bk == null ? null : 'dowhile($bk,$ck)';
			case ForIn(k, v, iter, body, _, _, _):
				var ik = exprKey(iter), bk = stmtListKey(body);
				ik == null || bk == null ? null : 'for($k,${v ?? ""},$ik,$bk)';
			case Break(_):
				"break";
			case Continue(_):
				"continue";
			case Switch(expr, cases, defaultBranch, hasDefault, _):
				var ek = exprKey(expr);
				if (ek == null)
					return null;
				var cks:Array<String> = [];
				for (c in cases) {
					var pks:Array<String> = [];
					for (p in c.patterns) {
						var pk = exprKey(p);
						if (pk == null)
							return null;
						pks.push(pk);
					}
					var gk = c.guard == null ? "" : exprKey(c.guard);
					var bk = c.statements.length == 0 ? "" : stmtListKey(c.statements);
					if (gk == null || bk == null)
						return null;
					cks.push('[${pks.join(",")}]|$gk|$bk');
				}
				var dk = defaultBranch.length == 0 ? "" : stmtListKey(defaultBranch);
				dk == null ? null : 'sw($ek,[${cks.join(",")}],$hasDefault,$dk)';
			case Increment(name, delta, _, _):
				'inc($name,$delta)';
			case Expression(expr, _):
				var ek = exprKey(expr);
				ek == null ? null : 'expr($ek)';
		};

	static function exprKey(expr:AstExpression):Null<String>
		return switch expr {
			case ErrorExpression(_) | TemporaryVariable(_, _) | DeclaredVariable(_, _, _) | Lambda(_, _, _, _, _, _, _,
				_):
				null;
			case AnnotatedExpression(meta, inner, _):
				var k = exprKey(inner);
				k == null ? null : 'ann($meta,$k)';
			case IntegerLiteral(v, _): 'i($v)';
			case HexBitsLiteral(b, _): 'h($b)';
			case Int64Literal(v, _): 'i64(${Std.string(v)})';
			case FloatLiteral(v, _): 'f($v)';
			case QuantityLiteral(sp, sf, _): 'q($sp$sf)';
			case StringLiteral(v, _): 's($v)';
			case BoolLiteral(v, _): 'b($v)';
			case NullLiteral(_): "null";
			case Unreachable(_): "unreach";
			case EmptyExpression(_): "empty";
			case Variable(name, _, _): 'v($name)';
			case Member(obj, name, _):
				var ok = exprKey(obj);
				ok == null ? null : 'm($ok,$name)';
			case Negate(v, _):
				var k = exprKey(v);
				k == null ? null : 'neg($k)';
			case Not(v, _):
				var k = exprKey(v);
				k == null ? null : 'not($k)';
			case ThrowExpression(v, _):
				var k = exprKey(v);
				k == null ? null : 'throwe($k)';
			case Propagate(v, _):
				var k = exprKey(v);
				k == null ? null : 'prop($k)';
			case Await(v, _):
				var k = exprKey(v);
				k == null ? null : 'await($k)';
			case Spread(v, _):
				var k = exprKey(v);
				k == null ? null : 'spread($k)';
			case NamedArgument(name, v, _):
				var k = exprKey(v);
				k == null ? null : 'narg($name,$k)';
			case TextOf(v, _):
				var k = exprKey(v);
				k == null ? null : 'txt($k)';
			case PostfixIncrement(v, d, _):
				var k = exprKey(v);
				k == null ? null : 'pinc($k,$d)';
			case Cast(v, t, _):
				var k = exprKey(v);
				k == null ? null : 'cast($k,${t == null ? "" : typeKey(t)})';
			case CheckType(v, t, _):
				var k = exprKey(v);
				k == null ? null : 'chk($k,${typeKey(t)})';
			case IsType(v, t, _):
				var k = exprKey(v);
				k == null ? null : 'is($k,${typeKey(t)})';
			case SafeCast(v, t, _):
				var k = exprKey(v);
				k == null ? null : 'as($k,${typeKey(t)})';
			case Add(l, r, _): binKey("+", l, r);
			case Sub(l, r, _): binKey("-", l, r);
			case Mul(l, r, _): binKey("*", l, r);
			case Div(l, r, _): binKey("/", l, r);
			case Mod(l, r, _): binKey("%", l, r);
			case BitAnd(l, r, _): binKey("&", l, r);
			case BitXor(l, r, _): binKey("^", l, r);
			case BitOr(l, r, _): binKey("|", l, r);
			case ShiftLeft(l, r, _): binKey("<<", l, r);
			case ShiftRight(l, r, _): binKey(">>", l, r);
			case UnsignedShiftRight(l, r, _): binKey(">>>", l, r);
			case Less(l, r, _): binKey("<", l, r);
			case LessEqual(l, r, _): binKey("<=", l, r);
			case Greater(l, r, _): binKey(">", l, r);
			case GreaterEqual(l, r, _): binKey(">=", l, r);
			case Equal(l, r, _): binKey("==", l, r);
			case NotEqual(l, r, _): binKey("!=", l, r);
			case And(l, r, _): binKey("&&", l, r);
			case Or(l, r, _): binKey("||", l, r);
			case Range(l, r, _): binKey("..", l, r);
			case Index(l, r, _): binKey("[]", l, r);
			case Extractor(l, r, _): binKey("=>", l, r);
			case Conditional(c, t, f, _):
				var ck = exprKey(c), tk = exprKey(t), fk = exprKey(f);
				ck == null || tk == null || fk == null ? null : 'cond($ck,$tk,$fk)';
			case Call(name, args, _):
				var ak = exprListKey(args);
				ak == null ? null : 'call($name,$ak)';
			case MethodCall(obj, name, args, _):
				var ok = exprKey(obj), ak = exprListKey(args);
				ok == null || ak == null ? null : 'mcall($ok,$name,$ak)';
			case ClosureCall(callee, args, _):
				var ck = exprKey(callee), ak = exprListKey(args);
				ck == null || ak == null ? null : 'ccall($ck,$ak)';
			case New(name, args, _):
				var ak = exprListKey(args);
				ak == null ? null : 'new($name,$ak)';
			case NewGeneric(name, targs, args, _):
				var ak = exprListKey(args);
				ak == null ? null : 'newg($name,${[for (t in targs) typeKey(t)].join(",")},$ak)';
			case GenericCall(inner, targs, _):
				var ik = exprKey(inner);
				ik == null ? null : 'gcall($ik,${[for (t in targs) typeKey(t)].join(",")})';
			case ArrayLiteral(values, _):
				var ak = exprListKey(values);
				ak == null ? null : 'arr($ak)';
			case ObjectLiteral(fields, _):
				var fks:Array<String> = [];
				for (f in fields) {
					var fk = exprKey(f.value);
					if (fk == null)
						return null;
					fks.push('${f.name}=$fk');
				}
				'obj(${fks.join(",")})';
			default:
				null;
		};

	static function binKey(op:String, l:AstExpression, r:AstExpression):Null<String> {
		var lk = exprKey(l), rk = exprKey(r);
		return lk == null || rk == null ? null : '($lk$op$rk)';
	}

	static function exprListKey(exprs:Array<AstExpression>):Null<String> {
		var parts:Array<String> = [];
		for (e in exprs) {
			var k = exprKey(e);
			if (k == null)
				return null;
			parts.push(k);
		}
		return parts.join(",");
	}

	static function typeKey(type:AstType):String
		return switch type {
			case IntType: "Int";
			case BoolType: "Bool";
			case FloatType: "Float";
			case StringType: "String";
			case VoidType: "Void";
			case InferredType: "_";
			case ErrorType(_): "?";
			case NativeAbstractType(d, t): 'nat($d,$t)';
			case NamedType(name): name;
			case AppliedType(name, args): '$name<${[for (a in args) typeKey(a)].join(",")}>';
			case ArrayType(el): 'Array<${typeKey(el)}>';
			case MapType(k, v): 'Map<${typeKey(k)},${typeKey(v)}>';
			case NullableType(el): 'Null<${typeKey(el)}>';
			case FunctionType(args, res, _): '(${[for (a in args) typeKey(a)].join(",")})->${typeKey(res)}';
			case AnonymousType(fields): '{${[for (f in fields) '${f.name}:${typeKey(f.type)}'].join(",")}}';
		};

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
			case Conditional(c, t, f, span):
				if (isPureExpr(t)) {
					var tk = exprKey(t);
					if (tk != null) {
						if (isPureExpr(f) && exprKey(f) == tk) {
							findings.push({
								start: span.start,
								message: "Duplicate branch expression in ternary operator"
							});
						} else {
							// Check chained ternary `x == A ? V : x == B ? W : V` where every condition is a mutually
							// exclusive equality check on the same scrutinee and the first arm duplicates the fallback.
							var scrutinee = eqScrutinee(c);
							if (scrutinee != null) {
								var tail = unwrapAnnotatedExpr(f);
								var depth = 0;
								var exclusive = true;
								while (depth < 16) {
									switch tail {
										case Conditional(nextC, _, nextF, _):
											if (eqScrutinee(nextC) != scrutinee) {
												exclusive = false;
												break;
											}
											tail = unwrapAnnotatedExpr(nextF);
											depth++;
										default:
											break;
									}
								}
								if (exclusive && depth > 0 && isPureExpr(tail) && exprKey(tail) == tk) {
									findings.push({
										start: span.start,
										message: "Ternary branch duplicates the final fallback expression"
									});
								}
							}
						}
					}
				}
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
