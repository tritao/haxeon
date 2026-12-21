package std.document;

import std.bytes.Bytes;

/** Byte offset into the input, or the replacement expression for an invalid edit. */
struct Problem {
	public final offset:Int;
	public final message:String;
	/** A one-based line and Unicode code-point column in the source that produced this problem. */
	public function describe(source:String):String {
		final bytes = Bytes.ofString(source);
		var line = 1;
		var column = 1;
		for (i in 0...offset.min(bytes.length)) {
			final c = bytes.get(i);
			if (c == 13 || c == 10) {
				if (c == 13 || i == 0 || bytes.get(i - 1) != 13) line++;
				column = 1;
			} else if ((c & 192) != 128) column++;
		}
		return 'Line $line, column $column (byte $offset): $message';
	}
}
