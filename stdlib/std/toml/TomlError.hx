package std.toml;

/**
 * Why text is not a TOML document (`Toml.parse`), and where: `line` and `column` count from 1, the column in code
 * points.
 */
struct TomlError {
	/** What is wrong, without the position. */
	public final message:String;

	/** The line of the error, from 1. */
	public final line:Int;

	/** The column of the error, from 1, in code points. */
	public final column:Int;

	/** The error `message` at `line` and `column`. */
	public function new(message:String, line:Int, column:Int) {
		this.message = message;
		this.line = line;
		this.column = column;
	}

	/** `line L, column C: message`. */
	public function toString():String
		return 'line $line, column $column: $message';
}
