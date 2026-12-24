package std.document;

/** A one-based line and Unicode code-point column. */
struct SourcePosition {
	public final line:Int;
	public final column:Int;
}

/** Half-open bytes of a file, and where a person finds them. */
struct SourceRange {
	public final file:SourceFile;
	public final start:Int;
	public final end:Int;

	public function from():SourcePosition return file.position(start);

	/** The position after the last character. */
	public function to():SourcePosition return file.position(end);

	/** `catalog/walls.hxon:3:5`, or `3:5` in a main document parsed without a path. */
	public function describe():String {
		final at = from();
		return (file.path == "" ? "" : file.path + ":") + '${at.line}:${at.column}';
	}
}
