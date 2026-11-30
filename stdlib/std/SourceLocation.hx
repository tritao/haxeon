package std;

/**
 * Where in the source a call was written, which the compiler fills in for an optional argument of this type that the call
 * leaves out: `function check(condition:Bool, ?location:SourceLocation)`. `trace` and `std.test`'s expectations take one.
 */
typedef SourceLocation = {
	/** The source file, as the build names it. */
	final fileName:String;

	/** The line, counted from 1. */
	final lineNumber:Int;

	/** The class or module the call is in. */
	final className:String;

	/** The function or method the call is in. */
	final methodName:String;
}
