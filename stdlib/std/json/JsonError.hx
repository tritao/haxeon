package std.json;

import std.text.TextIndex;

/** Why text is not JSON (`Json.parse`, `JsonReader`). */
enum JsonError {
	/** The text ended inside a value, or held no value at all. */
	UnexpectedEnd;

	/** The character at `at` cannot be where it is. */
	Unexpected(at:TextIndex);

	/** The number at `at` is too large to be a finite `Float`. */
	NumberOutOfRange(at:TextIndex);

	/** The object field `name` at `at` repeats an earlier field's name. */
	DuplicateField(name:String, at:TextIndex);

	/** An array or object at `at` nests deeper than the reader's limit. */
	TooDeep(at:TextIndex);
}
