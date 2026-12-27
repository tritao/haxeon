package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;

/** One finding produced by a rule in `StdlibIdiomsLint`. */
typedef StdlibFinding = {
	final start:Int;
	final message:String;
	final replaceStart:Int;
	final replaceEnd:Int;
	final replacement:Null<String>;
}

/**
 * Opt-in AST lint rules for idiomatic Haxeon stdlib usage:
 * - `prefer-stdlib-methods`:
 *   - `x.indexOf(y) >= 0` / `!= -1` -> `x.contains(y)` and `< 0` / `== -1` -> `!x.contains(y)`
 *   - `StringTools.startsWith/endsWith/trim/ltrim/rtrim/replace(s, ...)` -> instance methods on `s`
 * - `prefer-array-predicate-helpers`:
 *   - `xs.filter(fn).length == 0` -> `!xs.any(fn)`, `> 0` / `!= 0` -> `xs.any(fn)`, `.length` -> `xs.count(fn)`
 * - `prefer-std-comparison`:
 *   - `(a, b) -> a < b ? -1 : a > b ? 1 : 0` (and field paths / reversed) -> `std.Comparison.compare(...)`
 *   - `.sort((a, b) -> a - b)` -> `.sort((a, b) -> std.Comparison.compare(a, b))`
 * - `prefer-map-key-value-iter`: `for (k in m.keys())` whose body reads `m.get(k)` without mutating `m`
 * - `prefer-math-sqrt`: `Math.pow(x, 0.5)` -> `Math.sqrt(x)`
 * - `inline-array-contains`: `["a", "b", ...].contains(x)` (allocates constant array per call; advise `switch`)
 */
class StdlibIdiomsLint {
	final file:SourceFile;
	final checkStdlib:Bool;
	final checkPredicates:Bool;
	final checkComparison:Bool;
	final checkMapKv:Bool;
	final checkSqrt:Bool;
	final checkInlineContains:Bool;
	final checkMapDoubleLookup:Bool;
	var nonKvMaps:Map<String, Bool> = [];

	public final stdlibFindings:Array<StdlibFinding> = [];
	public final predicateFindings:Array<StdlibFinding> = [];
	public final comparisonFindings:Array<StdlibFinding> = [];
	public final mapKvFindings:Array<StdlibFinding> = [];
	public final sqrtFindings:Array<StdlibFinding> = [];
	public final inlineContainsFindings:Array<StdlibFinding> = [];
	public final mapDoubleLookupFindings:Array<StdlibFinding> = [];

	function new(file:SourceFile, checkStdlib:Bool, checkPredicates:Bool, checkComparison:Bool, checkMapKv:Bool,
			checkSqrt:Bool, checkInlineContains:Bool, checkMapDoubleLookup:Bool) {
		this.file = file;
		this.checkStdlib = checkStdlib;
		this.checkPredicates = checkPredicates;
		this.checkComparison = checkComparison;
		this.checkMapKv = checkMapKv;
		this.checkSqrt = checkSqrt;
		this.checkInlineContains = checkInlineContains;
		this.checkMapDoubleLookup = checkMapDoubleLookup;
	}

	public static function findInProgram(file:SourceFile, program:AstProgram, checkStdlib:Bool, checkPredicates:Bool,
			checkComparison:Bool, checkMapKv:Bool, checkSqrt:Bool, checkInlineContains:Bool,
			checkMapDoubleLookup:Bool = false):StdlibIdiomsLint {
		var walker = new StdlibIdiomsLint(file, checkStdlib, checkPredicates, checkComparison, checkMapKv, checkSqrt,
			checkInlineContains, checkMapDoubleLookup);
		var fieldNonKvMaps:Map<String, Bool> = [];
		function collectFields(fields:Null<Array<AstField>>):Void {
			if (fields == null)
				return;
			for (field in fields)
				if (isNonKvMapType(field.type) || isNonKvMapExpr(field.initializer))
					fieldNonKvMaps.set(field.name, true);
		}
		collectFields(program.fields);
		for (decl in program.classes)
			collectFields(decl.fields);
		for (decl in program.abstracts)
			collectFields(decl.fields);
		for (decl in program.enums)
			collectFields(decl.fields);
		for (fn in UnwrapInTryLint.functionsOf(program)) {
			walker.nonKvMaps = fieldNonKvMaps.copy();
			for (arg in fn.arguments) {
				if (isNonKvMapType(arg.type) || isNonKvMapExpr(arg.defaultValue))
					walker.nonKvMaps.set(arg.name, true);
				if (arg.defaultValue != null)
					walker.walkExpr(arg.defaultValue);
			}
			walker.walkStatements(fn.body.decode());
		}
		walker.nonKvMaps = fieldNonKvMaps.copy();
		for (init in UnwrapInTryLint.initializersOf(program))
			walker.walkExpr(init);
		return walker;
	}

	static function isNonKvMapName(name:String):Bool
		return name == "HashMap" || name == "SortedMap" || StringTools.endsWith(name, ".HashMap")
			|| StringTools.endsWith(name, ".SortedMap");

	static function isNonKvMapType(type:Null<AstType>):Bool {
		if (type == null)
			return false;
		return switch type {
			case NamedType(name) | AppliedType(name, _): isNonKvMapName(name);
			case NullableType(inner): isNonKvMapType(inner);
			default: false;
		};
	}

	static function isNonKvMapExpr(expr:Null<AstExpression>):Bool {
		if (expr == null)
			return false;
		return switch unwrapAnnotatedExpr(expr) {
			case New(typeName, _, _) | NewGeneric(typeName, _, _, _): isNonKvMapName(typeName);
			default: false;
		};
	}

	function walkStatements(stmts:Array<AstStatement>):Void {
		for (idx in 0...stmts.length) {
			var stmt = stmts[idx];
			if (checkMapDoubleLookup && idx + 1 < stmts.length)
				checkDoubleLookupPair(stmt, stmts[idx + 1]);
			walkStmt(stmt);
		}
	}

	function checkDoubleLookupPair(first:AstStatement, second:AstStatement):Void {
		switch unwrapAnnotatedStmt(first) {
			case If(cond, thenBranch, elseBranch, span) if (elseBranch.length == 0):
				var negExists = extractNegatedExists(cond);
				if (negExists != null && stmtReadsMapGet(second, negExists.map, negExists.key)
					&& !branchMayStoreNullableValue(thenBranch, negExists.map)) {
					mapDoubleLookupFindings.push({
						start: span.start,
						message: 'double map lookup "${negExists.map}.exists(${negExists.key})" followed by "${negExists.map}.get(${negExists.key})"; bind "final v = ${negExists.map}.get(${negExists.key});" and check null instead',
						replaceStart: -1,
						replaceEnd: -1,
						replacement: null
					});
				}
			default:
		}
	}

	/**
	 * Returns true if `stmts` writes `mapPath.set(..., value)` with a value that may be `null`
	 * (memoization cache for nullable results where `.exists(key)` cannot be replaced by `.get(key) != null`).
	 */
	static function branchMayStoreNullableValue(stmts:Array<AstStatement>, mapPath:String):Bool {
		for (stmt in stmts) {
			switch unwrapAnnotatedStmt(stmt) {
				case Expression(expr, _):
					if (exprSetsMapPotentiallyNull(expr, mapPath))
						return true;
				case If(_, t, e, _):
					if (branchMayStoreNullableValue(t, mapPath) || branchMayStoreNullableValue(e, mapPath))
						return true;
				case ForIn(_, _, _, body, _, _, _) | While(_, body, _) | DoWhile(body, _, _):
					if (branchMayStoreNullableValue(body, mapPath))
						return true;
				default:
			}
		}
		return false;
	}

	static function exprSetsMapPotentiallyNull(expr:AstExpression, mapPath:String):Bool {
		return switch unwrapAnnotatedExpr(expr) {
			case MethodCall(obj, "set", args, _) if (args.length == 2 && simplePath(obj) == mapPath):
				!isDefinitelyNonNull(args[1]);
			case Call(callee, args, _, _) if (callee == mapPath + ".set" && args.length == 2):
				!isDefinitelyNonNull(args[1]);
			default:
				false;
		};
	}

	static function isDefinitelyNonNull(expr:AstExpression):Bool {
		return switch unwrapAnnotatedExpr(expr) {
			case ArrayLiteral(_, _) | ObjectLiteral(_, _) | MapLiteral(_, _) | New(_, _, _) | NewGeneric(_, _, _, _)
				| NewArray(_, _, _) | NewMap(_, _, _) | IntegerLiteral(_, _) | FloatLiteral(_, _) | Int64Literal(_, _)
				| StringLiteral(_, _) | BoolLiteral(_, _) | PostfixIncrement(_, _, _) | ArrayComprehension(_, _, _, _,
				_, _, _, _, _)
				| MapComprehension(_, _, _, _, _, _, _, _, _):
				true;
			case Member(obj, "length", _):
				isDefinitelyNonNull(obj);
			default:
				false;
		};
	}

	static function unwrapAnnotatedStmt(stmt:AstStatement):AstStatement {
		var cur = stmt;
		while (true)
			switch cur {
				case AnnotatedStatement(_, inner, _): cur = inner;
				default: return cur;
			}
	}

	static function extractNegatedExists(cond:AstExpression):Null<{map:String, key:String}> {
		return switch unwrapAnnotatedExpr(cond) {
			case Not(inner, _): extractExistsCall(inner);
			default: null;
		};
	}

	static function extractExistsCall(expr:AstExpression):Null<{map:String, key:String}> {
		return switch unwrapAnnotatedExpr(expr) {
			case MethodCall(obj, "exists", args, _) if (args.length == 1):
				var mp = simplePath(obj), kp = simplePath(args[0]);
				mp != null && kp != null ? {map: mp, key: kp} : null;
			case Call(callee, args, _, _) if (args.length == 1 && StringTools.endsWith(callee, ".exists")):
				var mp = callee.substr(0, callee.length - ".exists".length), kp = simplePath(args[0]);
				mp.length > 0 && kp != null ? {map: mp, key: kp} : null;
			default:
				null;
		};
	}

	static function stmtReadsMapGet(stmt:AstStatement, mapPath:String, keyPath:String):Bool {
		return switch unwrapAnnotatedStmt(stmt) {
			case VarDeclaration(_, _, init, _, _) | ScopedDeclaration(_, _, init, _, _)
				| Assignment(_, init, _, _, _) | Return(init, _) | Expression(init, _):
				exprReadsMapGet(init, mapPath, keyPath);
			case FieldAssignment(obj, _, expr, _):
				exprReadsMapGet(obj, mapPath, keyPath) || exprReadsMapGet(expr, mapPath, keyPath);
			case IndexAssignment(arr, idx, expr, _):
				exprReadsMapGet(arr, mapPath, keyPath) || exprReadsMapGet(idx, mapPath, keyPath)
					|| exprReadsMapGet(expr, mapPath, keyPath);
			default:
				false;
		};
	}

	static function exprReadsMapGet(expr:AstExpression, mapPath:String, keyPath:String):Bool {
		return switch unwrapAnnotatedExpr(expr) {
			case MethodCall(obj, method, args, _):
				if (method == "get" && args.length == 1 && simplePath(obj) == mapPath
					&& simplePath(args[0]) == keyPath)
					return true;
				if (exprReadsMapGet(obj, mapPath, keyPath))
					return true;
				for (a in args)
					if (exprReadsMapGet(a, mapPath, keyPath))
						return true;
				false;
			case Call(callee, args, _, _):
				if (callee == mapPath + ".get" && args.length == 1 && simplePath(args[0]) == keyPath)
					return true;
				for (a in args)
					if (exprReadsMapGet(a, mapPath, keyPath))
						return true;
				false;
			case Member(obj, _, _):
				exprReadsMapGet(obj, mapPath, keyPath);
			default:
				false;
		};
	}

	function walkStmt(stmt:AstStatement):Void {
		switch stmt {
			case AnnotatedStatement(_, inner, _):
				walkStmt(inner);
			case VarDeclaration(name, type, init, _, _):
				if (isNonKvMapType(type) || isNonKvMapExpr(init))
					nonKvMaps.set(name, true);
				walkExpr(init);
			case ScopedDeclaration(_, _, init, _, _) | TemporaryDeclaration(_, _, init, _):
				walkExpr(init);
			case UninitializedDeclaration(name, type, _, _):
				if (isNonKvMapType(type))
					nonKvMaps.set(name, true);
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
			case ForIn(keyVar, valVar, iterable, body, span, _, _):
				if (checkMapKv && valVar == null)
					checkMapKeysLoop(keyVar, iterable, body, span);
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

	function checkMapKeysLoop(keyVar:String, iterable:AstExpression, body:Array<AstStatement>, span:SourceSpan):Void {
		var mapPath:Null<String> = switch unwrapAnnotatedExpr(iterable) {
			case MethodCall(mapObj, "keys", args, _) if (args.length == 0):
				simplePath(mapObj);
			case Call(callee, args, _, _) if (args.length == 0 && StringTools.endsWith(callee, ".keys")):
				callee.substr(0, callee.length - ".keys".length);
			default:
				null;
		};
		if (mapPath == null || mapPath.length == 0)
			return;
		var baseName = StringTools.startsWith(mapPath, "this.") ? mapPath.substr(5) : mapPath;
		if (nonKvMaps.exists(mapPath) || nonKvMaps.exists(baseName))
			return;
		var stats = {reads: 0, mutates: false};
		scanMapAccess(body, mapPath, keyVar, stats);
		if (stats.reads > 0 && !stats.mutates) {
			var fix = stats.reads == 1 ? tryMapKvFix(keyVar, mapPath, body, span) : null;
			mapKvFindings.push({
				start: span.start,
				message: 'loop iterates "$mapPath.keys()" and calls "$mapPath.get($keyVar)"; use "for ($keyVar => value in $mapPath)" instead',
				replaceStart: fix != null ? fix.start : -1,
				replaceEnd: fix != null ? fix.end : -1,
				replacement: fix != null ? fix.text : null
			});
		}
	}

	/**
	 * Safely builds a single-span replacement for `for (k in m.keys()) { var/final v = m.get(k); ... }` ->
	 * `for (k => v in m) { ... }` when `v` is untyped, never reassigned, never null-checked (`== null`/`!= null`/
	 * `??`/`?.`), and there are no comments between the loop header and the removed declaration.
	 */
	function tryMapKvFix(keyVar:String, mapPath:String, body:Array<AstStatement>,
			span:SourceSpan):Null<{
				start:Int,
				end:Int,
				text:String
			}> {
		if (body.length < 1)
			return null;
		var valName:Null<String> = null;
		var declSpan:Null<SourceSpan> = null;
		switch unwrapAnnotatedStmt(body[0]) {
			case VarDeclaration(name, type, init, s, _) if (type == null && name != keyVar):
				if (isDirectMapGet(init, mapPath, keyVar)) {
					valName = name;
					declSpan = s;
				}
			default:
		}
		if (valName == null || declSpan == null)
			return null;
		var rest = body.slice(1);
		if (stmtsReassignOrNullCheckVar(rest, valName))
			return null;
		// Find the `for (...)` header closing paren in source.
		var openParen = findByteForward(span.start, "(".code, declSpan.start);
		if (openParen < 0)
			return null;
		var closeParen = findMatchingParen(openParen, declSpan.start);
		if (closeParen < 0)
			return null;
		// Extend declEnd past trailing semicolon and optional horizontal space + single newline.
		var declLineStart = declSpan.start;
		while (declLineStart > closeParen + 1
			&& (file.bytes.get(declLineStart - 1) == " ".code || file.bytes.get(declLineStart - 1) == "\t".code))
			declLineStart--;
		var semi = (declSpan.end > 0 && file.bytes.get(declSpan.end - 1) == ";".code)
			? declSpan.end - 1 : findByteForward(declSpan.end, ";".code, file.bytes.length);
		if (semi < 0)
			return null;
		// Verify nothing non-whitespace between declSpan.end and `;`.
		if (semi > declSpan.end)
			for (p in declSpan.end...semi) {
				var b = file.bytes.get(p);
				if (b != " ".code && b != "\t".code && b != "\r".code && b != "\n".code)
					return null;
			}
		var declEnd = semi + 1;
		while (declEnd < file.bytes.length
			&& (file.bytes.get(declEnd) == " ".code || file.bytes.get(declEnd) == "\t".code))
			declEnd++;
		if (declEnd < file.bytes.length && file.bytes.get(declEnd) == "\r".code)
			declEnd++;
		if (declEnd < file.bytes.length && file.bytes.get(declEnd) == "\n".code)
			declEnd++;
		var between = slice(closeParen + 1, declLineStart);
		if (hasComment(between) || hasComment(slice(span.start, declEnd)))
			return null;
		// Ensure it is a braced loop body (must contain `{` between `)` and the declaration).
		if (between.indexOf("{") < 0)
			return null;
		return {
			start: span.start,
			end: declEnd,
			text: 'for ($keyVar => $valName in $mapPath)$between'
		};
	}

	static function isDirectMapGet(expr:AstExpression, mapPath:String, keyVar:String):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case MethodCall(obj, "get", args, _) if (args.length == 1 && simplePath(obj) == mapPath
				&& isVarNamed(args[0], keyVar)):
				true;
			case Call(callee, args, _, _) if (callee == mapPath + ".get" && args.length == 1
				&& isVarNamed(args[0], keyVar)):
				true;
			default:
				false;
		};

	static function stmtsReassignOrNullCheckVar(stmts:Array<AstStatement>, name:String):Bool {
		for (stmt in stmts)
			if (stmtReassignsOrNullChecksVar(stmt, name))
				return true;
		return false;
	}

	static function stmtReassignsOrNullChecksVar(stmt:AstStatement, name:String):Bool {
		return switch stmt {
			case AnnotatedStatement(_, inner, _):
				stmtReassignsOrNullChecksVar(inner, name);
			case Assignment(target, expr, _, _, _):
				target == name || exprNullChecksOrReassignsVar(expr, name);
			case Increment(target, _, _, _):
				target == name;
			case VarDeclaration(_, _, init, _, _) | ScopedDeclaration(_, _, init, _, _)
				| TemporaryDeclaration(_, _, init, _) | TemporaryAssignment(_, init, _)
				| DeclaredAssignment(_, _, init, _) | Return(init, _) | Throw(init, _) | Expression(init, _):
				exprNullChecksOrReassignsVar(init, name);
			case FieldAssignment(obj, _, expr, _):
				exprNullChecksOrReassignsVar(obj, name) || exprNullChecksOrReassignsVar(expr, name);
			case IndexAssignment(arr, idx, expr, _):
				exprNullChecksOrReassignsVar(arr, name) || exprNullChecksOrReassignsVar(idx, name)
					|| exprNullChecksOrReassignsVar(expr, name);
			case If(cond, thenBranch, elseBranch, _):
				exprNullChecksOrReassignsVar(cond, name) || stmtsReassignOrNullCheckVar(thenBranch, name)
					|| stmtsReassignOrNullCheckVar(elseBranch, name);
			case While(cond, body, _):
				exprNullChecksOrReassignsVar(cond, name) || stmtsReassignOrNullCheckVar(body, name);
			case DoWhile(body, cond, _):
				stmtsReassignOrNullCheckVar(body, name) || exprNullChecksOrReassignsVar(cond, name);
			case ForIn(_, _, iterable, body, _, _, _):
				exprNullChecksOrReassignsVar(iterable, name) || stmtsReassignOrNullCheckVar(body, name);
			case Defer(body, _):
				stmtsReassignOrNullCheckVar(body, name);
			case Try(tryBranch, catches, _):
				if (stmtsReassignOrNullCheckVar(tryBranch, name))
					return true;
				for (c in catches)
					if (stmtsReassignOrNullCheckVar(c.statements, name))
						return true;
				false;
			case Switch(expr, cases, defaultBranch, _, _):
				if (exprNullChecksOrReassignsVar(expr, name))
					return true;
				for (c in cases) {
					if (c.guard != null && exprNullChecksOrReassignsVar(c.guard, name))
						return true;
					if (stmtsReassignOrNullCheckVar(c.statements, name))
						return true;
				}
				stmtsReassignOrNullCheckVar(defaultBranch, name);
			default:
				false;
		};
	}

	static function exprNullChecksOrReassignsVar(expr:AstExpression, name:String):Bool {
		return switch expr {
			case Equal(l, r, _) | NotEqual(l, r, _):
				if ((isVarNamed(l, name) && unwrapAnnotatedExpr(r).match(NullLiteral(_)))
					|| (isVarNamed(r, name) && unwrapAnnotatedExpr(l).match(NullLiteral(_))))
					return true;
				exprNullChecksOrReassignsVar(l, name) || exprNullChecksOrReassignsVar(r, name);
			case BlockExpression(stmts, res, _):
				stmtsReassignOrNullCheckVar(stmts, name) || exprNullChecksOrReassignsVar(res, name);
			case AnnotatedExpression(_, inner, _) | Member(inner, _, _) | Not(inner, _) | Negate(inner, _)
				| ThrowExpression(inner, _) | Propagate(inner, _) | Await(inner, _) | Cast(inner, _, _)
				| CheckType(inner, _, _) | IsType(inner, _, _) | SafeCast(inner, _, _) | TextOf(inner, _)
				| Spread(inner, _) | NamedArgument(_, inner, _) | Capture(_, inner, _):
				exprNullChecksOrReassignsVar(inner, name);
			case PostfixIncrement(inner, _, _):
				isVarNamed(inner, name) || exprNullChecksOrReassignsVar(inner, name);
			case AssignmentValue(stmt, _):
				stmtReassignsOrNullChecksVar(stmt, name);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | And(l, r, _) | Or(l, r, _) | Range(l, r, _) | Index(l, r, _)
				| Extractor(l, r, _):
				exprNullChecksOrReassignsVar(l, name) || exprNullChecksOrReassignsVar(r, name);
			case Conditional(c, t, f, _):
				exprNullChecksOrReassignsVar(c, name) || exprNullChecksOrReassignsVar(t, name)
					|| exprNullChecksOrReassignsVar(f, name);
			case MethodCall(obj, _, args, _) | ClosureCall(obj, args, _):
				if (exprNullChecksOrReassignsVar(obj, name))
					return true;
				for (a in args)
					if (exprNullChecksOrReassignsVar(a, name))
						return true;
				false;
			case GenericCall(inner, _, _) | NewArray(_, inner, _):
				exprNullChecksOrReassignsVar(inner, name);
			case Call(_, args, _, _) | New(_, args, _) | NewGeneric(_, _, args, _) | ArrayLiteral(args, _):
				for (a in args)
					if (exprNullChecksOrReassignsVar(a, name))
						return true;
				false;
			case ObjectLiteral(fields, _):
				for (f in fields)
					if (exprNullChecksOrReassignsVar(f.value, name))
						return true;
				false;
			case ObjectInitializer(target, fields, _):
				if (exprNullChecksOrReassignsVar(target, name))
					return true;
				for (f in fields)
					if (exprNullChecksOrReassignsVar(f.value, name))
						return true;
				false;
			case MapLiteral(entries, _):
				for (e in entries)
					if (exprNullChecksOrReassignsVar(e.key, name) || exprNullChecksOrReassignsVar(e.value, name))
						return true;
				false;
			case SwitchExpression(subject, cases, defaultExpr, _):
				if (exprNullChecksOrReassignsVar(subject, name))
					return true;
				for (c in cases) {
					if (c.guard != null && exprNullChecksOrReassignsVar(c.guard, name))
						return true;
					if (exprNullChecksOrReassignsVar(c.result, name))
						return true;
				}
				defaultExpr != null && exprNullChecksOrReassignsVar(defaultExpr, name);
			case Lambda(_, body, _, _, _, _, _, _):
				stmtsReassignOrNullCheckVar(body, name);
			default:
				false;
		};
	}

	function findByteForward(from:Int, byte:Int, limit:Int):Int {
		var p = from;
		while (p < limit && p < file.bytes.length) {
			if (file.bytes.get(p) == byte)
				return p;
			p++;
		}
		return -1;
	}

	function findMatchingParen(openParen:Int, limit:Int):Int {
		var depth = 0;
		var p = openParen;
		while (p < limit && p < file.bytes.length) {
			var b = file.bytes.get(p);
			if (b == "(".code)
				depth++;
			else if (b == ")".code) {
				depth--;
				if (depth == 0)
					return p;
			}
			p++;
		}
		return -1;
	}

	function scanMapAccess(stmts:Array<AstStatement>, mapPath:String, keyVar:String,
			stats:{reads:Int, mutates:Bool}):Void {
		for (stmt in stmts)
			scanMapStmt(stmt, mapPath, keyVar, stats);
	}

	function scanMapStmt(stmt:AstStatement, mapPath:String, keyVar:String, stats:{reads:Int, mutates:Bool}):Void {
		switch stmt {
			case AnnotatedStatement(_, inner, _):
				scanMapStmt(inner, mapPath, keyVar, stats);
			case VarDeclaration(_, _, init, _, _) | ScopedDeclaration(_, _, init, _, _)
				| TemporaryDeclaration(_, _, init, _):
				scanMapExpr(init, mapPath, keyVar, stats);
			case Assignment(_, expr, _, _, _) | TemporaryAssignment(_, expr, _) | DeclaredAssignment(_, _, expr, _):
				scanMapExpr(expr, mapPath, keyVar, stats);
			case IndexAssignment(arr, idx, expr, _):
				if (simplePath(arr) == mapPath)
					stats.mutates = true;
				scanMapExpr(arr, mapPath, keyVar, stats);
				scanMapExpr(idx, mapPath, keyVar, stats);
				scanMapExpr(expr, mapPath, keyVar, stats);
			case FieldAssignment(obj, _, expr, _):
				scanMapExpr(obj, mapPath, keyVar, stats);
				scanMapExpr(expr, mapPath, keyVar, stats);
			case Return(expr, _) | Throw(expr, _) | Expression(expr, _):
				scanMapExpr(expr, mapPath, keyVar, stats);
			case Defer(body, _):
				scanMapAccess(body, mapPath, keyVar, stats);
			case Try(tryBranch, catches, _):
				scanMapAccess(tryBranch, mapPath, keyVar, stats);
				for (c in catches)
					scanMapAccess(c.statements, mapPath, keyVar, stats);
			case If(cond, thenBranch, elseBranch, _):
				scanMapExpr(cond, mapPath, keyVar, stats);
				scanMapAccess(thenBranch, mapPath, keyVar, stats);
				scanMapAccess(elseBranch, mapPath, keyVar, stats);
			case While(cond, body, _):
				scanMapExpr(cond, mapPath, keyVar, stats);
				scanMapAccess(body, mapPath, keyVar, stats);
			case DoWhile(body, cond, _):
				scanMapAccess(body, mapPath, keyVar, stats);
				scanMapExpr(cond, mapPath, keyVar, stats);
			case ForIn(_, _, iterable, body, _, _, _):
				scanMapExpr(iterable, mapPath, keyVar, stats);
				scanMapAccess(body, mapPath, keyVar, stats);
			case Switch(expr, cases, defaultBranch, _, _):
				scanMapExpr(expr, mapPath, keyVar, stats);
				for (c in cases) {
					if (c.guard != null)
						scanMapExpr(c.guard, mapPath, keyVar, stats);
					scanMapAccess(c.statements, mapPath, keyVar, stats);
				}
				scanMapAccess(defaultBranch, mapPath, keyVar, stats);
			default:
		}
	}

	function scanMapExpr(expr:AstExpression, mapPath:String, keyVar:String, stats:{reads:Int, mutates:Bool}):Void {
		switch expr {
			case MethodCall(obj, method, args, _):
				if (simplePath(obj) == mapPath) {
					if (method == "get" && args.length == 1 && isVarNamed(args[0], keyVar))
						stats.reads++;
					else if (method == "set" || method == "remove" || method == "clear")
						stats.mutates = true;
				}
				scanMapExpr(obj, mapPath, keyVar, stats);
				for (a in args)
					scanMapExpr(a, mapPath, keyVar, stats);
			case Index(arr, idx, _):
				if (simplePath(arr) == mapPath && isVarNamed(idx, keyVar))
					stats.reads++;
				scanMapExpr(arr, mapPath, keyVar, stats);
				scanMapExpr(idx, mapPath, keyVar, stats);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _) | Not(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _)
				| IsType(obj, _, _) | SafeCast(obj, _, _) | TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _)
				| PostfixIncrement(obj, _, _) | Capture(_, obj, _):
				scanMapExpr(obj, mapPath, keyVar, stats);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | Less(l, r, _) | LessEqual(l, r, _) | Greater(l, r, _)
				| GreaterEqual(l, r, _) | Equal(l, r, _) | NotEqual(l, r, _) | And(l, r, _) | Or(l, r, _)
				| Range(l, r, _) | Extractor(l, r, _):
				scanMapExpr(l, mapPath, keyVar, stats);
				scanMapExpr(r, mapPath, keyVar, stats);
			case Conditional(c, t, f, _):
				scanMapExpr(c, mapPath, keyVar, stats);
				scanMapExpr(t, mapPath, keyVar, stats);
				scanMapExpr(f, mapPath, keyVar, stats);
			case BlockExpression(stmts, res, _):
				scanMapAccess(stmts, mapPath, keyVar, stats);
				scanMapExpr(res, mapPath, keyVar, stats);
			case Call(callee, args, _, _):
				if (callee == mapPath + ".get" && args.length == 1 && isVarNamed(args[0], keyVar))
					stats.reads++;
				else if (callee == mapPath + ".set" || callee == mapPath + ".remove" || callee == mapPath + ".clear")
					stats.mutates = true;
				for (a in args)
					scanMapExpr(a, mapPath, keyVar, stats);
			case New(_, args, _) | NewGeneric(_, _, args, _):
				for (a in args)
					scanMapExpr(a, mapPath, keyVar, stats);
			case ClosureCall(callee, args, _):
				scanMapExpr(callee, mapPath, keyVar, stats);
				for (a in args)
					scanMapExpr(a, mapPath, keyVar, stats);
			case ObjectLiteral(fields, _):
				for (f in fields)
					scanMapExpr(f.value, mapPath, keyVar, stats);
			case ArrayLiteral(values, _):
				for (v in values)
					scanMapExpr(v, mapPath, keyVar, stats);
			case Lambda(_, stmts, _, _, _, _, _, _):
				scanMapAccess(stmts, mapPath, keyVar, stats);
			default:
		}
	}

	function walkExpr(expr:AstExpression):Void {
		switch expr {
			case GreaterEqual(l, r, span):
				if (checkStdlib && tryIndexOfComparison(l, r, ">=", span))
					return;
				walkExpr(l);
				walkExpr(r);
			case Less(l, r, span):
				if (checkStdlib && tryIndexOfComparison(l, r, "<", span))
					return;
				walkExpr(l);
				walkExpr(r);
			case Equal(l, r, span):
				if (checkStdlib && tryIndexOfComparison(l, r, "==", span))
					return;
				if (checkPredicates && tryFilterLengthComparison(l, r, "==", span))
					return;
				walkExpr(l);
				walkExpr(r);
			case NotEqual(l, r, span):
				if (checkStdlib && tryIndexOfComparison(l, r, "!=", span))
					return;
				if (checkPredicates && tryFilterLengthComparison(l, r, "!=", span))
					return;
				walkExpr(l);
				walkExpr(r);
			case Greater(l, r, span):
				if (checkStdlib && tryIndexOfComparison(l, r, ">", span))
					return;
				if (checkPredicates && tryFilterLengthComparison(l, r, ">", span))
					return;
				walkExpr(l);
				walkExpr(r);
			case Member(obj, "length", span):
				if (checkPredicates && tryFilterLengthCount(obj, span))
					return;
				walkExpr(obj);
			case Not(inner, notSpan):
				if (checkInlineContains) {
					switch unwrapAnnotatedExpr(inner) {
						case MethodCall(obj, "contains", args, _) if (args.length == 1):
							if (checkInlineArrayContains(obj, args[0], notSpan, true)) {
								walkExpr(args[0]);
								return;
							}
						default:
					}
				}
				walkExpr(inner);
			case MethodCall(obj, method, args, span):
				if (checkStdlib && tryStringToolsMethod(obj, method, args, span))
					return;
				if (checkSqrt && tryMathPowSqrt(obj, method, args, span))
					return;
				if (checkInlineContains && method == "contains" && args.length == 1)
					checkInlineArrayContains(obj, args[0], span, false);
				if (checkComparison && method == "sort" && args.length == 1)
					checkSortComparator(args[0]);
				walkExpr(obj);
				for (a in args)
					walkExpr(a);
			case AnnotatedExpression(_, obj, _) | Member(obj, _, _) | Negate(obj, _)
				| ThrowExpression(obj, _) | Propagate(obj, _) | Await(obj, _) | Cast(obj, _, _) | CheckType(obj, _, _)
				| IsType(obj, _, _) | SafeCast(obj, _, _) | TextOf(obj, _) | Spread(obj, _) | NamedArgument(_, obj, _)
				| PostfixIncrement(obj, _, _) | Capture(_, obj, _):
				walkExpr(obj);
			case Add(l, r, _) | Sub(l, r, _) | Mul(l, r, _) | Div(l, r, _) | Mod(l, r, _) | BitAnd(l, r, _)
				| BitXor(l, r, _) | BitOr(l, r, _) | ShiftLeft(l, r, _) | ShiftRight(l, r, _)
				| UnsignedShiftRight(l, r, _) | LessEqual(l, r, _) | And(l, r, _) | Or(l, r, _)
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
			case Call(callee, args, span, _):
				var dot = callee.lastIndexOf(".");
				if (dot > 0) {
					var prefix = callee.substr(0, dot);
					var method = callee.substr(dot + 1);
					if (checkStdlib && tryStringToolsCall(prefix, method, args, span))
						return;
					if (checkSqrt && tryMathPowCall(prefix, method, args, span))
						return;
					if (checkComparison && method == "sort" && args.length == 1)
						checkSortComparator(args[0]);
				}
				for (a in args)
					walkExpr(a);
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
				| QuantityLiteral(_, _, _) | StringLiteral(_, _) | BoolLiteral(_, _) | NullLiteral(_) | Unreachable(_)
				| EmptyExpression(_) | ErrorExpression(_) | Variable(_, _, _) | TemporaryVariable(_, _)
				| DeclaredVariable(_, _, _) | DefaultArgument(_) | BreakExpression(_) | ContinueExpression(_)
				| NativeLayoutQuery(_, _, _, _) | KeyPathLiteral(_, _, _) | NewMap(_, _, _):
		}
	}

	function tryIndexOfComparison(l:AstExpression, r:AstExpression, op:String, span:SourceSpan):Bool {
		var isPositive:Null<Bool> = null;
		switch op {
			case ">=":
				if (isIntValue(r, 0)) isPositive = true;
			case "<":
				if (isIntValue(r, 0)) isPositive = false;
			case "==":
				if (isIntValue(r, -1)) isPositive = false;
			case "!=":
				if (isIntValue(r, -1)) isPositive = true;
			case ">":
				if (isIntValue(r, -1)) isPositive = true;
			default:
		}
		if (isPositive == null)
			return false;
		var recvText:Null<String> = null;
		var argExpr:Null<AstExpression> = null;
		var objExpr:Null<AstExpression> = null;
		switch unwrapAnnotatedExpr(l) {
			case MethodCall(obj, "indexOf", args, _) if (args.length == 1):
				objExpr = obj;
				recvText = sliceSpan(exprSpan(obj));
				argExpr = args[0];
			case Call(callee, args, _, _) if (args.length == 1 && StringTools.endsWith(callee, ".indexOf")):
				recvText = callee.substr(0, callee.length - ".indexOf".length);
				argExpr = args[0];
			default:
		}
		if (recvText == null || argExpr == null || recvText.length == 0)
			return false;
		var outerRange = NullIdiomsLint.expandBalancedSpan(file, span.start, span.end, 0, file.bytes.length);
		if (outerRange == null)
			return false;
		var raw = slice(outerRange.start, outerRange.end);
		if (hasComment(raw))
			return false;
		var argText = sliceSpan(exprSpan(argExpr));
		if (argText.length == 0)
			return false;
		if (objExpr != null && needsParensAsReceiver(objExpr))
			recvText = '($recvText)';
		var replacement = isPositive ? '$recvText.contains($argText)' : '!$recvText.contains($argText)';
		stdlibFindings.push({
			start: outerRange.start,
			message: 'membership check with indexOf can be written "$replacement"',
			replaceStart: outerRange.start,
			replaceEnd: outerRange.end,
			replacement: replacement
		});
		if (objExpr != null)
			walkExpr(objExpr);
		walkExpr(argExpr);
		return true;
	}

	function tryStringToolsMethod(obj:AstExpression, method:String, args:Array<AstExpression>, span:SourceSpan):Bool {
		var p = simplePath(obj);
		return p != null && tryStringToolsCall(p, method, args, span);
	}

	function tryStringToolsCall(prefix:String, method:String, args:Array<AstExpression>, span:SourceSpan):Bool {
		if (prefix != "StringTools")
			return false;
		var target:Null<String> = null;
		var expectedArgs = 0;
		switch method {
			case "startsWith":
				target = "startsWith";
				expectedArgs = 2;
			case "endsWith":
				target = "endsWith";
				expectedArgs = 2;
			case "trim":
				target = "trim";
				expectedArgs = 1;
			case "ltrim":
				target = "trimStart";
				expectedArgs = 1;
			case "rtrim":
				target = "trimEnd";
				expectedArgs = 1;
			case "replace":
				target = "replace";
				expectedArgs = 3;
			default:
				return false;
		}
		if (args.length != expectedArgs)
			return false;
		var raw = slice(span.start, span.end);
		if (hasComment(raw))
			return false;
		var recvText = sliceSpan(exprSpan(args[0]));
		if (recvText.length == 0)
			return false;
		if (needsParensAsReceiver(args[0]))
			recvText = '($recvText)';
		var restArgs:Array<String> = [];
		for (idx in 1...args.length) {
			var argText = sliceSpan(exprSpan(args[idx]));
			if (argText.length == 0)
				return false;
			restArgs.push(argText);
		}
		var replacement = '$recvText.$target(${restArgs.join(", ")})';
		stdlibFindings.push({
			start: span.start,
			message: 'StringTools.$method(...) can be written "$replacement"',
			replaceStart: span.start,
			replaceEnd: span.end,
			replacement: replacement
		});
		for (a in args)
			walkExpr(a);
		return true;
	}

	function tryFilterLengthComparison(l:AstExpression, r:AstExpression, op:String, span:SourceSpan):Bool {
		if (!isIntValue(r, 0))
			return false;
		var negated = op == "==";
		if (!negated && op != ">" && op != "!=")
			return false;
		switch unwrapAnnotatedExpr(l) {
			case Member(inner, "length", _):
				var flt = extractFilterCall(inner);
				if (flt != null) {
					var outerRange = NullIdiomsLint.expandBalancedSpan(file, span.start, span.end, 0,
						file.bytes.length);
					if (outerRange == null)
						return false;
					var raw = slice(outerRange.start, outerRange.end);
					if (hasComment(raw))
						return false;
					var predText = sliceSpan(exprSpan(flt.pred));
					if (flt.arrText.length == 0 || predText.length == 0)
						return false;
					var replacement = negated ? '!${flt.arrText}.any($predText)' : '${flt.arrText}.any($predText)';
					predicateFindings.push({
						start: outerRange.start,
						message: 'avoid allocating a filtered array just to check emptiness; write "$replacement"',
						replaceStart: outerRange.start,
						replaceEnd: outerRange.end,
						replacement: replacement
					});
					if (flt.arrExpr != null)
						walkExpr(flt.arrExpr);
					walkExpr(flt.pred);
					return true;
				}
				return false;
			default:
				return false;
		}
	}

	function tryFilterLengthCount(obj:AstExpression, span:SourceSpan):Bool {
		var flt = extractFilterCall(obj);
		if (flt == null)
			return false;
		var raw = slice(span.start, span.end);
		if (hasComment(raw))
			return false;
		var predText = sliceSpan(exprSpan(flt.pred));
		if (flt.arrText.length == 0 || predText.length == 0)
			return false;
		var replacement = '${flt.arrText}.count($predText)';
		predicateFindings.push({
			start: span.start,
			message: 'avoid allocating a filtered array just to count; write "$replacement"',
			replaceStart: span.start,
			replaceEnd: span.end,
			replacement: replacement
		});
		if (flt.arrExpr != null)
			walkExpr(flt.arrExpr);
		walkExpr(flt.pred);
		return true;
	}

	function extractFilterCall(expr:AstExpression):Null<{
		arrText:String,
		arrExpr:Null<AstExpression>,
		pred:AstExpression
	}> {
		return switch unwrapAnnotatedExpr(expr) {
			case MethodCall(arr, "filter", args, _) if (args.length == 1):
				{arrText: sliceSpan(exprSpan(arr)), arrExpr: arr, pred: args[0]};
			case Call(callee, args, _, _) if (args.length == 1 && StringTools.endsWith(callee, ".filter")):
				{arrText: callee.substr(0, callee.length - ".filter".length), arrExpr: null, pred: args[0]};
			default:
				null;
		};
	}

	function tryMathPowSqrt(obj:AstExpression, method:String, args:Array<AstExpression>, span:SourceSpan):Bool {
		var p = simplePath(obj);
		return p != null && tryMathPowCall(p, method, args, span);
	}

	function tryMathPowCall(p:String, method:String, args:Array<AstExpression>, span:SourceSpan):Bool {
		if (method != "pow" || args.length != 2)
			return false;
		if (p != "Math" && p != "std.Math")
			return false;
		switch unwrapAnnotatedExpr(args[1]) {
			case FloatLiteral(v, _) if (v == 0.5):
				var raw = slice(span.start, span.end);
				if (hasComment(raw))
					return false;
				var baseText = sliceSpan(exprSpan(args[0]));
				if (baseText.length == 0)
					return false;
				var replacement = '$p.sqrt($baseText)';
				sqrtFindings.push({
					start: span.start,
					message: 'use "$replacement" instead of Math.pow(..., 0.5)',
					replaceStart: span.start,
					replaceEnd: span.end,
					replacement: replacement
				});
				walkExpr(args[0]);
				return true;
			default:
				return false;
		}
	}

	function checkInlineArrayContains(obj:AstExpression, arg:AstExpression, span:SourceSpan, negated:Bool):Bool {
		switch unwrapAnnotatedExpr(obj) {
			case ArrayLiteral(values, _) if (values.length >= 2):
				for (v in values)
					if (!isConstantLiteral(v))
						return false;
				var replaceStart = -1;
				var replaceEnd = -1;
				var replacement:Null<String> = null;
				var outerRange = NullIdiomsLint.expandBalancedSpan(file, span.start, span.end, 0, file.bytes.length);
				if (outerRange != null) {
					var raw = slice(outerRange.start, outerRange.end);
					var argText = sliceSpan(exprSpan(arg));
					if (!hasComment(raw) && argText.length > 0) {
						var pats:Array<String> = [];
						var allSwitchable = true;
						for (v in values) {
							if (!isSwitchPatternLiteral(v)) {
								allSwitchable = false;
								break;
							}
							var pText = sliceSpan(exprSpan(v));
							if (pText.length == 0) {
								allSwitchable = false;
								break;
							}
							pats.push(pText);
						}
						if (allSwitchable) {
							var matchedRes = negated ? "false" : "true";
							var defaultRes = negated ? "true" : "false";
							replaceStart = outerRange.start;
							replaceEnd = outerRange.end;
							replacement =
								'(switch $argText { case ${pats.join(" | ")}: $matchedRes; default: $defaultRes; })';
						}
					}
				}
				inlineContainsFindings.push({
					start: span.start,
					message: 'inline constant array literal with ".contains(...)" allocates on every evaluation; use a switch expression instead',
					replaceStart: replaceStart,
					replaceEnd: replaceEnd,
					replacement: replacement
				});
				return true;
			default:
				return false;
		}
	}

	static function isSwitchPatternLiteral(expr:AstExpression):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case StringLiteral(_, _) | IntegerLiteral(_, _) | BoolLiteral(_, _): true;
			case Negate(inner, _):
				switch unwrapAnnotatedExpr(inner) {
					case IntegerLiteral(_, _): true;
					default: false;
				};
			default: false;
		};

	function checkSortComparator(arg:AstExpression):Void {
		switch unwrapAnnotatedExpr(arg) {
			case Lambda(params, stmts, _, span, _, _, _, _) if (params.length == 2 && stmts.length == 1):
				var aName = params[0].name;
				var bName = params[1].name;
				var retExpr:Null<AstExpression> = switch stmts[0] {
					case Return(e, _): unwrapAnnotatedExpr(e);
					default: null;
				};
				if (retExpr == null)
					return;
				// Case 1: `(a, b) -> a - b` or `a.x - b.x` (Int32 subtraction overflow risk)
				switch retExpr {
					case Sub(l, r, _):
						var lp = simplePath(l), rp = simplePath(r);
						if (lp != null && rp != null && sameRelativeSuffix(lp, aName, rp, bName)) {
							var outerRange = NullIdiomsLint.expandBalancedSpan(file, span.start, span.end, 0,
								file.bytes.length);
							if (outerRange == null)
								return;
							var raw = slice(outerRange.start, outerRange.end);
							if (!hasComment(raw)) {
								var replacement = '($aName, $bName) -> std.Comparison.compare($lp, $rp)';
								comparisonFindings.push({
									start: outerRange.start,
									message: 'subtraction comparator "$lp - $rp" can overflow Int32; use "$replacement"',
									replaceStart: outerRange.start,
									replaceEnd: outerRange.end,
									replacement: replacement
								});
							}
							return;
						}
					case Conditional(c1, t1, f1, _):
						// Case 2: `(a, b) -> a < b ? -1 : a > b ? 1 : 0` (or reversed)
						var matched = matchManualThreeWay(c1, t1, f1, aName, bName);
						if (matched != null) {
							var outerRange = NullIdiomsLint.expandBalancedSpan(file, span.start, span.end, 0,
								file.bytes.length);
							if (outerRange == null)
								return;
							var raw = slice(outerRange.start, outerRange.end);
							if (!hasComment(raw)) {
								var replacement =
									'($aName, $bName) -> std.Comparison.compare(${matched.first}, ${matched.second})';
								comparisonFindings.push({
									start: outerRange.start,
									message: 'hand-rolled three-way comparator is verbose and NaN-unsafe; use "$replacement"',
									replaceStart: outerRange.start,
									replaceEnd: outerRange.end,
									replacement: replacement
								});
							}
						}
					default:
				}
			default:
		}
	}

	static function matchManualThreeWay(c1:AstExpression, t1:AstExpression, f1:AstExpression, aName:String,
			bName:String):Null<{
				first:String,
				second:String
			}> {
		// Pattern A: `x < y ? -1 : (x > y ? 1 : 0)` -> ascending (x, y)
		// Pattern B: `x > y ? -1 : (x < y ? 1 : 0)` -> descending (y, x)
		if (!isIntValue(t1, -1))
			return null;
		switch unwrapAnnotatedExpr(f1) {
			case Conditional(c2, t2, f2, _) if (isIntValue(t2, 1) && isIntValue(f2, 0)):
				switch [unwrapAnnotatedExpr(c1), unwrapAnnotatedExpr(c2)] {
					case [Less(l1, r1, _), Greater(l2, r2, _)]:
						var lp1 = simplePath(l1), rp1 = simplePath(r1), lp2 = simplePath(l2), rp2 = simplePath(r2);
						if (lp1 != null && rp1 != null && lp1 == lp2 && rp1 == rp2
							&& sameRelativeSuffix(lp1, aName, rp1, bName))
							return {first: lp1, second: rp1};
					case [Greater(l1, r1, _), Less(l2, r2, _)]:
						var lp1 = simplePath(l1), rp1 = simplePath(r1), lp2 = simplePath(l2), rp2 = simplePath(r2);
						if (lp1 != null && rp1 != null && lp1 == lp2 && rp1 == rp2
							&& sameRelativeSuffix(lp1, aName, rp1, bName))
							return {first: rp1, second: lp1};
					default:
				}
			default:
		}
		return null;
	}

	static function sameRelativeSuffix(lp:String, aName:String, rp:String, bName:String):Bool {
		if (lp == aName && rp == bName)
			return true;
		if (StringTools.startsWith(lp, aName + ".") && StringTools.startsWith(rp, bName + "."))
			return lp.substr(aName.length) == rp.substr(bName.length);
		return false;
	}

	static function isConstantLiteral(expr:AstExpression):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case StringLiteral(_, _) | IntegerLiteral(_, _) | FloatLiteral(_, _) | BoolLiteral(_, _): true;
			default: false;
		};

	static function isIntValue(expr:AstExpression, expected:Int):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case IntegerLiteral(v, _): v == expected;
			case Negate(IntegerLiteral(v, _), _): -v == expected;
			default: false;
		};

	static function isVarNamed(expr:AstExpression, name:String):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case Variable(n, _, _): n == name;
			default: false;
		};

	static function needsParensAsReceiver(expr:AstExpression):Bool
		return switch unwrapAnnotatedExpr(expr) {
			case Variable(_, _, _) | Member(_, _, _) | Call(_, _, _, _) | MethodCall(_, _, _, _)
				| StringLiteral(_, _) | Index(_, _, _):
				false;
			default:
				true;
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

	function slice(start:Int, end:Int):String
		return end > start && start >= 0 && end <= file.bytes.length ? file.slice(start, end) : "";

	function sliceSpan(span:SourceSpan):String {
		var balanced = NullIdiomsLint.expandBalancedSpan(file, span.start, span.end, 0, file.bytes.length);
		return balanced == null ? "" : StringTools.trim(slice(balanced.start, balanced.end));
	}

	static function hasComment(text:String):Bool
		return text.indexOf("//") >= 0 || text.indexOf("/*") >= 0;
}
