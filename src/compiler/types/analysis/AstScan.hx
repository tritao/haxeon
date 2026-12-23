package compiler.types.analysis;

import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstChildren;

/** Looks through every expression of a statement list, including nested bodies and lambdas, for one that passes a test. */
class AstScan {
	/** Whether a `return` in `body` returns from the function it belongs to, walking columnar storage directly. */
	public static function returnsBody(body:AstBody):Bool {
		if (body.isEmpty())
			return false;
		return returnsColumnarBlock(body, body.rootStart, body.rootCount, false);
	}

	/** Whether a `return` of a value in `body` returns from the function it belongs to, walking columnar storage directly. */
	public static function returnsValueBody(body:AstBody):Bool {
		if (body.isEmpty())
			return false;
		return returnsColumnarBlock(body, body.rootStart, body.rootCount, true);
	}

	public static function returnsColumnarBlock(body:AstBody, start:Int, count:Int, valueOnly:Bool):Bool {
		for (i in 0...count)
			if (returnsColumnarStmt(body, body.poolAt(start + i), valueOnly))
				return true;
		return false;
	}

	public static function returnsColumnarStmt(body:AstBody, id:AstStmtId, valueOnly:Bool):Bool {
		return switch body.stmtKindAt(id) {
			case SReturn:
				true;
			case SReturnVoid:
				!valueOnly;
			case SAnnotatedStatement:
				returnsColumnarStmt(body, body.stmtArg1At(id), valueOnly);
			case SErrorStatement | SUninitializedDeclaration | SBreak | SContinue | SIncrement:
				false;
			case SVarDeclaration | SScopedDeclaration | STemporaryDeclaration | SAssignment | STemporaryAssignment:
				exprReturnsColumnar(body, body.stmtArg1At(id), valueOnly);
			case SDeclaredAssignment:
				exprReturnsColumnar(body, body.stmtArg2At(id), valueOnly);
			case SIndexAssignment:
				exprReturnsColumnar(body, body.stmtArg0At(id), valueOnly)
					|| exprReturnsColumnar(body, body.stmtArg1At(id), valueOnly)
					|| exprReturnsColumnar(body, body.stmtArg2At(id), valueOnly);
			case SFieldAssignment:
				exprReturnsColumnar(body, body.stmtArg0At(id), valueOnly)
					|| exprReturnsColumnar(body, body.stmtArg2At(id), valueOnly);
			case SThrow | SExpression:
				exprReturnsColumnar(body, body.stmtArg0At(id), valueOnly);
			case SDefer:
				returnsColumnarBlock(body, body.stmtArg0At(id), body.stmtArg1At(id), valueOnly);
			case SIf:
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0) {
					returnsColumnarBlock(body, body.stmtArg1At(id), arg2, valueOnly)
						|| exprReturnsColumnar(body, body.stmtArg0At(id), valueOnly);
				} else {
					var meta = body.stmtArg1At(id);
					returnsColumnarBlock(body, body.poolAt(meta), body.poolAt(meta + 1), valueOnly)
						|| returnsColumnarBlock(body, body.poolAt(meta + 2), body.poolAt(meta + 3), valueOnly)
						|| exprReturnsColumnar(body, body.stmtArg0At(id), valueOnly);
				}
			case SWhile | SDoWhile:
				returnsColumnarBlock(body, body.stmtArg1At(id), body.stmtArg2At(id), valueOnly)
					|| exprReturnsColumnar(body, body.stmtArg0At(id), valueOnly);
			case SForIn:
				var meta = body.stmtArg1At(id);
				returnsColumnarBlock(body, body.poolAt(meta + 4), body.poolAt(meta + 5), valueOnly)
					|| exprReturnsColumnar(body, body.stmtArg0At(id), valueOnly);
			case STry:
				if (returnsColumnarBlock(body, body.stmtArg0At(id), body.stmtArg1At(id), valueOnly))
					return true;
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							if (returnsColumnarBlock(body, c.stmtsStart, c.stmtsCount, valueOnly))
								return true;
						}
				}
				false;
			case SSwitch:
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						if (returnsColumnarBlock(body, sc.stmtsStart, sc.stmtsCount, valueOnly))
							return true;
					}
				if (returnsColumnarBlock(body, body.poolAt(meta + 2), body.poolAt(meta + 3), valueOnly))
					return true;
				if (exprReturnsColumnar(body, body.stmtArg0At(id), valueOnly))
					return true;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						for (j in 0...sc.patternsCount)
							if (exprReturnsColumnar(body, body.poolAt(sc.patternsStart + j), valueOnly))
								return true;
						if (sc.guardExpr != AstExprId.NONE && exprReturnsColumnar(body, sc.guardExpr, valueOnly))
							return true;
					}
				false;
			default:
				false;
		};
	}

	static function exprReturnsColumnar(body:AstBody, id:AstExprId, valueOnly:Bool):Bool {
		return switch body.exprKindAt(id) {
			case KLambda:
				false;
			case KBlockExpression:
				returnsColumnarBlock(body, body.exprArg0At(id), body.exprArg1At(id), valueOnly)
					|| exprReturnsColumnar(body, body.exprAuxAt(id), valueOnly);
			case KAnnotatedExpression | KCapture | KNamedArgument | KNewArray:
				exprReturnsColumnar(body, body.exprArg1At(id), valueOnly);
			case KAssignmentValue:
				returnsColumnarStmt(body, body.exprArg0At(id), valueOnly);
			case KMember | KNegate | KNot | KSpread | KThrowExpression | KPropagate | KAwait | KCast | KCheckType
				| KIsType | KSafeCast
				| KTextOf | KGenericCall | KPostfixIncrement:
				exprReturnsColumnar(body, body.exprArg0At(id), valueOnly);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual | KAnd
				| KOr | KExtractor | KRange | KIndex:
				exprReturnsColumnar(body, body.exprArg0At(id), valueOnly)
					|| exprReturnsColumnar(body, body.exprArg1At(id), valueOnly);
			case KConditional:
				exprReturnsColumnar(body, body.exprArg0At(id), valueOnly)
					|| exprReturnsColumnar(body, body.exprArg1At(id), valueOnly)
					|| exprReturnsColumnar(body, body.exprAuxAt(id), valueOnly);
			case KSwitchExpression:
				if (exprReturnsColumnar(body, body.exprArg0At(id), valueOnly))
					return true;
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							for (j in 0...sc.patternsCount)
								if (exprReturnsColumnar(body, body.poolAt(sc.patternsStart + j), valueOnly))
									return true;
							if (sc.guardExpr != AstExprId.NONE && exprReturnsColumnar(body, sc.guardExpr, valueOnly))
								return true;
							if (exprReturnsColumnar(body, sc.resultExpr, valueOnly))
								return true;
						}
				}
				var def:AstExprId = body.exprArg1At(id);
				def != AstExprId.NONE && exprReturnsColumnar(body, def, valueOnly);
			case KObjectLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					if (exprReturnsColumnar(body, body.poolAt(start + i * 3 + 1), valueOnly))
						return true;
				false;
			case KObjectInitializer | KRecordUpdate:
				if (exprReturnsColumnar(body, body.exprArg0At(id), valueOnly))
					return true;
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					if (exprReturnsColumnar(body, body.poolAt(start + i * 3 + 1), valueOnly))
						return true;
				false;
			case KArrayLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					if (exprReturnsColumnar(body, body.poolAt(start + i), valueOnly))
						return true;
				false;
			case KMapLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count) {
					var base = start + i * 3;
					if (exprReturnsColumnar(body, body.poolAt(base), valueOnly)
						|| exprReturnsColumnar(body, body.poolAt(base + 1), valueOnly))
						return true;
				}
				false;
			case KArrayComprehension:
				var meta = body.exprAuxAt(id);
				var cond:AstExprId = body.poolAt(meta + 2);
				exprReturnsColumnar(body, body.exprArg0At(id), valueOnly)
					|| (cond != AstExprId.NONE && exprReturnsColumnar(body, cond, valueOnly))
					|| exprReturnsColumnar(body, body.exprArg1At(id), valueOnly);
			case KMapComprehension:
				var meta = body.exprAuxAt(id);
				var cond:AstExprId = body.poolAt(meta + 2);
				exprReturnsColumnar(body, body.exprArg0At(id), valueOnly)
					|| (cond != AstExprId.NONE && exprReturnsColumnar(body, cond, valueOnly))
					|| exprReturnsColumnar(body, body.exprArg1At(id), valueOnly)
					|| exprReturnsColumnar(body, body.poolAt(meta + 3), valueOnly);
			case KCall:
				var aStart = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var aCount = aux >= 0 ? aux >>> 1 : body.poolAt(~aux);
				for (i in 0...aCount)
					if (exprReturnsColumnar(body, body.poolAt(aStart + i), valueOnly))
						return true;
				false;
			case KClosureCall:
				if (exprReturnsColumnar(body, body.exprArg0At(id), valueOnly))
					return true;
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					if (exprReturnsColumnar(body, body.poolAt(aStart + i), valueOnly))
						return true;
				false;
			case KMethodCall:
				if (exprReturnsColumnar(body, body.exprArg0At(id), valueOnly))
					return true;
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						if (exprReturnsColumnar(body, body.poolAt(aStart + i), valueOnly))
							return true;
				}
				false;
			case KNew:
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					if (exprReturnsColumnar(body, body.poolAt(aStart + i), valueOnly))
						return true;
				false;
			case KNewGeneric:
				var meta = body.exprArg1At(id);
				var aStart = body.poolAt(meta + 2), aCount = body.poolAt(meta + 3);
				for (i in 0...aCount)
					if (exprReturnsColumnar(body, body.poolAt(aStart + i), valueOnly))
						return true;
				false;
			default:
				false;
		};
	}
	/** Whether a `return` in these statements returns from the function they belong to; a lambda's returns are its own. */
	public static function returns(statements:Array<AstStatement>):Bool
		return returnsFrom(statements, false);

	/** Whether a `return` of a value in these statements returns from the function they belong to (`returns`). */
	public static function returnsValue(statements:Array<AstStatement>):Bool
		return returnsFrom(statements, true);

	static function returnsFrom(statements:Array<AstStatement>, valueOnly:Bool):Bool {
		for (statement in statements) {
			switch statement {
				case Return(_, _):
					return true;
				case ReturnVoid(_):
					if (!valueOnly)
						return true;
				case AnnotatedStatement(_, inner, _):
					if (returnsFrom([inner], valueOnly))
						return true;
				case If(_, yes, no, _):
					if (returnsFrom(yes, valueOnly) || returnsFrom(no, valueOnly))
						return true;
				case While(_, body, _), DoWhile(body, _, _), ForIn(_, _, _, body, _, _, _), Defer(body, _):
					if (returnsFrom(body, valueOnly))
						return true;
				case Try(tryBranch, catches, _):
					if (returnsFrom(tryBranch, valueOnly))
						return true;
					for (caught in catches)
						if (returnsFrom(caught.statements, valueOnly))
							return true;
				case Switch(_, cases, defaultBranch, _, _):
					for (entry in cases)
						if (returnsFrom(entry.statements, valueOnly))
							return true;
					if (returnsFrom(defaultBranch, valueOnly))
						return true;
				default:
			}
			for (expression in compiler.syntax.AstChildren.statementExpressions(statement))
				if (expressionReturns(expression, valueOnly))
					return true;
		}
		return false;
	}

	static function expressionReturns(expression:AstExpression, valueOnly:Bool):Bool {
		switch expression {
			case BlockExpression(statements, value, _):
				return returnsFrom(statements, valueOnly) || expressionReturns(value, valueOnly);
			case Lambda(_, _, _, _):
				return false;
			default:
		}
		for (child in compiler.syntax.AstChildren.expressions(expression))
			if (expressionReturns(child, valueOnly))
				return true;
		return false;
	}

	/** Whether a `break` in these statements leaves the loop they are the body of; breaks of nested loops are theirs. */
	public static function breaksOut(statements:Array<AstStatement>):Bool
		return jumpsOut(statements, LoopJump.Break);

	/** Whether a `continue` in these statements restarts the loop they are the body of; continues of nested loops are theirs. */
	public static function continuesOut(statements:Array<AstStatement>):Bool
		return jumpsOut(statements, LoopJump.Continue);

	static function isJump(statement:AstStatement, jump:LoopJump):Bool
		return switch statement {
			case Break(_): jump == LoopJump.Break;
			case Continue(_): jump == LoopJump.Continue;
			default: false;
		};

	static function jumpsOut(statements:Array<AstStatement>, jump:LoopJump):Bool {
		for (statement in statements) {
			if (isJump(statement, jump))
				return true;
			switch statement {
				case AnnotatedStatement(_, inner, _):
					if (jumpsOut([inner], jump))
						return true;
				case If(_, yes, no, _):
					if (jumpsOut(yes, jump) || jumpsOut(no, jump))
						return true;
				case Try(tryBranch, catches, _):
					if (jumpsOut(tryBranch, jump))
						return true;
					for (caught in catches)
						if (jumpsOut(caught.statements, jump))
							return true;
				case Switch(_, cases, defaultBranch, _, _):
					for (entry in cases)
						if (jumpsOut(entry.statements, jump))
							return true;
					if (jumpsOut(defaultBranch, jump))
						return true;
				default:
			}
		}
		// A block expression is a statement list too, and a jump can be an expression (`if (done) break else next()`); look
		// for one anywhere inside to stay on the safe side.
		return new JumpSearch(jump).inStatements(statements);
	}

	/**
	 * Whether the statements call something named `remove` or `clear`, which may take entries out of a map. A removal of
	 * `visitedKey` itself is not counted when given: it only takes out the entry the loop is already past.
	 */
	public static function mayRemoveMapEntries(statements:Array<AstStatement>, ?visitedKey:String):Bool
		return new RemovalSearch(visitedKey).inStatements(statements);

	public static function breaksOutColumnar(body:AstBody, start:Int, count:Int):Bool
		return jumpsOutColumnar(body, start, count, LoopJump.Break);

	public static function continuesOutColumnar(body:AstBody, start:Int, count:Int):Bool
		return jumpsOutColumnar(body, start, count, LoopJump.Continue);

	static function jumpsOutColumnar(body:AstBody, start:Int, count:Int, jump:LoopJump):Bool {
		for (i in 0...count) {
			var id:AstStmtId = body.poolAt(start + i);
			if (stmtJumpsOutColumnar(body, id, jump))
				return true;
		}
		return exprJumpInBlockColumnar(body, start, count, jump);
	}

	static function stmtJumpsOutColumnar(body:AstBody, id:AstStmtId, jump:LoopJump):Bool {
		return switch body.stmtKindAt(id) {
			case SBreak: jump == LoopJump.Break;
			case SContinue: jump == LoopJump.Continue;
			case SAnnotatedStatement: stmtJumpsOutColumnar(body, body.stmtArg1At(id), jump);
			case SIf:
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0)
					jumpsOutColumnar(body, body.stmtArg1At(id), arg2, jump);
				else {
					var meta = body.stmtArg1At(id);
					jumpsOutColumnar(body, body.poolAt(meta), body.poolAt(meta + 1), jump)
						|| jumpsOutColumnar(body, body.poolAt(meta + 2), body.poolAt(meta + 3), jump);
				}
			case STry:
				if (jumpsOutColumnar(body, body.stmtArg0At(id), body.stmtArg1At(id), jump))
					return true;
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							if (jumpsOutColumnar(body, c.stmtsStart, c.stmtsCount, jump))
								return true;
						}
				}
				false;
			case SSwitch:
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						if (jumpsOutColumnar(body, sc.stmtsStart, sc.stmtsCount, jump))
							return true;
					}
				jumpsOutColumnar(body, body.poolAt(meta + 2), body.poolAt(meta + 3), jump);
			default: false;
		};
	}

	static function exprJumpInBlockColumnar(body:AstBody, start:Int, count:Int, jump:LoopJump):Bool {
		for (i in 0...count)
			if (stmtHasExprJumpColumnar(body, body.poolAt(start + i), jump))
				return true;
		return false;
	}

	static function stmtHasExprJumpColumnar(body:AstBody, id:AstStmtId, jump:LoopJump):Bool {
		return switch body.stmtKindAt(id) {
			case SAnnotatedStatement: stmtHasExprJumpColumnar(body, body.stmtArg1At(id), jump);
			case SVarDeclaration | SScopedDeclaration | SAssignment | STemporaryDeclaration | STemporaryAssignment:
				exprHasJumpColumnar(body, body.stmtArg1At(id), jump);
			case SDeclaredAssignment:
				exprHasJumpColumnar(body, body.stmtArg2At(id), jump);
			case SIndexAssignment:
				exprHasJumpColumnar(body, body.stmtArg0At(id), jump)
					|| exprHasJumpColumnar(body, body.stmtArg1At(id), jump)
					|| exprHasJumpColumnar(body, body.stmtArg2At(id), jump);
			case SFieldAssignment:
				exprHasJumpColumnar(body, body.stmtArg0At(id), jump)
					|| exprHasJumpColumnar(body, body.stmtArg2At(id), jump);
			case SReturn | SThrow | SExpression:
				exprHasJumpColumnar(body, body.stmtArg0At(id), jump);
			case SDefer:
				exprJumpInBlockColumnar(body, body.stmtArg0At(id), body.stmtArg1At(id), jump);
			case STry:
				if (exprJumpInBlockColumnar(body, body.stmtArg0At(id), body.stmtArg1At(id), jump))
					return true;
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							if (exprJumpInBlockColumnar(body, c.stmtsStart, c.stmtsCount, jump))
								return true;
						}
				}
				false;
			case SIf:
				if (exprHasJumpColumnar(body, body.stmtArg0At(id), jump))
					return true;
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0)
					exprJumpInBlockColumnar(body, body.stmtArg1At(id), arg2, jump);
				else {
					var meta = body.stmtArg1At(id);
					exprJumpInBlockColumnar(body, body.poolAt(meta), body.poolAt(meta + 1), jump)
						|| exprJumpInBlockColumnar(body, body.poolAt(meta + 2), body.poolAt(meta + 3), jump);
				}
			case SWhile | SDoWhile:
				exprHasJumpColumnar(body, body.stmtArg0At(id), jump)
					|| exprJumpInBlockColumnar(body, body.stmtArg1At(id), body.stmtArg2At(id), jump);
			case SForIn:
				var meta = body.stmtArg1At(id);
				exprHasJumpColumnar(body, body.stmtArg0At(id), jump)
					|| exprJumpInBlockColumnar(body, body.poolAt(meta + 4), body.poolAt(meta + 5), jump);
			case SSwitch:
				if (exprHasJumpColumnar(body, body.stmtArg0At(id), jump))
					return true;
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						for (j in 0...sc.patternsCount)
							if (exprHasJumpColumnar(body, body.poolAt(sc.patternsStart + j), jump))
								return true;
						if (sc.guardExpr != AstExprId.NONE && exprHasJumpColumnar(body, sc.guardExpr, jump))
							return true;
						if (exprJumpInBlockColumnar(body, sc.stmtsStart, sc.stmtsCount, jump))
							return true;
					}
				exprJumpInBlockColumnar(body, body.poolAt(meta + 2), body.poolAt(meta + 3), jump);
			default: false;
		};
	}

	static function exprHasJumpColumnar(body:AstBody, eId:AstExprId, jump:LoopJump):Bool {
		return switch body.exprKindAt(eId) {
			case KBreakExpression: jump == LoopJump.Break;
			case KContinueExpression: jump == LoopJump.Continue;
			case KAnnotatedExpression | KNewArray | KCapture | KNamedArgument:
				exprHasJumpColumnar(body, body.exprArg1At(eId), jump);
			case KMember | KNegate | KNot | KPropagate | KAwait | KThrowExpression | KCast | KCheckType | KIsType
				| KSafeCast
				| KTextOf
				| KGenericCall | KPostfixIncrement | KSpread:
				exprHasJumpColumnar(body, body.exprArg0At(eId), jump);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual | KAnd
				| KOr | KRange | KIndex | KExtractor:
				exprHasJumpColumnar(body, body.exprArg0At(eId), jump)
					|| exprHasJumpColumnar(body, body.exprArg1At(eId), jump);
			case KConditional:
				exprHasJumpColumnar(body, body.exprArg0At(eId), jump)
					|| exprHasJumpColumnar(body, body.exprArg1At(eId), jump)
					|| exprHasJumpColumnar(body, body.exprAuxAt(eId), jump);
			case KBlockExpression:
				jumpsOutColumnar(body, body.exprArg0At(eId), body.exprArg1At(eId), jump)
					|| exprHasJumpColumnar(body, body.exprAuxAt(eId), jump);
			case KLambda:
				exprJumpInBlockColumnar(body, body.exprArg1At(eId), body.exprAuxAt(eId), jump);
			case KAssignmentValue:
				stmtHasExprJumpColumnar(body, body.exprArg0At(eId), jump);
			case KCall:
				var start = body.exprArg1At(eId), aux = body.exprAuxAt(eId);
				var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
				for (i in 0...count)
					if (exprHasJumpColumnar(body, body.poolAt(start + i), jump))
						return true;
				false;
			case KClosureCall:
				if (exprHasJumpColumnar(body, body.exprArg0At(eId), jump))
					return true;
				var start = body.exprArg1At(eId), count = body.exprAuxAt(eId);
				for (i in 0...count)
					if (exprHasJumpColumnar(body, body.poolAt(start + i), jump))
						return true;
				false;
			case KMethodCall:
				if (exprHasJumpColumnar(body, body.exprArg0At(eId), jump))
					return true;
				var meta = body.exprAuxAt(eId);
				if (meta >= 0) {
					var start = body.poolAt(meta), count = body.poolAt(meta + 1);
					for (i in 0...count)
						if (exprHasJumpColumnar(body, body.poolAt(start + i), jump))
							return true;
				}
				false;
			case KNew:
				var start = body.exprArg1At(eId), count = body.exprAuxAt(eId);
				for (i in 0...count)
					if (exprHasJumpColumnar(body, body.poolAt(start + i), jump))
						return true;
				false;
			case KNewGeneric:
				var meta = body.exprArg1At(eId);
				var start = body.poolAt(meta + 2), count = body.poolAt(meta + 3);
				for (i in 0...count)
					if (exprHasJumpColumnar(body, body.poolAt(start + i), jump))
						return true;
				false;
			case KArrayLiteral:
				var start = body.exprArg0At(eId), count = body.exprArg1At(eId);
				for (i in 0...count)
					if (exprHasJumpColumnar(body, body.poolAt(start + i), jump))
						return true;
				false;
			case KObjectLiteral:
				var start = body.exprArg0At(eId), count = body.exprArg1At(eId);
				for (i in 0...count)
					if (exprHasJumpColumnar(body, body.poolAt(start + i * 3 + 1), jump))
						return true;
				false;
			case KObjectInitializer | KRecordUpdate:
				if (exprHasJumpColumnar(body, body.exprArg0At(eId), jump))
					return true;
				var start = body.exprArg1At(eId), count = body.exprAuxAt(eId);
				for (i in 0...count)
					if (exprHasJumpColumnar(body, body.poolAt(start + i * 3 + 1), jump))
						return true;
				false;
			case KMapLiteral:
				var start = body.exprArg0At(eId), count = body.exprArg1At(eId);
				for (i in 0...count)
					if (exprHasJumpColumnar(body, body.poolAt(start + i * 3), jump)
						|| exprHasJumpColumnar(body, body.poolAt(start + i * 3 + 1), jump))
						return true;
				false;
			case KSwitchExpression:
				if (exprHasJumpColumnar(body, body.exprArg0At(eId), jump))
					return true;
				var meta = body.exprAuxAt(eId);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							for (j in 0...sc.patternsCount)
								if (exprHasJumpColumnar(body, body.poolAt(sc.patternsStart + j), jump))
									return true;
							if (sc.guardExpr != AstExprId.NONE && exprHasJumpColumnar(body, sc.guardExpr, jump))
								return true;
							if (exprHasJumpColumnar(body, sc.resultExpr, jump))
								return true;
						}
				}
				var def:AstExprId = body.exprArg1At(eId);
				def != AstExprId.NONE && exprHasJumpColumnar(body, def, jump);
			case KArrayComprehension:
				var meta = body.exprAuxAt(eId);
				var cond:AstExprId = body.poolAt(meta + 2);
				exprHasJumpColumnar(body, body.exprArg0At(eId), jump)
					|| (cond != AstExprId.NONE && exprHasJumpColumnar(body, cond, jump))
					|| exprHasJumpColumnar(body, body.exprArg1At(eId), jump);
			case KMapComprehension:
				var meta = body.exprAuxAt(eId);
				var cond:AstExprId = body.poolAt(meta + 2);
				exprHasJumpColumnar(body, body.exprArg0At(eId), jump)
					|| (cond != AstExprId.NONE && exprHasJumpColumnar(body, cond, jump))
					|| exprHasJumpColumnar(body, body.exprArg1At(eId), jump)
					|| exprHasJumpColumnar(body, body.poolAt(meta + 3), jump);
			default: false;
		};
	}

	public static function mayRemoveMapEntriesColumnar(body:AstBody, start:Int, count:Int, extraExprId:AstExprId,
			?visitedKey:String):Bool {
		if (blockMayRemoveMapEntriesColumnar(body, start, count, visitedKey))
			return true;
		return extraExprId != AstExprId.NONE && exprMayRemoveMapEntriesColumnar(body, extraExprId, visitedKey);
	}

	static function blockMayRemoveMapEntriesColumnar(body:AstBody, start:Int, count:Int,
			visitedKey:Null<String>):Bool {
		for (i in 0...count)
			if (stmtMayRemoveMapEntriesColumnar(body, body.poolAt(start + i), visitedKey))
				return true;
		return false;
	}

	static function stmtMayRemoveMapEntriesColumnar(body:AstBody, id:AstStmtId, visitedKey:Null<String>):Bool {
		return switch body.stmtKindAt(id) {
			case SAnnotatedStatement: stmtMayRemoveMapEntriesColumnar(body, body.stmtArg1At(id), visitedKey);
			case SVarDeclaration | SScopedDeclaration | SAssignment | STemporaryDeclaration | STemporaryAssignment:
				exprMayRemoveMapEntriesColumnar(body, body.stmtArg1At(id), visitedKey);
			case SDeclaredAssignment:
				exprMayRemoveMapEntriesColumnar(body, body.stmtArg2At(id), visitedKey);
			case SIndexAssignment:
				exprMayRemoveMapEntriesColumnar(body, body.stmtArg0At(id), visitedKey)
					|| exprMayRemoveMapEntriesColumnar(body, body.stmtArg1At(id), visitedKey)
					|| exprMayRemoveMapEntriesColumnar(body, body.stmtArg2At(id), visitedKey);
			case SFieldAssignment:
				exprMayRemoveMapEntriesColumnar(body, body.stmtArg0At(id), visitedKey)
					|| exprMayRemoveMapEntriesColumnar(body, body.stmtArg2At(id), visitedKey);
			case SReturn | SThrow | SExpression:
				exprMayRemoveMapEntriesColumnar(body, body.stmtArg0At(id), visitedKey);
			case SDefer:
				blockMayRemoveMapEntriesColumnar(body, body.stmtArg0At(id), body.stmtArg1At(id), visitedKey);
			case STry:
				if (blockMayRemoveMapEntriesColumnar(body, body.stmtArg0At(id), body.stmtArg1At(id), visitedKey))
					return true;
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							if (blockMayRemoveMapEntriesColumnar(body, c.stmtsStart, c.stmtsCount, visitedKey))
								return true;
						}
				}
				false;
			case SIf:
				if (exprMayRemoveMapEntriesColumnar(body, body.stmtArg0At(id), visitedKey))
					return true;
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0)
					blockMayRemoveMapEntriesColumnar(body, body.stmtArg1At(id), arg2, visitedKey);
				else {
					var meta = body.stmtArg1At(id);
					blockMayRemoveMapEntriesColumnar(body, body.poolAt(meta), body.poolAt(meta + 1), visitedKey)
						|| blockMayRemoveMapEntriesColumnar(body, body.poolAt(meta + 2), body.poolAt(meta + 3),
						visitedKey);
				}
			case SWhile | SDoWhile:
				exprMayRemoveMapEntriesColumnar(body, body.stmtArg0At(id), visitedKey)
					|| blockMayRemoveMapEntriesColumnar(body, body.stmtArg1At(id), body.stmtArg2At(id), visitedKey);
			case SForIn:
				var meta = body.stmtArg1At(id);
				exprMayRemoveMapEntriesColumnar(body, body.stmtArg0At(id), visitedKey)
					|| blockMayRemoveMapEntriesColumnar(body, body.poolAt(meta + 4), body.poolAt(meta + 5), visitedKey);
			case SSwitch:
				if (exprMayRemoveMapEntriesColumnar(body, body.stmtArg0At(id), visitedKey))
					return true;
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						for (j in 0...sc.patternsCount)
							if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(sc.patternsStart + j), visitedKey))
								return true;
						if (sc.guardExpr != AstExprId.NONE
							&& exprMayRemoveMapEntriesColumnar(body, sc.guardExpr, visitedKey))
							return true;
						if (blockMayRemoveMapEntriesColumnar(body, sc.stmtsStart, sc.stmtsCount, visitedKey))
							return true;
					}
				blockMayRemoveMapEntriesColumnar(body, body.poolAt(meta + 2), body.poolAt(meta + 3), visitedKey);
			default: false;
		};
	}

	static function exprMayRemoveMapEntriesColumnar(body:AstBody, eId:AstExprId, visitedKey:Null<String>):Bool {
		return switch body.exprKindAt(eId) {
			case KMethodCall:
				var name = body.strings[body.exprArg1At(eId)];
				if (name == "clear")
					return true;
				var meta = body.exprAuxAt(eId);
				if (name == "remove"
					&& (meta < 0 || !isOnlyKeyColumnar(body, body.poolAt(meta), body.poolAt(meta + 1), visitedKey)))
					return true;
				if (exprMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), visitedKey))
					return true;
				if (meta >= 0) {
					var start = body.poolAt(meta), count = body.poolAt(meta + 1);
					for (i in 0...count)
						if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(start + i), visitedKey))
							return true;
				}
				false;
			case KCall:
				var name = body.strings[body.exprArg0At(eId)];
				var start = body.exprArg1At(eId), aux = body.exprAuxAt(eId);
				var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
				if (StringTools.endsWith(name, ".clear"))
					return true;
				if (StringTools.endsWith(name, ".remove") && !isOnlyKeyColumnar(body, start, count, visitedKey))
					return true;
				for (i in 0...count)
					if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(start + i), visitedKey))
						return true;
				false;
			case KAnnotatedExpression | KNewArray | KCapture | KNamedArgument:
				exprMayRemoveMapEntriesColumnar(body, body.exprArg1At(eId), visitedKey);
			case KMember | KNegate | KNot | KPropagate | KAwait | KThrowExpression | KCast | KCheckType | KIsType
				| KSafeCast
				| KTextOf
				| KGenericCall | KPostfixIncrement | KSpread:
				exprMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), visitedKey);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual | KAnd
				| KOr | KRange | KIndex | KExtractor:
				exprMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), visitedKey)
					|| exprMayRemoveMapEntriesColumnar(body, body.exprArg1At(eId), visitedKey);
			case KConditional:
				exprMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), visitedKey)
					|| exprMayRemoveMapEntriesColumnar(body, body.exprArg1At(eId), visitedKey)
					|| exprMayRemoveMapEntriesColumnar(body, body.exprAuxAt(eId), visitedKey);
			case KBlockExpression:
				blockMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), body.exprArg1At(eId), visitedKey)
					|| exprMayRemoveMapEntriesColumnar(body, body.exprAuxAt(eId), visitedKey);
			case KLambda:
				blockMayRemoveMapEntriesColumnar(body, body.exprArg1At(eId), body.exprAuxAt(eId), visitedKey);
			case KAssignmentValue:
				stmtMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), visitedKey);
			case KClosureCall:
				if (exprMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), visitedKey))
					return true;
				var start = body.exprArg1At(eId), count = body.exprAuxAt(eId);
				for (i in 0...count)
					if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(start + i), visitedKey))
						return true;
				false;
			case KNew:
				var start = body.exprArg1At(eId), count = body.exprAuxAt(eId);
				for (i in 0...count)
					if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(start + i), visitedKey))
						return true;
				false;
			case KNewGeneric:
				var meta = body.exprArg1At(eId);
				var start = body.poolAt(meta + 2), count = body.poolAt(meta + 3);
				for (i in 0...count)
					if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(start + i), visitedKey))
						return true;
				false;
			case KArrayLiteral:
				var start = body.exprArg0At(eId), count = body.exprArg1At(eId);
				for (i in 0...count)
					if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(start + i), visitedKey))
						return true;
				false;
			case KObjectLiteral:
				var start = body.exprArg0At(eId), count = body.exprArg1At(eId);
				for (i in 0...count)
					if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(start + i * 3 + 1), visitedKey))
						return true;
				false;
			case KObjectInitializer | KRecordUpdate:
				if (exprMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), visitedKey))
					return true;
				var start = body.exprArg1At(eId), count = body.exprAuxAt(eId);
				for (i in 0...count)
					if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(start + i * 3 + 1), visitedKey))
						return true;
				false;
			case KMapLiteral:
				var start = body.exprArg0At(eId), count = body.exprArg1At(eId);
				for (i in 0...count)
					if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(start + i * 3), visitedKey)
						|| exprMayRemoveMapEntriesColumnar(body, body.poolAt(start + i * 3 + 1), visitedKey))
						return true;
				false;
			case KSwitchExpression:
				if (exprMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), visitedKey))
					return true;
				var meta = body.exprAuxAt(eId);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							for (j in 0...sc.patternsCount)
								if (exprMayRemoveMapEntriesColumnar(body, body.poolAt(sc.patternsStart + j),
									visitedKey))
									return true;
							if (sc.guardExpr != AstExprId.NONE
								&& exprMayRemoveMapEntriesColumnar(body, sc.guardExpr, visitedKey))
								return true;
							if (exprMayRemoveMapEntriesColumnar(body, sc.resultExpr, visitedKey))
								return true;
						}
				}
				var def:AstExprId = body.exprArg1At(eId);
				def != AstExprId.NONE && exprMayRemoveMapEntriesColumnar(body, def, visitedKey);
			case KArrayComprehension:
				var meta = body.exprAuxAt(eId);
				var cond:AstExprId = body.poolAt(meta + 2);
				exprMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), visitedKey)
					|| (cond != AstExprId.NONE && exprMayRemoveMapEntriesColumnar(body, cond, visitedKey))
					|| exprMayRemoveMapEntriesColumnar(body, body.exprArg1At(eId), visitedKey);
			case KMapComprehension:
				var meta = body.exprAuxAt(eId);
				var cond:AstExprId = body.poolAt(meta + 2);
				exprMayRemoveMapEntriesColumnar(body, body.exprArg0At(eId), visitedKey)
					|| (cond != AstExprId.NONE && exprMayRemoveMapEntriesColumnar(body, cond, visitedKey))
					|| exprMayRemoveMapEntriesColumnar(body, body.exprArg1At(eId), visitedKey)
					|| exprMayRemoveMapEntriesColumnar(body, body.poolAt(meta + 3), visitedKey);
			default: false;
		};
	}

	static inline function isOnlyKeyColumnar(body:AstBody, argStart:Int, argCount:Int, visitedKey:Null<String>):Bool {
		if (visitedKey == null || argCount != 1)
			return false;
		var a0:AstExprId = body.poolAt(argStart);
		return body.exprKindAt(a0) == KVariable && body.strings[body.exprArg0At(a0)] == visitedKey;
	}
}

/** The loop jump `AstScan.jumpsOut` looks for. */
private enum abstract LoopJump(Int) {
	var Break;
	var Continue;
}

/**
 * A search of a statement list, nested bodies and lambdas included, for an expression that passes `test`, which each search
 * overrides. It walks the children through `AstChildren`'s visitor rather than its arrays, which every node of a scanned
 * body would allocate, and stops testing once an expression has passed.
 */
private class ExpressionSearch implements AstChildVisitor {
	var found = false;

	function test(expression:AstExpression):Bool
		return false;

	public function inStatements(statements:Array<AstStatement>):Bool {
		for (statement in statements)
			if (inStatement(statement))
				return true;
		return false;
	}

	function inStatement(statement:AstStatement):Bool {
		AstChildren.visitStatement(statement, this);
		if (found)
			return true;
		return switch statement {
			case AnnotatedStatement(_, inner, _): inStatement(inner);
			case If(_, yes, no, _): inStatements(yes) || inStatements(no);
			case While(_, body, _), DoWhile(body, _, _), ForIn(_, _, _, body, _, _, _): inStatements(body);
			case Defer(body, _): inStatements(body);
			case Try(tryBranch, catches, _):
				if (inStatements(tryBranch))
					return true;
				for (caught in catches)
					if (inStatements(caught.statements))
						return true;
				false;
			case Switch(_, cases, defaultBranch, _, _):
				for (entry in cases)
					if (inStatements(entry.statements))
						return true;
				inStatements(defaultBranch);
			default: false;
		};
	}

	public function visitChild(child:AstExpression):Void
		if (!found && inExpression(child))
			found = true;

	function inExpression(expression:AstExpression):Bool {
		if (test(expression))
			return true;
		switch expression {
			case BlockExpression(statements, value, _):
				return inStatements(statements) || inExpression(value);
			case Lambda(_, body, _, _):
				return inStatements(body);
			default:
		}
		AstChildren.visit(expression, this);
		return found;
	}
}

/** `AstScan.jumpsOut`'s search of expressions: a jump written as one, or in a block expression's statements. */
private class JumpSearch extends ExpressionSearch {
	final jump:LoopJump;

	public function new(jump:LoopJump)
		this.jump = jump;

	override function test(expression:AstExpression):Bool
		return switch expression {
			case BreakExpression(_): jump == LoopJump.Break;
			case ContinueExpression(_): jump == LoopJump.Continue;
			case BlockExpression(inner, _, _): jump == LoopJump.Break
				? AstScan.breaksOut(inner) : AstScan.continuesOut(inner);
			default: false;
		};
}

/** `AstScan.mayRemoveMapEntries`'s search: a call of `remove` or `clear`, other than a removal of `visitedKey` alone. */
private class RemovalSearch extends ExpressionSearch {
	final visitedKey:Null<String>;

	public function new(visitedKey:Null<String>)
		this.visitedKey = visitedKey;

	override function test(expression:AstExpression):Bool
		return switch expression {
			case MethodCall(_, name, arguments, _): name == "remove" ? !isOnlyKey(arguments) : name == "clear";
			case Call(name, arguments, _):
				StringTools.endsWith(name, ".remove") ? !isOnlyKey(arguments) : StringTools.endsWith(name, ".clear");
			default: false;
		};

	function isOnlyKey(arguments:Array<AstExpression>):Bool {
		if (visitedKey == null || arguments.length != 1)
			return false;
		return switch arguments[0] {
			case Variable(name, _): name == visitedKey;
			default: false;
		};
	}
}
