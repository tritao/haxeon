package compiler.types.analysis;

import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.AstChildren;

/** Looks through every expression of a statement list, including nested bodies and lambdas, for one that passes a test. */
class AstScan {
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
