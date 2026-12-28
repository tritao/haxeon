package portable.io;

/**
 * An argument quoted for the command line of the system's shell, for output that has to be redirected by one. A command that needs
 * no shell runs without quoting (`std.process.Command`, `platform.ProcessStatus.run`).
 */
class ShellQuote {
	/** `value` as one word of a POSIX shell, in single quotes, whatever it holds. */
	public static function posix(value:String):String
		return "'" + StringTools.replace(value, "'", "'\\''") + "'";

	/** `value` as one word of `cmd.exe`, in double quotes. */
	public static function windows(value:String):String
		return '"' + StringTools.replace(value, '"', '\\"') + '"';
}
