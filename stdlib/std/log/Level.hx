package std.log;

/** How much a record matters, least first: a logger writes the records at its level and above. */
enum Level implements Comparable {
	/** Detail for finding a fault, off unless asked for. */
	Debug;

	/** What the program is doing, in the normal course. */
	Info;

	/** Something unexpected the program carried on from. */
	Warn;

	/** A failure an operation did not recover from. */
	Error;
}
