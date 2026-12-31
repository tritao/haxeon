package std.document;

import std.document.Field.TrailingComma;
import std.expression.Expression;

/** A scoped local binding (`let name = expr`) at file top level or inside a block. */
class LetBinding {
	public final name:String;
	public final expression:Expression;
	public final file:SourceFile;
	/** Start of the expression value. */
	public final start:Int;
	/** Past-the-end byte offset of the expression value. */
	public final end:Int;
	/** Start of the `let` keyword. */
	public final letStart:Int;
	/** Start of the binding name. */
	public final nameStart:Int;
	/** Whether no comment lies between `let` and the expression. */
	internal final plain:Bool;
	internal final trailing:Array<TrailingComma>;

	/** The expression as written. */
	public function text():String return file.slice(start, end);

	/** The whole binding, from `let` to the end of the expression. */
	public function range():SourceRange return new SourceRange(file, letStart, end);

	/** The binding name. */
	public function nameRange():SourceRange return new SourceRange(file, nameStart, nameStart + name.byteLength());

	internal function new(file:SourceFile, letStart:Int, nameStart:Int, name:String, expression:Expression,
			start:Int, end:Int, plain:Bool, trailing:Array<TrailingComma>) {
		this.file = file;
		this.letStart = letStart;
		this.nameStart = nameStart;
		this.name = name;
		this.expression = expression;
		this.start = start;
		this.end = end;
		this.plain = plain;
		this.trailing = trailing;
	}
}
