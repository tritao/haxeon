package std.regex;

import std.text.Storage;
import std.text.TextIndex;
import std.text.unicode.Unicode;

/** A pattern as a tree, case-insensitivity already folded into its sets. */
internal enum PatternNode {
	Empty;
	Literal(code:Int);

	/** Any code point; a line feed too when `dotAll`. */
	AnyCodePoint(dotAll:Bool);

	/** A code point in one of `ranges` (pairs of first and last, inclusive), or in none of them when `negated`. */
	CodePointSet(ranges:Array<Int>, negated:Bool);

	Assertion(kind:AssertionKind);
	Group(node:PatternNode, index:Int);
	Sequence(nodes:Array<PatternNode>);
	Alternation(nodes:Array<PatternNode>);

	/** `node` `min` to `max` times (`max` -1 for no limit), as many as can be when `greedy`, else as few. */
	Repetition(node:PatternNode, min:Int, max:Int, greedy:Bool);
}

internal enum abstract AssertionKind(Int) to Int {
	var TextStart = 0;
	var TextEnd = 1;
	var LineStart = 2;
	var LineEnd = 3;
	var WordBoundary = 4;
	var NotWordBoundary = 5;
}

/** The flags a pattern sets with `(?i)`, `(?m)` and `(?s)`, for the rest of the group they are in. */
private class Flags {
	public var ignoreCase = false;
	public var multiline = false;
	public var dotAll = false;

	public function new() {}

	/** The same flags, to change for a group without changing them outside it. */
	public function copy():Flags {
		var flags = new Flags();
		flags.ignoreCase = ignoreCase;
		flags.multiline = multiline;
		flags.dotAll = dotAll;
		return flags;
	}
}

/**
	Reads a pattern into a `PatternNode` tree: the syntax `Regex` documents, read one code point at a time. Anything that
	needs backtracking to match is refused here, by name, rather than matched wrongly.
**/
internal class PatternParser {
	/** The most a counted repetition may repeat, `{n}` and `{n,m}`. */
	static inline final MAX_COUNT = 1000;

	final pattern:String;
	var offset = 0;
	var groupCount = 0;
	final groupNames:Map<String, Int> = [];

	function new(pattern:String)
		this.pattern = pattern;

	/** `pattern` as a tree, with its number of capturing groups and their names. */
	public static function parse(pattern:String):Result<{node:PatternNode, groups:Int,
		names:Map<String, Int>}, RegexError> {
		var parser = new PatternParser(pattern);
		try {
			var node = parser.alternation(new Flags());
			if (parser.offset < Storage.end(pattern))
				parser.syntax(parser.peek() == ")".code ? "a `)` closes no group" : "unexpected character");
			return Ok({node: node, groups: parser.groupCount, names: parser.groupNames});
		} catch (failure:PatternFailure) {
			return Err(failure.error);
		}
	}

	function alternation(flags:Flags):PatternNode {
		var branches = [sequence(flags)];
		while (peek() == "|".code) {
			advance();
			branches.push(sequence(flags));
		}
		return branches.length == 1 ? branches[0] : Alternation(branches);
	}

	function sequence(flags:Flags):PatternNode {
		var nodes:Array<PatternNode> = [];
		while (!atEnd() && peek() != "|".code && peek() != ")".code) {
			// `(?i)` sets flags for the rest of this sequence, so it is read here rather than as an atom.
			if (flagGroupEnd(offset) == ")".code) {
				advance();
				advance();
				readFlags(flags, ")".code);
				continue;
			}
			var atomStart = offset, atom = atom(flags);
			nodes.push(quantified(atom, atomStart));
		}
		return nodes.length == 0 ? Empty : nodes.length == 1 ? nodes[0] : Sequence(nodes);
	}

	function quantified(atom:PatternNode, atomStart:Int):PatternNode {
		var node = atom;
		while (!atEnd()) {
			var start = offset, min = 0, max = -1;
			switch peek() {
				case "*".code:
					advance();
				case "+".code:
					advance();
					min = 1;
				case "?".code:
					advance();
					max = 1;
				case "{".code:
					var counts = counted();
					if (counts == null)
						return node;
					min = counts.min;
					max = counts.max;
				default:
					return node;
			}
			if (isAssertion(node) || node.match(Empty))
				syntax("nothing to repeat", start);
			var greedy = true;
			if (peek() == "?".code) {
				advance();
				greedy = false;
			} else if (peek() == "+".code)
				unsupported("a possessive quantifier");
			node = Repetition(node, min, max, greedy);
		}
		return node;
	}

	/** `{n}`, `{n,}` or `{n,m}` at the current offset, consumed; null, consuming nothing, when it is a literal `{`. */
	function counted():Null<{min:Int, max:Int}> {
		var start = offset;
		advance();
		var min = number();
		if (min == null) {
			offset = start;
			return null;
		}
		var max:Null<Int> = min;
		if (peek() == ",".code) {
			advance();
			max = peek() == "}".code ? -1 : number();
		}
		if (max == null || peek() != "}".code) {
			offset = start;
			return null;
		}
		advance();
		if (min > MAX_COUNT || max > MAX_COUNT)
			syntax('a count is above $MAX_COUNT', start);
		if (max >= 0 && max < min)
			syntax("a count's maximum is below its minimum", start);
		return {min: min, max: max};
	}

	function number():Null<Int> {
		var value = 0, digits = 0;
		while (!atEnd() && peek() >= "0".code && peek() <= "9".code) {
			if (value <= MAX_COUNT)
				value = value * 10 + (advance() - "0".code);
			else
				advance();
			digits++;
		}
		return digits == 0 ? null : value;
	}

	function atom(flags:Flags):PatternNode {
		var start = offset, code = advance();
		return switch code {
			case "(".code: group(flags, start);
			case "[".code: set(flags);
			case ".".code: AnyCodePoint(flags.dotAll);
			case "^".code: Assertion(flags.multiline ? LineStart : TextStart);
			case "$".code: Assertion(flags.multiline ? LineEnd : TextEnd);
			case "\\".code: escape(flags, false);
			case "*".code | "+".code | "?".code: syntax("nothing to repeat", start);
			default: literal(code, flags);
		}
	}

	function group(flags:Flags, start:Int):PatternNode {
		var inner = flags.copy(), index = 0;
		if (peek() == "?".code) {
			advance();
			switch peek() {
				case ":".code:
					advance();
				case "=".code | "!".code:
					unsupported("lookahead", start);
				case "<".code if (peekAt(1) == "=".code || peekAt(1) == "!".code):
					unsupported("lookbehind", start);
				case "<".code | "P".code:
					if (advance() == "P".code && advance() != "<".code)
						syntax("expected `<` after `(?P`", start);
					var name = groupName();
					if (groupNames.exists(name))
						syntax('the group name "$name" is used twice', start);
					index = ++groupCount;
					groupNames.set(name, index);
				default:
					if (flagGroupEnd(start) != ":".code)
						syntax("unknown group kind", start);
					readFlags(inner, ":".code);
			}
		} else
			index = ++groupCount;
		var node = alternation(inner);
		if (atEnd())
			syntax("a `(` is never closed", start);
		advance();
		return index > 0 ? Group(node, index) : node;
	}

	function groupName():String {
		var start = offset;
		while (!atEnd() && peek() != ">".code) {
			var at = offset;
			var code = advance();
			if (!(isWordCode(code) && !(at == start && code >= "0".code && code <= "9".code)))
				syntax("a group name is letters, digits and `_`, not starting with a digit", at);
		}
		if (atEnd() || offset == start)
			syntax("a group name is empty or not closed with `>`", start);
		var name = Storage.slice(pattern, start, offset);
		advance();
		return name;
	}

	/**
		Whether the text at `at` is a flag group: `)` for `(?ims-ims)`, which sets flags for the rest of its sequence, `:` for
		`(?ims-ims:`, which opens a group with them; -1 when it is neither.
	**/
	function flagGroupEnd(at:Int):Int {
		if (at + 2 > Storage.end(pattern) || !Storage.matchesAt(pattern, "(?", at, 2))
			return -1;
		var position = at + 2;
		while (position < Storage.end(pattern)) {
			var code = Storage.codePointAt(pattern, position);
			if (code == ")".code || code == ":".code)
				return position > at + 2 ? code : -1;
			if (code != "i".code && code != "m".code && code != "s".code && code != "-".code)
				return -1;
			position++;
		}
		return -1;
	}

	/** Reads flags, from the current offset up to and past `terminator`, into `flags`. */
	function readFlags(flags:Flags, terminator:Int):Void {
		var on = true;
		while (true) {
			var start = offset, code = advance();
			switch code {
				case "i".code: flags.ignoreCase = on;
				case "m".code: flags.multiline = on;
				case "s".code: flags.dotAll = on;
				case "-".code if (on): on = false;
				case ")".code if (terminator == ")".code): return;
				case ":".code if (terminator == ":".code): return;
				default: syntax("unknown flag", start);
			}
		}
	}

	function set(flags:Flags):PatternNode {
		var start = offset - 1, ranges:Array<Int> = [], negated = false;
		if (peek() == "^".code) {
			advance();
			negated = true;
		}
		var first = true;
		while (true) {
			if (atEnd())
				syntax("a `[` is never closed", start);
			var itemStart = offset, code = advance();
			if (code == "]".code && !first)
				break;
			first = false;
			var low = code;
			if (code == "\\".code) {
				switch escape(flags, true) {
					case Literal(value): low = value;
					case CodePointSet(more, false):
						for (value in more)
							ranges.push(value);
						continue;
					case CodePointSet(more, true):
						addComplement(ranges, more);
						continue;
					default: syntax("this escape is not allowed in a set", itemStart);
				}
			} else if (code == "[".code && peek() == ":".code)
				unsupported("a POSIX class", itemStart);
			if (peek() == "-".code && peekAt(1) != "]".code && peekAt(1) != -1) {
				advance();
				var highStart = offset, high = advance();
				if (high == "\\".code)
					switch escape(flags, true) {
						case Literal(value): high = value;
						default: syntax("a range ends at a class", highStart);
					}
				if (high < low)
					syntax("a range runs backward", itemStart);
				ranges.push(low);
				ranges.push(high);
			} else {
				ranges.push(low);
				ranges.push(low);
			}
		}
		return CodePointSet(flags.ignoreCase ? foldRanges(ranges) : normalize(ranges), negated);
	}

	/**
		What follows a `\`. In a set (`inSet`) `\b` is a backspace; outside, the word-boundary assertions and the text anchors
		are allowed.
	**/
	function escape(flags:Flags, inSet:Bool):PatternNode {
		var start = offset - 1;
		if (atEnd())
			syntax("a pattern cannot end with `\\`", start);
		var code = advance();
		return switch code {
			case "d".code: CodePointSet(DIGITS.copy(), false);
			case "D".code: CodePointSet(DIGITS.copy(), true);
			case "w".code: CodePointSet(WORD.copy(), false);
			case "W".code: CodePointSet(WORD.copy(), true);
			case "s".code: CodePointSet(SPACE.copy(), false);
			case "S".code: CodePointSet(SPACE.copy(), true);
			case "t".code: Literal(9);
			case "n".code: Literal(10);
			case "v".code: Literal(11);
			case "f".code: Literal(12);
			case "r".code: Literal(13);
			case "0".code: unsupported("an octal escape (write `\\x{0}`)", start);
			case "b".code if (inSet): Literal(8);
			case "b".code: Assertion(WordBoundary);
			case "B".code if (!inSet): Assertion(NotWordBoundary);
			case "A".code if (!inSet): Assertion(TextStart);
			case "z".code if (!inSet): Assertion(TextEnd);
			case "x".code: Literal(hex(peek() == "{".code ? -1 : 2, start));
			case "u".code: Literal(hex(peek() == "{".code ? -1 : 4, start));
			case "p".code | "P".code: property(flags, code == "P".code, start);
			case "k".code: unsupported("a backreference", start);
			default:
				if (code >= "1".code && code <= "9".code)
					unsupported("a backreference", start);
				if (isWordCode(code) || code > 0x7F)
					syntax("unknown escape", start);
				literal(code, flags);
		}
	}

	/**
		A Unicode property after `\p` or `\P` (`negated`): one letter (`\pL`) or a name in braces (`\p{Greek}`), which a `^`
		negates (`\p{^Greek}`). The name is `Any`, a general category or group of them (`Lu`, `Letter`), or a script
		(`Greek`, `Grek`), matched as UAX #44 matches names: case, spaces, hyphens and underscores ignored.
	**/
	function property(flags:Flags, negated:Bool, start:Int):PatternNode {
		if (atEnd())
			syntax("a Unicode property needs a name", start);
		var name:String;
		if (peek() == "{".code) {
			advance();
			if (!atEnd() && peek() == "^".code) {
				advance();
				negated = !negated;
			}
			var nameStart = offset;
			while (!atEnd() && peek() != "}".code)
				advance();
			if (atEnd())
				syntax("a `\\p{` is never closed", start);
			name = Storage.slice(pattern, nameStart, offset);
			advance();
		} else
			name = String.fromCharCode(advance());
		var ranges = Unicode.loose(name) == "any" ? [0, 0x10FFFF] : Unicode.namedCategoryRanges(name);
		if (ranges == null) {
			var script = Unicode.scriptIndex(name);
			if (script < 0)
				syntax('unknown Unicode property "$name"', start);
			ranges = Unicode.scriptRanges(script);
		}
		return CodePointSet(flags.ignoreCase ? normalize(Unicode.foldClosure(ranges)) : ranges, negated);
	}

	/** `digits` hexadecimal digits, or, for -1, digits in braces: a code point. */
	function hex(digits:Int, start:Int):Int {
		var braced = digits < 0, value = 0, count = 0;
		if (braced)
			advance();
		while (braced ? peek() != "}".code : count < digits) {
			var code = atEnd() ? -1 : advance(), digit = hexDigit(code);
			if (digit < 0)
				syntax("expected a hexadecimal code point", start);
			value = value * 16 + digit;
			// Checked as the digits come, so leading zeros are free and no count of digits overflows.
			if (value > 0x10FFFF)
				syntax("a code point is above U+10FFFF", start);
			count++;
		}
		if (braced) {
			if (count == 0)
				syntax("expected a hexadecimal code point", start);
			advance();
		}
		if (value > 0x10FFFF)
			syntax("a code point is above U+10FFFF", start);
		return value;
	}

	static function hexDigit(code:Int):Int
		return code >= "0".code && code <= "9".code ? code - "0".code : code >= "a".code && code <= "f".code ? code
			- "a".code + 10 : code >= "A".code && code <= "F".code ? code - "A".code + 10 : -1;

	/** `code`, or with `i` every code point that folds as it does (Unicode simple case folding, as RE2 folds). */
	function literal(code:Int, flags:Flags):PatternNode {
		if (!flags.ignoreCase)
			return Literal(code);
		var orbit = Unicode.caseOrbit(code);
		return orbit.length == 1 ? Literal(code) : CodePointSet(normalize([for (each in orbit) for (_ in 0...2) each]),
			false);
	}

	static final DIGITS = ["0".code, "9".code];
	static final WORD = ["0".code, "9".code, "A".code, "Z".code, "_".code, "_".code, "a".code, "z".code];
	static final SPACE = [9, 13, 32, 32];

	static function isWordCode(code:Int):Bool
		return code >= "0".code && code <= "9".code || code >= "A".code && code <= "Z".code || code >= "a".code
			&& code <= "z".code || code == "_".code;

	/** `ranges` with every code point that folds as one of theirs does, normalized. */
	static function foldRanges(ranges:Array<Int>):Array<Int>
		return normalize(Unicode.foldClosure(normalize(ranges)));

	/** `ranges` sorted, with overlapping and touching ranges merged. */
	static function normalize(ranges:Array<Int>):Array<Int> {
		var pairs = [for (index in 0...(ranges.length >> 1)) {low: ranges[index * 2], high: ranges[index * 2 + 1]}];
		pairs.sort((left, right) -> left.low - right.low);
		var result:Array<Int> = [];
		for (pair in pairs) {
			if (result.length > 0 && pair.low <= result[result.length - 1] + 1) {
				if (pair.high > result[result.length - 1])
					result[result.length - 1] = pair.high;
			} else {
				result.push(pair.low);
				result.push(pair.high);
			}
		}
		return result;
	}

	/** Adds to `ranges` every code point outside `excluded`, which is normalized. */
	static function addComplement(ranges:Array<Int>, excluded:Array<Int>):Void {
		var next = 0, index = 0;
		while (index < excluded.length) {
			if (excluded[index] > next) {
				ranges.push(next);
				ranges.push(excluded[index] - 1);
			}
			next = excluded[index + 1] + 1;
			index += 2;
		}
		if (next <= 0x10FFFF) {
			ranges.push(next);
			ranges.push(0x10FFFF);
		}
	}

	static function isAssertion(node:PatternNode):Bool
		return node.match(Assertion(_));

	inline function atEnd():Bool
		return offset >= Storage.end(pattern);

	function peek():Int
		return atEnd() ? -1 : Storage.codePointAt(pattern, offset);

	function peekAt(ahead:Int):Int {
		var at = offset;
		for (_ in 0...ahead) {
			if (at >= Storage.end(pattern))
				return -1;
			at = Storage.next(pattern, at);
		}
		return at >= Storage.end(pattern) ? -1 : Storage.codePointAt(pattern, at);
	}

	function advance():Int {
		var code = Storage.codePointAt(pattern, offset);
		offset = Storage.next(pattern, offset);
		return code;
	}

	@:noReturn function syntax(message:String, ?at:Int):Void
		throw new PatternFailure(Syntax(message, new TextIndex(at ?? offset)));

	@:noReturn function unsupported(feature:String, ?at:Int):Void
		throw new PatternFailure(Unsupported(feature, new TextIndex(at ?? offset)));
}

/** A pattern the parser cannot read, carried out of the recursion to `PatternParser.parse`. */
private class PatternFailure extends Exception {
	public final error:RegexError;

	public function new(error:RegexError) {
		super("invalid pattern");
		this.error = error;
	}
}
