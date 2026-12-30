package cli;

import build.WorkspaceManifest.WorkspaceProject;
import compiler.core.UsageError;
import runtime.NumberText;
import std.regex.Regex;

/** What `haxeon workspace plan|build|test|check` was asked for, and which members of the workspace that selects. */
class WorkspaceOptions {
	/** The subcommands `haxeon workspace` takes. */
	public static final COMMANDS = ["plan", "build", "test", "check"];

	/** The options that take a value, as `--name VALUE` or `--name=VALUE`. */
	static final VALUED = [
		"--workspace", "--tag", "--skip-tag", "--exclude-tag", "--only", "--jobs", "-j", "--compilers", "-W",
		"--warning", "-v", "--verbosity", "--color", "--diagnostic-format"
	];

	/** `--workspace PATH`; null finds the workspace file of the current directory. */
	public var path(default, null):Null<String> = null;

	/** `--tag`: only members with at least one of these; every member when empty. */
	public final tags:Array<String> = [];

	/** `--skip-tag`, also written `--exclude-tag`: no member with any of these, whatever `tags` and `only` say. */
	public final skippedTags:Array<String> = [];

	/** `--only`: only members with one of these names; every member when empty. */
	public final only:Array<String> = [];

	/** `--jobs N`; null leaves the default (`CliBuildOptions.defaultWorkspaceJobs`). */
	public var jobs(default, null):Null<Int> = null;

	public var compilers(default, null) = 3;

	/** Whether what does not depend on a failed action still runs (`--keep-going`, the default) or not (`--fail-fast`). */
	public var keepGoing(default, null) = true;

	public var showActions(default, null) = false;
	public var noTestCache(default, null) = false;
	public var frozenFfi(default, null) = false;
	public var warningsAsErrors(default, null) = false;

	/**
	 * `-W`, `-v`, `--color` and `--diagnostic-format`, each before its value, in the order given: for `CliBuildOptions.parse`, which
	 * this class cannot call, as the help names its options (`CliHelp`).
	 */
	public final reporting:Array<String> = [];

	public static function usage():String
		return "Usage: haxeon workspace " + COMMANDS.join("|")
			+ " [--workspace PATH] [--tag TAG] [--exclude-tag TAG] [--only NAME] [--jobs N] [--compilers N] [--keep-going|--fail-fast] [--no-test-cache] [--frozen-ffi] [-W NAME=LEVEL|LEVEL] [--warnings-as-errors] [-v LEVEL] [--color WHEN] [--diagnostic-format FORMAT] [--actions]";

	public function new(arguments:Array<String>) {
		var index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++],
				parts = argument.startsWith("--") ? argument.splitOnce("=") : null,
				name = parts == null ? argument : parts.before;
			if (VALUED.indexOf(name) >= 0) {
				var value:String;
				if (parts != null)
					value = parts.after;
				else {
					if (index >= arguments.length)
						throw new UsageError('Option "$name" requires a value');
					value = arguments[index++];
				}
				take(name, value);
			} else
				switch argument {
					case "--actions": showActions = true;
					case "--no-test-cache": noTestCache = true;
					case "--frozen-ffi": frozenFfi = true;
					case "--warnings-as-errors": warningsAsErrors = true;
					case "--keep-going": keepGoing = true;
					case "--fail-fast": keepGoing = false;
					default: throw new UsageError('Unknown workspace option "$argument"');
				}
		}
	}

	function take(name:String, value:String):Void
		switch name {
			case "--workspace": path = value;
			case "--only": only.push(value);
			case "--tag": addTags(name, value, tags);
			case "--skip-tag" | "--exclude-tag": addTags(name, value, skippedTags);
			case "--compilers": compilers = count(name, value);
			case "-W" | "--warning" | "-v" | "--verbosity" | "--color" | "--diagnostic-format":
				reporting.push(name);
				reporting.push(value);
			default: jobs = count(name, value);
		}

	/** The tags of one flag: one, or several with commas between them. */
	static function addTags(name:String, value:String, into:Array<String>):Void {
		for (part in value.split(",")) {
			var tag = part.trim();
			if (tag == "")
				throw new UsageError('Option "$name" requires a tag, or tags separated by commas, not "$value"');
			if (into.indexOf(tag) < 0)
				into.push(tag);
		}
	}

	static function count(name:String, value:String):Int {
		var parsed = Regex.compile("^[0-9]+$").unwrap().isMatch(value) ? NumberText.parseIntPrefix(value) : null;
		if (parsed == null || parsed < 1)
			throw new UsageError('Option "$name" requires a positive integer');
		return parsed;
	}

	/** Whether the options choose `member`: named by `only`, with one of `tags`, and with none of `skippedTags`. */
	public function selects(member:WorkspaceProject):Bool {
		if (only.length > 0 && only.indexOf(member.name) < 0)
			return false;
		for (tag in skippedTags)
			if (member.hasTag(tag))
				return false;
		if (tags.length == 0)
			return true;
		for (tag in tags)
			if (member.hasTag(tag))
				return true;
		return false;
	}
}
