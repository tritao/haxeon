package std.document;
import std.expression.Expression;

/** One expression and its half-open byte range in the original document. */
class Field {
	public final name:String;
	internal final keyStart:Int;
	public final expression:Expression;
	public final start:Int;
	public final end:Int;
	internal function new(keyStart:Int, name:String, expression:Expression, start:Int, end:Int) {
		this.keyStart = keyStart;
		this.name = name;
		this.expression = expression;
		this.start = start;
		this.end = end;
	}
}
