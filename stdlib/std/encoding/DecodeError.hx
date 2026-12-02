package std.encoding;

import std.text.TextIndex;

/** Why text is not what a decoder reads (`Base64.decode`, `Url.decodeComponent`). */
enum DecodeError {
	/** The character at `at`, an index into the text decoded, cannot be where it is. */
	Invalid(at:TextIndex);

	/** The text ends where more of it was needed: a Base64 text one character past a group of four. */
	Truncated;

	/** The bytes the text stands for are not UTF-8, where text was decoded. */
	NotUtf8;
}
