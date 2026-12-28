package std.expression;

import std.collections.ReadonlyArray;
import std.collections.ReadonlyMap;

/** Unevaluated syntax. Number spellings survive without floating point conversion. */
enum Expression {
	Decimal(spelling:String, suffix:String);
	Text(value:String);
	Boolean(value:Bool);
	Nil;
	Path(parts:ReadonlyArray<String>);
	/** `#id`: a block named by its ID. It evaluates to the ID's text; whether the block exists is the host's to check. */
	Reference(id:String);
	/** `#id.field`: a field of the block named by `#id`. */
	ReferencePath(id:String, parts:ReadonlyArray<String>);
	Items(values:ReadonlyArray<Expression>);
	Record(fields:ReadonlyMap<String, Expression>);
	Call(name:String, arguments:ReadonlyArray<Expression>);
	Negative(operand:Expression);
	/** `!operand`, for a boolean. */
	Not(operand:Expression);
	/** Arithmetic (`+ - * /`), a comparison (`== != < <= > >=`) or logic (`&& ||`, which skip a right side that cannot matter). */
	Binary(op:String, left:Expression, right:Expression);
	/** `if (condition) then else otherwise`. Only the branch it takes is evaluated. */
	Conditional(condition:Expression, then:Expression, otherwise:Expression);

	/** Visit this expression and then every one inside it, in source order. */
	public function visit(visitor:(Expression) -> Void):Void {
		visitor(this);
		switch this {
			case Items(values) | Call(_, values): for (value in values) value.visit(visitor);
			case Record(fields): for (value in fields) value.visit(visitor);
			case Negative(operand) | Not(operand): operand.visit(visitor);
			case Binary(_, left, right):
				left.visit(visitor);
				right.visit(visitor);
			case Conditional(condition, then, otherwise):
				condition.visit(visitor);
				then.visit(visitor);
				otherwise.visit(visitor);
			case Decimal(_, _) | Text(_) | Boolean(_) | Nil | Path(_) | Reference(_) | ReferencePath(_, _):
		}
	}
}
