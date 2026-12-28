package std.process;

/**
 * An argument quoted for the command line of the system's shell, for output that has to be redirected by one. A command that needs
 * no shell runs without quoting (`Command`).
 */
class ShellQuote {
	/** `value` as one word of a POSIX shell, in single quotes, whatever it holds. */
	public static function posix(value:String):String
		return "'" + value.replace("'", "'\\''") + "'";

	/** `value` as one word of `cmd.exe`, in double quotes. */
	public static function windows(value:String):String
		return '"' + value.replace('"', '\\"') + '"';
}
