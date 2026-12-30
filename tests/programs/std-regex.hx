// std.regex (ADR 0012): the syntax, leftmost-first matches, groups, flags, replacement and splitting, refusals by name,
// non-ASCII text, and a pattern that makes a backtracking engine take exponential time, matched here in linear time.
import std.Exception;
import std.regex.Regex;
import std.regex.RegexError;

function compiled(pattern:String):Regex
	return switch Regex.compile(pattern) {
		case Ok(regex): regex;
		case Err(error): throw new Exception('$pattern: $error');
	}

function first(pattern:String, text:String):Null<String> {
	var found = compiled(pattern).find(text);
	return found == null ? null : found.value();
}

function refused(pattern:String, feature:String):Bool
	return switch Regex.compile(pattern) {
		case Err(Unsupported(name, _)): name == feature;
		default: false;
	}

function invalid(pattern:String):Bool
	return switch Regex.compile(pattern) {
		case Err(Syntax(_, _)): true;
		default: false;
	}

function main():Int {
	if (first("b+", "abbbc") != "bbb" || first("b+?", "abbbc") != "b" || first("x", "abc") != null)
		return 1;
	// Leftmost first: the earlier alternative wins at the same start, and the leftmost start wins over a longer match.
	if (first("a|ab", "ab") != "a" || first("ab|a", "ab") != "ab" || first("b|abc", "abc") != "abc")
		return 2;
	if (first("[a-c]+", "xxcabz") != "cab" || first("[^a-c]+", "abxyc") != "xy" || first("\\d{2,3}", "a12345") != "123"
		|| first("\\w+", "  hello_1!") != "hello_1" || first("\\s+", "a \t\nb") != " \t\n"
		|| first("a{2}", "aaa") != "aa")
		return 3;
	if (first("^b", "ab") != null || first("(?m)^b", "a\nb") != "b" || first("a$", "a\nb") != null
		|| first("(?m)a$", "a\nb") != "a" || first("\\bcat\\b", "concat cat") != "cat"
		|| first("\\Bcat", "concat") != "cat")
		return 4;
	if (first("(?i)hello", "Say HeLLo") != "HeLLo" || first("(?i:a)b", "AB") != null || first("(?i:a)b", "Ab") != "Ab"
		|| first("a.c", "a\nc") != null || first("(?s)a.c", "a\nc") != "a\nc")
		return 5;
	var date = compiled("(?<year>\\d{4})-(?<month>\\d{2})(-(\\d{2}))?").find("on 2026-12 then");
	if (date == null || date.value() != "2026-12" || date.named("year") != "2026" || date.group(2) != "12"
		|| date.group(3) != null || date.groupCount() != 4 || date.groupStart(3) != null)
		return 6;
	var words = compiled("\\w+");
	if (words.findAll("one two  three").map(match -> match.value()).join("|") != "one|two|three")
		return 7;
	if (compiled("a*").findAll("baa").map(match -> match.value()).join("|") != "|aa|")
		return 8;
	if (compiled("(\\w+)@(\\w+)").replace("me@home, you@work", "$2:$1") != "home:me, work:you"
		|| compiled("(?<n>\\d)").replace("a1b2", "[${n}$$]") != "a[1$]b[2$]"
		|| compiled("\\d").replaceWith("a1b22", match -> '<${match.value()}>') != "a<1>b<2><2>"
		|| compiled("x").replace("abc", "y") != "abc")
		return 9;
	if (compiled(",").split("a,b,,c").join("|") != "a|b||c" || compiled(",").split("abc").join("|") != "abc")
		return 10;
	if (!compiled("a|ab").matchesWhole("ab") || compiled("a|ab").matchesWhole("abc") || !compiled("\\d+").isMatch("x9"))
		return 11;
	// Code points, not code units: `.` takes a whole emoji, and positions are TextIndex values.
	var emoji = compiled("é(.)b").find("xé😀b");
	if (emoji == null || emoji.group(1) != "😀" || emoji.value() != "é😀b" || "xé😀b".slice(emoji.start) != "é😀b"
		|| first("[😀-😂]+", "a😁😂b") != "😁😂" || first("\\u{1F600}", "😀") != "😀" || first("\\x41", "zA") != "A")
		return 12;
	if (!refused("(a)\\1", "a backreference") || !refused("a(?=b)", "lookahead") || !refused("(?<!a)b", "lookbehind")
		|| !refused("a++", "a possessive quantifier")
		|| !refused("[[:alpha:]]", "a POSIX class"))
		return 13;
	if (!invalid("(a") || !invalid("a)") || !invalid("[a") || !invalid("*a") || !invalid("a{3,2}") || !invalid("\\q")
		|| !invalid("(?<1a>x)"))
		return 14;
	// `{` that starts no count is literal, as in PCRE.
	if (first("a{,2}", "a{,2}") != "a{,2}" || first("x{", "x{") != "x{")
		return 15;
	// (a+)+b against a long run of a's takes a backtracking engine 2^n steps; here it is one pass.
	var long = "a".repeat(5000);
	if (compiled("(a+)+b").isMatch(long) || !compiled("(a|aa)*c").isMatch(long + "c"))
		return 16;
	// The automaton for "an a sixteen from the end" needs a state per pattern of the last sixteen letters, more than it
	// keeps: it drops its states, and then leaves the search to the Pike VM, with the same answer.
	var letters = new std.text.StringBuilder(), seed = 7;
	for (_ in 0...20000) {
		seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
		letters.append((seed >> 16) % 2 == 0 ? "a" : "b");
	}
	var text = letters.toString(), wide = compiled("[ab]*a[ab]{15}"), found = wide.find(text);
	if (found == null || text.slice(text.startIndex(), found.start) != "" || found.value().byteLength() < 16
		|| found.value().utf8Bytes().get(found.value().byteLength() - 16) != "a".code || !wide.isMatch(text)
		|| !wide.matchesWhole(found.value()))
		return 17;
	// Unicode properties: categories and their groups by any name, scripts, negation, and case folding beyond ASCII.
	if (first("\\p{Lu}+", "abcÉÀBdef") != "ÉÀB" || first("\\pN+", "x٣4²y") != "٣4²"
		|| first("\\p{Greek}+", "aαβγb") != "αβγ"
		|| first("\\P{L}+", "ab12, cd") != "12, " || first("\\p{^Letter}+", "ab-1c") != "-1"
		|| first("[\\p{Nd}\\p{Lu}]+", "aA9Bb") != "A9B" || first("\\p{any}", "😀") != "😀")
		return 19;
	if (first("(?i)straße", "STRAẞE") != "STRAẞE" || first("(?i)σ+", "ΣσςΣ") != "ΣσςΣ" || first("(?i)k", "K") != "K"
		|| first("(?i)[à-å]+", "ÀÅ") != "ÀÅ" || first("(?i)\\p{Lu}+", "abC") != "abC")
		return 20;
	if (!invalid("\\p{NoSuchProperty}") || !invalid("\\p{L"))
		return 21;
	// Groups come from the Pike VM run over the match the automata found.
	var dated = compiled("(\\d+)-(\\d+)").find("on 2026-12 and 2027-01");
	if (dated == null || dated.group(1) != "2026" || dated.group(2) != "12"
		|| "on 2026-12 and 2027-01".slice("on 2026-12 and 2027-01".startIndex(), dated.start) != "on ")
		return 18;
	return 42;
}
