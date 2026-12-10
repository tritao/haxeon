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
		if (!body.isColumnar)
			return returnsFrom(body.statements, false);
		return returnsColumnarBlock(body, body.rootStart, body.rootCount, false);
	}

	/** Whether a `return` of a value in `body` returns from the function it belongs to, walking columnar storage directly. */
	public static function returnsValueBody(body:AstBody):Bool {
		if (body.isEmpty())
			return false;
		if (!body.isColumnar)
			return returnsFrom(body.statements, true);
		return returnsColumnarBlock(body, body.rootStart, body.rootCount, true);
	}

	static function returnsColumnarBlock(body:AstBody, start:Int, count:Int, valueOnly:Bool):Bool {
		for (i in 0...count)
			if (returnsColumnarStmt(body, body.poolAt(start + i), valueOnly))
				return true;
		return false;
	}

	static function returnsColumnarStmt(body:AstBody, id:AstStmtId, valueOnly:Bool):Bool {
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
			case KMember | KNegate | KNot | KSpread | KThrowExpression | KPropagate | KCast | KCheckType | KIsType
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
