package std.text;

/** Why text is not a number (`Numbers.parseInt`, `Numbers.parseFloat`). */
enum ParseError {
	/** The text is empty. */
	Empty;

	/** The character at `position` cannot be where it is in a number. */
	Invalid(position:Int);

	/** The number is too large or too small for the type. */
	OutOfRange;
}
