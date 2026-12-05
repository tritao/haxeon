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

	/**
	 * An option whose value is not one it takes, with what it takes (`a number of seconds, 0 or more`). `parse` takes any
	 * value; a program that checks one itself answers this.
	 */
	InvalidValue(option:String, value:String, expected:String);

	/** An option given without another it needs (`--capture-seconds` without `--capture`). `parse` does not answer it. */
	Requires(option:String, required:String);
}
