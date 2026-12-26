package std.document;

/** A `#id` token in an expression (standalone or as the `#id` target of `#id.field`), `#` included in its half-open byte range. Quoted IDs and colors are strings, not references. */
class BlockReference {
	public final id:String;
	public final file:SourceFile;
	public final start:Int;
	public final end:Int;

	internal function new(id:String, file:SourceFile, start:Int, end:Int) {
		this.id = id;
		this.file = file;
		this.start = start;
		this.end = end;
	}
}
