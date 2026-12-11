package compiler.syntax;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.AstBody.AstExprId;

/**
 * One expression of a body as written, as an assignment's value is: typing reads it from its columns, a rule that reads it as
 * syntax decodes it (`syntax`), and syntax the typer builds in its place (`ofSyntax`) is encoded as a body of its own.
 */
@:nullSafety(Strict)
final class AstExprRef {
	public final body:AstBody;
	public final id:AstExprId;

	var decoded:Null<AstExpression> = null;

	public function new(body:AstBody, id:AstExprId) {
		this.body = body;
		this.id = id;
	}

	/** `expression`, syntax the typer built or decoded, encoded as a body of its own. */
	public static function ofSyntax(expression:AstExpression):AstExprRef {
		var body = AstBody.encode([Expression(expression, Parser.expressionSpan(expression))]);
		var ref = new AstExprRef(body, body.stmtArg0At(body.rootStmtId(0)));
		ref.decoded = expression;
		return ref;
	}

	public inline function span():SourceSpan
		return body.exprSpanAt(id);

	/** The expression as syntax, decoded once. */
	public function syntax():AstExpression {
		var made = decoded;
		if (made == null)
			decoded = made = body.decodeExpression(id);
		return made;
	}
}
