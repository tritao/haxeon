import std.regex.Program.SearchThreads;
import std.regex.Regex;
import std.text.Storage;
import std.text.StringBuilder;
import std.text.Utf16;

private typedef ERegMatch = {
	final pos:Int;
	final len:Int;
}

/**
 * A regular expression, written `~/pattern/options` or made with `new EReg`, matched by `std.regex` on every target (ADR
 * 0012): in time linear in the text, with that engine's syntax, so a pattern with a backreference or lookaround throws. It
 * remembers its last match, which `matched` and the others read. With the `g` option, `replace`, `split` and `map` act on
 * every match, not the first. Positions count UTF-16 code units, as in Haxe (`std.text.Utf16`).
 */
@:noWarning("throw-non-exception")
class EReg {
	final regex:Regex;
	final threads:SearchThreads;
	final global:Bool;
	var last:String = "";

	/** The last match's capture slots, as storage offsets into `last`; null when there is none. */
	var slots:Null<Array<Int>> = null;

	/**
	 * A position in `last` and its storage offset, not after the last match: what `matchSub` and `matchedPos` count on from,
	 * so going through a text match by match takes time linear in it.
	 */
	var knownPosition:Int = 0;

	var knownOffset:Int = 0;

	/**
	 * A regular expression of `pattern` with `options`: `i` ignores case, `m` makes `^` and `$` match at each line, `s`
	 * lets `.` match a newline, `g` makes `replace`, `split` and `map` global, and `u` is accepted, as matching is by code
	 * point always. Throws for another option or a pattern `std.regex` refuses.
	 */
	public function new(pattern:String, options:String) {
		global = options.contains("g");
		var flags = "";
		for (code in options.codePoints()) {
			var option = String.fromCharCode(code);
			if (!"gismu".contains(option))
				throw new Exception('Unsupported regular-expression option "$option"');
			if (option != "g" && option != "u")
				flags += option;
		}
		regex = switch Regex.compile(flags == "" ? pattern : '(?$flags)$pattern') {
			case Ok(value): value;
			case Err(error): throw new Exception('Invalid regular expression "$pattern": $error');
		}
		threads = regex.threads();
	}

	/** Whether the expression matches somewhere in `value`, remembered for `matched` and the others. */
	public function match(value:String):Bool
		return matchSub(value, 0);

	/**
	 * Whether the expression matches in the `length` characters of `value` from `position` (the rest of it when
	 * `length` is negative). Positions the match reports are in `value`, which ends, for its anchors, where the part does.
	 */
	public function matchSub(value:String, position:Int, length:Int = -1):Bool {
		if (position < 0)
			return remember(value, null);
		if (last != value || position < knownPosition)
			know(0, 0);
		var start = Utf16.offsetOfUnits(value, position, knownPosition, knownOffset);
		if (start == Storage.end(value)
			&& position > Utf16.unitsOfOffset(value, start, knownPosition, knownOffset))
			return remember(value, null);
		var end = length < 0 ? Storage.end(value) : Utf16.offsetOfUnits(value, position + length, position, start);
		last = value;
		know(position, start);
		return remember(value, search(value, start, end));
	}

	/**
	 * The text of capture group `group` in the last match (0 for the whole match), or "" when the group took no part.
	 * Throws when there is no match, or no such group.
	 */
	public function matched(group:Int):String {
		var found = matchSlots();
		if (group < 0 || group * 2 >= found.length)
			throw new Exception('The regular expression has no group $group');
		return found[group * 2] < 0 ? "" : Storage.slice(last, found[group * 2], found[group * 2 + 1]);
	}

	/** The text before the last match. Throws when there is no match. */
	public function matchedLeft():String
		return Storage.slice(last, 0, matchSlots()[0]);

	/** The text after the last match. Throws when there is no match. */
	public function matchedRight():String
		return Storage.slice(last, matchSlots()[1], Storage.end(last));

	/** Where the last match is in the string: its position and length. Throws when there is no match. */
	public function matchedPos():ERegMatch {
		var found = matchSlots(),
			position = Utf16.unitsOfOffset(last, found[0], knownPosition, knownOffset);
		know(position, found[0]);
		return {pos: position, len: Utf16.unitsOfOffset(last, found[1], position, found[0]) - position};
	}

	/** How many groups the last match has, the whole match counted. Throws when there is no match. */
	public function matchedNum():Int
		return matchSlots().length >> 1;

	/**
	 * `value` with the first match replaced by `replacement`, or every match with `g`. In `replacement`, `$1` to `$9`
	 * stand for a group and `$$` for `$`.
	 */
	public function replace(value:String, replacement:String):String {
		var output = new StringBuilder(), offset = 0, end = Storage.end(value);
		while (offset <= end) {
			var found = search(value, offset, end);
			if (!remember(value, found) || found == null)
				break;
			output.append(Storage.slice(value, offset, found[0]));
			output.append(expandReplacement(replacement));
			var next = found[1];
			if (!global) {
				offset = next;
				break;
			}
			// An empty match where the search began: keep the code point after it and search on past it.
			if (next == found[0] && next == offset) {
				if (next >= end) {
					offset = end;
					break;
				}
				var advanced = Storage.next(value, next);
				output.append(Storage.slice(value, next, advanced));
				next = advanced;
			}
			offset = next;
		}
		output.append(Storage.slice(value, offset, end));
		return output.toString();
	}

	/** `value` split at the first match, or at every match with `g`, without the matched text. */
	public function split(value:String):Array<String> {
		var result:Array<String> = [], offset = 0, end = Storage.end(value);
		while (offset <= end) {
			var found = search(value, offset, end);
			if (!remember(value, found) || found == null)
				break;
			result.push(Storage.slice(value, offset, found[0]));
			var next = found[1];
			if (!global) {
				offset = next;
				break;
			}
			if (next == found[0] && next == offset) {
				if (next >= end)
					break;
				next = Storage.next(value, next);
			}
			offset = next;
		}
		result.push(Storage.slice(value, offset, end));
		return result;
	}

	/** Replaces each match (or only the first, without `g`) with what `f` returns for it. */
	public function map(value:String, f:EReg->String):String {
		var output = new StringBuilder(), offset = 0, end = Storage.end(value);
		while (offset < end) {
			var found = search(value, offset, end);
			if (!remember(value, found) || found == null) {
				output.append(Storage.slice(value, offset, end));
				offset = end;
				break;
			}
			output.append(Storage.slice(value, offset, found[0]));
			output.append(f(this));
			if (found[1] == found[0]) {
				var next = Storage.next(value, found[0]);
				output.append(Storage.slice(value, found[0], next));
				offset = next;
			} else
				offset = found[1];
			if (!global)
				break;
		}
		if (!global && offset < end)
			output.append(Storage.slice(value, offset, end));
		return output.toString();
	}

	function search(value:String, start:Int, end:Int):Null<Array<Int>>
		return regex.searchSlots(threads, value, start, end);

	/** Remembers `found` in `value` as the last match, answering whether there is one. */
	function remember(value:String, found:Null<Array<Int>>):Bool {
		if (found == null || found[0] < knownOffset || last != value)
			know(0, 0);
		slots = found;
		last = found == null ? "" : value;
		return found != null;
	}

	function know(position:Int, offset:Int):Void {
		knownPosition = position;
		knownOffset = offset;
	}

	function matchSlots():Array<Int> {
		var found = slots;
		if (found == null)
			throw new Exception("No regular-expression match is available");
		return found;
	}

	function expandReplacement(replacement:String):String {
		var output = new StringBuilder(), bytes = replacement.utf8Bytes(), groups = matchedNum(), start = 0, index = 0;
		while (index + 1 < bytes.length) {
			if (bytes.get(index) != "$".code) {
				index++;
				continue;
			}
			var code = bytes.get(index + 1);
			if (code == "$".code) {
				output.append(bytes.slice(start, index + 1));
			} else if (code >= "1".code && code <= "9".code && code - "0".code < groups) {
				output.append(bytes.slice(start, index));
				output.append(matched(code - "0".code));
			} else {
				index++;
				continue;
			}
			index += 2;
			start = index;
		}
		output.append(bytes.drop(start));
		return output.toString();
	}

	/** `value` with each character that is special in a pattern escaped, so the expression matches it literally. */
	public static function escape(value:String):String {
		var output = new StringBuilder();
		for (code in value.codePoints()) {
			if ("\\^$.*+?()[]{}|".contains(String.fromCharCode(code)))
				output.append("\\");
			output.appendChar(code);
		}
		return output.toString();
	}
}
