package compiler.ir.gen;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBlockId;
import compiler.ir.IrBuilder;
import compiler.ir.IrIteratorReplacement;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyCapture;
import compiler.types.TypedBody.TypedBodyCatch;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypedBody.TypedStmtId;

/** Control-flow lowering from `TypedBody`: cleanup/defer regions, try/catch, loops, comprehensions, ranges, and boolean branching. */
@:allow(compiler.ir.gen)
class IrBodyControlFlow {
	/** Protect the remaining statements from the registration point through block exit. */
	static function lowerCleanupBody(gen:IrGenerator, typedBody:TypedBody, stmtsStart:Int, stmtsCount:Int,
			span:SourceSpan, scopedDisposal:Bool, builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var previous = gen.scratch.loweringScopedDisposal;
		gen.scratch.loweringScopedDisposal = scopedDisposal;
		try {
			IrBodyLowering.lowerStmts(gen, typedBody, stmtsStart, stmtsCount, builder, localTypes, span.end);
		} catch (error:haxe.Exception) {
			gen.scratch.loweringScopedDisposal = previous;
			throw error;
		}
		gen.scratch.loweringScopedDisposal = previous;
	}

	/** Emit the applicable cleanups on a return or loop exit, closing only traps crossed by that exit. */
	static function emitExitCleanups(gen:IrGenerator, builder:IrBuilder, localTypes:IrLocalTypes, loopDepth:Int,
			destinationTrapDepth:Int):Void {
		var original = gen.scratch.cleanupRegions,
			depth = builder.trapDepth(),
			index = original.length;
		while (index > 0) {
			index--;
			var region = original[index];
			if (loopDepth > 0 && region.loopDepth < loopDepth)
				break;
			builder.closeTrapsBetween(depth, region.trapDepth - 1);
			depth = region.trapDepth - 1;
			gen.scratch.cleanupRegions = original.slice(0, index);
			lowerCleanupBody(gen, region.typedBody, region.stmtsStart, region.stmtsCount, region.span,
				region.scopedDisposal, builder, localTypes);
			if (builder.isTerminated())
				break;
		}
		gen.scratch.cleanupRegions = original;
		if (!builder.isTerminated())
			builder.closeTrapsBetween(depth, destinationTrapDepth);
	}

	static function lowerCleanupRegionInBody(gen:IrGenerator, body:TypedBody, deferStart:Int, deferCount:Int,
			remStart:Int, remCount:Int, span:SourceSpan, scopedDisposal:Bool, builder:IrBuilder,
			localTypes:IrLocalTypes, scopeEnd:Int):Void {
		var handler = builder.createBlock(), after = builder.createBlock();
		builder.enterTry(handler, after);
		gen.scratch.cleanupRegions.push({
			typedBody: body,
			stmtsStart: deferStart,
			stmtsCount: deferCount,
			span: span,
			trapDepth: builder.trapDepth(),
			loopDepth: gen.loopContexts.length,
			scopedDisposal: scopedDisposal
		});
		IrBodyLowering.lowerStmts(gen, body, remStart, remCount, builder, localTypes, scopeEnd);
		gen.scratch.cleanupRegions.pop();
		var continues = !builder.isTerminated();
		if (continues) {
			builder.leaveTry();
			lowerCleanupBody(gen, body, deferStart, deferCount, span, scopedDisposal, builder, localTypes);
			continues = !builder.isTerminated();
			if (continues)
				builder.jump(after);
		} else
			builder.discardTry();

		builder.select(handler);
		var primary = new TypedLocal('$' + 'cleanup-exception:${handler.id}');
		localTypes.set(primary, Dyn);
		builder.store(primary, builder.caught());
		var suppressed = builder.createBlock(), rethrow = builder.createBlock();
		builder.enterTry(suppressed, rethrow, true);
		lowerCleanupBody(gen, body, deferStart, deferCount, span, scopedDisposal, builder, localTypes);
		if (builder.isTerminated())
			builder.discardTry();
		else {
			builder.leaveTry();
			builder.jump(rethrow);
		}
		builder.select(suppressed);
		builder.caught();
		builder.jump(rethrow);
		builder.select(rethrow);
		builder.rethrow(builder.load(primary, Dyn));
		builder.select(after);
		if (!continues)
			builder.markUnreachable();
	}

	/**
	 * Whether a `break` of the loop whose body is the given statements can run: one of its own, as a statement or an
	 * expression, also inside an expression's statements (as in a switch expression's case), not one of a nested loop's body.
	 */
	static function canBreakCurrentLoop(body:TypedBody, start:Int, count:Int):Bool {
		var found = false;
		var visitStmts:(Int, Int) -> Void = (_, _) -> {};
		function visitExpr(eid:TypedExprId):Void {
			if (found)
				return;
			switch body.exprKindAt(eid) {
				case KBreakExpression: found = true;
				default: body.forEachExprChild(eid, visitExpr, visitStmts);
			}
		}
		visitStmts = (sStart:Int, sCount:Int) -> {
			for (i in 0...sCount) {
				if (found)
					return;
				var sid:TypedStmtId = body.poolAt(sStart + i);
				switch body.stmtKindAt(sid) {
					case SBreak: found = true;
					// A nested loop's body breaks that loop; only its condition or iterable runs in this one.
					case SWhile | SDoWhile | SForIn: visitExpr(body.stmtArg0At(sid));
					default: body.forEachStmtChild(sid, visitExpr, visitStmts);
				}
			}
		};
		visitStmts(start, count);
		return found;
	}

	static function containsLoopJumpInBody(body:TypedBody, id:TypedExprId):Bool {
		var found = false;
		var visitStmts:(Int, Int) -> Void = (_, _) -> {};
		function visitExpr(eid:TypedExprId):Void {
			if (found)
				return;
			switch body.exprKindAt(eid) {
				case KBreakExpression | KContinueExpression: found = true;
				default: body.forEachExprChild(eid, visitExpr, visitStmts);
			}
		}
		visitStmts = (sStart:Int, sCount:Int) -> {
			for (i in 0...sCount) {
				if (found)
					return;
				var sid:TypedStmtId = body.poolAt(sStart + i);
				switch body.stmtKindAt(sid) {
					case SBreak | SContinue: found = true;
					default: body.forEachStmtChild(sid, visitExpr, visitStmts);
				}
			}
		};
		visitExpr(id);
		return found;
	}

	static function isActiveCatchLocal(gen:IrGenerator, body:TypedBody, id:TypedExprId):Bool {
		var active = gen.scratch.catchLocals;
		for (i in 0...active.length)
			if (isCatchLocalRefInBody(body, id, active[i]))
				return true;
		return false;
	}

	static function isLocalReassignedInBody(body:TypedBody, start:Int, count:Int, target:TypedLocal):Bool {
		var mutated = false;
		var checkStmts:(Int, Int) -> Void = (_, _) -> {};
		function checkExpr(eid:TypedExprId):Void {
			if (mutated)
				return;
			switch body.exprKindAt(eid) {
				case KPostfixLocal if (body.locals[body.exprArg0At(eid)] == target):
					mutated = true;
					return;
				case KLambda:
					var meta = body.exprAuxAt(eid);
					var coldData = body.cold;
					var capTable = coldData == null ? null : coldData.captures;
					if (meta >= 0 && capTable != null) {
						var capStart = body.poolAt(meta), capCount = body.poolAt(meta + 1);
						for (ci in 0...capCount) {
							var cap = capTable[capStart + ci];
							if (cap.sourceKind == TypedBodyCapture.SRC_CELL_LOCAL
								&& body.locals[cap.sourceArg0] == target) {
								mutated = true;
								return;
							}
						}
					}
				default:
			}
			body.forEachExprChild(eid, checkExpr, checkStmts);
		}
		checkStmts = (sStart:Int, sCount:Int) -> {
			for (i in 0...sCount) {
				if (mutated)
					return;
				var sid:TypedStmtId = body.poolAt(sStart + i);
				switch body.stmtKindAt(sid) {
					case SAssign | SIncrement if (body.locals[body.stmtArg0At(sid)] == target):
						mutated = true;
						return;
					default:
				}
				body.forEachStmtChild(sid, checkExpr, checkStmts);
			}
		};
		checkStmts(start, count);
		return mutated;
	}

	static function isCatchLocalRefInBody(body:TypedBody, id:TypedExprId, target:TypedLocal):Bool {
		return switch body.exprKindAt(id) {
			case KLocal: body.locals[body.exprArg0At(id)] == target;
			case KToDynamic | KCast | KAbiCast: isCatchLocalRefInBody(body, body.exprArg0At(id), target);
			default: false;
		};
	}

	/**
	 * Whether catch `c` is the only one of its try and ends rethrowing its binding unchanged, so the thrown value is rethrown as
	 * it is. Only a catch that binds the thrown value itself (`TypeRelations.catchesEveryValue`) does: a catch of Exception binds
	 * the exception that wraps a thrown non-exception, and `throw e` throws that wrapper, as in Haxe.
	 */
	static function isRethrowOnlyCatchInBody(body:TypedBody, c:TypedBodyCatch):Bool {
		if (!TypeRelations.catchesEveryValue(body.types[c.type]) || c.stmtsCount == 0)
			return false;
		var target = body.locals[c.local];
		var lastId:TypedStmtId = body.poolAt(c.stmtsStart + c.stmtsCount - 1);
		if (body.stmtKindAt(lastId) != SThrow || !isCatchLocalRefInBody(body, body.stmtArg0At(lastId), target))
			return false;
		if (c.stmtsCount == 1)
			return true;
		var used = false;
		var checkStmts:(Int, Int) -> Void = (_, _) -> {};
		function checkExpr(eid:TypedExprId):Void {
			if (used)
				return;
			switch body.exprKindAt(eid) {
				case KLocal | KPostfixLocal if (body.locals[body.exprArg0At(eid)] == target):
					used = true;
					return;
				case KLambda:
					var meta = body.exprAuxAt(eid);
					var coldData = body.cold;
					var capTable = coldData == null ? null : coldData.captures;
					if (meta >= 0 && capTable != null) {
						var capStart = body.poolAt(meta), capCount = body.poolAt(meta + 1);
						for (ci in 0...capCount) {
							var cap = capTable[capStart + ci];
							if ((cap.sourceKind == TypedBodyCapture.SRC_LOCAL
								|| cap.sourceKind == TypedBodyCapture.SRC_CELL_LOCAL)
								&& body.locals[cap.sourceArg0] == target) {
								used = true;
								return;
							}
						}
					}
				default:
			}
			body.forEachExprChild(eid, checkExpr, checkStmts);
		}
		checkStmts = (sStart:Int, sCount:Int) -> {
			for (i in 0...sCount) {
				if (used)
					return;
				var sid:TypedStmtId = body.poolAt(sStart + i);
				switch body.stmtKindAt(sid) {
					case SAssign | SIncrement if (body.locals[body.stmtArg0At(sid)] == target):
						used = true;
						return;
					default:
				}
				body.forEachStmtChild(sid, checkExpr, checkStmts);
			}
		};
		checkStmts(c.stmtsStart, c.stmtsCount - 1);
		return !used;
	}

	static function lowerTry(gen:IrGenerator, body:TypedBody, stmtId:TypedStmtId, spanEnd:Int,
			builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var tryStart = body.stmtArg0At(stmtId), tryCount = body.stmtArg1At(stmtId);
		var meta = body.stmtArg2At(stmtId);
		var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
		var cold = body.cold;
		var catchTable = cold == null ? null : cold.catches;
		var catchBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.enterTry(catchBlock, afterBlock);
		IrBodyLowering.lowerStmts(gen, body, tryStart, tryCount, builder, localTypes,
			IrBodyLowering.stmtsScopeEnd(body, tryStart, tryCount, spanEnd));
		var tryActive = !builder.isTerminated();
		if (!tryActive)
			builder.discardTry();
		else {
			builder.leaveTry();
			builder.jump(afterBlock);
		}
		builder.select(catchBlock);
		var exception = builder.caught(),
			exceptionLocal = new TypedLocal('$' + 'exception:${catchBlock}'),
			catchActive = false,
			catchesEveryValue = false;
		var exceptionType:IrType = Dyn;
		localTypes.set(exceptionLocal, exceptionType);
		builder.store(exceptionLocal, exception);
		if (cCount == 1 && catchTable != null && isRethrowOnlyCatchInBody(body, catchTable[cStart])) {
			var c = catchTable[cStart];
			if (c.stmtsCount > 1)
				IrBodyLowering.lowerStmts(gen, body, c.stmtsStart, c.stmtsCount - 1, builder, localTypes, c.spanEnd);
			if (!builder.isTerminated())
				builder.rethrow(builder.load(exceptionLocal, Dyn));
			builder.select(afterBlock);
			if (!tryActive)
				builder.markUnreachable();
			return;
		}
		var caughtLocal = new TypedLocal('$' + 'exception-caught:${catchBlock}'),
			unwrappedLocal = new TypedLocal('$' + 'exception-unwrapped:${catchBlock}'),
			madeCaught = false,
			madeUnwrapped = false;
		if (catchTable != null) {
			for (i in 0...cCount)
				switch catchTable[cStart + i].subject {
					case Caught if (!madeCaught):
						madeCaught = true;
						localTypes.set(caughtLocal, Dyn);
						builder.store(caughtLocal,
							builder.toDyn(builder.call(StdlibNames.EXCEPTION_CAUGHT,
							[builder.load(exceptionLocal, Dyn)],
							gen.lowerType(TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.EXCEPTION), [])))));
					case Unwrapped if (!madeUnwrapped):
						madeUnwrapped = true;
						localTypes.set(unwrappedLocal, Dyn);
						builder.store(unwrappedLocal,
							builder.call(StdlibNames.EXCEPTION_CAUGHT_VALUE, [builder.load(exceptionLocal, Dyn)], Dyn));
					default:
				}
			for (i in 0...cCount) {
				var c = catchTable[cStart + i],
					cType = body.types[c.type],
					cLocal = body.locals[c.local],
					catchIrType = gen.lowerType(cType),
					subjectLocal = switch c.subject {
						case Thrown: exceptionLocal;
						case Caught: caughtLocal;
						case Unwrapped: unwrappedLocal;
					},
						nextDispatch:Null<IrBlockId> = null;
				var catchesAll = TypeRelations.catchesEveryValue(cType) || switch cType {
					case TInstance(_, name, _): name.name == StdlibNames.EXCEPTION;
					default: false;
				};
				if (!catchesAll) {
					var handlerBlock = builder.createBlock(),
						mismatchBlock = builder.createBlock();
					nextDispatch = mismatchBlock;
					builder.branch(builder.call("__exception_matches", [
						builder.load(subjectLocal, Dyn),
						builder.typeValue(catchIrType)
					], Bool),
						handlerBlock, mismatchBlock);
					builder.select(handlerBlock);
				} else
					catchesEveryValue = true;
				localTypes.set(cLocal, catchIrType);
				builder.debugLocalCoords(cLocal, body.files[c.spanFile], c.spanStart, c.spanEnd, c.spanEnd);
				var caught = builder.load(subjectLocal, Dyn);
				gen.initializeLocal(cLocal, TypeRelations.catchesEveryValue(cType) ? caught : builder.safeCast(caught,
					catchIrType), builder, localTypes);
				var canRethrow = !gen.scratch.cells.exists(cLocal)
					&& !isLocalReassignedInBody(body, c.stmtsStart, c.stmtsCount, cLocal);
				if (canRethrow)
					gen.scratch.catchLocals.push(cLocal);
				IrBodyLowering.lowerStmts(gen, body, c.stmtsStart, c.stmtsCount, builder, localTypes, c.spanEnd);
				if (canRethrow)
					gen.scratch.catchLocals.pop();
				if (!builder.isTerminated()) {
					catchActive = true;
					builder.jump(afterBlock);
				}
				if (nextDispatch == null)
					break;
				builder.select(nextDispatch);
			}
		}
		if (!catchesEveryValue && !builder.isTerminated())
			builder.rethrow(builder.load(exceptionLocal, Dyn));
		builder.select(afterBlock);
		if (!tryActive && !catchActive)
			builder.markUnreachable();
	}

	static function arrayIteratorSourceInBody(body:TypedBody, id:TypedExprId):TypedExprId {
		if (body.exprKindAt(id) == KCall && body.strings[body.exprArg0At(id)] == "__iterator_new"
			&& body.exprAuxAt(id) == 1) {
			var source:TypedExprId = body.poolAt(body.exprArg1At(id));
			var arrayId:TypedExprId = body.exprKindAt(source) == KToDynamic ? body.exprArg0At(source) : source;
			switch body.types[body.exprTypeAt(arrayId)] {
				case TArray(_): return arrayId;
				default:
			}
		}
		return id;
	}

	/** A fresh array consumed through a fresh iterator. Keep next() on the runtime path if it could be exhausted. */
	static function immediateIteratorArray(gen:IrGenerator, body:TypedBody, iterator:TypedExprId,
			nextType:Null<IrType>):TypedExprId {
		var source = arrayIteratorSourceInBody(body, iterator);
		if (source == iterator)
			return iterator;
		var nonempty = switch body.exprKindAt(source) {
			case KArrayLiteral: body.exprArg1At(source) > 0;
			case KNewArray:
				var length:TypedExprId = body.exprArg1At(source);
				body.exprKindAt(length) == KIntLiteral && body.exprArg0At(length) > 0;
			case KArrayComprehension: false;
			default: return iterator;
		};
		if (nextType == null)
			return source;
		if (!nonempty || !IrIteratorReplacement.replaceable(nextType))
			return iterator;
		return switch body.types[body.exprTypeAt(source)] {
			case TArray(element) if (compiler.ir.IrTypeIdentity.same(gen.lowerArrayElement(element), nextType))
				: source;
			default: iterator;
		};
	}

	static function lowerWhile(gen:IrGenerator, body:TypedBody, stmtId:TypedStmtId, condId:TypedExprId,
			bodyStart:Int, bodyCount:Int, spanEnd:Int, builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var loops = gen.loopContexts;
		var infinite = body.exprKindAt(condId) == KBoolLiteral && body.exprArg0At(condId) != 0
			&& !canBreakCurrentLoop(body, bodyStart, bodyCount);
		var breakFlag = builder.internalLocal('while-break');
		localTypes.set(breakFlag, Bool);
		builder.store(breakFlag, builder.constBool(false));
		var conditionBlock = builder.createBlock(),
			checkBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(checkBlock);
		lowerBranch(gen, body, condId, bodyBlock, afterBlock, builder, localTypes);
		builder.select(bodyBlock);
		var loop:IrLoopContext = {
			breakBlock: afterBlock,
			continueBlock: conditionBlock,
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
		loops.push(loop);
		IrBodyLowering.lowerStmts(gen, body, bodyStart, bodyCount, builder, localTypes,
			IrBodyLowering.stmtsScopeEnd(body, bodyStart, bodyCount, spanEnd));
		loops.pop();
		if (!builder.isTerminated())
			builder.jump(conditionBlock);
		lowerLoopHeader(builder, body.decodeStmtSpan(stmtId), conditionBlock, checkBlock, afterBlock, loop);
		builder.select(afterBlock);
		if (infinite)
			builder.markUnreachable();
	}

	static function lowerDoWhile(gen:IrGenerator, body:TypedBody, stmtId:TypedStmtId, condId:TypedExprId,
			bodyStart:Int, bodyCount:Int, spanEnd:Int, builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var loops = gen.loopContexts;
		var breakFlag = builder.internalLocal('do-while-break');
		localTypes.set(breakFlag, Bool);
		builder.store(breakFlag, builder.constBool(false));
		var bodyBlock = builder.createOpenBlock(),
			conditionBlock = builder.createBlock(),
			conditionCheck = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(bodyBlock);
		builder.select(bodyBlock);
		var loop:IrLoopContext = {
			breakBlock: afterBlock,
			continueBlock: conditionBlock,
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
		loops.push(loop);
		IrBodyLowering.lowerStmts(gen, body, bodyStart, bodyCount, builder, localTypes,
			IrBodyLowering.stmtsScopeEnd(body, bodyStart, bodyCount, spanEnd));
		loops.pop();
		if (!builder.isTerminated())
			builder.jump(conditionBlock);
		lowerLoopHeader(builder, body.decodeStmtSpan(stmtId), conditionBlock, conditionCheck, afterBlock, loop);
		builder.select(conditionCheck);
		lowerBranch(gen, body, condId, bodyBlock, afterBlock, builder, localTypes);
		builder.select(afterBlock);
	}

	static function lowerMapWalkLoopInBody(gen:IrGenerator, body:TypedBody, keyLocal:Null<TypedLocal>,
			valueLocal:Null<TypedLocal>, mapExprId:TypedExprId, keyType:CompilerType, valueType:CompilerType,
			bodyStart:Int, bodyCount:Int, span:SourceSpan, builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var names = IrMapLowering.mapWalkNames(gen, builder),
			breakFlag = builder.internalLocal('for-break'),
			scopeEnd = IrBodyLowering.stmtsScopeEnd(body, bodyStart, bodyCount, span.end),
			mapIrType = gen.lowerType(body.types[body.exprTypeAt(mapExprId)]);
		localTypes.set(breakFlag, Bool);
		if (keyLocal != null) {
			localTypes.set(keyLocal, gen.lowerType(keyType));
			builder.debugLocal(keyLocal, span, scopeEnd);
		}
		if (valueLocal != null) {
			localTypes.set(valueLocal, gen.lowerType(valueType));
			builder.debugLocal(valueLocal, span, scopeEnd);
		}
		IrMapLowering.startMapWalkValue(gen, keyType, valueType, mapIrType,
			IrBodyLowering.lowerExpr(gen, body, mapExprId, builder, localTypes),
			names, builder, localTypes);
		builder.store(breakFlag, builder.constBool(false));
		var conditionBlock = builder.createBlock(),
			checkBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(checkBlock);
		IrMapLowering.stepMapWalkByTypes(gen, keyType, valueType, mapIrType, names, bodyBlock, afterBlock, builder);
		builder.select(bodyBlock);
		IrMapLowering.bindMapWalkEntryByTypes(gen, keyType, valueType, mapIrType, names, keyLocal, valueLocal, builder,
			localTypes);
		var loop:IrLoopContext = {
			breakBlock: afterBlock,
			continueBlock: conditionBlock,
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
		gen.loopContexts.push(loop);
		IrBodyLowering.lowerStmts(gen, body, bodyStart, bodyCount, builder, localTypes, scopeEnd);
		gen.loopContexts.pop();
		if (!builder.isTerminated())
			builder.jump(conditionBlock);
		lowerLoopHeader(builder, span, conditionBlock, checkBlock, afterBlock, loop);
		builder.select(afterBlock);
	}

	static function lowerForIn(gen:IrGenerator, body:TypedBody, stmtId:TypedStmtId, spanEnd:Int,
			builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var sourceIterId:TypedExprId = body.stmtArg0At(stmtId);
		var meta = body.stmtArg1At(stmtId);
		var kId = body.poolAt(meta), vId = body.poolAt(meta + 1);
		var bodyStart = body.poolAt(meta + 2), bodyCount = body.poolAt(meta + 3);
		// Map walks (direct map iteration) lower via IrGenerator's shared map-walk helpers.
		var sourceType = body.types[body.exprTypeAt(sourceIterId)];
		switch sourceType {
			case TMap(keyType, valueType):
				lowerMapWalkLoopInBody(gen, body, kId < 0 ? null : body.locals[kId],
					vId < 0 ? null : body.locals[vId], sourceIterId, keyType, valueType, bodyStart, bodyCount,
					body.decodeStmtSpan(stmtId), builder, localTypes);
				return;
			default:
		}
		var item = kId < 0 ? throw new InternalError("A loop over items binds each item") : body.locals[kId];
		var iterableId = arrayIteratorSourceInBody(body, sourceIterId);
		var iterType = body.types[body.exprTypeAt(iterableId)];
		var arrayLocal = builder.internalLocal('for-array'),
			indexLocal = builder.internalLocal('for-index'),
			breakFlag = builder.internalLocal('for-break'),
			iterator = switch iterType {
				case TIterator(_): true;
				default: false;
			};
		var arrayType:IrType = gen.lowerType(iterType);
		var elementCompilerType:Null<CompilerType> = switch iterType {
			case TArray(element): element;
			case TIterator(element): element;
			default: null;
		};
		var elementType = switch iterType {
			case TArray(element): gen.lowerType(element);
			case TIterator(element): gen.lowerType(element);
			case TRange: I32;
			default: throw new InternalError('For-in iterable is not an array');
		};
		var counted = body.exprKindAt(iterableId) == KRange;
		var rangeStart:TypedExprId = counted ? body.exprArg0At(iterableId) : TypedExprId.NONE;
		var rangeEnd:TypedExprId = counted ? body.exprArg1At(iterableId) : TypedExprId.NONE;
		var rangeEndLocal = builder.internalLocal('for-end');
		if (!counted)
			localTypes.set(arrayLocal, arrayType);
		localTypes.set(indexLocal, I32);
		localTypes.set(breakFlag, Bool);
		localTypes.set(item, elementType);
		var loopSpan = body.decodeStmtSpan(stmtId);
		builder.debugLocal(item, loopSpan, IrBodyLowering.stmtsScopeEnd(body, bodyStart, bodyCount, spanEnd));
		if (counted) {
			localTypes.set(rangeEndLocal, I32);
			builder.store(indexLocal,
				builder.sub(IrBodyLowering.lowerExpr(gen, body, rangeStart, builder, localTypes), builder.constInt(1)));
			builder.store(rangeEndLocal, IrBodyLowering.lowerExpr(gen, body, rangeEnd, builder, localTypes));
		} else
			builder.store(arrayLocal, IrBodyLowering.lowerExpr(gen, body, iterableId, builder, localTypes));
		if (!iterator && !counted)
			builder.store(indexLocal, builder.constInt(-1));
		builder.store(breakFlag, builder.constBool(false));
		var conditionBlock = builder.createBlock(),
			checkBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(checkBlock);
		if (counted) {
			var indexValue = builder.add(builder.load(indexLocal, I32), builder.constInt(1));
			builder.store(indexLocal, indexValue);
			builder.branch(builder.less(indexValue, builder.load(rangeEndLocal, I32)), bodyBlock, afterBlock);
		} else if (iterator)
			builder.branch(builder.iteratorHasNext(builder.load(arrayLocal, arrayType)), bodyBlock, afterBlock);
		else {
			var indexValue = builder.add(builder.load(indexLocal, I32), builder.constInt(1));
			builder.store(indexLocal, indexValue);
			var arrayValue = builder.load(arrayLocal, arrayType);
			builder.branch(builder.less(indexValue, builder.arraySize(arrayValue)), bodyBlock, afterBlock);
		}
		builder.select(bodyBlock);
		if (counted)
			gen.initializeLocal(item, builder.load(indexLocal, I32), builder, localTypes);
		else if (iterator) {
			var next = builder.iteratorNext(builder.load(arrayLocal, arrayType), elementType);
			gen.initializeLocal(item, next, builder, localTypes);
		} else {
			var bodyArray = builder.load(arrayLocal, arrayType),
				bodyIndex = builder.load(indexLocal, I32);
			gen.initializeLocal(item,
				IrValueAndArrayLowering.elementGet(gen, builder, bodyArray, bodyIndex, elementType,
				elementCompilerType), builder, localTypes);
		}
		var loops = gen.loopContexts;
		var loop:IrLoopContext = {
			breakBlock: afterBlock,
			continueBlock: conditionBlock,
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
		loops.push(loop);
		IrBodyLowering.lowerStmts(gen, body, bodyStart, bodyCount, builder, localTypes,
			IrBodyLowering.stmtsScopeEnd(body, bodyStart, bodyCount, spanEnd));
		loops.pop();
		if (!builder.isTerminated())
			builder.jump(conditionBlock);
		lowerLoopHeader(builder, loopSpan, conditionBlock, checkBlock, afterBlock, loop);
		builder.select(afterBlock);
	}

	static function lowerRange(gen:IrGenerator, body:TypedBody, startId:TypedExprId, endId:TypedExprId,
			exprType:CompilerType, builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var startLocal = builder.internalLocal('range-start'),
			endLocal = builder.internalLocal('range-end'),
			differenceLocal = builder.internalLocal('range-difference'),
			lengthLocal = builder.internalLocal('range-length'),
			resultLocal = builder.internalLocal('range-result'),
			indexLocal = builder.internalLocal('range-index'),
			resultType:IrType = Array(I32);
		for (name in [startLocal, endLocal, differenceLocal, lengthLocal, indexLocal])
			localTypes.set(name, I32);
		localTypes.set(resultLocal, resultType);
		builder.store(startLocal, IrBodyLowering.lowerExpr(gen, body, startId, builder, localTypes));
		builder.store(endLocal, IrBodyLowering.lowerExpr(gen, body, endId, builder, localTypes));
		builder.store(differenceLocal,
			builder.sub(builder.load(endLocal, I32), builder.load(startLocal, I32)));
		var positiveLength = builder.createBlock(),
			emptyLength = builder.createBlock(),
			allocateBlock = builder.createBlock();
		builder.branch(builder.less(builder.load(differenceLocal, I32), builder.constInt(0)), emptyLength,
			positiveLength);
		builder.select(emptyLength);
		builder.store(lengthLocal, builder.constInt(0));
		builder.jump(allocateBlock);
		builder.select(positiveLength);
		builder.store(lengthLocal, builder.load(differenceLocal, I32));
		builder.jump(allocateBlock);
		builder.select(allocateBlock);
		builder.store(resultLocal,
			IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, TInt, builder.load(lengthLocal, I32)));
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		builder.branch(builder.less(builder.load(indexLocal, I32), builder.load(lengthLocal, I32)), bodyBlock,
			afterBlock);
		builder.select(bodyBlock);
		builder.arraySet(builder.load(resultLocal, resultType), builder.load(indexLocal, I32),
			builder.add(builder.load(startLocal, I32), builder.load(indexLocal, I32)));
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
		// A range the typer gives as an Iterator<Int> (a value, not a loop's head) iterates the array it fills.
		var range = builder.load(resultLocal, resultType);
		return exprType.match(TIterator(_)) ? builder.iteratorNew(range) : range;
	}

	static function lowerBranch(gen:IrGenerator, body:TypedBody, condId:TypedExprId, whenTrue:IrBlockId,
			whenFalse:IrBlockId, builder:IrBuilder, localTypes:IrLocalTypes):Bool {
		switch body.exprKindAt(condId) {
			case KNot:
				return lowerBranch(gen, body, body.exprArg0At(condId), whenFalse, whenTrue, builder, localTypes);
			case KAnd:
				var middle = builder.createBlock();
				if (!lowerBranch(gen, body, body.exprArg0At(condId), middle, whenFalse, builder, localTypes))
					return false;
				builder.select(middle);
				return lowerBranch(gen, body, body.exprArg1At(condId), whenTrue, whenFalse, builder, localTypes);
			case KOr:
				var middle = builder.createBlock();
				if (!lowerBranch(gen, body, body.exprArg0At(condId), whenTrue, middle, builder, localTypes))
					return false;
				builder.select(middle);
				return lowerBranch(gen, body, body.exprArg1At(condId), whenTrue, whenFalse, builder, localTypes);
			default:
				var value = IrBodyLowering.lowerExpr(gen, body, condId, builder, localTypes);
				if (builder.isTerminated())
					return false;
				builder.branch(value, whenTrue, whenFalse);
				return true;
		}
	}

	static function lowerLogical(gen:IrGenerator, body:TypedBody, leftId:TypedExprId, rightId:TypedExprId, and:Bool,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var resultLocal = builder.internalLocal('logical');
		localTypes.set(resultLocal, Bool);
		var sameKind:TypedExprKind = and ? KAnd : KOr;
		var shortBlock = builder.createBlock(),
			joinBlock = builder.createBlock(),
			valueActive = true,
			valueExit:IrBlockId = builder.currentBlock();
		if (body.exprKindAt(leftId) != sameKind && body.exprKindAt(rightId) != sameKind) {
			var leftVal = IrBodyLowering.lowerExpr(gen, body, leftId, builder, localTypes);
			valueActive = !builder.isTerminated();
			valueExit = builder.currentBlock();
			if (valueActive) {
				var nextBlock = builder.createBlock();
				if (and)
					builder.branch(leftVal, nextBlock, shortBlock);
				else
					builder.branch(leftVal, shortBlock, nextBlock);
				builder.select(nextBlock);
				var rightVal = IrBodyLowering.lowerExpr(gen, body, rightId, builder, localTypes);
				valueActive = !builder.isTerminated();
				valueExit = builder.currentBlock();
				if (valueActive)
					builder.store(resultLocal, rightVal);
			}
		} else {
			var operands:Array<TypedExprId> = [],
				pending:Array<TypedExprId> = [rightId, leftId];
			while (pending.length > 0) {
				var current:TypedExprId = cast pending.pop();
				if (body.exprKindAt(current) == sameKind) {
					pending.push(body.exprArg1At(current));
					pending.push(body.exprArg0At(current));
				} else
					operands.push(current);
			}
			for (index in 0...operands.length) {
				var value = IrBodyLowering.lowerExpr(gen, body, operands[index], builder, localTypes);
				valueActive = !builder.isTerminated();
				valueExit = builder.currentBlock();
				if (!valueActive)
					break;
				if (index == operands.length - 1)
					builder.store(resultLocal, value);
				else {
					var nextBlock = builder.createBlock();
					if (and)
						builder.branch(value, nextBlock, shortBlock);
					else
						builder.branch(value, shortBlock, nextBlock);
					builder.select(nextBlock);
				}
			}
		}
		if (valueActive)
			builder.jumpFrom(valueExit, joinBlock);
		builder.select(shortBlock);
		builder.store(resultLocal, builder.constBool(and ? false : true));
		var shortActive = !builder.isTerminated(),
			shortExit = builder.currentBlock();
		if (shortActive)
			builder.jumpFrom(shortExit, joinBlock);
		builder.select(joinBlock);
		return builder.load(resultLocal, Bool);
	}

	static function appendFlattenedComprehensionInBody(gen:IrGenerator, body:TypedBody, valId:TypedExprId,
			resultLocal:TypedLocal, resultType:IrType, resultElement:CompilerType, builder:IrBuilder,
			localTypes:IrLocalTypes):Void {
		if (body.exprKindAt(valId) == KArrayComprehension) {
			var innerElement = switch body.types[body.exprTypeAt(valId)] {
				case TArray(element): element;
				default: null;
			};
			if (innerElement != null
				&& gen.sameIrType(gen.lowerType(innerElement), gen.lowerType(resultElement))
				&& gen.sameIrType(gen.lowerArrayElement(innerElement), gen.lowerArrayElement(resultElement))) {
				lowerArrayComprehensionIntoInBody(gen, body, valId, resultLocal, resultType, resultElement, builder,
					localTypes);
				return;
			}
		}
		var sourceType = gen.lowerType(body.types[body.exprTypeAt(valId)]),
			sourceLocal = builder.internalLocal('flattened-comprehension'),
			indexLocal = new TypedLocal(sourceLocal.text + ":index");
		localTypes.set(sourceLocal, sourceType);
		localTypes.set(indexLocal, I32);
		builder.store(sourceLocal, IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes));
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		builder.branch(builder.less(builder.load(indexLocal, I32),
			builder.arraySize(builder.load(sourceLocal, sourceType))), bodyBlock, afterBlock);
		builder.select(bodyBlock);
		var element = IrValueAndArrayLowering.elementGet(gen, builder, builder.load(sourceLocal, sourceType),
			builder.load(indexLocal, I32),
			gen.lowerType(resultElement), resultElement);
		IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, resultElement, "push", [
			builder.load(resultLocal, resultType),
			element
		], I32);
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
	}

	/**
	 * Whether the value `valId` of the comprehension `id` is a nested `for`, whose elements go into the result one by one. One over
	 * a span, an index and element, or an iterator is a block around its loop (`ExpressionTyper.typeArrayComprehensionId`), and
	 * it alone has the comprehension's own type: any other value has the type of one element.
	 */
	static function flattenedComprehensionInBody(body:TypedBody, id:TypedExprId, valId:TypedExprId):Bool
		return switch body.exprKindAt(valId) {
			case KArrayComprehension: body.poolAt(body.exprAuxAt(valId) + 3) != 0;
			case KBlockExpression: TypeRelations.equals(body.types[body.exprTypeAt(valId)],
				body.types[body.exprTypeAt(id)]);
			default: false;
		};

	static function lowerArrayComprehensionInBody(gen:IrGenerator, body:TypedBody, id:TypedExprId,
			exprType:CompilerType, builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var resultElement = switch exprType {
			case TArray(element): element;
			default: throw new InternalError("Array comprehension requires an array result");
		},
			resultType:IrType = Array(gen.lowerArrayElement(resultElement));
		var resultLocal = lowerArrayComprehensionIntoInBody(gen, body, id, null, resultType, resultElement, builder,
			localTypes);
		return builder.load(resultLocal, resultType);
	}

	static function lowerArrayComprehensionIntoInBody(gen:IrGenerator, body:TypedBody, id:TypedExprId,
			targetResultLocal:Null<TypedLocal>, resultType:IrType, resultElement:CompilerType, builder:IrBuilder,
			localTypes:IrLocalTypes):TypedLocal {
		var meta = body.exprAuxAt(id);
		var kId = body.poolAt(meta), vId = body.poolAt(meta + 1), condId:TypedExprId = body.poolAt(meta + 2);
		var keyLocal:Null<TypedLocal> = kId < 0 ? null : body.locals[kId];
		var valueLocal:Null<TypedLocal> = vId < 0 ? null : body.locals[vId];
		var valId:TypedExprId = body.exprArg1At(id);
		var iterableId = arrayIteratorSourceInBody(body, body.exprArg0At(id));
		var iterType = body.types[body.exprTypeAt(iterableId)];
		var walkKey:Null<CompilerType> = null, walkVal:Null<CompilerType> = null;
		switch iterType {
			case TMap(k, v):
				walkKey = k;
				walkVal = v;
			default:
		}
		var isWalk = walkKey != null;
		var walkNames = IrMapLowering.mapWalkNames(gen, builder),
			itemLocal = keyLocal ?? builder.internalLocal('comprehension-item');
		var inputLocal = builder.internalLocal('comprehension-input'),
			resultLocal = targetResultLocal ?? builder.internalLocal('comprehension-result'),
			indexLocal = builder.internalLocal('comprehension-index'),
			iterator = switch iterType {
				case TIterator(_): true;
				default: false;
			},
				keyType = walkKey != null ? walkKey : switch iterType {
			case TArray(element): element;
			case TIterator(element): element;
			case TRange: TInt;
			default: throw new InternalError("Array comprehension requires an array or iterator iterable");
		},
			inputType:IrType = iterator ? gen.lowerType(iterType) : Array(gen.lowerArrayElement(keyType));
		localTypes.set(inputLocal, inputType);
		if (targetResultLocal == null)
			localTypes.set(resultLocal, resultType);
		localTypes.set(indexLocal, I32);
		if (!isWalk)
			localTypes.set(itemLocal, gen.lowerType(keyType));
		var isRange = !isWalk && body.exprKindAt(iterableId) == KRange;
		var rangeStartLocal = builder.internalLocal('comprehension-range-start'),
			rangeLengthLocal = builder.internalLocal('comprehension-range-length');
		var mapIrType = gen.lowerType(iterType);
		if (isRange) {
			var endLocal = builder.internalLocal('comprehension-range-end');
			for (name in [rangeStartLocal, rangeLengthLocal, endLocal])
				localTypes.set(name, I32);
			builder.store(rangeStartLocal,
				IrBodyLowering.lowerExpr(gen, body, body.exprArg0At(iterableId), builder, localTypes));
			builder.store(endLocal,
				IrBodyLowering.lowerExpr(gen, body, body.exprArg1At(iterableId), builder, localTypes));
			var positiveLength = builder.createBlock(),
				emptyLength = builder.createBlock(),
				lengthKnown = builder.createBlock();
			var difference = builder.sub(builder.load(endLocal, I32), builder.load(rangeStartLocal, I32));
			builder.branch(builder.less(difference, builder.constInt(0)), emptyLength, positiveLength);
			builder.select(emptyLength);
			builder.store(rangeLengthLocal, builder.constInt(0));
			builder.jump(lengthKnown);
			builder.select(positiveLength);
			builder.store(rangeLengthLocal, difference);
			builder.jump(lengthKnown);
			builder.select(lengthKnown);
		} else if (walkKey != null && walkVal != null) {
			IrMapLowering.startMapWalkValue(gen, walkKey, walkVal, mapIrType,
				IrBodyLowering.lowerExpr(gen, body, iterableId, builder, localTypes),
				walkNames, builder, localTypes);
		} else {
			builder.store(inputLocal, IrBodyLowering.lowerExpr(gen, body, iterableId, builder, localTypes));
		}
		var flattened = flattenedComprehensionInBody(body, id, valId);
		var jumps = containsLoopJumpInBody(body, valId)
			|| (condId != TypedExprId.NONE && containsLoopJumpInBody(body, condId));
		// Without a condition, a nested `for` or a jump, the result has one element per input, preallocated and set by index;
		// an iterator's length is not known up front, so its elements are pushed.
		var preallocated = targetResultLocal == null && !iterator && condId == TypedExprId.NONE && !flattened && !jumps;
		var inputLengthLocal:Null<TypedLocal> = null;
		if (targetResultLocal == null) {
			var capacity = if (preallocated) {
				if (isRange)
					builder.load(rangeLengthLocal, I32);
				else if (walkKey != null && walkVal != null)
					IrMapLowering.lowerMapWalkCallByTypes(gen, builder, walkKey, walkVal, "size",
						[builder.load(walkNames.map, mapIrType)], I32);
				else {
					inputLengthLocal = builder.internalLocal('comprehension-input-length');
					localTypes.set(inputLengthLocal, I32);
					builder.store(inputLengthLocal, builder.arraySize(builder.load(inputLocal, inputType)));
					builder.load(inputLengthLocal, I32);
				}
			} else
				builder.constInt(0);
			builder.store(resultLocal,
				IrValueAndArrayLowering.lowerArrayAllocation(gen, builder, resultElement, capacity));
		}
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		var loop = jumps ? comprehensionLoop(builder.internalLocal('comprehension-break'), afterBlock,
			builder, localTypes) : null;
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		var index = builder.load(indexLocal, I32);
		if (isRange)
			builder.branch(builder.less(index, builder.load(rangeLengthLocal, I32)), bodyBlock, afterBlock);
		else if (walkKey != null && walkVal != null)
			IrMapLowering.stepMapWalkByTypes(gen, walkKey, walkVal, mapIrType, walkNames, bodyBlock, afterBlock,
				builder);
		else if (iterator)
			builder.branch(builder.iteratorHasNext(builder.load(inputLocal, inputType)), bodyBlock, afterBlock);
		else if (inputLengthLocal != null)
			builder.branch(builder.less(index, builder.load(inputLengthLocal, I32)), bodyBlock, afterBlock);
		else
			builder.branch(builder.less(index, builder.arraySize(builder.load(inputLocal, inputType))), bodyBlock,
				afterBlock);
		builder.select(bodyBlock);
		if (isRange)
			builder.store(itemLocal, builder.add(builder.load(rangeStartLocal, I32), builder.load(indexLocal, I32)));
		else if (walkKey != null && walkVal != null)
			IrMapLowering.bindMapWalkEntryByTypes(gen, walkKey, walkVal, mapIrType, walkNames, keyLocal, valueLocal,
				builder,
				localTypes);
		else if (iterator)
			builder.store(itemLocal, builder.iteratorNext(builder.load(inputLocal, inputType), gen.lowerType(keyType)));
		else
			builder.store(itemLocal,
				IrValueAndArrayLowering.elementGet(gen, builder, builder.load(inputLocal, inputType),
				builder.load(indexLocal, I32), gen.lowerType(keyType), keyType));
		if (loop != null)
			gen.loopContexts.push(loop);
		if (condId == TypedExprId.NONE) {
			if (flattened)
				appendFlattenedComprehensionInBody(gen, body, valId, resultLocal, resultType, resultElement, builder,
					localTypes);
			else if (preallocated) {
				var loweredValue = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
				builder.arraySet(builder.load(resultLocal, resultType), builder.load(indexLocal, I32), loweredValue,
					true);
			} else {
				var loweredValue = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, resultElement, "push",
					[builder.load(resultLocal, resultType), loweredValue], I32);
			}
		} else {
			var includeBlock = builder.createBlock(),
				excludeBlock = builder.createBlock(),
				nextBlock = builder.createBlock();
			builder.branch(IrBodyLowering.lowerExpr(gen, body, condId, builder, localTypes), includeBlock,
				excludeBlock);
			builder.select(excludeBlock);
			builder.jump(nextBlock);
			builder.select(includeBlock);
			if (flattened)
				appendFlattenedComprehensionInBody(gen, body, valId, resultLocal, resultType, resultElement, builder,
					localTypes);
			else {
				var loweredValue = IrBodyLowering.lowerExpr(gen, body, valId, builder, localTypes);
				IrValueAndArrayLowering.lowerArrayNativeCall(gen, builder, resultElement, "push",
					[builder.load(resultLocal, resultType), loweredValue], I32);
			}
			builder.jump(nextBlock);
			builder.select(nextBlock);
		}
		if (loop != null)
			endComprehensionLoop(gen, loop, body.decodeExprSpan(id), builder);
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
		return resultLocal;
	}

	static function lowerMapComprehensionInBody(gen:IrGenerator, body:TypedBody, id:TypedExprId, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var meta = body.exprAuxAt(id);
		var kId = body.poolAt(meta), vId = body.poolAt(meta + 1), condId:TypedExprId = body.poolAt(meta + 2);
		var keyExprId:TypedExprId = body.exprArg1At(id), valExprId:TypedExprId = body.poolAt(meta + 3);
		var keyLocal:Null<TypedLocal> = kId < 0 ? null : body.locals[kId];
		var valueLocal:Null<TypedLocal> = vId < 0 ? null : body.locals[vId];
		var iterableId = arrayIteratorSourceInBody(body, body.exprArg0At(id));
		var iterType = body.types[body.exprTypeAt(iterableId)];
		var walkKey:Null<CompilerType> = null, walkVal:Null<CompilerType> = null;
		switch iterType {
			case TMap(k, v):
				walkKey = k;
				walkVal = v;
			default:
		}
		var isWalk = walkKey != null;
		var walkNames = IrMapLowering.mapWalkNames(gen, builder),
			itemLocal = keyLocal ?? builder.internalLocal('map-comprehension-item');
		var inputLocal = builder.internalLocal('map-comprehension-input'),
			resultLocal = builder.internalLocal('map-comprehension-result'),
			indexLocal = builder.internalLocal('map-comprehension-index'),
			iterator = switch iterType {
				case TIterator(_): true;
				default: false;
			},
				itemType = walkKey != null ? walkKey : switch iterType {
			case TArray(element): element;
			case TIterator(element): element;
			case TRange: TInt;
			default: throw new InternalError("Map comprehension requires an array or iterator iterable");
		},
			inputType:IrType = iterator ? gen.lowerType(iterType) : Array(gen.lowerArrayElement(itemType));
		var resultKey:CompilerType, resultVal:CompilerType;
		switch exprType {
			case TMap(mapKey, mapValue):
				resultKey = mapKey;
				resultVal = mapValue;
			default:
				throw new InternalError("Map comprehension requires a map result");
		}
		var resultType = gen.lowerType(exprType), mapIrType = gen.lowerType(iterType);
		localTypes.set(inputLocal, inputType);
		localTypes.set(resultLocal, resultType);
		localTypes.set(indexLocal, I32);
		if (!isWalk)
			localTypes.set(itemLocal, gen.lowerType(itemType));
		if (walkKey != null && walkVal != null)
			IrMapLowering.startMapWalkValue(gen, walkKey, walkVal, mapIrType,
				IrBodyLowering.lowerExpr(gen, body, iterableId, builder, localTypes),
				walkNames, builder, localTypes);
		else
			builder.store(inputLocal, IrBodyLowering.lowerExpr(gen, body, iterableId, builder, localTypes));
		var map = IrMapLowering.lowerMapAllocation(gen, builder, resultKey, resultVal);
		builder.store(resultLocal, map);
		// Only a range or a map walk gives distinct inputs. Preserve the original key and take every entry.
		var jumps = containsLoopJumpInBody(body, keyExprId) || containsLoopJumpInBody(body, valExprId)
			|| (condId != TypedExprId.NONE && containsLoopJumpInBody(body, condId));
		if (!jumps && condId == TypedExprId.NONE && keyLocal != null && body.exprKindAt(keyExprId) == KLocal
			&& body.locals[body.exprArg0At(keyExprId)] == keyLocal) {
			if (walkKey != null && walkVal != null)
				IrMapLowering.reserve(gen, builder, map, resultKey, resultVal,
					IrMapLowering.lowerMapWalkCallByTypes(gen, builder, walkKey, walkVal, "size",
					[builder.load(walkNames.map, mapIrType)], I32));
			else if (body.exprKindAt(iterableId) == KRange)
				IrMapLowering.reserve(gen, builder, map, resultKey, resultVal,
					builder.arraySize(builder.load(inputLocal, inputType)));
		}
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		var loop = jumps ? comprehensionLoop(builder.internalLocal('map-comprehension-break'), afterBlock, builder,
			localTypes) : null;
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		if (walkKey != null && walkVal != null)
			IrMapLowering.stepMapWalkByTypes(gen, walkKey, walkVal, mapIrType, walkNames, bodyBlock, afterBlock,
				builder);
		else if (iterator)
			builder.branch(builder.iteratorHasNext(builder.load(inputLocal, inputType)), bodyBlock, afterBlock);
		else
			builder.branch(builder.less(builder.load(indexLocal, I32),
				builder.arraySize(builder.load(inputLocal, inputType))), bodyBlock, afterBlock);
		builder.select(bodyBlock);
		if (walkKey != null && walkVal != null)
			IrMapLowering.bindMapWalkEntryByTypes(gen, walkKey, walkVal, mapIrType, walkNames, keyLocal, valueLocal,
				builder,
				localTypes);
		else if (iterator)
			builder.store(itemLocal,
				builder.iteratorNext(builder.load(inputLocal, inputType), gen.lowerType(itemType)));
		else
			builder.store(itemLocal,
				IrValueAndArrayLowering.elementGet(gen, builder, builder.load(inputLocal, inputType),
				builder.load(indexLocal, I32), gen.lowerType(itemType), itemType));
		if (loop != null)
			gen.loopContexts.push(loop);
		if (condId == TypedExprId.NONE) {
			var kVal = IrBodyLowering.lowerExpr(gen, body, keyExprId, builder, localTypes);
			if (!builder.isTerminated()) {
				var vVal = IrBodyLowering.lowerExpr(gen, body, valExprId, builder, localTypes);
				if (!builder.isTerminated())
					IrMapLowering.lowerMapSet(gen, builder, builder.load(resultLocal, resultType), kVal, vVal,
						resultKey,
						resultVal);
			}
		} else {
			var includeBlock = builder.createBlock(),
				excludeBlock = builder.createBlock(),
				nextBlock = builder.createBlock();
			builder.branch(IrBodyLowering.lowerExpr(gen, body, condId, builder, localTypes), includeBlock,
				excludeBlock);
			builder.select(excludeBlock);
			builder.jump(nextBlock);
			builder.select(includeBlock);
			var kVal = IrBodyLowering.lowerExpr(gen, body, keyExprId, builder, localTypes);
			if (!builder.isTerminated()) {
				var vVal = IrBodyLowering.lowerExpr(gen, body, valExprId, builder, localTypes);
				if (!builder.isTerminated())
					IrMapLowering.lowerMapSet(gen, builder, builder.load(resultLocal, resultType), kVal, vVal,
						resultKey,
						resultVal);
			}
			builder.jump(nextBlock);
			builder.select(nextBlock);
		}
		if (loop != null)
			endComprehensionLoop(gen, loop, body.decodeExprSpan(id), builder);
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
		return builder.load(resultLocal, resultType);
	}

	/**
	 * The loop a comprehension whose body can `break` or `continue` is to them: a round's end is a block of its own,
	 * `continueBlock`, which `endComprehensionLoop` closes; the comprehension goes on with its step from there.
	 */
	static function comprehensionLoop(breakFlag:TypedLocal, afterBlock:IrBlockId, builder:IrBuilder,
			localTypes:IrLocalTypes):IrLoopContext {
		localTypes.set(breakFlag, Bool);
		builder.store(breakFlag, builder.constBool(false));
		return {
			breakBlock: afterBlock,
			continueBlock: builder.createBlock(),
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
	}

	/**
	 * Ends a round of `loop`'s body (the comprehension at `span`): on to its end block, which leaves after a `break` and
	 * otherwise takes the step.
	 */
	static function endComprehensionLoop(gen:IrGenerator, loop:IrLoopContext, span:SourceSpan,
			builder:IrBuilder):Void {
		gen.loopContexts.pop();
		if (!builder.isTerminated())
			builder.jump(loop.continueBlock);
		var step = builder.createBlock();
		lowerLoopHeader(builder, span, loop.continueBlock, step, loop.breakBlock, loop);
		builder.select(step);
	}

	/**
	 * Closes a loop's header once its body has been lowered, so a loop that never breaks tests nothing: its
	 * `break` flag is only read when some `break` stored to it. Fills `header`, where a round of `loop` (the loop at
	 * `span`) ends: it is lowered after the body, but belongs to the loop itself, so a breakpoint on the body's last
	 * line does not bind to it.
	 */
	static function lowerLoopHeader(builder:IrBuilder, span:SourceSpan, header:IrBlockId,
			check:IrBlockId, after:IrBlockId, loop:IrLoopContext):Void {
		var previous = builder.enterSource(span);
		builder.select(header);
		if (loop.breakUsed)
			builder.branch(builder.load(loop.breakFlag, Bool), after, check);
		else
			builder.jump(check);
		builder.restoreSource(previous);
	}
}
