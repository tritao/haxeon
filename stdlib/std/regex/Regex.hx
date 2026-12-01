package std.regex;

import std.regex.Program.SearchThreads;
import std.text.Storage;
import std.text.StringBuilder;
import std.text.TextIndex;

/**
	A regular expression, matched in time proportional to the text times the pattern, never more (ADR 0012): the engine runs
	every way the pattern can match at once instead of trying them in turn, so no pattern and no text make it slow. The
	match it finds is the one a backtracking engine would find first: the leftmost, preferring greedy repetition and earlier
	alternatives.

	The syntax is the common one of Perl, PCRE and JavaScript:

	- **Characters:** a literal code point; `.` any code point but a line feed; `[abc]`, `[a-z]`, `[^...]` sets;
	  `\d`, `\w`, `\s` and their negations `\D`, `\W`, `\S` (ASCII digits, word characters and white space); escapes
	  `\t \n \r \f \v \0 \xhh \x{h...} \uhhhh \u{h...}` and any escaped punctuation.
	- **Anchors:** `^` and `$` (the text's start and end, or each line's with `(?m)`), `\A` and `\z` (the text's always),
	  `\b` and `\B` (a word boundary and its absence).
	- **Groups:** `(...)` captures, `(?<name>...)` captures under a name, `(?:...)` groups without capturing, `a|b`
	  alternates.
	- **Repetition:** `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}`, each greedy, or lazy with a `?` after it.
	- **Flags:** `(?i)` ignores case (ASCII letters), `(?m)` makes `^` and `$` match at lines, `(?s)` lets `.` match a line
	  feed; `(?-i)` turns one off, and `(?i:...)` sets them for a group only.

	Backreferences, lookahead and lookbehind need backtracking, so the engine refuses them (`RegexError.Unsupported`);
	Unicode properties (`\p{L}`) and Unicode case folding come with the Unicode tables.
**/
class Regex {
	/** The pattern the expression was compiled from. */
	public final pattern:String;

	final program:Program;
	final names:Map<String, Int>;

	function new(pattern:String, program:Program, names:Map<String, Int>) {
		this.pattern = pattern;
		this.program = program;
		this.names = names;
	}

	/** `pattern` compiled, or why it cannot be. */
	public static function compile(pattern:String):Result<Regex, RegexError> {
		var parsed = switch PatternParser.parse(pattern) {
			case Ok(value): value;
			case Err(error): return Err(error);
		};
		var program = Program.compile(parsed.node, parsed.groups);
		return program == null ? Err(TooLarge) : Ok(new Regex(pattern, program, parsed.names));
	}

	/** How many capturing groups the pattern has. */
	public function groupCount():Int
		return (program.slotCount >> 1) - 1;

	/** Whether the pattern matches anywhere in `text`. */
	public function isMatch(text:String):Bool
		return program.search(program.threads(), text, 0, Storage.end(text), false, false, true) != null;

	/** Whether the pattern matches the whole of `text`, from its start to its end. */
	public function matchesWhole(text:String):Bool
		return program.search(program.threads(), text, 0, Storage.end(text), true, true, true) != null;

	/** The first match in `text` that starts at `from` (the start by default) or later; null when there is none. */
	public function find(text:String, ?from:TextIndex):Null<Match> {
		var slots = program.search(program.threads(), text, from == null ? 0 : boundary(text, from), Storage.end(text),
			false, false,
			false);
		return slots == null ? null : new Match(text, slots, names);
	}

	/**
		Every match in `text`, from its start, none overlapping. After an empty match the search goes on one code point
		later, so `a*` in `"baa"` matches `""`, `"aa"` and `""`.
	**/
	public function findAll(text:String):Array<Match> {
		var matches:Array<Match> = [], offset = 0, end = Storage.end(text), threads = program.threads();
		while (offset <= end) {
			var slots = program.search(threads, text, offset, end, false, false, false);
			if (slots == null)
				break;
			matches.push(new Match(text, slots, names));
			offset = slots[1] > slots[0] ? slots[1] : slots[1] < end ? Storage.next(text, slots[1]) : end + 1;
		}
		return matches;
	}

	/**
		`text` with every match replaced by `replacement`, in which `$0` is the whole match, `$1` to `$99` a group's text
		(empty when it took no part), `${name}` a named group's, and `$$` a `$`. A `$` followed by anything else, or a group
		the pattern does not have, is a misuse: it throws.
	**/
	public function replace(text:String, replacement:String):String
		return replaceWith(text, match -> expand(match, replacement));

	/** `text` with every match replaced by what `replace` gives for it. */
	public function replaceWith(text:String, replace:Match->String):String {
		var matches = findAll(text);
		if (matches.length == 0)
			return text;
		var result = new StringBuilder(), last = 0;
		for (match in matches) {
			result.append(Storage.slice(text, last, match.startOffset(0)));
			result.append(replace(match));
			last = match.endOffset(0);
		}
		result.append(Storage.slice(text, last, Storage.end(text)));
		return result.toString();
	}

	/**
		`text` cut at every match, the matches left out: `,` splits `"a,b,,c"` into `"a"`, `"b"`, `""` and `"c"`. A text with
		no match is one piece; an empty match at the very start or end cuts off an empty piece there.
	**/
	public function split(text:String):Array<String> {
		var pieces:Array<String> = [], last = 0;
		for (match in findAll(text)) {
			pieces.push(Storage.slice(text, last, match.startOffset(0)));
			last = match.endOffset(0);
		}
		pieces.push(Storage.slice(text, last, Storage.end(text)));
		return pieces;
	}

	function expand(match:Match, template:String):String {
		var result = new StringBuilder(), offset = 0, end = Storage.end(template), literal = 0;
		while (offset < end) {
			if (Storage.codePointAt(template, offset) != "$".code) {
				offset = Storage.next(template, offset);
				continue;
			}
			result.append(Storage.slice(template, literal, offset));
			var at = offset + 1, code = at < end ? Storage.codePointAt(template, at) : -1;
			if (code == "$".code) {
				result.append("$");
				offset = at + 1;
			} else if (code >= "0".code && code <= "9".code) {
				var number = code - "0".code;
				at++;
				var second = at < end ? Storage.codePointAt(template, at) : -1;
				if (second >= "0".code && second <= "9".code && number * 10 + second - "0".code <= match.groupCount()) {
					number = number * 10 + second - "0".code;
					at++;
				}
				result.append(match.group(number) ?? "");
				offset = at;
			} else if (code == "{".code) {
				var close = Storage.find(template, "}", at);
				if (close < 0)
					throw new Exception("Regex.replace: a `${` in the replacement is never closed");
				result.append(match.named(Storage.slice(template, at + 1, close)) ?? "");
				offset = close + 1;
			} else
				throw new Exception("Regex.replace: a `$` in the replacement is followed by neither a group nor `$`");
			literal = offset;
		}
		result.append(Storage.slice(template, literal, end));
		return result.toString();
	}

	/** Threads for `searchSlots`, which a caller that searches again and again keeps, as `EReg` does. */
	internal function threads():SearchThreads
		return program.threads();

	/**
		The capture slots of the first match that starts at the storage offset `start` or later, in `text` cut at `end`,
		which its anchors see as its end; null when there is none. For `EReg`, which matches in part of a text.
	**/
	internal function searchSlots(threads:SearchThreads, text:String, start:Int, end:Int):Null<Array<Int>>
		return program.search(threads, text, start, end, false, false, false);

	static function boundary(text:String, index:TextIndex):Int {
		var offset = index.offset();
		if (!Storage.isBoundary(text, offset))
			throw new Exception("Regex.find: the index is outside the text or inside a code point");
		return offset;
	}
}
