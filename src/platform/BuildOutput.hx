package platform;

import std.io.Stdio;
import std.io.Writer;
import std.text.StringBuilder;
import std.thread.Mutex;

/**
 * Where a build's progress goes: the executor's action lines and the compiler worker's messages. Standard output by
 * default; while `capture` is in effect the lines are kept instead, so a quiet run (`haxeon run --quiet`, a script) prints
 * them only if the build fails. Either way each line also reaches `OutputCapture`'s listener, which is how `haxeon run
 * --watch` streams a rebuild's output into its events file. `haxeon run` sends the progress to standard error
 * (`onStandardError`), as standard output is the program's.
 */
class BuildOutput {
	static var captured:Null<Array<String>> = null;
	/** Actions run on several threads, and each one's output arrives as it finishes. */
	static final keeping = new Mutex();

	/** The failed actions of the last execution, for the command's closing summary (`takeFailures`). */
	static var failures:Array<String> = [];

	/** Whether CLI status lines use ANSI colour sequences (set from the command's `--color` and terminal detection). */
	public static var color = false;

	/**
	 * Whether progress goes to standard error, leaving standard output to the program a command launches: what reads that
	 * program's output through a pipe (a client of a protocol on its standard streams) gets nothing else.
	 */
	public static var onStandardError = false;

	/** Where progress goes: the stream a build step's own standard output is forwarded to. */
	public static function progress():Writer
		return onStandardError ? Stdio.stderr() : Stdio.stdout();

	public static function line(text:String):Void {
		if (!tryKeep(text)) {
			if (onStandardError)
				Console.writeError(text + "\n");
			else
				println(text);
		}
		// Listeners (a watch's events file) get the text without the terminal's colours.
		OutputCapture.record(stripAnsi(text) + "\n");
	}

	/** Whether lines are kept rather than printed: an external process's output then comes here too. */
	public static function capturing():Bool {
		keeping.acquire();
		var active = captured != null;
		keeping.release();
		return active;
	}

	/** A line for standard error: a diagnostic or a failure. */
	public static function error(text:String):Void {
		if (!tryKeep(text)) {
			// What standard output holds goes first, so the two read in order when they share a pipe.
			Console.flush();
			Console.writeError(text + "\n");
		}
		// Listeners (a watch's events file) get the text without the terminal's colours.
		OutputCapture.record(stripAnsi(text) + "\n");
	}

	/** A failed build action's line: printed as an error, and kept to be said again when the command ends. */
	public static function failure(text:String):Void {
		keeping.acquire();
		failures.push(text);
		keeping.release();
		error(text);
	}

	/** The lines `failure` printed since the last call, which forgets them. */
	public static function takeFailures():Array<String> {
		keeping.acquire();
		var taken = failures;
		failures = [];
		keeping.release();
		return taken;
	}

	static function tryKeep(text:String):Bool {
		keeping.acquire();
		var lines = captured;
		if (lines != null)
			lines.push(text);
		keeping.release();
		return lines != null;
	}

	/** Keeps the lines from now on instead of printing them. */
	public static function capture():Void {
		keeping.acquire();
		captured = [];
		keeping.release();
	}

	/** Stops keeping lines and returns those kept. */
	public static function release():Array<String> {
		keeping.acquire();
		var lines = captured == null ? [] : captured;
		captured = null;
		keeping.release();
		return lines;
	}

	static function stripAnsi(text:String):String {
		if (!text.contains("\x1b["))
			return text;
		// Escape sequences are ASCII: the text between them is kept whole, `kept` being where its next part starts.
		var out = new StringBuilder(), i = 0, kept = 0, len = text.byteLength();
		while (i < len) {
			if (text.utf8Bytes().get(i) == 27 && i + 1 < len && text.utf8Bytes().get(i + 1) == "[".code) {
				var j = i + 2;
				while (j < len) {
					var c = text.utf8Bytes().get(j);
					if ((c >= "0".code && c <= "9".code) || c == ";".code)
						j++;
					else
						break;
				}
				if (j < len && text.utf8Bytes().get(j) == "m".code) {
					out.append(text.utf8Bytes().slice(kept, i));
					i = kept = j + 1;
					continue;
				}
			}
			i++;
		}
		out.append(text.utf8Bytes().slice(kept, len));
		return out.toString();
	}
}
