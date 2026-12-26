package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Maps;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.AstPredicates;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedBody;

/** Cached declaration-level `@:parallel` metadata derived solely from AST signatures and annotations. */
typedef ParallelMetadata = {
	final parallelParams:Map<String, Array<Int>>;
	final threadSafeClasses:SymbolMap<Bool>;
	final threadSafeStatics:Map<String, Bool>;
	final mutableStatics:Map<String, Bool>;
	final mutableFinalStatics:Map<String, Bool>;
}

typedef ParallelRawClosure = {
	final closureName:String;
	final captures:Array<compiler.types.TypedAst.TypedCapture>;
}

/** Snapshot of program-wide `@:parallel` parameter indices, tracked by structural equality in `QueryDatabase`. */
typedef ParallelParamsSnapshot = {
	final params:Map<String, Array<Int>>;
}

/** Cached `@:parallel` closures found in one immutable `TypedFunction`. */
typedef ParallelFunctionClosures = {
	final source:TypedFunction;
	final closures:Null<Array<ParallelRawClosure>>;
}

/** Dependency-tracked per-function cache for `@:parallel` closure discovery across warm edits. */
class ParallelSafetyCache {
	final queries:QueryDatabase;
	final params:ComputedQueryKind<ParallelParamsSnapshot>;
	final closures:ComputedQueryKind<ParallelFunctionClosures>;

	public function new(queries:QueryDatabase) {
		this.queries = queries;
		params = queries.register(new ComputedQueryKind<ParallelParamsSnapshot>("session-parallel-safety-params",
			sameParams, null, null, true), Decides);
		closures = queries.register(new ComputedQueryKind<ParallelFunctionClosures>("session-parallel-safety-closures",
			(left, right) -> left == right, null, id -> SymbolTable.nameOf(SymbolId.fromInt(id)), true), Recomputable);
	}

	public function updateParams(parallelParams:Map<String, Array<Int>>):Void
		params.put(queries, 0, {params: parallelParams});

	public function cachedClosures(fn:TypedFunction):Null<ParallelFunctionClosures> {
		if (queries.checkReuse)
			return null;
		var key = SymbolTable.intern(fn.name).toInt(),
			slot = closures.slotFor(key);
		if (!closures.current(queries, slot))
			return null;
		var entry = closures.value(slot);
		return entry.source == fn ? entry : null;
	}

	public function storeClosures(fn:TypedFunction, found:Null<Array<ParallelRawClosure>>):Void {
		var key = SymbolTable.intern(fn.name).toInt(),
			slot = closures.slotFor(key);
		closures.begin(queries, slot);
		params.get(queries, 0);
		closures.end(queries, slot, {source: fn, closures: found});
	}

	public function clear():Void {
		params.clear();
		closures.clear();
	}

	static function sameParams(left:ParallelParamsSnapshot, right:ParallelParamsSnapshot):Bool {
		if (left == right || left.params == right.params)
			return true;
		var leftCount = 0;
		for (key => leftIndices in left.params) {
			leftCount++;
			var rightIndices = right.params.get(key);
			if (rightIndices == null || leftIndices.length != rightIndices.length)
				return false;
			for (i in 0...leftIndices.length)
				if (leftIndices[i] != rightIndices[i])
					return false;
		}
		var rightCount = 0;
		for (_ in right.params.keys())
			rightCount++;
		return leftCount == rightCount;
	}
}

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
class ParallelSafetyChecker {
	final parallelParams:Map<String, Array<Int>>;
	final threadSafeClasses:SymbolMap<Bool>;
	final threadSafeStatics:Map<String, Bool>;
	final mutableStatics:Map<String, Bool>;
	final mutableFinalStatics:Map<String, Bool>;
	final functionsByName:Map<String, TypedFunction>;
	final checkedStaticCallers:Map<String, Bool> = [];
	final paramMutations:Map<String, Int> = [];
	final visitingParamMutations:Map<String, Bool> = [];
	final diagnostics:Array<Diagnostic> = [];

	function new(parallelParams:Map<String, Array<Int>>, threadSafeClasses:SymbolMap<Bool>,
			threadSafeStatics:Map<String, Bool>, mutableStatics:Map<String, Bool>,
			mutableFinalStatics:Map<String, Bool>, functionsByName:Map<String, TypedFunction>) {
		this.parallelParams = parallelParams;
		this.threadSafeClasses = threadSafeClasses;
		this.threadSafeStatics = threadSafeStatics;
		this.mutableStatics = mutableStatics;
		this.mutableFinalStatics = mutableFinalStatics;
		this.functionsByName = functionsByName;
	}

	@:processWide("empty raw closure list shared by functions that pass no @:parallel closures")
	/** Computes and caches `@:parallel` declaration metadata on `semantic` (or builds it once for uncached AST checks). */
	public static function metadataOf(ast:AstProgram):ParallelMetadata {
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
		var threadSafeClasses = new SymbolMap<Bool>();
		var threadSafeStatics:Map<String, Bool> = [],
			mutableStatics:Map<String, Bool> = [],
			mutableFinalStatics:Map<String, Bool> = [];
		if (!Maps.isEmpty(parallelParams)) {
			for (classDecl in ast.classes) {
				var classSafe = AstPredicates.marksThreadSafe(classDecl.metadata);
				if (classSafe)
					threadSafeClasses.set(SymbolTable.intern(classDecl.name), true);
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
		}
		return {
			parallelParams: parallelParams,
			threadSafeClasses: threadSafeClasses,
			threadSafeStatics: threadSafeStatics,
			mutableStatics: mutableStatics,
			mutableFinalStatics: mutableFinalStatics
		};
	}

	/** Checks every `@:parallel` closure in `typed` against ADR 0039's capture and static-state rules. */
	public static function check(ast:AstProgram, typed:TypedProgram, ?meta:ParallelMetadata,
			?cache:ParallelSafetyCache):Void {
		var resolvedMeta = meta != null ? meta : metadataOf(ast);
		var parallelParams = resolvedMeta.parallelParams;
		if (Maps.isEmpty(parallelParams))
			return;
		var threadSafeClasses = resolvedMeta.threadSafeClasses,
			threadSafeStatics = resolvedMeta.threadSafeStatics,
			mutableStatics = resolvedMeta.mutableStatics,
			mutableFinalStatics = resolvedMeta.mutableFinalStatics;
		if (cache != null)
			cache.updateParams(parallelParams);
		var rawFound = findParallelRawClosures(typed, parallelParams, cache);
		if (rawFound.length == 0)
			return;
		var functionsByName:Map<String, TypedFunction> = [];
		for (fn in typed.functions)
			functionsByName.set(fn.name, fn);
		var checker = new ParallelSafetyChecker(parallelParams, threadSafeClasses, threadSafeStatics, mutableStatics,
			mutableFinalStatics, functionsByName);
		var seen:Map<String, Bool> = [];
		for (raw in rawFound) {
			if (seen.exists(raw.closureName))
				continue;
			var fn = functionsByName.get(raw.closureName);
			if (fn != null) {
				seen.set(raw.closureName, true);
				checker.checkCaptures(fn, raw.captures);
				checker.checkStaticGraph(fn, fn.name);
			}
		}
		if (checker.diagnostics.length > 0)
			throw new CompileError(checker.diagnostics[0], checker.diagnostics.slice(1));
	}

	/** Checks every `@:parallel` closure using metadata cached on `semantic`. */
	public static function checkSemantic(semantic:compiler.semantic.SemanticProgram, typed:TypedProgram,
			?cache:ParallelSafetyCache):Void {
		var meta = semantic.parallelSafetyMetadata;
		if (meta == null) {
			meta = metadataOf(semantic.program);
			semantic.parallelSafetyMetadata = meta;
		}
		check(semantic.program, typed, meta, cache);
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

	static function findParallelRawClosures(typed:TypedProgram, parallelParams:Map<String, Array<Int>>,
			cache:Null<ParallelSafetyCache>):Array<ParallelRawClosure> {
		var collected:Array<ParallelRawClosure> = [];
		var perFn:Null<Array<ParallelRawClosure>> = null;
		function recordRaw(name:String, captures:Array<compiler.types.TypedAst.TypedCapture>):Void {
			var list = perFn;
			if (list == null) {
				list = [];
				perFn = list;
			}
			list.push({closureName: name, captures: captures});
		}
		function noteClosureId(body:TypedBody, exprId:TypedExprId):Void {
			var inner = unwrapId(body, exprId);
			switch body.exprKindAt(inner) {
				case KLambda:
					var name = body.strings[body.exprArg0At(inner)];
					var captures:Array<compiler.types.TypedAst.TypedCapture> = [];
					var meta = body.exprAuxAt(inner);
					var cold = body.cold;
					var capTable = cold == null ? null : cold.captures;
					if (meta >= 0 && capTable != null) {
						var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
						for (ci in 0...cCount) {
							var cap = capTable[cStart + ci];
							captures.push({
								field: body.strings[cap.field],
								local: body.locals[cap.local],
								type: body.types[cap.type],
								storageType: body.types[cap.storageType],
								source: CaptureReceiver
							});
						}
					}
					recordRaw(name, captures);
				case KFunctionRef:
					recordRaw(body.strings[body.exprArg0At(inner)], []);
				default:
			}
		}
		for (fn in typed.functions) {
			if (cache != null) {
				var cached = cache.cachedClosures(fn);
				if (cached != null) {
					var knownClosures = cached.closures;
					if (knownClosures != null)
						for (item in knownClosures)
							collected.push(item);
					continue;
				}
			}
			perFn = null;
			TypedAstTools.withBody(fn, body -> {
				var strings = body.strings;
				var maybeCallsParallel = false;
				for (s in strings)
					if (parallelParams.exists(s)) {
						maybeCallsParallel = true;
						break;
					}
				if (maybeCallsParallel) {
					for (i in 0...body.exprCount) {
						var kind = body.exprKindAt(i);
						if (kind == KCall) {
							var indices = parallelParams.get(strings[body.exprArg0At(i)]);
							if (indices != null) {
								var start = body.exprArg1At(i), count = body.exprAuxAt(i);
								for (index in indices)
									if (index < count)
										noteClosureId(body, body.poolAt(start + index));
							}
						} else if (kind == KMethodCall) {
							var indices = parallelParams.get(strings[body.exprArg1At(i)]);
							if (indices != null) {
								var meta = body.exprAuxAt(i);
								if (meta >= 0) {
									var start = body.poolAt(meta), count = body.poolAt(meta + 1);
									for (index in indices)
										if (index < count)
											noteClosureId(body, body.poolAt(start + index));
								}
							}
						}
					}
				}
			});
			if (cache != null)
				cache.storeClosures(fn, perFn);
			if (perFn != null)
				for (item in perFn)
					collected.push(item);
		}
		return collected;
	}

	function checkCaptures(fn:TypedFunction, captures:Array<compiler.types.TypedAst.TypedCapture>):Void {
		var threadSafeCaptures:Map<String, Bool> = [];
		for (capture in captures)
			if (isThreadSafeType(capture.type))
				threadSafeCaptures.set(capture.field, true);
		var indexParam:Null<TypedLocal> = fn.arguments.length > 0 ? fn.arguments[0].local : null;
		TypedAstTools.withBody(fn, body -> {
			var strings = body.strings;
			body.walk(stmtId -> switch body.stmtKindAt(stmtId) {
				case SCapturedAssign:
					var name = strings[body.stmtArg0At(stmtId)];
					reportStmt(body, stmtId, 'Cannot assign captured variable "$name" inside a @:parallel closure');
				case SCapturedIncrement:
					var name = strings[body.stmtArg0At(stmtId)];
					reportStmt(body, stmtId, 'Cannot mutate captured variable "$name" inside a @:parallel closure');
				case SFieldAssign:
					var cap = capturedRootId(body, body.stmtArg0At(stmtId));
					if (cap != null && !threadSafeCaptures.exists(cap)) {
						var field = strings[body.stmtArg1At(stmtId)];
						reportStmt(body, stmtId,
							'Cannot mutate field "$field" of captured "$cap" inside a @:parallel closure');
					}
				case SMapAssign:
					var cap = capturedRootId(body, body.stmtArg0At(stmtId));
					if (cap != null && !threadSafeCaptures.exists(cap))
						reportStmt(body, stmtId, 'Cannot mutate captured map "$cap" inside a @:parallel closure');
				case SIndexAssign:
					var cap = capturedRootId(body, body.stmtArg0At(stmtId));
					if (cap != null && !threadSafeCaptures.exists(cap)
						&& !isDirectIndexParamId(body, body.stmtArg1At(stmtId), indexParam))
						reportStmt(body, stmtId,
							'Cannot write captured array "$cap" at a non-index offset inside a @:parallel closure');
				case SForIn:
					var iterId:TypedExprId = body.stmtArg0At(stmtId);
					if (isMapType(body.types[body.exprTypeAt(iterId)])) {
						var cap = capturedRootId(body, iterId, indexParam);
						if (cap != null && !threadSafeCaptures.exists(cap))
							reportStmt(body, stmtId,
								'Cannot iterate captured map "$cap" inside a @:parallel closure (map iteration mutates its walk list)');
					}
				default:
			}, exprId -> switch body.exprKindAt(exprId) {
				case KPostfixCaptured:
					var name = strings[body.exprArg0At(exprId)];
					reportExpr(body, exprId, 'Cannot mutate captured variable "$name" inside a @:parallel closure');
				case KPostfixField:
					var cap = capturedRootId(body, body.exprArg0At(exprId));
					if (cap != null && !threadSafeCaptures.exists(cap)) {
						var field = strings[body.exprArg1At(exprId)];
						reportExpr(body, exprId,
							'Cannot mutate field "$field" of captured "$cap" inside a @:parallel closure');
					}
				case KPostfixIndex:
					var cap = capturedRootId(body, body.exprArg0At(exprId));
					if (cap != null && !threadSafeCaptures.exists(cap)
						&& !isDirectIndexParamId(body, body.exprArg1At(exprId), indexParam))
						reportExpr(body, exprId, 'Cannot mutate captured array "$cap" inside a @:parallel closure');
				case KArrayPush | KArrayUnshift | KArrayPop | KArraySort:
					var cap = capturedRootId(body, body.exprArg0At(exprId));
					if (cap != null && !threadSafeCaptures.exists(cap))
						reportExpr(body, exprId, 'Cannot mutate captured array "$cap" inside a @:parallel closure');
				case KCollectionCall:
					var operation = strings[body.exprArg1At(exprId)];
					if (isMutatingCollectionOp(operation)) {
						var cap = capturedRootId(body, body.exprArg0At(exprId));
						if (cap != null && !threadSafeCaptures.exists(cap))
							reportExpr(body, exprId,
								'Cannot call mutating "$operation" on captured "$cap" inside a @:parallel closure');
					}
				case KMethodCall:
					var objId:TypedExprId = body.exprArg0At(exprId);
					var functionName = strings[body.exprArg1At(exprId)];
					var resolved = resolveMethodCalleeId(body, objId, functionName);
					var cap = capturedRootId(body, objId);
					if (cap != null && !threadSafeCaptures.exists(cap)) {
						if (isMutatingMethod(resolved))
							reportExpr(body, exprId,
								'Cannot call mutating "$resolved" on captured "$cap" inside a @:parallel closure');
						else if ((mutatedParamMask(resolved, true) & 1) != 0)
							reportExpr(body, exprId,
								'Cannot call mutating method "$resolved" on captured "$cap" inside a @:parallel closure');
					}
					var mask = mutatedParamMask(resolved, true);
					var meta = body.exprAuxAt(exprId);
					if (mask != 0 && meta >= 0) {
						var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
						for (index in 0...aCount)
							if (index < 29 && (mask & (1 << (index + 1))) != 0) {
								var argId:TypedExprId = body.poolAt(aStart + index);
								var argCap = capturedRootId(body, argId, indexParam);
								if (argCap != null && !threadSafeCaptures.exists(argCap))
									reportExpr(body, argId,
										'Cannot pass captured "$argCap" to mutating parameter of "$resolved" inside a @:parallel closure');
							}
					}
				case KCall:
					var functionName = strings[body.exprArg0At(exprId)];
					var mask = mutatedParamMask(functionName, false);
					if (mask != 0) {
						var aStart = body.exprArg1At(exprId), aCount = body.exprAuxAt(exprId);
						for (index in 0...aCount)
							if (index < 30 && (mask & (1 << index)) != 0) {
								var argId:TypedExprId = body.poolAt(aStart + index);
								var argCap = capturedRootId(body, argId, indexParam);
								if (argCap != null && !threadSafeCaptures.exists(argCap))
									reportExpr(body, argId,
										'Cannot pass captured "$argCap" to mutating parameter of "$functionName" inside a @:parallel closure');
							}
					}
				default:
			}, false);
		});
	}

	function checkStaticGraph(fn:TypedFunction, entryName:String):Void {
		if (checkedStaticCallers.exists(fn.name))
			return;
		checkedStaticCallers.set(fn.name, true);
		var callees:Array<String> = [];
		TypedAstTools.withBody(fn, body -> {
			var strings = body.strings;
			body.walk(stmtId -> switch body.stmtKindAt(stmtId) {
				case SStaticFieldAssign:
					var key = strings[body.stmtArg0At(stmtId)] + "." + strings[body.stmtArg1At(stmtId)];
					if (!threadSafeStatics.exists(key))
						reportStmt(body, stmtId,
							'Cannot write unsynchronized static field "$key" from @:parallel closure ($entryName)');
				case SFieldAssign:
					var stat = mutableFinalStaticRootId(body, body.stmtArg0At(stmtId));
					if (stat != null) {
						var field = strings[body.stmtArg1At(stmtId)];
						reportStmt(body, stmtId,
							'Cannot mutate field "$field" of static final "$stat" from @:parallel closure ($entryName)');
					}
				case SMapAssign:
					var stat = mutableFinalStaticRootId(body, body.stmtArg0At(stmtId));
					if (stat != null)
						reportStmt(body, stmtId,
							'Cannot mutate static final map "$stat" from @:parallel closure ($entryName)');
				case SIndexAssign:
					var stat = mutableFinalStaticRootId(body, body.stmtArg0At(stmtId));
					if (stat != null)
						reportStmt(body, stmtId,
							'Cannot mutate static final array "$stat" from @:parallel closure ($entryName)');
				default:
			}, exprId -> switch body.exprKindAt(exprId) {
				case KPostfixStaticField:
					var key = strings[body.exprArg0At(exprId)] + "." + strings[body.exprArg1At(exprId)];
					if (!threadSafeStatics.exists(key))
						reportExpr(body, exprId,
							'Cannot mutate unsynchronized static field "$key" from @:parallel closure ($entryName)');
				case KStaticField:
					var key = strings[body.exprArg0At(exprId)] + "." + strings[body.exprArg1At(exprId)];
					if (mutableStatics.exists(key))
						reportExpr(body, exprId,
							'Cannot read mutable static var "$key" from @:parallel closure ($entryName)');
				case KPostfixField:
					var stat = mutableFinalStaticRootId(body, body.exprArg0At(exprId));
					if (stat != null) {
						var field = strings[body.exprArg1At(exprId)];
						reportExpr(body, exprId,
							'Cannot mutate field "$field" of static final "$stat" from @:parallel closure ($entryName)');
					}
				case KPostfixIndex:
					var stat = mutableFinalStaticRootId(body, body.exprArg0At(exprId));
					if (stat != null)
						reportExpr(body, exprId,
							'Cannot mutate static final array "$stat" from @:parallel closure ($entryName)');
				case KArrayPush | KArrayUnshift | KArrayPop | KArraySort:
					var stat = mutableFinalStaticRootId(body, body.exprArg0At(exprId));
					if (stat != null)
						reportExpr(body, exprId,
							'Cannot mutate static final array "$stat" from @:parallel closure ($entryName)');
				case KCollectionCall:
					var operation = strings[body.exprArg1At(exprId)];
					if (isMutatingCollectionOp(operation)) {
						var stat = mutableFinalStaticRootId(body, body.exprArg0At(exprId));
						if (stat != null)
							reportExpr(body, exprId,
								'Cannot call mutating "$operation" on static final "$stat" from @:parallel closure ($entryName)');
					}
				case KMethodCall:
					var objId:TypedExprId = body.exprArg0At(exprId);
					var resolved = resolveMethodCalleeId(body, objId, strings[body.exprArg1At(exprId)]);
					var stat = mutableFinalStaticRootId(body, objId);
					if (stat != null && isMutatingMethod(resolved))
						reportExpr(body, exprId,
							'Cannot call mutating "$resolved" on static final "$stat" from @:parallel closure ($entryName)');
					callees.push(resolved);
				case KCall | KLambda:
					callees.push(strings[body.exprArg0At(exprId)]);
				default:
			}, false);
		});
		for (callee in callees) {
			var target = functionsByName.get(callee);
			if (target != null && !checkedStaticCallers.exists(target.name))
				checkStaticGraph(target, entryName);
		}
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
		var owner = fn.owner,
			ownerSafe = owner != null && !threadSafeClasses.isEmpty()
				&& threadSafeClasses.exists(SymbolTable.known(owner));
		var mask = 0;
		TypedAstTools.withBody(fn, body -> {
			var strings = body.strings;
			inline function noteTargetId(exprId:TypedExprId):Void {
				var local = localRootId(body, exprId);
				if (local != null) {
					if (hasReceiver && !ownerSafe && local == TypedLocal.RECEIVER)
						mask |= 1;
					else {
						var bit = paramBits.get(local);
						if (bit != null)
							mask |= bit;
					}
				}
			}
			body.walk(stmtId -> switch body.stmtKindAt(stmtId) {
				case SFieldAssign | SMapAssign | SIndexAssign:
					noteTargetId(body.stmtArg0At(stmtId));
				case SForIn:
					var iterId:TypedExprId = body.stmtArg0At(stmtId);
					if (isMapType(body.types[body.exprTypeAt(iterId)]))
						noteTargetId(iterId);
				default:
			}, exprId -> switch body.exprKindAt(exprId) {
				case KPostfixField | KPostfixIndex | KArrayPush | KArrayUnshift | KArrayPop | KArraySort:
					noteTargetId(body.exprArg0At(exprId));
				case KCollectionCall:
					if (isMutatingCollectionOp(strings[body.exprArg1At(exprId)]))
						noteTargetId(body.exprArg0At(exprId));
				case KMethodCall:
					var objId:TypedExprId = body.exprArg0At(exprId);
					var resolved = resolveMethodCalleeId(body, objId, strings[body.exprArg1At(exprId)]);
					if (isMutatingMethod(resolved))
						noteTargetId(objId);
					var calleeMask = mutatedParamMask(resolved, true);
					if ((calleeMask & 1) != 0)
						noteTargetId(objId);
					var meta = body.exprAuxAt(exprId);
					if (calleeMask != 0 && meta >= 0) {
						var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
						for (index in 0...aCount)
							if (index < 29 && (calleeMask & (1 << (index + 1))) != 0)
								noteTargetId(body.poolAt(aStart + index));
					}
				case KCall:
					var calleeMask = mutatedParamMask(strings[body.exprArg0At(exprId)], false);
					if (calleeMask != 0) {
						var aStart = body.exprArg1At(exprId), aCount = body.exprAuxAt(exprId);
						for (index in 0...aCount)
							if (index < 30 && (calleeMask & (1 << index)) != 0)
								noteTargetId(body.poolAt(aStart + index));
					}
				default:
			}, false);
		});
		visitingParamMutations.remove(fnName);
		paramMutations.set(fnName, mask);
		return mask;
	}

	static function isMapType(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isMapType(inner);
			case TMap(_, _): true;
			case TInstance(NominalKind.Class, name, _):
				name.name == "haxe.ds.StringMap" || name.name == "haxe.ds.IntMap"
					|| name.name == StdlibNames.OBJECT_MAP || name.name == "haxe.ds.ObjectMap"
					|| name.name == "haxe.ds.EnumValueMap";
			default: false;
		};

	function isThreadSafeType(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isThreadSafeType(inner);
			case TInstance(NominalKind.Class, name, _): !threadSafeClasses.isEmpty()
				&& threadSafeClasses.exists(name.symbol);
			default: false;
		};

	static function resolveMethodCalleeId(body:TypedBody, receiverId:TypedExprId, functionName:String):String {
		if (functionName.indexOf(".") >= 0)
			return functionName;
		return switch body.types[body.exprTypeAt(unwrapId(body, receiverId))] {
			case TNullable(TInstance(NominalKind.Class, name, _)), TInstance(NominalKind.Class, name, _):
				name.name + "." + functionName;
			default: functionName;
		};
	}

	static function localRootId(body:TypedBody, exprId:TypedExprId):Null<TypedLocal> {
		var inner = unwrapId(body, exprId);
		return switch body.exprKindAt(inner) {
			case KLocal: body.locals[body.exprArg0At(inner)];
			case KField | KIndex: localRootId(body, body.exprArg0At(inner));
			default: null;
		};
	}

	static function isDirectIndexParamId(body:TypedBody, exprId:TypedExprId, param:Null<TypedLocal>):Bool {
		if (param == null)
			return false;
		var inner = unwrapId(body, exprId);
		return body.exprKindAt(inner) == KLocal && body.locals[body.exprArg0At(inner)] == param;
	}

	static function capturedRootId(body:TypedBody, exprId:TypedExprId, ?indexParam:Null<TypedLocal>):Null<String> {
		var inner = unwrapId(body, exprId);
		return switch body.exprKindAt(inner) {
			case KCaptured: body.strings[body.exprArg0At(inner)];
			case KField: capturedRootId(body, body.exprArg0At(inner), indexParam);
			case KIndex:
				isDirectIndexParamId(body, body.exprArg1At(inner), indexParam) ? null : capturedRootId(body,
					body.exprArg0At(inner), indexParam);
			default: null;
		};
	}

	function mutableFinalStaticRootId(body:TypedBody, exprId:TypedExprId):Null<String> {
		var inner = unwrapId(body, exprId);
		return switch body.exprKindAt(inner) {
			case KStaticField:
				var key = body.strings[body.exprArg0At(inner)] + "." + body.strings[body.exprArg1At(inner)];
				mutableFinalStatics.exists(key) ? key : null;
			case KField | KIndex: mutableFinalStaticRootId(body, body.exprArg0At(inner));
			default: null;
		};
	}

	static function unwrapId(body:TypedBody, exprId:TypedExprId):TypedExprId {
		var cur = exprId;
		while (true) {
			switch body.exprKindAt(cur) {
				case KCast | KAbiCast | KNullableWrap | KToDynamic:
					cur = body.exprArg0At(cur);
				default:
					return cur;
			}
		}
	}

	static function isMutatingCollectionOp(op:String):Bool
		return switch op {
			case "set", "push", "pop", "shift", "unshift", "remove", "clear", "resize", "truncate", "reserve",
				"reserveTable",
				"sort", "reverse", "splice", "insert", "blit", "fill", "add", "addChar", "addSub":
				true;
			default: false;
		};

	static function isMutatingMethod(qualifiedName:String):Bool {
		var dot = qualifiedName.lastIndexOf(".");
		var method = dot >= 0 ? qualifiedName.substr(dot + 1) : qualifiedName;
		return isMutatingCollectionOp(method);
	}

	function reportStmt(body:TypedBody, stmtId:TypedStmtId, message:String):Void
		report(message, body.decodeStmtSpan(stmtId));

	function reportExpr(body:TypedBody, exprId:TypedExprId, message:String):Void
		report(message, body.decodeExprSpan(exprId));

	function report(message:String, span:SourceSpan):Void
		diagnostics.push(new Diagnostic(DiagnosticCode.MUTABLE_CAPTURE, message, span));
}
