package std.encoding;

/** Why text is not what a decoder reads (`Base64.decode`, `Url.decodeComponent`). */
enum DecodeError {
	/** The character at `position` cannot be where it is. */
	Invalid(position:Int);

	/** The text ends where more of it was needed: a Base64 text one character past a group of four. */
	Truncated;

	/** The bytes the text stands for are not UTF-8, where text was decoded. */
	NotUtf8;
}
