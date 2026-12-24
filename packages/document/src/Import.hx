package std.document;

/** An `import "relative/path.hxon"` directive and its half-open byte range. */
class Import {
	/** The path as written, relative to the importing file. */
	public final target:String;
	public final file:SourceFile;
	public final start:Int;
	public final end:Int;
	internal final targetStart:Int;
	internal final plain:Bool;

	internal function new(target:String, file:SourceFile, start:Int, targetStart:Int, end:Int, plain:Bool) {
		this.target = target;
		this.file = file;
		this.start = start;
		this.targetStart = targetStart;
		this.end = end;
		this.plain = plain;
	}
}
