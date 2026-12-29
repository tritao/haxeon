package haxe;

import haxe.ds.ReadOnlyArray;
import std.text.StringBuilder;

/** Quoting of command line arguments, as in Haxe's standard library. */
class SysTools {
	/** Character codes of the characters that will be escaped by `quoteWinArg(_, true)`. */
	public static final winMetaCharacters:ReadOnlyArray<Int> = [
		" ".code, "(".code, ")".code, "%".code, "!".code, "^".code, "\"".code, "<".code, ">".code, "&".code, "|".code,
		"\n".code, "\r".code, ",".code, ";".code
	];

	/** `argument` as a single command line argument on Unix: quoted, or escaped if necessary. */
	public static function quoteUnixArg(argument:String):String {
		// Based on cpython's shlex.quote().
		if (argument == "")
			return "''";
		if (unixPlain(argument))
			return argument;
		// Single quotes, with single quotes inside put into double quotes: $'b becomes '$'"'"'b'.
		return "'" + StringTools.replace(argument, "'", "'\"'\"'") + "'";
	}

	/**
	 * `argument` as a single command line argument on Windows, by the rules of
	 * http://msdn.microsoft.com/en-us/library/ms880421; with `escapeMetaCharacters`, cmd.exe's meta characters are escaped with "^".
	 */
	public static function quoteWinArg(argument:String, escapeMetaCharacters:Bool):String {
		// Unless there is no space, tab, slash, backslash or double quote and it is not empty. Based on cpython's subprocess.list2cmdline().
		if (!winPlain(argument)) {
			var result = new StringBuilder();
			var needquote = argument.indexOf(" ") != -1 || argument.indexOf("\t") != -1 || argument == ""
				|| argument.indexOf("/") > 0;
			if (needquote)
				result.append('"');
			var backslashes = new StringBuilder();
			for (i in 0...argument.length) {
				var code = StringTools.fastCodeAt(argument, i);
				if (code == "\\".code) {
					// Whether they double is known at the next character.
					backslashes.append("\\");
				} else if (code == '"'.code) {
					var run = backslashes.toString();
					result.append(run);
					result.append(run);
					backslashes = new StringBuilder();
					result.append('\\"');
				} else {
					if (backslashes.byteLength() > 0) {
						result.append(backslashes.toString());
						backslashes = new StringBuilder();
					}
					result.appendChar(code);
				}
			}
			result.append(backslashes.toString());
			if (needquote) {
				result.append(backslashes.toString());
				result.append('"');
			}
			argument = result.toString();
		}
		if (!escapeMetaCharacters)
			return argument;
		var result = new StringBuilder();
		for (i in 0...argument.length) {
			var code = StringTools.fastCodeAt(argument, i);
			if (winMetaCharacters.indexOf(code) >= 0)
				result.appendChar("^".code);
			result.appendChar(code);
		}
		return result.toString();
	}

	/** Whether every character of `argument` is one a Unix shell reads as itself: a letter, a digit or one of _@%+=:,./- */
	static function unixPlain(argument:String):Bool {
		for (i in 0...argument.length)
			switch StringTools.fastCodeAt(argument, i) {
				case "_".code, "@".code, "%".code, "+".code, "=".code, ":".code, ",".code, ".".code, "/".code, "-".code:
				case code if (code >= "a".code && code <= "z".code || code >= "A".code && code <= "Z".code
					|| code >= "0".code && code <= "9".code):
				default:
					return false;
			}
		return true;
	}

	/**
	 * Whether `argument` needs no quoting on Windows: not empty, and with no space, tab, slash, backslash or double quote,
	 * but for one slash it may start with.
	 */
	static function winPlain(argument:String):Bool {
		var start = StringTools.startsWith(argument, "/") ? 1 : 0;
		if (argument.length <= start)
			return false;
		for (i in start...argument.length)
			switch StringTools.fastCodeAt(argument, i) {
				case " ".code, "\t".code, "/".code, "\\".code, '"'.code:
					return false;
				default:
			}
		return true;
	}
}
