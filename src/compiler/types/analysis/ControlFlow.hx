package compiler.types.analysis;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedSwitchCase;
import compiler.types.TypedChildren;

/** Structural exit analysis for typed statement bodies. */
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
	 * a `try` is accepted with a warning, as Haxe accepts it (`BodyTyper.typeStatements`).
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
		var visitStatements:Array<TypedStatement>->Void = null;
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
		var statements:Array<TypedStatement>->Void = null;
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
