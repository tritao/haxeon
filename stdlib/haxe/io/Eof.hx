package haxe.io;

/** Thrown by an input read past its end, such as `Sys.stdin().readLine()` after the last line. */
class Eof extends Exception {
	/** The end of an input, whose message is `"Eof"`. */
	public function new()
		super("Eof");
}
