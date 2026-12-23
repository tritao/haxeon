package build;

/**
 * Where a build's progress goes: the executor's action lines and the compiler worker's messages. Standard output by
 * default; while `capture` is in effect the lines are kept instead, so a quiet run (`haxeon run --quiet`, a script) prints
 * them only if the build fails. Either way each line also reaches `OutputCapture`'s listener, which is how `haxeon run
 * --watch` streams a rebuild's output into its events file. `haxeon run` sends the progress to standard error
 * (`onStandardError`), as standard output is the program's.
 */
class BuildOutput {
	static var captured:Null<Array<String>> = null;
	#if (target.threaded && !eval)
	/** Actions run on several threads, and each one's output arrives as it finishes. */
	static final keeping = new sys.thread.Mutex();
	#end

	/** Whether CLI status lines use ANSI colour sequences (set from the command's `--color` and terminal detection). */
	public static var color = false;

	/**
	 * Whether progress goes to standard error, leaving standard output to the program a command launches: what reads that
	 * program's output through a pipe (a client of a protocol on its standard streams) gets nothing else.
	 */
	public static var onStandardError = false;

	/** Where progress goes: the stream a build step's own standard output is forwarded to. */
	public static function progress():haxe.io.Output
		return onStandardError ? Sys.stderr() : Sys.stdout();

	public static function line(text:String):Void {
		if (!tryKeep(text)) {
			if (onStandardError)
				Sys.stderr().writeString(text + "\n");
			else
				Sys.println(text);
		}
		// Listeners (a watch's events file) get the text without the terminal's colours.
		build.execution.OutputCapture.record(stripAnsi(text) + "\n");
	}

	/** Whether lines are kept rather than printed: an external process's output then comes here too. */
	public static function capturing():Bool {
		#if (target.threaded && !eval)
		keeping.acquire();
		var active = captured != null;
		keeping.release();
		return active;
		#else
		return captured != null;
		#end
	}

	/** A line for standard error: a diagnostic or a failure. */
	public static function error(text:String):Void {
		if (!tryKeep(text)) {
			// What standard output holds goes first, so the two read in order when they share a pipe.
			Sys.stdout().flush();
			Sys.stderr().writeString(text + "\n");
		}
		// Listeners (a watch's events file) get the text without the terminal's colours.
		build.execution.OutputCapture.record(stripAnsi(text) + "\n");
	}

	static function tryKeep(text:String):Bool {
		#if (target.threaded && !eval)
		keeping.acquire();
		#end
		var lines = captured;
		if (lines != null)
			lines.push(text);
		#if (target.threaded && !eval)
		keeping.release();
		#end
		return lines != null;
	}

	/** Keeps the lines from now on instead of printing them. */
	public static function capture():Void {
		#if (target.threaded && !eval)
		keeping.acquire();
		#end
		captured = [];
		#if (target.threaded && !eval)
		keeping.release();
		#end
	}

	/** Stops keeping lines and returns those kept. */
	public static function release():Array<String> {
		#if (target.threaded && !eval)
		keeping.acquire();
		#end
		var lines = captured == null ? [] : captured;
		captured = null;
		#if (target.threaded && !eval)
		keeping.release();
		#end
		return lines;
	}

	static function stripAnsi(text:String):String {
		if (text.indexOf("\x1b[") < 0)
			return text;
		var out = new StringBuf(), i = 0, len = text.length;
		while (i < len) {
			if (StringTools.fastCodeAt(text, i) == 27 && i + 1 < len
				&& StringTools.fastCodeAt(text, i + 1) == "[".code) {
				var j = i + 2;
				while (j < len) {
					var c = StringTools.fastCodeAt(text, j);
					if ((c >= "0".code && c <= "9".code) || c == ";".code)
						j++;
					else
						break;
				}
				if (j < len && StringTools.fastCodeAt(text, j) == "m".code) {
					i = j + 1;
					continue;
				}
			}
			out.addChar(StringTools.fastCodeAt(text, i));
			i++;
		}
		return out.toString();
	}
}
