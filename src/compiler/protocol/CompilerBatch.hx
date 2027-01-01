package compiler.protocol;

import compiler.core.UsageError;
import runtime.NumberText;

/** One compile a batch file lists: where its output goes, and the compiler's command-line arguments. */
typedef BatchRequest = {
	/** The file that gets what the compile prints; empty for the process's own output. */
	final log:String;

	final arguments:Array<String>;
}

/**
 * The file of compiles `compiler.driver.CompilerMain.BATCH` and `SHARED` name: for each its log, its count of arguments, and the
 * arguments, a line each. The command line writes it without the compiler, which it does not link.
 */
class CompilerBatch {
	/**
	 * `--shared-batch FILE`: a `CompilerMain.BATCH` whose requests describe the packages of one workspace (`--api-json`), answered by
	 * one compiler where that gives each what its own would (`compiler.driver.SharedChecks`). Each request has a log;
	 * `FILE.status` gets the status of each, a line each in the file's order, and the process fails when one of them failed.
	 */
	public static inline final SHARED = "--shared-batch";

	/** The requests `text`, of the file `path`, lists. */
	public static function parse(path:String, text:String):Array<BatchRequest> {
		var lines = text.split("\n"), next = 0, requests:Array<BatchRequest> = [];
		// The file ends with a line break, after which `split` gives one empty string.
		while (next + 1 < lines.length) {
			var count = NumberText.parseIntPrefix(lines[next + 1]);
			if (count == null || next + 2 + count > lines.length)
				throw new UsageError('$path: a request without its count of arguments, or with fewer arguments than its count');
			requests.push({log: lines[next], arguments: lines.slice(next + 2, next + 2 + count)});
			next += 2 + count;
		}
		return requests;
	}

	/** The text of a file listing `requests`. */
	public static function text(requests:Array<BatchRequest>):String
		return [
			for (request in requests)
				[request.log, '${request.arguments.length}'].concat(request.arguments).join("\n") + "\n"
		].join("");
}
