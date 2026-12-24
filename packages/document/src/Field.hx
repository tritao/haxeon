package std.document;

import std.expression.Expression;

/** One expression and its half-open byte range in its file. */
class Field {
	public final name:String;
	public final expression:Expression;
	public final file:SourceFile;
	public final start:Int;
	public final end:Int;
	/** The start of the name. */
	public final keyStart:Int;
	/** Whether no comment lies between the name and the expression. */
	internal final plain:Bool;

	/** The expression as written. */
	public function text():String return file.slice(start, end);

	internal function new(file:SourceFile, keyStart:Int, name:String, expression:Expression, start:Int, end:Int,
			plain:Bool) {
		this.file = file;
		this.keyStart = keyStart;
		this.name = name;
		this.expression = expression;
		this.start = start;
		this.end = end;
		this.plain = plain;
	}
}
