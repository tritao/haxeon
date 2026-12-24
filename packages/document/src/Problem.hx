package std.document;

import std.bytes.Bytes;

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
		final bytes = file == null ? Bytes.ofString(source) : file.bytes;
		var line = 1;
		var column = 1;
		for (i in 0...offset.min(bytes.length)) {
			final c = bytes.get(i);
			if (c == 13 || c == 10) {
				if (c == 13 || i == 0 || bytes.get(i - 1) != 13) line++;
				column = 1;
			} else if ((c & 192) != 128) column++;
		}
		final place = 'Line $line, column $column (byte $offset): $message';
		return file == null || file.path == "" ? place : file.path + ": " + place;
	}
}
