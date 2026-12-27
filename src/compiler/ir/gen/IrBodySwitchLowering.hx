package compiler.ir.gen;

import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBlockId;
import compiler.ir.IrBuilder;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodySwitchArm;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;

/** Switch statement, switch expression, and jump-table lowering from `TypedBody`. */
@:allow(compiler.ir.gen)
class IrBodySwitchLowering {
	static function lowerSwitch(gen:IrGenerator, body:TypedBody, stmtId:TypedStmtId, spanEnd:Int,
			builder:IrBuilder, localTypes:IrLocalTypes):Void {
		var subjId:TypedExprId = body.stmtArg0At(stmtId);
		var meta = body.stmtArg1At(stmtId);
		var hasDefault = body.stmtArg2At(stmtId) != 0;
		var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
		var defStart = body.poolAt(meta + 2), defCount = body.poolAt(meta + 3);
		var cold = body.cold;
		var caseTable = cold == null ? null : cold.switchCases;
		var armTable = cold == null ? null : cold.switchArms;
		var subjType = body.types[body.exprTypeAt(subjId)];
		var switchLocal = builder.internalLocal('switch'),
			switchType = gen.lowerType(subjType);
		// Store switch subject: handle tuple directly or single expression without decoding.
		var tuple = false;
		if (body.exprKindAt(subjId) == KTuple) {
			tuple = true;
			var tStart = body.exprArg0At(subjId), tCount = body.exprArg1At(subjId);
			for (index in 0...tCount) {
				var elId:TypedExprId = body.poolAt(tStart + index);
				var elementLocal = IrSwitchLowering.tupleElementLocal(gen, switchLocal, index);
				localTypes.set(elementLocal, gen.lowerType(body.types[body.exprTypeAt(elId)]));
				builder.store(elementLocal, IrBodyLowering.lowerExpr(gen, body, elId, builder, localTypes));
			}
		} else {
			localTypes.set(switchLocal, switchType);
			builder.store(switchLocal, IrBodyLowering.lowerExpr(gen, body, subjId, builder, localTypes));
		}
		var exits:Array<IrBlockId> = [];
		var bodyArms:Array<TypedBodySwitchArm> = [];
		var caseOf:Array<Int> = [];
		var bodies:Array<Null<IrBlockId>> = [for (_ in 0...cCount) null];
		if (caseTable != null && armTable != null) {
			for (caseIndex in 0...cCount) {
				var sc = caseTable[cStart + caseIndex];
				for (a in 0...sc.armsCount) {
					bodyArms.push(armTable[sc.armsStart + a]);
					caseOf.push(caseIndex);
				}
			}
		}
		function lowerCaseBody(caseIndex:Int):Void {
			var cases = caseTable, arms = armTable;
			if (cases == null)
				return;
			var shared = bodies[caseIndex], sc = cases[cStart + caseIndex];
			if (shared != null) {
				builder.jump(shared);
				return;
			}
			if (sc.armsCount > 1) {
				var block = builder.createOpenBlock();
				builder.jump(block);
				builder.select(block);
				bodies[caseIndex] = block;
			}
			var firstArmEnd = arms != null && sc.armsCount > 0 ? arms[sc.armsStart].spanEnd : spanEnd;
			IrBodyLowering.lowerStmts(gen, body, sc.stmtsStart, sc.stmtsCount, builder, localTypes, firstArmEnd);
			if (!builder.isTerminated())
				exits.push(builder.currentBlock());
		}
		var tablePlan = bodySwitchTablePlan(gen, body, subjType, bodyArms, true);
		if (tablePlan != null) {
			var defaultBlock = builder.createBlock();
			lowerBodyTableSwitch(gen, body, tablePlan, bodyArms, switchLocal, switchType, defaultBlock, true, builder,
				localTypes, armIndex -> lowerCaseBody(caseOf[armIndex]));
			builder.select(defaultBlock);
			if (!hasDefault && tablePlan.catchAll < 0 && IrSwitchLowering.isNullableEnumType(gen, subjType))
				IrSwitchLowering.throwUnmatchedNull(gen, builder);
			else if (!hasDefault && (IrSwitchLowering.isEnumType(gen, subjType) || tablePlan.catchAll >= 0))
				builder.markUnreachable();
			else
				IrBodyLowering.lowerStmts(gen, body, defStart, defCount, builder, localTypes,
					IrBodyLowering.stmtsScopeEnd(body, defStart, defCount, spanEnd));
			if (!builder.isTerminated())
				exits.push(builder.currentBlock());
			if (exits.length > 0) {
				var joinBlock = builder.createBlock();
				for (exit in exits)
					builder.jumpFrom(exit, joinBlock);
				builder.select(joinBlock);
			}
		} else {
			var checkBlock = builder.currentBlock(),
				matchesEverything = false,
				nullAsFalse = IrSwitchLowering.readsNullAsFalse(gen, body, subjType, bodyArms, hasDefault);
			for (armIndex in 0...bodyArms.length) {
				var caseIndex = caseOf[armIndex], arm = bodyArms[armIndex];
				if (arm.guardExpr == TypedExprId.NONE && arm.isCatchAll)
					matchesEverything = true;
				var matchBlock = builder.createBlock(),
					bodyBlock = arm.guardExpr == TypedExprId.NONE ? matchBlock : builder.createBlock(),
					nextBlock = builder.createBlock();
				if (arm.arrayPattern != null)
					IrSwitchLowering.lowerSwitchArrayPattern(gen, body, arm.arrayPattern, switchLocal, switchType,
						tuple, armIndex,
						checkBlock, matchBlock, nextBlock, builder, localTypes);
				else if (tuple) {
					builder.select(checkBlock);
					builder.jump(matchBlock);
				} else {
					builder.select(checkBlock);
					var subjectValue = builder.load(switchLocal, switchType);
					if (IrSwitchLowering.isNullableEnumType(gen, subjType) && arm.constructorIndex >= 0) {
						var nonNullBlock = builder.createBlock();
						builder.branch(builder.equal(subjectValue, builder.constNull(switchType)), nextBlock,
							nonNullBlock);
						builder.select(nonNullBlock);
						subjectValue = builder.load(switchLocal, switchType);
					}
					var valueType = IrSwitchLowering.nullableSwitchValueType(gen, subjType),
						predicateBlock = arm.predicates.length == 0 ? matchBlock : builder.createBlock(),
						boolPattern = IrSwitchLowering.boolLiteral(body, arm.valueExpr);
					if (valueType != null && !IrBodyLowering.isNullExpr(body, arm.valueExpr) && !arm.isCatchAll) {
						var nonNullBlock = builder.createBlock();
						builder.branch(builder.equal(subjectValue, builder.constNull(switchType)),
							nullAsFalse && boolPattern == false ? predicateBlock : nextBlock, nonNullBlock);
						builder.select(nonNullBlock);
						subjectValue = gen.abiBoundaryCast(builder, builder.load(switchLocal, switchType),
							gen.lowerType(valueType));
					}
					if (arm.isCatchAll)
						builder.jump(predicateBlock);
					else if (boolPattern != null)
						builder.branch(subjectValue, boolPattern ? predicateBlock : nextBlock,
							boolPattern ? nextBlock : predicateBlock);
					else {
						var switchValue = (arm.constructorIndex >= 0
							&& IrSwitchLowering.isEnumType(gen, subjType))
							? builder.enumIndex(subjectValue) : subjectValue;
						var caseValue = arm.constructorIndex >= 0
							? builder.constInt(arm.constructorIndex) : IrBodyLowering.lowerExpr(gen, body,
							arm.valueExpr, builder, localTypes);
						var matches = if (IrBodyLowering.isNullExpr(body, arm.valueExpr)) builder.equal(switchValue,
							builder.constNull(switchType));
						else if ((switch switchValue.type {
							case Bytes: true;
							default: false;
						})) builder.call("__string_equal", [switchValue, caseValue], Bool);
						else if (IrValueAndArrayLowering.isNullableScalar(switchValue.type))
							IrValueAndArrayLowering.lowerNullableScalarEquality(gen, switchValue, caseValue, builder,
								localTypes);
						else builder.equal(switchValue, caseValue);
						builder.branch(matches, predicateBlock, nextBlock);
					}
					if (arm.predicates.length > 0)
						IrSwitchLowering.lowerEnumPredicates(gen, body, switchLocal, switchType, arm.constructorIndex,
							arm.predicates,
							predicateBlock, matchBlock, nextBlock, builder, localTypes);
				}
				builder.select(matchBlock);
				if (arm.subjectBinding >= 0) {
					var subjectBinding = body.locals[arm.subjectBinding];
					localTypes.set(subjectBinding, switchType);
					gen.initializeLocal(subjectBinding, builder.load(switchLocal, switchType), builder, localTypes);
					builder.debugLocalCoords(subjectBinding, body.files[arm.spanFile], arm.spanStart, arm.spanEnd,
						arm.spanEnd);
				}
				if (arm.arrayPattern != null)
					IrSwitchLowering.lowerSwitchArrayPatternBindings(gen, body, arm.arrayPattern, switchLocal,
						switchType, tuple,
						body.files[arm.spanFile], arm.spanStart, arm.spanEnd, builder, localTypes);
				else {
					if (arm.constructorIndex >= 0)
						for (binding in arm.bindings) {
							localTypes.set(binding.local, gen.lowerType(binding.type));
							builder.debugLocalCoords(binding.local, body.files[arm.spanFile], arm.spanStart,
								arm.spanEnd, arm.spanEnd);
						}
					for (binding in arm.bindings)
						gen.initializeLocal(binding.local,
							IrSwitchLowering.lowerEnumBinding(gen, builder, builder.load(switchLocal, switchType),
							arm.constructorIndex,
							binding), builder, localTypes);
				}
				if (arm.guardExpr != TypedExprId.NONE) {
					builder.branch(IrBodyLowering.lowerExpr(gen, body, arm.guardExpr, builder, localTypes), bodyBlock,
						nextBlock);
					builder.select(bodyBlock);
				}
				lowerCaseBody(caseIndex);
				checkBlock = nextBlock;
			}
			builder.select(checkBlock);
			if (!hasDefault
				&& (tuple || (IrSwitchLowering.nullReachesFallback(gen, subjType, nullAsFalse) && !matchesEverything)))
				IrSwitchLowering.throwUnmatchedNull(gen, builder);
			else if (!hasDefault && (IrSwitchLowering.isEnumType(gen, subjType) || IrSwitchLowering.isBoolType(subjType)
				|| matchesEverything))
				builder.markUnreachable();
			else
				IrBodyLowering.lowerStmts(gen, body, defStart, defCount, builder, localTypes,
					IrBodyLowering.stmtsScopeEnd(body, defStart, defCount, spanEnd));
			if (!builder.isTerminated())
				exits.push(builder.currentBlock());
			if (exits.length > 0) {
				var joinBlock = builder.createBlock();
				for (exit in exits)
					builder.jumpFrom(exit, joinBlock);
				builder.select(joinBlock);
			}
		}
	}

	static function lowerSwitchExpression(gen:IrGenerator, body:TypedBody, id:TypedExprId, exprType:CompilerType,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue {
		var subjId:TypedExprId = body.exprArg0At(id);
		var defId:TypedExprId = body.exprArg1At(id);
		var meta = body.exprAuxAt(id);
		var hasDefault = defId != TypedExprId.NONE;
		var cStart = meta < 0 ? 0 : body.poolAt(meta), cCount = meta < 0 ? 0 : body.poolAt(meta + 1);
		var cold = body.cold;
		var caseTable = cold == null ? null : cold.switchExprCases;
		var subjType = body.types[body.exprTypeAt(subjId)];
		var subjectLocal = builder.internalLocal('switch-expression-subject'),
			resultLocal = builder.internalLocal('switch-expression-result'),
			subjectType = gen.lowerType(subjType),
			resultType = gen.lowerType(exprType);
		localTypes.set(resultLocal, resultType);
		var tuple = false;
		if (body.exprKindAt(subjId) == KTuple) {
			tuple = true;
			var tStart = body.exprArg0At(subjId), tCount = body.exprArg1At(subjId);
			for (index in 0...tCount) {
				var elId:TypedExprId = body.poolAt(tStart + index);
				var elementLocal = IrSwitchLowering.tupleElementLocal(gen, subjectLocal, index);
				localTypes.set(elementLocal, gen.lowerType(body.types[body.exprTypeAt(elId)]));
				builder.store(elementLocal, IrBodyLowering.lowerExpr(gen, body, elId, builder, localTypes));
			}
		} else {
			localTypes.set(subjectLocal, subjectType);
			builder.store(subjectLocal, IrBodyLowering.lowerExpr(gen, body, subjId, builder, localTypes));
		}
		var armTable = cold == null ? null : cold.switchArms;
		var bodyArms:Array<TypedBodySwitchArm> = [];
		var caseOf:Array<Int> = [];
		var results:Array<Null<IrBlockId>> = [for (_ in 0...cCount) null];
		if (caseTable != null && armTable != null) {
			for (caseIndex in 0...cCount) {
				var sc = caseTable[cStart + caseIndex];
				for (a in 0...sc.armsCount) {
					bodyArms.push(armTable[sc.armsStart + a]);
					caseOf.push(caseIndex);
				}
			}
		}
		function lowerCaseResult(caseIndex:Int, afterBlock:IrBlockId):Void {
			var cases = caseTable;
			if (cases == null)
				return;
			var shared = results[caseIndex], sc = cases[cStart + caseIndex];
			if (shared != null) {
				builder.jump(shared);
				return;
			}
			if (sc.armsCount > 1) {
				var block = builder.createOpenBlock();
				builder.jump(block);
				builder.select(block);
				results[caseIndex] = block;
			}
			var caseResult = gen.abiBoundaryCast(builder,
				IrBodyLowering.lowerExpr(gen, body, sc.resultExpr, builder, localTypes), resultType);
			if (!builder.isTerminated()) {
				builder.store(resultLocal, caseResult);
				builder.jump(afterBlock);
			}
		}
		var tablePlan = bodySwitchTablePlan(gen, body, subjType, bodyArms, hasDefault);
		if (tablePlan != null) {
			var afterBlock = builder.createBlock(), fallbackBlock = builder.createBlock();
			lowerBodyTableSwitch(gen, body, tablePlan, bodyArms, subjectLocal, subjectType, fallbackBlock, false,
				builder, localTypes, armIndex -> lowerCaseResult(caseOf[armIndex], afterBlock));
			builder.select(fallbackBlock);
			if (!hasDefault && tablePlan.catchAll < 0 && IrSwitchLowering.isNullableEnumType(gen, subjType))
				IrSwitchLowering.throwUnmatchedNull(gen, builder);
			else if (!hasDefault)
				builder.markUnreachable();
			else {
				var fallbackResult = gen.abiBoundaryCast(builder,
					IrBodyLowering.lowerExpr(gen, body, defId, builder, localTypes), resultType);
				if (!builder.isTerminated()) {
					builder.store(resultLocal, fallbackResult);
					builder.jump(afterBlock);
				}
			}
			builder.select(afterBlock);
			return builder.load(resultLocal, resultType);
		}
		var entryBlock = builder.currentBlock(),
			nullAsFalse = IrSwitchLowering.readsNullAsFalse(gen, body, subjType, bodyArms, hasDefault),
			throwsAtFallback = !hasDefault
				&& (tuple || IrSwitchLowering.nullReachesFallback(gen, subjType, nullAsFalse));
		var bodyBlocks:Array<IrBlockId> = [];
		var matchBlocks:Array<IrBlockId> = [];
		var checkBlocks:Array<IrBlockId> = [entryBlock];
		for (armIndex in 0...bodyArms.length) {
			var matchBlock = builder.createBlock();
			matchBlocks.push(matchBlock);
			bodyBlocks.push(bodyArms[armIndex].guardExpr == TypedExprId.NONE ? matchBlock : builder.createBlock());
			if (armIndex + 1 < bodyArms.length)
				checkBlocks.push(builder.createBlock());
		}
		var fallbackBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		if (bodyArms.length == 0)
			builder.jumpFrom(entryBlock, fallbackBlock);
		for (armIndex in 0...bodyArms.length) {
			var arm = bodyArms[armIndex],
				isExhaustiveFinalCase = !hasDefault && armIndex == bodyArms.length - 1
					&& arm.guardExpr == TypedExprId.NONE,
				bodyBlock = bodyBlocks[armIndex],
				nextBlock = armIndex + 1 < bodyArms.length
					? checkBlocks[armIndex + 1]
					: (!hasDefault && !throwsAtFallback ? afterBlock : fallbackBlock);
			var matchBlock = matchBlocks[armIndex];
			if (arm.arrayPattern != null)
				IrSwitchLowering.lowerSwitchArrayPattern(gen, body, arm.arrayPattern, subjectLocal, subjectType, tuple,
					armIndex,
					checkBlocks[armIndex], matchBlocks[armIndex], nextBlock, builder, localTypes);
			else if (tuple) {
				builder.select(checkBlocks[armIndex]);
				builder.jump(matchBlock);
			} else {
				builder.select(checkBlocks[armIndex]);
				var subjectValue = builder.load(subjectLocal, subjectType);
				if (IrSwitchLowering.isNullableEnumType(gen, subjType) && arm.constructorIndex >= 0
					&& !isExhaustiveFinalCase) {
					var nonNullBlock = builder.createBlock();
					builder.branch(builder.equal(subjectValue, builder.constNull(subjectType)), nextBlock,
						nonNullBlock);
					builder.select(nonNullBlock);
					subjectValue = builder.load(subjectLocal, subjectType);
				}
				var valueType = IrSwitchLowering.nullableSwitchValueType(gen, subjType),
					boolPattern = IrSwitchLowering.boolLiteral(body, arm.valueExpr);
				if (valueType != null && !IrBodyLowering.isNullExpr(body, arm.valueExpr) && !arm.isCatchAll
					&& !isExhaustiveFinalCase) {
					var nonNullBlock = builder.createBlock();
					builder.branch(builder.equal(subjectValue, builder.constNull(subjectType)),
						nullAsFalse && boolPattern == false ? matchBlock : nextBlock, nonNullBlock);
					builder.select(nonNullBlock);
					subjectValue = gen.abiBoundaryCast(builder, builder.load(subjectLocal, subjectType),
						gen.lowerType(valueType));
				}
				if (arm.isCatchAll)
					builder.jump(matchBlock);
				else if (isExhaustiveFinalCase) {
					if (arm.constructorIndex >= 0 && IrSwitchLowering.isEnumType(gen, subjType))
						builder.enumIndex(subjectValue);
					builder.jump(matchBlock);
				} else if (boolPattern != null)
					builder.branch(subjectValue, boolPattern ? matchBlock : nextBlock,
						boolPattern ? nextBlock : matchBlock);
				else {
					var comparisonValue = (arm.constructorIndex >= 0
						&& IrSwitchLowering.isEnumType(gen, subjType)) ? builder.enumIndex(subjectValue) : subjectValue;
					var caseValue = arm.constructorIndex >= 0
						? builder.constInt(arm.constructorIndex) : IrBodyLowering.lowerExpr(gen, body, arm.valueExpr,
						builder, localTypes);
					var matches = if (IrBodyLowering.isNullExpr(body, arm.valueExpr)) builder.equal(comparisonValue,
						builder.constNull(subjectType));
					else if ((switch comparisonValue.type {
						case Bytes: true;
						default: false;
					})) builder.call("__string_equal", [comparisonValue, caseValue], Bool);
					else if (IrValueAndArrayLowering.isNullableScalar(comparisonValue.type))
						IrValueAndArrayLowering.lowerNullableScalarEquality(gen, comparisonValue, caseValue, builder,
							localTypes);
					else builder.equal(comparisonValue, caseValue);
					var predicateBlock = arm.predicates.length == 0 ? matchBlock : builder.createBlock();
					builder.branch(matches, predicateBlock, nextBlock);
					if (arm.predicates.length > 0)
						IrSwitchLowering.lowerEnumPredicates(gen, body, subjectLocal, subjectType, arm.constructorIndex,
							arm.predicates,
							predicateBlock, matchBlock, nextBlock, builder, localTypes);
				}
			}
			builder.select(matchBlock);
			if (arm.subjectBinding >= 0) {
				var subjectBinding = body.locals[arm.subjectBinding];
				localTypes.set(subjectBinding, subjectType);
				gen.initializeLocal(subjectBinding, builder.load(subjectLocal, subjectType), builder, localTypes);
			}
			if (arm.arrayPattern != null)
				IrSwitchLowering.lowerSwitchArrayPatternBindings(gen, body, arm.arrayPattern, subjectLocal, subjectType,
					tuple,
					body.files[arm.spanFile], arm.spanStart, arm.spanEnd, builder, localTypes);
			else {
				for (binding in arm.bindings) {
					localTypes.set(binding.local, gen.lowerType(binding.type));
					gen.initializeLocal(binding.local,
						IrSwitchLowering.lowerEnumBinding(gen, builder, builder.load(subjectLocal, subjectType),
						arm.constructorIndex,
						binding), builder, localTypes);
				}
			}
			if (arm.guardExpr != TypedExprId.NONE) {
				builder.branch(IrBodyLowering.lowerExpr(gen, body, arm.guardExpr, builder, localTypes), bodyBlock,
					nextBlock);
				builder.select(bodyBlock);
			}
			lowerCaseResult(caseOf[armIndex], afterBlock);
		}
		if (throwsAtFallback) {
			builder.select(fallbackBlock);
			IrSwitchLowering.throwUnmatchedNull(gen, builder);
		} else if (hasDefault) {
			builder.select(fallbackBlock);
			var fallbackResult = gen.abiBoundaryCast(builder,
				IrBodyLowering.lowerExpr(gen, body, defId, builder, localTypes), resultType);
			if (!builder.isTerminated()) {
				builder.store(resultLocal, fallbackResult);
				builder.jump(afterBlock);
			}
		}
		builder.select(afterBlock);
		return builder.load(resultLocal, resultType);
	}

	static function bodyIntLiteral(body:TypedBody, id:TypedExprId):Null<Int> {
		return switch body.exprKindAt(id) {
			case KIntLiteral: body.exprArg0At(id);
			case KCast | KAbiCast: bodyIntLiteral(body, body.exprArg0At(id));
			default: null;
		};
	}

	static function bodySwitchTablePlan(gen:IrGenerator, body:TypedBody, subject:CompilerType,
			arms:Array<TypedBodySwitchArm>, hasFallback:Bool):Null<compiler.ir.gen.IrSwitchLowering.SwitchTablePlan> {
		if (!IrSwitchLowering.isEnumType(gen, subject)) {
			switch subject {
				case TInt:
				default:
					return null;
			}
			var catchAll = -1, keys:Array<Int> = [], low = 0, high = 0, constants = 0;
			for (index in 0...arms.length) {
				var arm = arms[index];
				if (arm.arrayPattern != null || arm.predicates.length > 0 || arm.bindings.length > 0
					|| arm.constructorIndex >= 0)
					return null;
				if (arm.isCatchAll) {
					if (arm.guardExpr != TypedExprId.NONE || index != arms.length - 1)
						return null;
					catchAll = index;
					keys.push(0);
					continue;
				}
				var value = bodyIntLiteral(body, arm.valueExpr);
				if (value == null)
					return null;
				if (constants == 0 || value < low)
					low = value;
				if (constants == 0 || value > high)
					high = value;
				constants++;
				keys.push(value);
			}
			if (constants < IrSwitchLowering.MIN_INT_TABLE_CASES || (catchAll < 0 && !hasFallback))
				return null;
			var size = high - low + 1;
			if (size <= 0 || size > IrSwitchLowering.MAX_INT_TABLE_SIZE
				|| size > constants * IrSwitchLowering.INT_TABLE_SPREAD)
				return null;
			var fallbacks:Array<Int> = [], entries = [for (_ in 0...size) -1];
			for (index in 0...arms.length) {
				var next = -1;
				if (index != catchAll)
					for (later in index + 1...arms.length)
						if (later == catchAll || keys[later] == keys[index]) {
							next = later;
							break;
						}
				fallbacks.push(next);
				if (index != catchAll && entries[keys[index] - low] < 0)
					entries[keys[index] - low] = index;
			}
			return {
				fallbacks: fallbacks,
				entries: entries,
				nullArm: catchAll,
				catchAll: catchAll,
				nullable: false,
				offset: low
			};
		}
		if (arms.length < 2)
			return null;
		var nullable = IrSwitchLowering.isNullableEnumType(gen, subject), catchAll = -1;
		for (index in 0...arms.length) {
			var arm = arms[index];
			if (arm.arrayPattern != null)
				return null;
			if (arm.isCatchAll) {
				if (arm.guardExpr != TypedExprId.NONE || index != arms.length - 1)
					return null;
				catchAll = index;
			} else if (IrBodyLowering.isNullExpr(body, arm.valueExpr)) {
				if (!nullable)
					return null;
			} else if (arm.constructorIndex < 0)
				return null;
		}
		var fallbacks:Array<Int> = [], entries:Array<Int> = [], nullArm = -1;
		for (index in 0...arms.length) {
			var arm = arms[index],
				isNull = !arm.isCatchAll && IrBodyLowering.isNullExpr(body, arm.valueExpr),
				next = -1;
			if (!arm.isCatchAll)
				for (later in index + 1...arms.length) {
					var other = arms[later];
					if (other.isCatchAll
						|| (isNull ? !other.isCatchAll && IrBodyLowering.isNullExpr(body, other.valueExpr)
						: !IrBodyLowering.isNullExpr(body, other.valueExpr)
						&& other.constructorIndex == arm.constructorIndex)) {
						next = later;
						break;
					}
				}
			fallbacks.push(next);
			if (isNull) {
				if (nullArm < 0)
					nullArm = index;
			} else if (!arm.isCatchAll) {
				while (entries.length <= arm.constructorIndex)
					entries.push(-1);
				if (entries[arm.constructorIndex] < 0)
					entries[arm.constructorIndex] = index;
			}
		}
		return {
			fallbacks: fallbacks,
			entries: entries,
			nullArm: nullArm >= 0 ? nullArm : catchAll,
			catchAll: catchAll,
			nullable: nullable,
			offset: null
		};
	}

	static function lowerBodyTableSwitch(gen:IrGenerator, body:TypedBody,
			plan:compiler.ir.gen.IrSwitchLowering.SwitchTablePlan, arms:Array<TypedBodySwitchArm>,
			subjectLocal:TypedLocal,
			subjectType:IrType, defaultBlock:IrBlockId, debugBindings:Bool, builder:IrBuilder,
			localTypes:IrLocalTypes, lowerArm:(Int) -> Void):Void {
		var entryBlocks = [for (_ in arms) builder.createBlock()],
			matchBlocks = [for (index in 0...arms.length) arms[index].predicates.length == 0
				? entryBlocks[index] : builder.createBlock()];
		function blockOf(arm:Int):IrBlockId
			return arm >= 0 ? entryBlocks[arm] : defaultBlock;
		var otherwise = blockOf(plan.catchAll);
		if (plan.nullable) {
			var tableBlock = builder.createBlock();
			builder.branch(builder.equal(builder.load(subjectLocal, subjectType), builder.constNull(subjectType)),
				blockOf(plan.nullArm), tableBlock);
			builder.select(tableBlock);
		}
		var hasAnyEntry = false;
		for (arm in plan.entries)
			if (arm >= 0) {
				hasAnyEntry = true;
				break;
			}
		if (!hasAnyEntry)
			builder.jump(otherwise);
		else {
			var subject = builder.load(subjectLocal, subjectType), offset = plan.offset;
			builder.switchOn(offset == null ? builder.enumIndex(subject) : offset == 0 ? subject : builder.sub(subject,
				builder.constInt(offset)), [for (arm in plan.entries) arm >= 0 ? entryBlocks[arm] : otherwise],
				otherwise);
		}
		for (index in 0...arms.length) {
			var arm = arms[index], failure = blockOf(plan.fallbacks[index]);
			if (arm.predicates.length > 0)
				IrSwitchLowering.lowerEnumPredicates(gen, body, subjectLocal, subjectType, arm.constructorIndex,
					arm.predicates,
					entryBlocks[index], matchBlocks[index], failure, builder, localTypes);
			builder.select(matchBlocks[index]);
			if (arm.subjectBinding >= 0) {
				var subjectBinding = body.locals[arm.subjectBinding];
				localTypes.set(subjectBinding, subjectType);
				gen.initializeLocal(subjectBinding, builder.load(subjectLocal, subjectType), builder, localTypes);
				if (debugBindings)
					builder.debugLocalCoords(subjectBinding, body.files[arm.spanFile], arm.spanStart, arm.spanEnd,
						arm.spanEnd);
			}
			if (arm.constructorIndex >= 0) {
				for (binding in arm.bindings) {
					localTypes.set(binding.local, gen.lowerType(binding.type));
					if (debugBindings)
						builder.debugLocalCoords(binding.local, body.files[arm.spanFile], arm.spanStart, arm.spanEnd,
							arm.spanEnd);
				}
				for (binding in arm.bindings)
					gen.initializeLocal(binding.local,
						IrSwitchLowering.lowerEnumBinding(gen, builder, builder.load(subjectLocal, subjectType),
						arm.constructorIndex,
						binding), builder, localTypes);
			}
			if (arm.guardExpr != TypedExprId.NONE) {
				var bodyBlock = builder.createBlock();
				builder.branch(IrBodyLowering.lowerExpr(gen, body, arm.guardExpr, builder, localTypes), bodyBlock,
					failure);
				builder.select(bodyBlock);
			}
			lowerArm(index);
		}
	}
}
