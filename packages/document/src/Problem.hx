package std.document;

/** What is wrong with a source, or with the replacement expression of an invalid edit, and the bytes it is about. */
struct Problem {
	public final offset:Int;
	public final message:String;
	/** Byte length of the offending token, zero where something is missing. */
	public final length:Int = 0;
	/** The file `offset` is in, when known. */
	public final file:Null<SourceFile> = null;

	/** A one-based line and Unicode code-point column, in the problem's own file when it is known, otherwise in `source`. */
	public function describe(source:String):String {
		final at = (file ?? new SourceFile("", source)).position(offset);
		final place = 'Line ${at.line}, column ${at.column} (byte $offset): $message';
		return file == null || file.path == "" ? place : file.path + ": " + place;
	}
}
