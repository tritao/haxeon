package compiler.syntax;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;

/**
 * Expressions of one body in order, as a call's arguments are written: the ids at `[start, start + length)` of `body`'s pool.
 * Typing reads each from its columns; a rule that reads an expression as syntax decodes it (`syntax`), and syntax the typer
 * builds in their place (`ofSyntax`) is encoded as a body of its own.
 */
@:nullSafety(Strict)
final class AstExprList {
	public final body:AstBody;
	public final length:Int;

	final start:Int;
	var decoded:Null<Array<AstExpression>> = null;

	public function new(body:AstBody, start:Int, length:Int) {
		this.body = body;
		this.start = start;
		this.length = length;
	}

	/** No expressions. */
	public static function empty():AstExprList
		return new AstExprList(AstBody.empty(), 0, 0);

	/** `expressions`, syntax the typer built or decoded, encoded as a body of their own. */
	public static function ofSyntax(expressions:Array<AstExpression>):AstExprList {
		if (expressions.length == 0)
			return empty();
		var span = Parser.expressionSpan(expressions[0]),
			body = AstBody.encode([Expression(ArrayLiteral(expressions, span), span)]),
			literal:AstExprId = body.stmtArg0At(body.rootStmtId(0));
		var list = new AstExprList(body, body.exprArg0At(literal), expressions.length);
		list.decoded = expressions;
		return list;
	}

	/** The id of expression `index` in `body`. */
	public inline function id(index:Int):AstExprId
		return body.poolAt(start + index);

	public inline function kind(index:Int):AstExprKind
		return body.exprKindAt(id(index));

	public inline function span(index:Int):SourceSpan
		return body.exprSpanAt(id(index));

	/** Expression `index` as syntax, decoded once. */
	public function syntax(index:Int):AstExpression
		return toSyntax()[index];

	/** Every expression as syntax, decoded once. */
	public function toSyntax():Array<AstExpression> {
		var made = decoded;
		if (made == null)
			decoded = made = body.decodeExpressions(start, length);
		return made;
	}

	/** The expressions from `from` to `to` (excluded, by default the end). */
	public function slice(from:Int, ?to:Int):AstExprList {
		var end = to == null || to > length ? length : to;
		return from >= end ? empty() : new AstExprList(body, start + from, end - from);
	}

	/** Whether any expression is of `kind`. */
	public function has(kind:AstExprKind):Bool {
		for (index in 0...length)
			if (this.kind(index) == kind)
				return true;
		return false;
	}
}
