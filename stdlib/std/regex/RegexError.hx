package std.regex;

import std.text.TextIndex;

/** Why a pattern is not a regular expression `Regex.compile` can match (ADR 0012). */
enum RegexError {
	/** The pattern breaks the syntax at `at`: `message` says how. */
	Syntax(message:String, at:TextIndex);

	/**
		The pattern uses `feature` at `at`, which this engine does not match: backreferences and lookaround, which need
		backtracking, and Unicode properties, until the Unicode tables arrive.
	 **/
	Unsupported(feature:String, at:TextIndex);

	/** The pattern compiles to more than the engine's limit of instructions, usually through a large counted repetition. */
	TooLarge;
}
