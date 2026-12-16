package std.regex;

import std.regex.PatternParser.PatternNode;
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
	  `\t \n \r \f \v \xhh \x{h...} \uhhhh \u{h...}` and any escaped punctuation; Unicode properties `\p{...}` (a general
	  category or group of them, as `Lu` or `Letter`, a script, as `Greek`, or `Any`), `\pL` for a one-letter name, and
	  `\P{...}` or `\p{^...}` for the rest.
	- **Anchors:** `^` and `$` (the text's start and end, or each line's with `(?m)`), `\A` and `\z` (the text's always),
	  `\b` and `\B` (a word boundary and its absence).
	- **Groups:** `(...)` captures, `(?<name>...)` captures under a name, `(?:...)` groups without capturing, `a|b`
	  alternates.
	- **Repetition:** `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}`, each greedy, or lazy with a `?` after it.
	- **Flags:** `(?i)` ignores case (Unicode simple case folding, as RE2's: `k` matches `K` and the Kelvin sign), `(?m)`
	  makes `^` and `$` match at lines, `(?s)` lets `.` match a line
	  feed; `(?-i)` turns one off, and `(?i:...)` sets them for a group only.

	Backreferences, lookahead and lookbehind need backtracking, so the engine refuses them (`RegexError.Unsupported`).
**/
class Regex {
	/** The pattern the expression was compiled from. */
	public final pattern:String;

	final program:Program;
	final names:Map<String, Int>;
	final node:PatternNode;

	/** The automata a search runs before the Pike VM, each built when first needed (`Dfa`). */
	var leftmost:Null<Dfa> = null;

	var whole:Null<Dfa> = null;
	var backward:Null<Dfa> = null;

	/** Whether the reversed pattern passes the limit of instructions, so no backward automaton can be built. */
	var noBackward = false;

	function new(pattern:String, program:Program, names:Map<String, Int>, node:PatternNode) {
		this.pattern = pattern;
		this.program = program;
		this.names = names;
		this.node = node;
	}

	/** `pattern` compiled, or why it cannot be. */
	public static function compile(pattern:String):Result<Regex, RegexError> {
		var parsed = switch PatternParser.parse(pattern) {
			case Ok(value): value;
			case Err(error): return Err(error);
		};
		var program = Program.compile(parsed.node, parsed.groups);
		return program == null ? Err(TooLarge) : Ok(new Regex(pattern, program, parsed.names, parsed.node));
	}

	/** How many capturing groups the pattern has. */
	public function groupCount():Int
		return (program.slotCount >> 1) - 1;

	/** Whether the pattern matches anywhere in `text`. */
	public function isMatch(text:String):Bool {
		var end = Storage.end(text), found = leftmostDfa().forward(text, 0, end, false, true);
		return found == Dfa.GAVE_UP ? program.search(program.threads(), text, 0, end, false, false, true)
			!= null : found >= 0;
	}

	/** Whether the pattern matches the whole of `text`, from its start to its end. */
	public function matchesWhole(text:String):Bool {
		var end = Storage.end(text),
			automaton = whole ?? (whole = new Dfa(program, true, false)),
			found = automaton.forward(text, 0, end, true, false);
		return found == Dfa.GAVE_UP ? program.search(program.threads(), text, 0, end, true, true, true) != null : found
			== end;
	}

	/** The first match in `text` that starts at `from` (the start by default) or later; null when there is none. */
	public function find(text:String, ?from:TextIndex):Null<Match> {
		var slots = searchSlots(null, text, from == null ? 0 : boundary(text, from), Storage.end(text));
		return slots == null ? null : new Match(text, slots, names);
	}

	/**
		Every match in `text`, from its start, none overlapping. After an empty match the search goes on one code point
		later, so `a*` in `"baa"` matches `""`, `"aa"` and `""`.
	**/
	public function findAll(text:String):Array<Match> {
		var matches:Array<Match> = [],
			offset = 0,
			end = Storage.end(text),
			threads:Null<SearchThreads> = program.slotCount > 2 ? program.threads() : null;
		while (offset <= end) {
			var slots = searchSlots(threads, text, offset, end);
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
					throw new Exception("a `${` in the replacement is never closed");
				result.append(match.named(Storage.slice(template, at + 1, close)) ?? "");
				offset = close + 1;
			} else
				throw new Exception("a `$` in the replacement is followed by neither a group nor `$`");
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
		which its anchors see as its end; null when there is none. For `EReg`, which matches in part of a text, too.

		The forward automaton finds where the match ends, the backward one where it starts, and the Pike VM, run only from
		that start, its groups; it searches alone when an automaton gives up. `threads` are the Pike VM's, made when
		needed when null.
	**/
	internal function searchSlots(threads:Null<SearchThreads>, text:String, start:Int, end:Int):Null<Array<Int>> {
		var ends = leftmostDfa().forward(text, start, end, false, false);
		if (ends == Dfa.NONE)
			return null;
		var automaton = ends < 0 ? null : backwardDfa(),
			starts = automaton == null ? Dfa.GAVE_UP : automaton.backward(text, ends, start, end);
		if (starts < 0)
			return program.search(threads ?? program.threads(), text, start, end, false, false, false);
		if (program.slotCount == 2)
			return [starts, ends];
		return program.search(threads ?? program.threads(), text, starts, end, true, false, false);
	}

	function leftmostDfa():Dfa
		return leftmost ?? (leftmost = new Dfa(program, false, false));

	function backwardDfa():Null<Dfa> {
		if (backward != null || noBackward)
			return backward;
		var reversed = Program.compileReversed(node);
		noBackward = reversed == null;
		return reversed == null ? null : backward = new Dfa(reversed, true, true);
	}

	static function boundary(text:String, index:TextIndex):Int {
		var offset = index.offset();
		if (!Storage.isBoundary(text, offset))
			throw new Exception("the index is outside the text or inside a code point");
		return offset;
	}
}
