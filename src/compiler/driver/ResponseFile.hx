package compiler.driver;

import compiler.core.DiskFiles;
import compiler.core.UsageError;
import std.fs.TempDir;

/**
 * `@FILE`: arguments read from a file, for a command line longer than the system starts a process with (32767 characters on
 * Windows). The file is UTF-8 and holds one argument a line, as `--sources-file` and a `.hxml` file do: the whole line is the
 * argument, so spaces, quotes and backslashes stand for themselves and nothing is escaped. Empty lines are skipped, lines may
 * end in CRLF, and an `@` line in the file is an argument like any other. Haxeon writes the file for the compiler and the tools
 * it starts (`launch`); the command line reads it without the compiler, which it does not link.
 */
class ResponseFile {
	static inline final PREFIX = "@";

	/**
	 * The command-line length from which `launch` writes a file. Far below Windows's limit, which quoting can bring a command
	 * line to at half its length, and which also counts the program's path.
	 */
	public static inline final THRESHOLD = 4000;

	/** `arguments` with each `@FILE` replaced by the arguments FILE holds. */
	public static function expand(arguments:Array<String>):Array<String> {
		var result:Array<String> = [];
		for (argument in arguments) {
			if (!argument.startsWith(PREFIX)) {
				result.push(argument);
				continue;
			}
			var path = argument.removePrefix(PREFIX);
			if (path.isEmpty() || !DiskFiles.exists(path) || DiskFiles.isDirectory(path))
				throw new UsageError('Response file not found: "$path"');
			for (line in DiskFiles.readText(path).split("\n")) {
				if (line.endsWith("\r"))
					line = line.removeSuffix("\r");
				if (!line.isEmpty())
					result.push(line);
			}
		}
		return result;
	}

	/**
	 * Calls `start` with the arguments to start a process with: `arguments` as they are when they are short, else `@FILE` of a
	 * temporary file that holds them, which is removed when `start` returns or throws. The process must have read it by then.
	 */
	public static function launch(arguments:Array<String>, start:(Array<String>) -> Int):Int {
		var length = 0;
		for (argument in arguments)
			// A separating space and two quotes.
			length += argument.byteLength() + 3;
		if (length <= THRESHOLD)
			return start(arguments);
		for (argument in arguments)
			if (argument.contains("\n") || argument.contains("\r"))
				throw new UsageError('An argument with a line break cannot be written to a response file: "$argument"');
		var directory = switch TempDir.create("haxeon-args-") {
			case Ok(created): created;
			case Err(error): throw new UsageError("Could not make a directory for a response file: "
				+ error.describe());
		};
		defer directory.dispose();
		var file = directory.path.join("arguments.rsp").toString();
		DiskFiles.writeText(file, arguments.join("\n") + "\n");
		return start([PREFIX + file]);
	}
}
