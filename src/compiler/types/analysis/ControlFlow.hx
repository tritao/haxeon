package compiler.types.analysis;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedSwitchCase;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.TypedChildren;

/** Structural exit analysis for typed statement bodies. */
@:nullSafety(Strict)
class ControlFlow {
	/**
	 * Whether the else of an `if` can run. A bare block `{ ... }` is an `if (true)` without an else (the parser lowers it so), so
	 * its body always runs and no path skips it. The one rule for flow merges and for the exit analysis. As in C# and Java, a constant
	 * true condition is definitely taken for definite assignment (`if (true) x = 1;` assigns x), a constant false one is not.
	 */
	public static function elseCanRun(condition:TypedExpression):Bool
		return !isTrueLiteral(condition);

	public static function isInfiniteLoop(condition:TypedExpression, body:Array<TypedStatement>):Bool
		return isTrueLiteral(condition) && !canBreakCurrentLoop(body);

	/**
	 * Whether the statements certainly return or throw. Code after such statements is reported as unreachable, so this
	 * recognises only the forms that rule has always been written against; an infinite loop is not one of them.
	 */
	public static function alwaysReturns(statements:Array<TypedStatement>,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool):Bool
		return alwaysTerminates(statements, exhaustive, false, false);

	/**
	 * Whether the statements certainly return or throw without counting a `try` whose every branch does: code after only such
	 * a `try` is accepted with a warning, as Haxe accepts it (`BodyTyper.typeColumnarBlock`).
	 */
	public static function alwaysReturnsOutsideTry(statements:Array<TypedStatement>,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool):Bool
		return alwaysTerminates(statements, exhaustive, false, false, false);

	/**
	 * Whether a body returns on every path, for the missing-return check. As in Haxe, a switch ending in the wildcard
	 * arm `case _:` has a default and a bare block runs its body, which `alwaysReturns` does not count: dead code after
	 * one of them has always been accepted.
	 */
	public static function returnsOnEveryPath(statements:Array<TypedStatement>,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool):Bool
		return alwaysTerminates(statements, exhaustive, false, true);

	public static function alwaysExits(statements:Array<TypedStatement>,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool):Bool
		return alwaysTerminates(statements, exhaustive, true, false);

	/** Columnar `alwaysExits` operating directly on `TypedBody` without decoding. */
	public static function alwaysExitsBody(body:TypedBody,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool):Bool
		return alwaysTerminatesBody(body, body.rootStart, body.rootCount, exhaustive, true, false);

	/** Columnar `returnsOnEveryPath` operating directly on `TypedBody` without decoding. */
	public static function returnsOnEveryPathBody(body:TypedBody,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool):Bool
		return alwaysTerminatesBody(body, body.rootStart, body.rootCount, exhaustive, false, true);

	/** Columnar `alwaysExits` on a committed `TypedBodyBuilder` statement pool range. */
	public static function alwaysExitsBuilderPool(builder:TypedBodyBuilder, start:Int, count:Int,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool):Bool
		return alwaysTerminatesBuilderPool(builder, start, count, exhaustive, true, false);

	/** Columnar `alwaysReturns` on an in-progress `TypedBodyBuilder.stmtStack[mark...mark+count]` slice. */
	public static function alwaysReturnsBuilderStack(builder:TypedBodyBuilder, mark:Int, count:Int,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool):Bool {
		var stack = builder.stmtStack;
		for (i in 0...count)
			if (stmtTerminatesBuilder(builder, stack[mark + i], exhaustive, false, false, true))
				return true;
		return false;
	}

	/** Columnar `alwaysReturnsOutsideTry` on an in-progress `TypedBodyBuilder.stmtStack[mark...mark+count]` slice. */
	public static function alwaysReturnsOutsideTryBuilderStack(builder:TypedBodyBuilder, mark:Int, count:Int,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool):Bool {
		var stack = builder.stmtStack;
		for (i in 0...count)
			if (stmtTerminatesBuilder(builder, stack[mark + i], exhaustive, false, false, false))
				return true;
		return false;
	}

	static function alwaysTerminatesBuilderPool(builder:TypedBodyBuilder, start:Int, count:Int,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool, loopExit:Bool, complete:Bool,
			countTry:Bool = true):Bool {
		for (i in 0...count)
			if (stmtTerminatesBuilder(builder, builder.poolAt(start + i), exhaustive, loopExit, complete, countTry))
				return true;
		return false;
	}

	static function stmtTerminatesBuilder(builder:TypedBodyBuilder, id:TypedStmtId,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool, loopExit:Bool, complete:Bool,
			countTry:Bool):Bool {
		switch builder.stmtKindAt(id) {
			case SReturn | SReturnVoid | SThrow:
				return true;
			case SBreak | SContinue if (loopExit):
				return true;
			case SExpression:
				var exprId:TypedExprId = builder.stmtArg0At(id);
				if (builder.exprTypeAt(exprId).match(TNever))
					return true;
			case SIf:
				var condId:TypedExprId = builder.stmtArg0At(id);
				var meta = builder.stmtArg1At(id);
				var thenStart = builder.poolAt(meta), thenCount = builder.poolAt(meta + 1);
				var elseStart = builder.poolAt(meta + 2), elseCount = builder.poolAt(meta + 3);
				var isTrueLit = builder.exprKindAt(condId) == KBoolLiteral && builder.exprArg0At(condId) != 0;
				if ((complete || loopExit) && isTrueLit) {
					if (alwaysTerminatesBuilderPool(builder, thenStart, thenCount, exhaustive, loopExit, complete,
						countTry))
						return true;
				} else if (elseCount > 0
					&& alwaysTerminatesBuilderPool(builder, thenStart, thenCount, exhaustive, loopExit, complete,
					countTry)
					&& alwaysTerminatesBuilderPool(builder, elseStart, elseCount, exhaustive, loopExit, complete,
					countTry))
					return true;
			case SDoWhile:
				if (alwaysTerminatesBuilderPool(builder, builder.stmtArg1At(id), builder.stmtArg2At(id), exhaustive,
					loopExit, complete, countTry))
					return true;
			case SWhile:
				var condId:TypedExprId = builder.stmtArg0At(id);
				if ((loopExit || complete) && builder.exprKindAt(condId) == KBoolLiteral
					&& builder.exprArg0At(condId) != 0) {
					var bStart = builder.stmtArg1At(id), bCount = builder.stmtArg2At(id);
					var hasBreakExpr = false;
					for (e in 0...builder.exprCount)
						if (builder.exprKindAt(e) == KBreakExpression) {
							hasBreakExpr = true;
							break;
						}
					if (!hasBreakExpr && !canBreakBuilderLoop(builder, bStart, bCount))
						return true;
				}
			case STry if (countTry):
				var tryStart = builder.stmtArg0At(id), tryCount = builder.stmtArg1At(id);
				var meta = builder.stmtArg2At(id);
				var cStart = builder.poolAt(meta), cCount = builder.poolAt(meta + 1);
				var catchTable = builder.catchesTable();
				if (cCount > 0 && catchTable != null
					&& alwaysTerminatesBuilderPool(builder, tryStart, tryCount, exhaustive, loopExit, complete)) {
					var allCatches = true;
					for (c in 0...cCount) {
						var caught = catchTable[cStart + c];
						if (!alwaysTerminatesBuilderPool(builder, caught.stmtsStart, caught.stmtsCount, exhaustive,
							loopExit, complete)) {
							allCatches = false;
							break;
						}
					}
					if (allCatches)
						return true;
				}
			case SSwitch:
				var subjId:TypedExprId = builder.stmtArg0At(id);
				var meta = builder.stmtArg1At(id);
				var hasDefault = builder.stmtArg2At(id) != 0;
				var cStart = builder.poolAt(meta), cCount = builder.poolAt(meta + 1);
				var defStart = builder.poolAt(meta + 2), defCount = builder.poolAt(meta + 3);
				var caseTable = builder.switchCasesTable();
				var armTable = builder.switchArmsTable();
				var allCases = true;
				if (caseTable != null)
					for (c in 0...cCount) {
						var sc = caseTable[cStart + c];
						if (!alwaysTerminatesBuilderPool(builder, sc.stmtsStart, sc.stmtsCount, exhaustive, loopExit,
							complete, countTry)) {
							allCases = false;
							break;
						}
					}
				if (allCases) {
					var covered = if (hasDefault) alwaysTerminatesBuilderPool(builder, defStart, defCount, exhaustive,
						loopExit, complete, countTry);
					else {
						var hasCatchAll = false;
						if (complete && caseTable != null && armTable != null)
							for (c in 0...cCount) {
								var sc = caseTable[cStart + c];
								for (a in 0...sc.armsCount) {
									var arm = armTable[sc.armsStart + a];
									if (arm.guardExpr == TypedExprId.NONE && arm.isCatchAll) {
										hasCatchAll = true;
										break;
									}
								}
								if (hasCatchAll)
									break;
							}
						if (hasCatchAll || builder.exprKindAt(subjId) == KTuple)
							true;
						else
							exhaustive(builder.exprTypeAt(subjId),
								builder.decodeSwitchCasesForExhaustive(cStart, cCount));
					};
					if (covered)
						return true;
				}
			default:
		}
		return false;
	}

	static function canBreakBuilderLoop(builder:TypedBodyBuilder, start:Int, count:Int):Bool {
		for (i in 0...count) {
			var id:TypedStmtId = builder.poolAt(start + i);
			switch builder.stmtKindAt(id) {
				case SBreak:
					return true;
				case SIf:
					var meta = builder.stmtArg1At(id);
					if (canBreakBuilderLoop(builder, builder.poolAt(meta), builder.poolAt(meta + 1))
						|| canBreakBuilderLoop(builder, builder.poolAt(meta + 2), builder.poolAt(meta + 3)))
						return true;
				case STry:
					if (canBreakBuilderLoop(builder, builder.stmtArg0At(id), builder.stmtArg1At(id)))
						return true;
					var meta = builder.stmtArg2At(id);
					var catchTable = builder.catchesTable();
					if (catchTable != null) {
						var cStart = builder.poolAt(meta), cCount = builder.poolAt(meta + 1);
						for (j in 0...cCount) {
							var c = catchTable[cStart + j];
							if (canBreakBuilderLoop(builder, c.stmtsStart, c.stmtsCount))
								return true;
						}
					}
				case SDefer:
					if (canBreakBuilderLoop(builder, builder.stmtArg0At(id), builder.stmtArg1At(id)))
						return true;
				case SSwitch:
					var meta = builder.stmtArg1At(id);
					var caseTable = builder.switchCasesTable();
					if (caseTable != null) {
						var cStart = builder.poolAt(meta), cCount = builder.poolAt(meta + 1);
						for (j in 0...cCount) {
							var sc = caseTable[cStart + j];
							if (canBreakBuilderLoop(builder, sc.stmtsStart, sc.stmtsCount))
								return true;
						}
					}
					if (canBreakBuilderLoop(builder, builder.poolAt(meta + 2), builder.poolAt(meta + 3)))
						return true;
				default:
			}
		}
		return false;
	}

	static function alwaysTerminatesBody(body:TypedBody, start:Int, count:Int,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool, loopExit:Bool, complete:Bool,
			countTry:Bool = true):Bool {
		for (i in 0...count) {
			var id:TypedStmtId = body.poolAt(start + i);
			switch body.stmtKindAt(id) {
				case SReturn | SReturnVoid | SThrow:
					return true;
				case SBreak | SContinue if (loopExit):
					return true;
				case SExpression:
					var exprId:TypedExprId = body.stmtArg0At(id);
					if (body.types[body.exprTypeAt(exprId)].match(TNever))
						return true;
				case SIf:
					var condId:TypedExprId = body.stmtArg0At(id);
					var meta = body.stmtArg1At(id);
					var thenStart = body.poolAt(meta), thenCount = body.poolAt(meta + 1);
					var elseStart = body.poolAt(meta + 2), elseCount = body.poolAt(meta + 3);
					var isTrueLit = body.exprKindAt(condId) == KBoolLiteral && body.exprArg0At(condId) != 0;
					if ((complete || loopExit) && isTrueLit) {
						if (alwaysTerminatesBody(body, thenStart, thenCount, exhaustive, loopExit, complete, countTry))
							return true;
					} else if (elseCount > 0
						&& alwaysTerminatesBody(body, thenStart, thenCount, exhaustive, loopExit, complete, countTry)
						&& alwaysTerminatesBody(body, elseStart, elseCount, exhaustive, loopExit, complete, countTry))
						return true;
				case SDoWhile:
					if (alwaysTerminatesBody(body, body.stmtArg1At(id), body.stmtArg2At(id), exhaustive, loopExit,
						complete, countTry))
						return true;
				case SWhile:
					var condId:TypedExprId = body.stmtArg0At(id);
					if ((loopExit || complete) && body.exprKindAt(condId) == KBoolLiteral
						&& body.exprArg0At(condId) != 0) {
						var bStart = body.stmtArg1At(id), bCount = body.stmtArg2At(id);
						var hasBreakExpr = false;
						for (e in 0...body.exprCount)
							if (body.exprKindAt(e) == KBreakExpression) {
								hasBreakExpr = true;
								break;
							}
						var infinite = hasBreakExpr ? !canBreakBodyLoopFull(body, bStart,
							bCount) : !canBreakBodyLoop(body,
							bStart, bCount);
						if (infinite)
							return true;
					}
				case STry if (countTry):
					var tryStart = body.stmtArg0At(id), tryCount = body.stmtArg1At(id);
					var meta = body.stmtArg2At(id);
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var cold = body.cold;
					var catchTable = cold == null ? null : cold.catches;
					if (cCount > 0 && catchTable != null
						&& alwaysTerminatesBody(body, tryStart, tryCount, exhaustive, loopExit, complete)) {
						var allCatches = true;
						for (c in 0...cCount) {
							var caught = catchTable[cStart + c];
							if (!alwaysTerminatesBody(body, caught.stmtsStart, caught.stmtsCount, exhaustive,
								loopExit, complete)) {
								allCatches = false;
								break;
							}
						}
						if (allCatches)
							return true;
					}
				case SSwitch:
					var subjId:TypedExprId = body.stmtArg0At(id);
					var meta = body.stmtArg1At(id);
					var hasDefault = body.stmtArg2At(id) != 0;
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var defStart = body.poolAt(meta + 2), defCount = body.poolAt(meta + 3);
					var cold = body.cold;
					var caseTable = cold == null ? null : cold.switchCases;
					var armTable = cold == null ? null : cold.switchArms;
					var allCases = true;
					if (caseTable != null)
						for (c in 0...cCount) {
							var sc = caseTable[cStart + c];
							if (!alwaysTerminatesBody(body, sc.stmtsStart, sc.stmtsCount, exhaustive, loopExit,
								complete, countTry)) {
								allCases = false;
								break;
							}
						}
					if (allCases) {
						var covered = if (hasDefault) alwaysTerminatesBody(body, defStart, defCount, exhaustive,
							loopExit, complete, countTry);
						else {
							var hasCatchAll = false;
							if (complete && caseTable != null && armTable != null)
								for (c in 0...cCount) {
									var sc = caseTable[cStart + c];
									for (a in 0...sc.armsCount) {
										var arm = armTable[sc.armsStart + a];
										if (arm.guardExpr == TypedExprId.NONE && arm.isCatchAll) {
											hasCatchAll = true;
											break;
										}
									}
									if (hasCatchAll)
										break;
								}
							if (hasCatchAll || body.exprKindAt(subjId) == KTuple)
								true;
							else {
								var decodedCases:Array<TypedSwitchCase> = [];
								if (caseTable != null)
									for (c in 0...cCount) {
										var sc = caseTable[cStart + c];
										decodedCases.push({
											arms: body.decodeSwitchArms(sc.armsStart, sc.armsCount),
											statements: []
										});
									}
								exhaustive(body.types[body.exprTypeAt(subjId)], decodedCases);
							}
						};
						if (covered)
							return true;
					}
				default:
			}
		}
		return false;
	}

	static function canBreakBodyLoopFull(body:TypedBody, start:Int, count:Int):Bool {
		var found = false;
		var visitExpr:TypedExprId->Void = _ -> {};
		var visitStmts:Int->Int->Void = (_, _) -> {};
		visitExpr = (eid:TypedExprId) -> {
			if (found)
				return;
			switch body.exprKindAt(eid) {
				case KBreakExpression: found = true;
				default: body.forEachExprChild(eid, visitExpr, visitStmts);
			}
		};
		visitStmts = (sStart:Int, sCount:Int) -> {
			for (i in 0...sCount) {
				if (found)
					return;
				var sid:TypedStmtId = body.poolAt(sStart + i);
				switch body.stmtKindAt(sid) {
					case SBreak: found = true;
					case SWhile | SDoWhile | SForIn: visitExpr(body.stmtArg0At(sid));
					default: body.forEachStmtChild(sid, visitExpr, visitStmts);
				}
			}
		};
		visitStmts(start, count);
		return found;
	}

	static function canBreakBodyLoop(body:TypedBody, start:Int, count:Int):Bool {
		for (i in 0...count) {
			var id:TypedStmtId = body.poolAt(start + i);
			switch body.stmtKindAt(id) {
				case SBreak:
					return true;
				case SIf:
					var meta = body.stmtArg1At(id);
					if (canBreakBodyLoop(body, body.poolAt(meta), body.poolAt(meta + 1))
						|| canBreakBodyLoop(body, body.poolAt(meta + 2), body.poolAt(meta + 3)))
						return true;
				case STry:
					if (canBreakBodyLoop(body, body.stmtArg0At(id), body.stmtArg1At(id)))
						return true;
					var meta = body.stmtArg2At(id);
					var cold = body.cold;
					var catchTable = cold == null ? null : cold.catches;
					if (catchTable != null) {
						var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
						for (j in 0...cCount) {
							var c = catchTable[cStart + j];
							if (canBreakBodyLoop(body, c.stmtsStart, c.stmtsCount))
								return true;
						}
					}
				case SDefer:
					if (canBreakBodyLoop(body, body.stmtArg0At(id), body.stmtArg1At(id)))
						return true;
				case SSwitch:
					var meta = body.stmtArg1At(id);
					var cold = body.cold;
					var caseTable = cold == null ? null : cold.switchCases;
					if (caseTable != null) {
						var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
						for (j in 0...cCount) {
							var sc = caseTable[cStart + j];
							if (canBreakBodyLoop(body, sc.stmtsStart, sc.stmtsCount))
								return true;
						}
					}
					if (canBreakBodyLoop(body, body.poolAt(meta + 2), body.poolAt(meta + 3)))
						return true;
				default:
			}
		}
		return false;
	}

	static function alwaysTerminates(statements:Array<TypedStatement>,
			exhaustive:(CompilerType, Array<TypedSwitchCase>) -> Bool, loopExit:Bool,
			complete:Bool, countTry:Bool = true):Bool {
		for (statement in statements)
			switch statement {
				case TReturn(_, _), TReturnVoid(_), TThrow(_, _):
					return true;
				case TBreak(_), TContinue(_) if (loopExit):
					return true;
				case TExpression(expression, _) if ((switch (expression.type) {
					case TNever: true;
					default: false;
				})): return true;
				case TIf(condition, yes, no, _):
					// A bare block always runs its body. `alwaysReturns`, the unreachable-code rule, still does not count it: dead code after
					// one has always been accepted.
					if ((complete || loopExit) && !elseCanRun(condition)) {
						if (alwaysTerminates(yes, exhaustive, loopExit, complete, countTry))
							return true;
					} else if (no.length > 0
						&& alwaysTerminates(yes, exhaustive, loopExit, complete, countTry)
						&& alwaysTerminates(no, exhaustive, loopExit, complete, countTry))
						return true;
				case TDoWhile(body, _, _):
					if (alwaysTerminates(body, exhaustive, loopExit, complete, countTry))
						return true;
				// As in Haxe, code after `while (true)` that only leaves by returning is accepted, so the unreachable-code rule
				// (`alwaysReturns`) does not count the loop; the missing-return check does.
				case TWhile(condition, body, _) if ((loopExit || complete) && isInfiniteLoop(condition, body)):
					return true;
				case TTry(tryBranch, catches, _) if (countTry):
					if (alwaysTerminates(tryBranch, exhaustive, loopExit, complete) && catches.length > 0 && [
						for (catchClause in catches)
							alwaysTerminates(catchClause.statements, exhaustive, loopExit, complete)
					].indexOf(false) < 0)
						return true;
				case TSwitch(expression, cases, defaultBranch, hasDefault, _):
					// A tuple switch without a default was typed only once its arms cover every tuple.
					var covered = hasDefault ? alwaysTerminates(defaultBranch, exhaustive, loopExit,
						complete, countTry) : (complete && hasCatchAllArm(cases)) || isTuple(expression)
						|| exhaustive(expression.type, cases);
					if (covered && [
						for (switchCase in cases)
							alwaysTerminates(switchCase.statements, exhaustive, loopExit, complete, countTry)
					].indexOf(false) < 0)
						return true;
				default:
			}
		return false;
	}

	/** An arm without a guard that matches every value: the wildcard `case _:` or a bare name `case other:`. It is the default. */
	static function hasCatchAllArm(cases:Array<TypedSwitchCase>):Bool {
		for (switchCase in cases)
			for (arm in switchCase.arms)
				if (arm.guard == null && arm.isCatchAll)
					return true;
		return false;
	}

	static function isTuple(expression:TypedExpression):Bool
		return switch expression.expression {
			case TTuple(_): true;
			default: false;
		};

	static function isTrueLiteral(expression:TypedExpression):Bool
		return switch expression.expression {
			case TBoolLiteral(value): value;
			default: false;
		};

	/**
	 * Whether a `break` of the loop whose body is `statements` can run: one of its own, as a statement or an expression,
	 * not one of a nested loop or lambda. A `continue` stays in the loop, so it is not one.
	 */
	static function canBreakCurrentLoop(statements:Array<TypedStatement>):Bool {
		var found = false;
		var visitStatements:Array<TypedStatement>->Void = _ -> {};
		function visit(child:TypedExpression):Void {
			if (found)
				return;
			switch child.expression {
				case TBreakExpression: found = true;
				case kind: TypedChildren.ofExpression(kind, visit, visitStatements);
			}
		}
		visitStatements = function(list:Array<TypedStatement>):Void {
			for (statement in list) {
				if (found)
					return;
				switch statement {
					case TBreak(_): found = true;
					// A nested loop's body breaks that loop; only its condition or iterable runs in this one.
					case TWhile(condition, _, _), TDoWhile(_, condition, _): visit(condition);
					case TForIn(_, _, iterable, _, _): visit(iterable);
					case _: TypedChildren.ofStatement(statement, visit, visitStatements);
				}
			}
		};
		visitStatements(statements);
		return found;
	}

	/**
	 * Whether `expression` holds a `break` or `continue`, as a statement or an expression, outside any lambda: one of a loop
	 * nested in it counts too, so a caller that needs certainty only learns that the expression may jump.
	 */
	public static function containsLoopJump(expression:TypedExpression):Bool {
		var found = false;
		var statements:Array<TypedStatement>->Void = _ -> {};
		function visit(child:TypedExpression):Void {
			if (found)
				return;
			switch child.expression {
				case TBreakExpression, TContinueExpression: found = true;
				case kind: TypedChildren.ofExpression(kind, visit, statements);
			}
		}
		statements = function(list:Array<TypedStatement>):Void {
			for (statement in list) {
				if (found)
					return;
				switch statement {
					case TBreak(_), TContinue(_): found = true;
					case _: TypedChildren.ofStatement(statement, visit, statements);
				}
			}
		};
		visit(expression);
		return found;
	}
}
