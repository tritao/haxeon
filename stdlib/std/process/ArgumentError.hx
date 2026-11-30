package std.process;

/** Why command-line arguments do not fit what an `ArgumentParser` declares. */
enum ArgumentError {
	/** `--help` or `-h` was given: the caller prints `help()`. */
	HelpRequested;

	/** An option or flag nobody declared, as written. */
	Unknown(argument:String);

	/** An option given without its value. */
	MissingValue(option:String);

	/** A flag given a value (`--verbose=yes`). */
	UnexpectedValue(flag:String);

	/** A positional argument declared but not given. */
	MissingPositional(name:String);

	/** An argument past every declared positional one. */
	Extra(argument:String);
}
