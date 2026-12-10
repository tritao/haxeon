package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Maps;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.AstPredicates;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedAst.TypedStatement;

/**
 * Compile-time concurrency safety checker for `@:parallel` closures (ADR 0039).
 *
 * When a program declares no `@:parallel` parameter, `check` exits immediately with zero allocations. Otherwise it verifies
 * every closure passed to a `@:parallel` parameter for two invariants:
 * 1. No mutation of captured variables, fields, maps, or arrays (except disjoint per-index array writes `out[index] = ...`
 *    indexed by the closure's first parameter, or captures of `@:threadSafe` types).
 * 2. No unsynchronized access to mutable `static var` fields or mutation of mutable `static final` objects across the direct
 *    call graph reachable from the `@:parallel` closure (unless marked `@:threadSafe`).
 */
@:nullSafety(Strict)
class ParallelSafetyChecker {
	final parallelParams:Map<String, Array<Int>>;
	final threadSafeClasses:Map<String, Bool>;
	final threadSafeStatics:Map<String, Bool>;
	final mutableStatics:Map<String, Bool>;
	final mutableFinalStatics:Map<String, Bool>;
	final functionsByName:Map<String, TypedFunction>;
	final checkedStaticCallers:Map<String, Bool> = [];
	final paramMutations:Map<String, Int> = [];
	final visitingParamMutations:Map<String, Bool> = [];
	final diagnostics:Array<Diagnostic> = [];

	function new(parallelParams:Map<String, Array<Int>>, threadSafeClasses:Map<String, Bool>,
			threadSafeStatics:Map<String, Bool>, mutableStatics:Map<String, Bool>,
			mutableFinalStatics:Map<String, Bool>, functionsByName:Map<String, TypedFunction>) {
		this.parallelParams = parallelParams;
		this.threadSafeClasses = threadSafeClasses;
		this.threadSafeStatics = threadSafeStatics;
		this.mutableStatics = mutableStatics;
		this.mutableFinalStatics = mutableFinalStatics;
		this.functionsByName = functionsByName;
	}

	/** Checks every `@:parallel` closure in `typed` against ADR 0039's capture and static-state rules. */
	public static function check(ast:AstProgram, typed:TypedProgram):Void {
		var parallelParams:Map<String, Array<Int>> = [];
		for (fn in ast.functions) {
			var indices = parallelArgumentIndices(fn.arguments);
			if (indices != null)
				parallelParams.set(fn.name, indices);
		}
		for (classDecl in ast.classes)
			for (method in classDecl.methods) {
				var indices = parallelArgumentIndices(method.arguments);
				if (indices != null)
					parallelParams.set(classDecl.name + "." + method.name, indices);
			}
		if (Maps.isEmpty(parallelParams))
			return;
		var threadSafeClasses:Map<String, Bool> = [];
		for (classDecl in ast.classes)
			if (AstPredicates.marksThreadSafe(classDecl.metadata))
				threadSafeClasses.set(classDecl.name, true);
		var threadSafeStatics:Map<String, Bool> = [],
			mutableStatics:Map<String, Bool> = [],
			mutableFinalStatics:Map<String, Bool> = [];
		for (classDecl in ast.classes) {
			var classSafe = threadSafeClasses.exists(classDecl.name);
			for (field in classDecl.fields)
				if (field.isStatic) {
					var key = classDecl.name + "." + field.name;
					if (classSafe || AstPredicates.marksThreadSafe(field.metadata))
						threadSafeStatics.set(key, true);
					else if (field.isFinal)
						mutableFinalStatics.set(key, true);
					else
						mutableStatics.set(key, true);
				}
		}
		var functionsByName:Map<String, TypedFunction> = [];
		for (fn in typed.functions)
			functionsByName.set(fn.name, fn);
		var checker = new ParallelSafetyChecker(parallelParams, threadSafeClasses, threadSafeStatics, mutableStatics,
			mutableFinalStatics, functionsByName);
		var entryClosures = checker.findParallelClosures(typed);
		for (entry in entryClosures) {
			checker.checkCaptures(entry.fn, entry.captures);
			checker.checkStaticGraph(entry.fn, entry.fn.name);
		}
		if (checker.diagnostics.length > 0)
			throw new CompileError(checker.diagnostics[0], checker.diagnostics.slice(1));
	}

	static function parallelArgumentIndices(arguments:Array<compiler.syntax.Ast.AstArgument>):Null<Array<Int>> {
		var indices:Null<Array<Int>> = null;
		for (index in 0...arguments.length)
			if (AstPredicates.marksParallel(arguments[index].metadata)) {
				if (indices == null)
					indices = [];
				indices.push(index);
			}
		return indices;
	}

	function findParallelClosures(typed:TypedProgram):Array<{
		fn:TypedFunction,
		captures:Array<compiler.types.TypedAst.TypedCapture>
	}> {
		var found:Array<{fn:TypedFunction, captures:Array<compiler.types.TypedAst.TypedCapture>}> = [],
			seen:Map<String, Bool> = [];
		function noteClosure(expr:TypedExpression):Void {
			switch unwrap(expr).expression {
				case TLambda(name, _, captures):
					if (!seen.exists(name)) {
						var fn = functionsByName.get(name);
						if (fn != null) {
							seen.set(name, true);
							found.push({fn: fn, captures: captures});
						}
					}
				case TFunctionRef(name):
					if (!seen.exists(name)) {
						var fn = functionsByName.get(name);
						if (fn != null) {
							seen.set(name, true);
							found.push({fn: fn, captures: []});
						}
					}
				default:
			}
		}
		function checkCall(callee:String, arguments:Array<TypedExpression>):Void {
			var indices = parallelParams.get(callee);
			if (indices != null)
				for (index in indices)
					if (index < arguments.length)
						noteClosure(arguments[index]);
		}
		for (fn in typed.functions) {
			var body = fn.body;
			if (body != null) {
				var strings = body.strings;
				var maybeCallsParallel = false;
				for (s in strings)
					if (parallelParams.exists(s)) {
						maybeCallsParallel = true;
						break;
					}
				if (!maybeCallsParallel)
					continue;
				for (i in 0...body.exprCount) {
					var kind = body.exprKindAt(i);
					if (kind == KCall) {
						var indices = parallelParams.get(strings[body.exprArg0At(i)]);
						if (indices != null) {
							var start = body.exprArg1At(i), count = body.exprAuxAt(i);
							for (index in indices)
								if (index < count)
									noteClosure(body.decodeExpr(body.poolAt(start + index)));
						}
					} else if (kind == KMethodCall) {
						var indices = parallelParams.get(strings[body.exprArg1At(i)]);
						if (indices != null) {
							var meta = body.exprAuxAt(i);
							if (meta >= 0) {
								var start = body.poolAt(meta), count = body.poolAt(meta + 1);
								for (index in indices)
									if (index < count)
										noteClosure(body.decodeExpr(body.poolAt(start + index)));
							}
						}
					}
				}
				continue;
			}
			walkStatements(fn.statements, _ -> {}, expr -> switch expr.expression {
				case TCall(name, arguments): checkCall(name, arguments);
				case TMethodCall(_, functionName, arguments): checkCall(functionName, arguments);
				default:
			});
		}
		return found;
	}

	function checkCaptures(fn:TypedFunction, captures:Array<compiler.types.TypedAst.TypedCapture>):Void {
		var threadSafeCaptures:Map<String, Bool> = [];
		for (capture in captures)
			if (isThreadSafeType(capture.type))
				threadSafeCaptures.set(capture.field, true);
		var indexParam:Null<TypedLocal> = fn.arguments.length > 0 ? fn.arguments[0].local : null;
		walkStatements(compiler.types.TypedAst.TypedAstTools.statementsOf(fn), stmt -> switch stmt {
			case TCapturedAssign(name, _, span):
				report('Cannot assign captured variable "$name" inside a @:parallel closure', span);
			case TCapturedIncrement(name, _, _, span):
				report('Cannot mutate captured variable "$name" inside a @:parallel closure', span);
			case TFieldAssign(object, field, _, span):
				var cap = capturedRoot(object);
				if (cap != null && !threadSafeCaptures.exists(cap))
					report('Cannot mutate field "$field" of captured "$cap" inside a @:parallel closure', span);
			case TMapAssign(map, _, _, span):
				var cap = capturedRoot(map);
				if (cap != null && !threadSafeCaptures.exists(cap))
					report('Cannot mutate captured map "$cap" inside a @:parallel closure', span);
			case TIndexAssign(array, indexExpr, _, span):
				var cap = capturedRoot(array);
				if (cap != null && !threadSafeCaptures.exists(cap) && !isDirectIndexParam(indexExpr, indexParam))
					report('Cannot write captured array "$cap" at a non-index offset inside a @:parallel closure',
						span);
			case TForIn(_, _, iterable, _, span) if (isMapType(iterable.type)):
				var cap = capturedRoot(iterable, indexParam);
				if (cap != null && !threadSafeCaptures.exists(cap))
					report('Cannot iterate captured map "$cap" inside a @:parallel closure (map iteration mutates its walk list)',
						span);
			default:
		}, expr -> switch expr.expression {
			case TPostfixCaptured(name, _):
				report('Cannot mutate captured variable "$name" inside a @:parallel closure', expr.span);
			case TPostfixField(object, field, _):
				var cap = capturedRoot(object);
				if (cap != null && !threadSafeCaptures.exists(cap))
					report('Cannot mutate field "$field" of captured "$cap" inside a @:parallel closure', expr.span);
			case TPostfixIndex(array, indexExpr, _):
				var cap = capturedRoot(array);
				if (cap != null && !threadSafeCaptures.exists(cap) && !isDirectIndexParam(indexExpr, indexParam))
					report('Cannot mutate captured array "$cap" inside a @:parallel closure', expr.span);
			case TArrayPush(array, _), TArrayUnshift(array, _), TArrayPop(array), TArraySort(array, _):
				var cap = capturedRoot(array);
				if (cap != null && !threadSafeCaptures.exists(cap))
					report('Cannot mutate captured array "$cap" inside a @:parallel closure', expr.span);
			case TCollectionCall(receiver, operation, _) if (isMutatingCollectionOp(operation)):
				var cap = capturedRoot(receiver);
				if (cap != null && !threadSafeCaptures.exists(cap))
					report('Cannot call mutating "$operation" on captured "$cap" inside a @:parallel closure',
						expr.span);
			case TMethodCall(object, functionName, arguments):
				var resolved = resolveMethodCallee(object, functionName),
					cap = capturedRoot(object);
				if (cap != null && !threadSafeCaptures.exists(cap)) {
					if (isMutatingMethod(resolved))
						report('Cannot call mutating "$resolved" on captured "$cap" inside a @:parallel closure',
							expr.span);
					else if ((mutatedParamMask(resolved, true) & 1) != 0)
						report('Cannot call mutating method "$resolved" on captured "$cap" inside a @:parallel closure',
							expr.span);
				}
				var mask = mutatedParamMask(resolved, true);
				if (mask != 0)
					for (index in 0...arguments.length)
						if (index < 29 && (mask & (1 << (index + 1))) != 0) {
							var argCap = capturedRoot(arguments[index], indexParam);
							if (argCap != null && !threadSafeCaptures.exists(argCap))
								report('Cannot pass captured "$argCap" to mutating parameter of "$resolved" inside a @:parallel closure',
									arguments[index].span);
						}
			case TCall(functionName, arguments):
				var mask = mutatedParamMask(functionName, false);
				if (mask != 0)
					for (index in 0...arguments.length)
						if (index < 30 && (mask & (1 << index)) != 0) {
							var argCap = capturedRoot(arguments[index], indexParam);
							if (argCap != null && !threadSafeCaptures.exists(argCap))
								report('Cannot pass captured "$argCap" to mutating parameter of "$functionName" inside a @:parallel closure',
									arguments[index].span);
						}
			default:
		});
	}

	function checkStaticGraph(fn:TypedFunction, entryName:String):Void {
		if (checkedStaticCallers.exists(fn.name))
			return;
		checkedStaticCallers.set(fn.name, true);
		var callees:Array<String> = [];
		walkStatements(compiler.types.TypedAst.TypedAstTools.statementsOf(fn), stmt -> switch stmt {
			case TStaticFieldAssign(owner, field, _, span):
				var key = owner + "." + field;
				if (!threadSafeStatics.exists(key))
					report('Cannot write unsynchronized static field "$key" from @:parallel closure ($entryName)',
						span);
			case TFieldAssign(object, field, _, span):
				var stat = mutableFinalStaticRoot(object);
				if (stat != null)
					report('Cannot mutate field "$field" of static final "$stat" from @:parallel closure ($entryName)',
						span);
			case TMapAssign(map, _, _, span):
				var stat = mutableFinalStaticRoot(map);
				if (stat != null)
					report('Cannot mutate static final map "$stat" from @:parallel closure ($entryName)', span);
			case TIndexAssign(array, _, _, span):
				var stat = mutableFinalStaticRoot(array);
				if (stat != null)
					report('Cannot mutate static final array "$stat" from @:parallel closure ($entryName)', span);
			default:
		}, expr -> switch expr.expression {
			case TPostfixStaticField(owner, field, _):
				var key = owner + "." + field;
				if (!threadSafeStatics.exists(key))
					report('Cannot mutate unsynchronized static field "$key" from @:parallel closure ($entryName)',
						expr.span);
			case TStaticField(owner, field):
				var key = owner + "." + field;
				if (mutableStatics.exists(key))
					report('Cannot read mutable static var "$key" from @:parallel closure ($entryName)', expr.span);
			case TPostfixField(object, field, _):
				var stat = mutableFinalStaticRoot(object);
				if (stat != null)
					report('Cannot mutate field "$field" of static final "$stat" from @:parallel closure ($entryName)',
						expr.span);
			case TPostfixIndex(array, _, _):
				var stat = mutableFinalStaticRoot(array);
				if (stat != null)
					report('Cannot mutate static final array "$stat" from @:parallel closure ($entryName)', expr.span);
			case TArrayPush(array, _), TArrayUnshift(array, _), TArrayPop(array), TArraySort(array, _):
				var stat = mutableFinalStaticRoot(array);
				if (stat != null)
					report('Cannot mutate static final array "$stat" from @:parallel closure ($entryName)', expr.span);
			case TCollectionCall(receiver, operation, _) if (isMutatingCollectionOp(operation)):
				var stat = mutableFinalStaticRoot(receiver);
				if (stat != null)
					report('Cannot call mutating "$operation" on static final "$stat" from @:parallel closure ($entryName)',
						expr.span);
			case TMethodCall(object, functionName, _):
				var resolved = resolveMethodCallee(object, functionName),
					stat = mutableFinalStaticRoot(object);
				if (stat != null && isMutatingMethod(resolved))
					report('Cannot call mutating "$resolved" on static final "$stat" from @:parallel closure ($entryName)',
						expr.span);
				callees.push(resolved);
			case TCall(name, _):
				callees.push(name);
			case TLambda(name, _, _):
				callees.push(name);
			default:
		});
		for (callee in callees) {
			var target = functionsByName.get(callee);
			if (target != null && !checkedStaticCallers.exists(target.name))
				checkStaticGraph(target, entryName);
		}
	}

	static function resolveMethodCallee(receiver:TypedExpression, functionName:String):String {
		if (functionName.indexOf(".") >= 0)
			return functionName;
		return switch unwrap(receiver).type {
			case TNullable(TInstance(NominalKind.Class, name, _)), TInstance(NominalKind.Class, name, _):
				name.name + "." + functionName;
			default: functionName;
		};
	}

	/**
	 * Bitmask of parameters mutated by `fnName`. When `hasReceiver` is true (instance method), bit 0 is implicit `this`
	 * and bit `1 + i` is explicit argument `i`; otherwise bit `i` is explicit argument `i`.
	 */
	function mutatedParamMask(fnName:String, hasReceiver:Bool):Int {
		var cached = paramMutations.get(fnName);
		if (cached != null)
			return cached;
		if (visitingParamMutations.exists(fnName))
			return 0;
		var fn = functionsByName.get(fnName);
		if (fn == null)
			return 0;
		if (!hasReceiver && fn.arguments.length == 0)
			return 0;
		visitingParamMutations.set(fnName, true);
		var paramBits = new haxe.ds.ObjectMap<TypedLocal, Int>();
		var shift = hasReceiver ? 1 : 0;
		var maxArgs = hasReceiver ? 29 : 30;
		var limit = fn.arguments.length < maxArgs ? fn.arguments.length : maxArgs;
		for (index in 0...limit)
			if (!isThreadSafeType(fn.arguments[index].type))
				paramBits.set(fn.arguments[index].local, 1 << (index + shift));
		var ownerSafe = fn.owner != null && threadSafeClasses.exists(fn.owner);
		var mask = 0;
		inline function noteTarget(expr:TypedExpression):Void {
			var local = localRoot(expr);
			if (local != null) {
				if (hasReceiver && !ownerSafe && local.text == "this")
					mask |= 1;
				else {
					var bit = paramBits.get(local);
					if (bit != null)
						mask |= bit;
				}
			}
		}
		walkStatements(compiler.types.TypedAst.TypedAstTools.statementsOf(fn), stmt -> switch stmt {
			case TFieldAssign(object, _, _, _), TMapAssign(object, _, _, _), TIndexAssign(object, _, _, _):
				noteTarget(object);
			case TForIn(_, _, iterable, _, _) if (isMapType(iterable.type)):
				noteTarget(iterable);
			default:
		}, expr -> switch expr.expression {
			case TPostfixField(object, _, _), TPostfixIndex(object, _, _), TArrayPush(object, _),
				TArrayUnshift(object, _), TArrayPop(object), TArraySort(object, _):
				noteTarget(object);
			case TCollectionCall(receiver, operation, _) if (isMutatingCollectionOp(operation)):
				noteTarget(receiver);
			case TMethodCall(receiver, calleeName, arguments):
				var resolved = resolveMethodCallee(receiver, calleeName);
				if (isMutatingMethod(resolved))
					noteTarget(receiver);
				var calleeMask = mutatedParamMask(resolved, true);
				if ((calleeMask & 1) != 0)
					noteTarget(receiver);
				if (calleeMask != 0)
					for (index in 0...arguments.length)
						if (index < 29 && (calleeMask & (1 << (index + 1))) != 0)
							noteTarget(arguments[index]);
			case TCall(calleeName, arguments):
				var calleeMask = mutatedParamMask(calleeName, false);
				if (calleeMask != 0)
					for (index in 0...arguments.length)
						if (index < 30 && (calleeMask & (1 << index)) != 0)
							noteTarget(arguments[index]);
			default:
		});
		visitingParamMutations.remove(fnName);
		paramMutations.set(fnName, mask);
		return mask;
	}

	static function localRoot(expr:TypedExpression):Null<TypedLocal>
		return switch unwrap(expr).expression {
			case TLocal(local): local;
			case TField(object, _), TIndex(object, _): localRoot(object);
			default: null;
		};

	static function isMapType(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isMapType(inner);
			case TMap(_, _): true;
			case TInstance(NominalKind.Class, name, _):
				name.name == "haxe.ds.StringMap" || name.name == "haxe.ds.IntMap"
					|| name.name == "haxe.ds.ObjectMap" || name.name == "haxe.ds.EnumValueMap";
			default: false;
		};

	function isThreadSafeType(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isThreadSafeType(inner);
			case TInstance(NominalKind.Class, name, _): threadSafeClasses.exists(name.name);
			default: false;
		};

	static function isDirectIndexParam(expr:TypedExpression, param:Null<TypedLocal>):Bool {
		if (param == null)
			return false;
		return switch unwrap(expr).expression {
			case TLocal(local): local == param;
			default: false;
		};
	}

	static function capturedRoot(expr:TypedExpression, ?indexParam:Null<TypedLocal>):Null<String>
		return switch unwrap(expr).expression {
			case TCaptured(name): name;
			case TField(object, _): capturedRoot(object, indexParam);
			case TIndex(object, idx): isDirectIndexParam(idx, indexParam) ? null : capturedRoot(object, indexParam);
			default: null;
		};

	function mutableFinalStaticRoot(expr:TypedExpression):Null<String>
		return switch unwrap(expr).expression {
			case TStaticField(owner, field):
				var key = owner + "." + field;
				mutableFinalStatics.exists(key) ? key : null;
			case TField(object, _), TIndex(object, _): mutableFinalStaticRoot(object);
			default: null;
		};

	static function unwrap(expr:TypedExpression):TypedExpression
		return switch expr.expression {
			case TCast(inner), TAbiCast(inner), TNullableWrap(inner), TToDynamic(inner): unwrap(inner);
			default: expr;
		};

	static function isMutatingCollectionOp(op:String):Bool
		return switch op {
			case "set", "push", "pop", "shift", "unshift", "remove", "clear", "resize", "truncate", "sort", "reverse",
				"splice", "insert", "blit", "fill", "add", "addChar", "addSub":
				true;
			default: false;
		};

	static function isMutatingMethod(qualifiedName:String):Bool {
		var dot = qualifiedName.lastIndexOf(".");
		var method = dot >= 0 ? qualifiedName.substr(dot + 1) : qualifiedName;
		return isMutatingCollectionOp(method);
	}

	function report(message:String, span:SourceSpan):Void
		diagnostics.push(new Diagnostic(DiagnosticCode.MUTABLE_CAPTURE, message, span));

	static function walkStatements(statements:Array<TypedStatement>, onStatement:TypedStatement->Void,
			onExpression:TypedExpression->Void):Void {
		for (statement in statements) {
			onStatement(statement);
			switch statement {
				case TDeclare(_, _, _), TReturnVoid(_), TBreak(_), TContinue(_), TIncrement(_, _, _, _),
					TCapturedIncrement(_, _, _, _):
				case TVar(_, value, _), TAssign(_, value, _), TCapturedAssign(_, value, _),
					TStaticFieldAssign(_, _, value, _), TReturn(value, _), TThrow(value, _), TExpression(value, _):
					walkExpression(value, onStatement, onExpression);
				case TFieldAssign(object, _, value, _):
					walkExpression(object, onStatement, onExpression);
					walkExpression(value, onStatement, onExpression);
				case TIndexAssign(array, index, value, _):
					walkExpression(array, onStatement, onExpression);
					walkExpression(index, onStatement, onExpression);
					walkExpression(value, onStatement, onExpression);
				case TMapAssign(map, key, value, _):
					walkExpression(map, onStatement, onExpression);
					walkExpression(key, onStatement, onExpression);
					walkExpression(value, onStatement, onExpression);
				case TDefer(body, _, _):
					walkStatements(body, onStatement, onExpression);
				case TTry(tryBranch, catches, _):
					walkStatements(tryBranch, onStatement, onExpression);
					for (branch in catches)
						walkStatements(branch.statements, onStatement, onExpression);
				case TIf(condition, thenBranch, elseBranch, _):
					walkExpression(condition, onStatement, onExpression);
					walkStatements(thenBranch, onStatement, onExpression);
					walkStatements(elseBranch, onStatement, onExpression);
				case TWhile(condition, body, _):
					walkExpression(condition, onStatement, onExpression);
					walkStatements(body, onStatement, onExpression);
				case TDoWhile(body, condition, _):
					walkStatements(body, onStatement, onExpression);
					walkExpression(condition, onStatement, onExpression);
				case TForIn(_, _, iterable, body, _):
					walkExpression(iterable, onStatement, onExpression);
					walkStatements(body, onStatement, onExpression);
				case TSwitch(expression, cases, defaultBranch, _, _):
					walkExpression(expression, onStatement, onExpression);
					for (branch in cases) {
						for (arm in branch.arms)
							if (arm.guard != null)
								walkExpression(arm.guard, onStatement, onExpression);
						walkStatements(branch.statements, onStatement, onExpression);
					}
					walkStatements(defaultBranch, onStatement, onExpression);
			}
		}
	}

	static function walkExpression(expr:TypedExpression, onStatement:TypedStatement->Void,
			onExpression:TypedExpression->Void):Void {
		onExpression(expr);
		switch expr.expression {
			case TIntLiteral(_), TInt64Literal(_, _), TFloatLiteral(_), TStringLiteral(_), TRuntimeDataAddress(_),
				TBoolLiteral(_), TEnumLiteral(_, _), TNullLiteral, TUnreachable, TVoidLiteral, TLocal(_), TCaptured(_),
				TClassRef(_), TStaticField(_, _), TFunctionRef(_), TBreakExpression, TContinueExpression,
				TPostfixLocal(_, _), TPostfixCaptured(_, _), TPostfixStaticField(_, _, _), TNewMap(_, _):
			case TEnumConstruct(_, _, arguments), TTuple(arguments), TArrayLiteral(arguments), TCall(_, arguments),
				TCNativeCall(_, arguments), TNew(_, arguments, _), TSuperCall(_, arguments),
				TParameterOperation(_, arguments):
				for (argument in arguments)
					walkExpression(argument, onStatement, onExpression);
			case TEnumIndex(v), TEnumField(v, _, _), TNullableWrap(v), TCopy(v, _), TIntToFloat(v), TIntToInt64(v),
				TFloatToInt(v), TToDynamic(v), TTypeTest(v, _, _), TMethodRef(v, _, _), TNegate(v), TNot(v),
				TThrowExpression(v), TNoReturn(v), TCast(v), TAbiCast(v), TParameterConversion(v, _),
				TToInterface(v, _), TNewArray(_, v), TField(v, _), TPostfixField(v, _, _), TArrayLength(v),
				TStringLength(v), TStringFromCharCode(v), TArrayPop(v), TEnumDynamicBox(v, _), TEnumDynamicView(v, _):
				walkExpression(v, onStatement, onExpression);
			case TAdd(a, b), TSub(a, b), TMul(a, b), TDiv(a, b), TMod(a, b), TBitAnd(a, b), TBitXor(a, b),
				TBitOr(a, b), TShiftLeft(a, b), TShiftRight(a, b), TUnsignedShiftRight(a, b), TLess(a, b),
				TLessEqual(a, b), TEqual(a, b), TAnd(a, b), TOr(a, b), TRange(a, b), TIndex(a, b),
				TPostfixIndex(a, b, _), TMapGet(a, b), TStringIndexOf(a, b), TStringCharAt(a, b),
				TStringCharCodeAt(a, b), TArrayPush(a, b), TArrayUnshift(a, b), TArraySort(a, b):
				walkExpression(a, onStatement, onExpression);
				walkExpression(b, onStatement, onExpression);
			case TStringSubstring(value, start, end):
				walkExpression(value, onStatement, onExpression);
				walkExpression(start, onStatement, onExpression);
				if (end != null)
					walkExpression(end, onStatement, onExpression);
			case TConditional(condition, whenTrue, whenFalse):
				walkExpression(condition, onStatement, onExpression);
				walkExpression(whenTrue, onStatement, onExpression);
				walkExpression(whenFalse, onStatement, onExpression);
			case TBlockExpression(statements, result):
				walkStatements(statements, onStatement, onExpression);
				walkExpression(result, onStatement, onExpression);
			case TSwitchExpression(expression, cases, defaultExpression):
				walkExpression(expression, onStatement, onExpression);
				for (branch in cases) {
					for (arm in branch.arms)
						if (arm.guard != null)
							walkExpression(arm.guard, onStatement, onExpression);
					walkExpression(branch.result, onStatement, onExpression);
				}
				if (defaultExpression != null)
					walkExpression(defaultExpression, onStatement, onExpression);
			case TObjectLiteral(_, fields, _):
				for (field in fields)
					walkExpression(field.value, onStatement, onExpression);
			case TMapLiteral(entries):
				for (entry in entries) {
					walkExpression(entry.key, onStatement, onExpression);
					walkExpression(entry.value, onStatement, onExpression);
				}
			case TArrayComprehension(_, _, iterable, condition, value, _):
				walkExpression(iterable, onStatement, onExpression);
				if (condition != null)
					walkExpression(condition, onStatement, onExpression);
				walkExpression(value, onStatement, onExpression);
			case TMapComprehension(_, _, iterable, condition, key, value):
				walkExpression(iterable, onStatement, onExpression);
				if (condition != null)
					walkExpression(condition, onStatement, onExpression);
				walkExpression(key, onStatement, onExpression);
				walkExpression(value, onStatement, onExpression);
			case TCollectionCall(receiver, _, arguments), TMethodCall(receiver, _, arguments):
				walkExpression(receiver, onStatement, onExpression);
				for (argument in arguments)
					walkExpression(argument, onStatement, onExpression);
			case TClosureCall(callee, arguments):
				walkExpression(callee, onStatement, onExpression);
				for (argument in arguments)
					walkExpression(argument, onStatement, onExpression);
			case TLambda(_, _, _):
		}
	}
}
