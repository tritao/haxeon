# Text

`std.text` builds text a part at a time and writes numbers as text; a number type reads itself from text (`Int.parse`), strictly, saying why when a text is not one.

```haxe
import std.text.Numbers;
import std.text.StringBuilder;

function main():Int {
	var text = new StringBuilder();
	text.append("total: ");
	text.append(Numbers.fixed(41.5, 1));
	println(text.toString());
	return switch Int.parse("42") {
		case Ok(value): value;
		case Err(_): 1;
	}
}
```

## Building text

A `StringBuilder` collects text: `append(text)`, `appendChar(code)`, `byteLength()` (UTF-8 bytes),
`utf16Length()` (UTF-16 units, for the edges that need them) and `toString()`, which leaves the builder as it was so appending can go on. On HashLink and the C backend what is
appended is copied into one growing buffer in the runtime, so the parts do not stay alive; on Wasm the parts are joined
once, when `toString` is called. Haxe's `StringBuf` is the same buffer under Haxe's names (`add`, `addChar`, `addSub`).

## Positions in text

Strings store UTF-8 on every target. A position is a `std.text.TextIndex`: a boundary between code points that only
makes sense in the string it came from.

Haxe's `length`, `charCodeAt`, `charAt`, `substr`, `substring`, `indexOf` and `lastIndexOf` count UTF-16 code units.
They are part of Haxe's API, so they compile only with `--compat=haxe` (`compat = ["haxe"]` in `haxeon.toml`). On Wasm
`length` and `charCodeAt` count from the start of the string on each call.

| Call | Answers |
| --- | --- |
| `text.startIndex()`, `text.endIndex()` | the index before the first code point, and after the last |
| `text.indexAfter(index)`, `text.indexBefore(index)` | the index one code point on, or back; past either end throws |
| `text.codePointAt(index)` | the code point that starts at `index`; at the end it throws |
| `text.find(needle, from)` | where the first `needle` at `from` (the start by default) or after it starts, or null |
| `text.findLast(needle, before)` | where the last `needle` that ends at `before` (the end by default) or earlier starts, or null |
| `text.splitOnce(delimiter)`, `text.splitOnceLast(delimiter)` | `{before, after}` around the first or last `delimiter`, or null when there is none |
| `text.contains(needle)` | whether `needle` occurs in `text`; every text contains the empty one |
| `text.slice(from, to)` | the text between two indices, `to` the end by default; `to` before `from` throws |
| `text.byteLength()`, `text.codePointCount()` | the size as UTF-8 bytes, and in code points |
| `text.utf8Bytes()`, `text.utf16Units()` | a read-only view of the UTF-8 bytes, and an iterator over UTF-16 units |
| `text.codePoints()`, `text.indices()` | an iterator of the code points, and of the index where each starts |
| `text.graphemes()` | an iterator of the user-perceived characters (Unicode's extended grapheme clusters), each as text: `"e\u{301}"` is one |

Indices compare with `index.isBefore(other)` and `index.equals(other)`. A search answers `Null<TextIndex>`, which is
checked against null before it is used.

```haxe
function main():Int {
	var text = "naïve café";
	var space = text.find(" ");
	if (space == null)
		return 1;
	println(text.slice(text.startIndex(), space)); // naïve
	return text.codePointCount() == 10 && text.byteLength() == 12 ? 0 : 1;
}
```

## Text in bytes

`std.text.StringView` is UTF-8 text read where its bytes lie: in a `String` (`text.view()`), or in `Bytes`, a
[mapped file](FILES.md#mapped-files) or an [arena](ARENAS.md), through a [`BytesView`](BYTES.md#reading-in-place). Making, slicing, trimming and comparing one copies no byte and makes no object,
so a parser or a router can run in a [`@:noGc`](ERRORS.md#e1038-allocation-in-a-nogc-function) function.

```haxe
import std.bytes.BytesView;
import std.text.StringView;

/** The length a header line such as `Content-Length: 42` gives, or -1. */
@:noGc function contentLength(line:BytesView):Int {
	var text = StringView.ofUtf8(line), colon = text.indexOfByte(":".code);
	if (colon < 0 || !text.slice(0, colon).equalsLiteral("Content-Length"))
		return -1;
	return text.slice(colon + 1, text.byteLength() - colon - 1).trim().parseInt(-1);
}
```

| Call | Answers |
| --- | --- |
| `string.view()`, `StringView.ofString(string)` | the text of a `String`, where it lies |
| `StringView.ofUtf8(bytes)`, `text.asView()` | the text a `BytesView` holds, and its bytes again |
| `byteLength()`, `isEmpty()`, `byteAt(index)`, `indexOfByte(byte)` | the size in bytes, a byte, and where the first such byte is, or -1 |
| `slice(start, length)` | part of it, in bytes; a range outside the text throws |
| `trim()`, `trimLeft()`, `trimRight()` | the text without the ASCII whitespace around it, before it or after it |
| `startsWith(view)`, `endsWith(view)`, `equals(view)` | compares it with another view |
| `startsWithLiteral(text)`, `endsWithLiteral(text)`, `equalsLiteral(text)` | compares it with a `String` |
| `parseInt(invalid)` | the `Int` the whole text is, as `Int.parse` reads it in decimal, or `invalid` |
| `parseFloat()` | the `Float` the whole text is, as `Float.parse` reads it, or NaN |
| `toString()` | a `String` to keep, the one call that allocates |

- Positions count bytes, and nothing checks that the bytes are UTF-8 or that a `slice` cuts between characters.
- It is a borrowed view ([error E1037](ERRORS.md#e1037-borrowed-view-escapes)): it stays in locals, arguments and results.
- A `String`'s view holds the `String`, so the collector keeps it. It is a borrowed view all the same. It has no `BytesView`:
  `asView()` throws, and `Bytes.ofString(text.toString())` makes a copy.
- `startsWithLiteral(string)` is `startsWith(string.view())`, and so on.
- `toString()` of the view of a whole `String` gives that `String`, and allocates nothing.

## Regular expressions

`std.regex.Regex.compile(pattern)` answers `Ok(regex)` or `Err(error)`: `Syntax(message, at)` for a pattern that is not
one, `Unsupported(feature, at)` for one that needs a feature the engine leaves out, and `TooLarge`. A regex matches in time
proportional to the text times the pattern, never more, on every target: it follows every way the pattern can match at
once instead of trying them in turn, so neither a pattern nor a text can make it slow. A regex builds an automaton for
itself as it searches, which makes later searches read each code point once; it is safe to share between threads. The match it finds is the one a
backtracking engine finds first: the leftmost, preferring greedy repetition and earlier alternatives.

The syntax is Perl's, PCRE's and JavaScript's common one: literal code points, `.`, sets `[a-z]` and `[^...]`, `\d \w \s`
and their negations (ASCII), escapes such as `\n`, `\x41` and `\u{1F600}`, anchors `^ $ \A \z \b \B`, groups `(...)`,
`(?<name>...)` and `(?:...)`, alternation `|`, repetition `* + ? {n} {n,} {n,m}` (lazy with a `?` after), and the flags
`(?i)` (Unicode case folding, as RE2's), `(?m)` and `(?s)`, for the rest of the group or as `(?i:...)` for one. Unicode
properties are `\p{...}` with a general category or group of them (`Lu`, `Letter`), a script (`Greek`) or `Any`, `\pL`
for a one-letter name, and `\P{...}` or `\p{^...}` for the rest. Backreferences and lookaround need backtracking, so
they are refused, as are octal escapes such as `\0`, which read like them (`\x{0}` is the same code point). Its
matches are checked against RE2's, on RE2's own search tests. A program that uses regular expressions carries the
Unicode tables they read, about 15 KB, decoded only when a pattern uses a property or `(?i)`.

Haxe's `EReg`, and the `~/pattern/options` literal, run on this engine too, so they take the same syntax: `$` is the end
of the text, with no final line feed passed over unless the `m` option is given. Their positions count UTF-16 code units, as
Haxe's API does.

| Call | Answers |
| --- | --- |
| `regex.isMatch(text)`, `regex.matchesWhole(text)` | whether it matches anywhere, or the whole text |
| `regex.find(text, from)` | the first `Match` at `from` (the start by default) or after it, or null |
| `regex.findAll(text)` | every match, none overlapping; after an empty match the search goes on one code point later |
| `regex.replace(text, template)` | every match replaced: `$0`, `$1` to `$99`, `${name}` for groups, `$$` for a `$` |
| `regex.replaceWith(text, match -> ...)` | every match replaced by what the function gives |
| `regex.split(text)` | the text cut at every match |

A `Match` has `start` and `end` (`TextIndex` values), `value()`, `group(number)` and `named(name)` (null for a group that
took no part), `groupStart` and `groupEnd`, and `groupCount()`.

```haxe
import std.regex.Regex;

function main():Int {
	var date = switch Regex.compile("(?<year>\\d{4})-(?<month>\\d{2})") {
		case Ok(regex): regex;
		case Err(_): return 1;
	}
	var found = date.find("due 2026-12, paid");
	if (found == null || found.named("year") != "2026")
		return 1;
	println(date.replace("2026-12 and 2027-01", "${month}/${year}")); // 12/2026 and 01/2027
	return 0;
}
```

## Numbers from text

| Call | Answers |
| --- | --- |
| `Int.parse(text, radix = 10)` | the `Int` the whole text is: an optional sign, then digits of the radix (2 to 36, letters of either case past 9) |
| `Int64.parse(text, radix = 10)` | the `Int64` the whole text is, read as `Int.parse` reads an `Int` |
| `Float.parse(text)` | the `Float` the whole text is: digits with an optional `.` and fraction, an optional exponent, or `inf`, `infinity` or `nan` |

Each answers a `Result`. Its `ParseError` says why the text is not a number: `Empty`, `Invalid(at)` for the first
character that cannot be where it is (a space, a trailing unit as in `"2.5px"`), or `OutOfRange` for a value beyond the
type's range or too large to be finite. `at` is a `TextIndex` into the text read, as every position is:
`text.slice(text.startIndex(), at).codePointCount()` is its column. Haxe's `Std.parseInt` and `Std.parseFloat` stay lenient: they read the number a
text starts with, after spaces, and answer null or NaN when there is none.

## Numbers as text

`Numbers.fixed(value, digits)` writes `value` with exactly `digits` digits after the point (0 to 20), rounded to the
nearest with halves away from zero: `fixed(2.5, 0)` is `"3"`, `fixed(0.5, 3)` is `"0.500"`. It rounds the binary value,
so `fixed(1.005, 2)` is `"1.00"`, as 1.005 is stored a little below it, and `fixed(0.1, 20)` is
`"0.10000000000000000555"`. A value that rounds to zero has no sign. A value that is not finite, or of 1e21 or more,
is written as `Std.string` writes it. Interpolation (`'$value'`) writes a value's shortest exact form.

## String methods

A `String` has these methods beside Haxe's (`indexOf`, `split`, `substring` and the rest). They count code units, as
`length` does. Whitespace is a space, a tab, a line feed, a vertical tab, a form feed or a carriage return.

| Call | Answers |
| --- | --- |
| `text.startsWith(prefix)`, `text.endsWith(suffix)` | whether `text` begins or ends with it; every text does with `""` |
| `text.removePrefix(prefix)`, `text.removeSuffix(suffix)` | `text` without `prefix` or `suffix` when it begins or ends with it, else `text` as it is |
| `text.isEmpty()` | whether `text` has no code units |
| `text.trim()`, `text.trimStart()`, `text.trimEnd()` | `text` without the whitespace at both ends, its start or its end |
| `text.replace(from, to)` | `text` with every occurrence of `from` replaced, searching on after each one; an empty `from` throws |
| `text.repeat(count)` | `count` copies of `text`; a negative count throws |
| `text.lines()` | the lines, split at each line feed and without a carriage return before it; `"a\nb\n"` has two |

Haxe's `toLowerCase` and `toUpperCase` map by Unicode's default case conversion, the same on every target: `"ÀÉ"`
lowercases to `"àé"`, `"straße"` uppercases to `"STRASSE"`, and a capital sigma ending a word lowercases to `ς`. No
language's own rules apply (Turkish `I`, for one). A text that may change length, as these may, is measured again
after mapping.

```haxe
function main():Int {
	var lines = "name = value\r\n\n  other = 2\n".lines();
	return lines.length == 3 && lines[0].replace(" = ", "=") == "name=value" && lines[2].trim().startsWith("other") ? 0 : 1;
}
```

## Laying text out

A `String` pads itself to a width, and `Format` lays text out and writes numbers for people, called as
`Format.grouped(value)` after `import std.text.Format;`. Both compose with interpolation: `'$count'.padStart(6)`.

| Call | Answers |
| --- | --- |
| `text.padStart(width, fill = " ")` | `text` with `fill` before it to `width` (`"  7"`, or `"007"` with `"0"`) |
| `text.padEnd(width, fill = " ")` | `text` with `fill` after it to `width` |
| `Format.center(text, width, fill = " ")` | `text` in the middle of `width`, one more fill after than before when the space is odd |
| `Format.grouped(value, separator = ",")` | an `Int` with its digits in groups of three: `1,234,567` |
| `Format.hex(value, digits = 1)` | an `Int`'s 32 bits in lowercase hexadecimal, zeros before to `digits`: `-1` is `ffffffff` |

Text already as wide is returned as it is, never cut. Widths count code points, not UTF-16 units or grapheme
clusters: `"😀".padStart(2, ".")` gives `".😀"` though the emoji is two UTF-16 units.

