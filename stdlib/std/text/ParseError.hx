package std.text;

/** Why text is not a number (`Int.parse`, `Int64.parse`, `Float.parse`). */
enum ParseError {
	/** The text is empty. */
	Empty;

	/** The character at `at`, an index into the text read, cannot be where it is in a number. */
	Invalid(at:TextIndex);

	/** The number is too large or too small for the type. */
	OutOfRange;
}
