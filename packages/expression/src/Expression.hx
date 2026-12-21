package std.expression;

/** Unevaluated syntax. Number spellings survive without floating point conversion. */
enum Expression {
	Decimal(spelling:String, suffix:String);
	Text(value:String);
	Boolean(value:Bool);
	Nil;
	Path(parts:Array<String>);
	Items(values:Array<Expression>);
	Record(fields:Map<String, Expression>);
	Call(name:String, arguments:Array<Expression>);
	Negative(operand:Expression);
	Binary(op:String, left:Expression, right:Expression);
}
