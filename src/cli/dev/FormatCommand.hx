package cli.dev;

import compiler.core.Paths;
import platform.Console;
import platform.HostFiles;
import platform.ProcessStatus;
import std.text.StringBuilder;
import std.thread.Semaphore;
import std.thread.Thread;

/**
 * `haxeon dev format [--check] [--changed | --range FROM..TO]`: formats the Haxe sources of this checkout with `haxeon fmt`, after
 * `haxeon lint --fix` removes their unused imports and sorts the rest, or with `--check` reports what either would change. The
 * format-check suite runs it. The style is each project's "format" setting in its manifest; this tree uses the default (tabs, 120 columns). A
 * file that must keep its layout (a test that names its lines) says so with `@formatter:off` on its first line.
 *
 * Every `.hx` file git tracks or would add is formatted, vendored code aside; with `--changed`, only those that differ from
 * the merge base with origin/main; with `--range`, only those the commits in `FROM..TO` change, which is what the pre-push hook
 * (scripts/hooks/pre-push) checks. `--check` exits 1 when a file is not formatted, imports something it never uses or has its
 * imports out of order, and 2 when a file cannot be formatted.
 */
class FormatCommand {
	public static function run(arguments:Array<String>, home:String):Int {
		var check = false, changed = false, range:Null<String> = null, index = 0;
		while (index < arguments.length) {
			switch arguments[index] {
				case "--check":
					check = true;
				case "--changed":
					changed = true;
				case "--range" if (index + 1 < arguments.length && arguments[index + 1].contains("..")
					&& !arguments[index + 1].startsWith("..")):
					range = arguments[++index];
				case _:
					Console.writeError("Usage: haxeon dev format [--check] [--changed | --range FROM..TO]\n");
					return 2;
			}
			index++;
		}
		var relatives = range != null ? rangeSources(home, range) : changed
			? changedSources(home) : trackedSources(home),
			files = [for (relative in relatives) Paths.join([home, relative])];
		if (files.length == 0)
			return 0;
		var haxeon = Paths.join([home, "scripts", "haxeon"]);
		if (check) {
			var ordered = batched(files,
				batch -> ProcessStatus.run(haxeon, ["lint", "--only", "unused-imports,import-order"].concat(batch))),
				formatted = batched(files, batch -> ProcessStatus.run(haxeon, ["fmt", "--check"].concat(batch)));
			return formatted > ordered ? formatted : ordered;
		}
		// Imports first, so the formatter lays out what remains of them in their final order.
		var ordered = batched(files,
			batch -> quiet(haxeon, ["lint", "--fix", "--only", "unused-imports,import-order"].concat(batch)));
		return ordered != 0 ? ordered : batched(files, batch -> ProcessStatus.run(haxeon, ["fmt"].concat(batch)));
	}

	/**
	 * Runs `command` over the files a batch at a time and returns the worst status. Each file is one argument of the program,
	 * with no shell in between (`ProcessStatus.run`), but the system still bounds a program's arguments: Windows a command line
	 * to 32767 characters, Linux and macOS all of them together to ARG_MAX (1 MB or more). The whole tree's paths are longer
	 * than the first, so a batch holds at most `BATCH_CHARACTERS` of paths.
	 */
	static function batched(files:Array<String>, command:(Array<String>) -> Int):Int {
		var worst = 0, index = 0;
		while (index < files.length) {
			var end = index, characters = 0;
			while (end < files.length
				&& (end == index || characters + files[end].codePointCount() + 3 <= BATCH_CHARACTERS))
				characters += files[end++].codePointCount() + 3;
			var status = command(files.slice(index, end));
			if (status > worst)
				worst = status;
			index = end;
		}
		return worst;
	}

	/** The paths one batch passes, with a space and quotes for each: well within Windows' command line, with room for the program. */
	static inline final BATCH_CHARACTERS = 24000;

	/** Every `.hx` file git tracks or would add, outside vendored code. */
	static function trackedSources(home:String):Array<String>
		return haxeSources(home, lines(capture("git", [
			"-C",
			home,
			"ls-files",
			"--cached",
			"--others",
			"--exclude-standard"
		])));

	/** The `.hx` files that differ from the merge base with origin/main, untracked ones included. */
	static function changedSources(home:String):Array<String> {
		var base = capture("git", ["-C", home, "merge-base", "HEAD", "origin/main"]).trim();
		return haxeSources(home,
			lines(capture("git", ["-C", home, "diff", "--name-only", "--diff-filter=d", base]))
			.concat(lines(capture("git", [
				"-C",
				home,
				"ls-files",
				"--others",
				"--exclude-standard"
			]))));
	}

	/** The `.hx` files the commits in `range` (`FROM..TO`) change, deletions aside. */
	static function rangeSources(home:String, range:String):Array<String>
		return haxeSources(home, lines(capture("git", ["-C", home, "diff", "--name-only", "--diff-filter=d", range])));

	static function haxeSources(home:String, names:Array<String>):Array<String> {
		var seen:Map<String, Bool> = [], result = [];
		for (name in names)
			if (name.endsWith(".hx") && !isVendored(name) && !seen.exists(name)
				&& HostFiles.exists(Paths.join([
					home,
					name
				]))) {
				seen.set(name, true);
				result.push(name);
			}
		result.sort(Reflect.compare);
		return result;
	}

	static function isVendored(name:String):Bool
		return name.startsWith("vendor/") || name.contains("/vendor/");

	static function lines(text:String):Array<String>
		return [for (line in text.split("\n")) if (line.trim() != "") line.trim()];

	static function capture(command:String, arguments:Array<String>):String {
		var process = ProcessStatus.start(command, arguments);
		var output = ProcessStatus.readAll(ProcessStatus.output(process)).toString();
		ProcessStatus.wait(process);
		process.close();
		return output;
	}

	/** Runs `command` without showing its output unless it fails. */
	static function quiet(command:String, arguments:Array<String>):Int {
		var process = ProcessStatus.start(command, arguments), errors = new StringBuilder();
		// Both streams are drained at once, so neither fills its pipe while the other is read.
		var done = new Semaphore();
		Thread.spawn("haxeon.format.stderr", () -> {
			errors.append(ProcessStatus.readAll(ProcessStatus.errors(process)).toString());
			done.release();
		});
		var output = ProcessStatus.readAll(ProcessStatus.output(process)).toString();
		done.acquire();
		var status = ProcessStatus.wait(process);
		process.close();
		if (status != 0)
			Console.writeError(output + errors.toString());
		return status;
	}
}
