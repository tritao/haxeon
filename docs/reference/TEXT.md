# Text

`std.text` builds text a part at a time and reads numbers from text, strictly, saying why when a text is not one.

```haxe
import std.text.Numbers;
import std.text.StringBuilder;

function main():Int {
	var text = new StringBuilder();
	text.append("total: ");
	text.append(Numbers.fixed(41.5, 1));
	println(text.toString());
	return switch Numbers.parseInt("42") {
		case Ok(value): value;
		case Err(_): 1;
	}
}
```

## Building text

A `StringBuilder` collects text: `append(text)`, `appendChar(code)`, `length` (in code units, as `String.length` counts
them) and `toString()`, which leaves the builder as it was so appending can go on. On HashLink and the C backend what is
appended is copied into one growing buffer in the runtime, so the parts do not stay alive; on Wasm the parts are joined
once, when `toString` is called. Haxe's `StringBuf` is the same buffer under Haxe's names (`add`, `addChar`, `addSub`).

## Positions in text

A position in a text is a `std.text.TextIndex`, never an `Int` (ADR 0012): it is always
between two code points, its number is not offered, and it means something only in the text it came from.

| Call | Answers |
| --- | --- |
| `text.startIndex()`, `text.endIndex()` | the index before the first code point, and after the last |
| `text.indexAfter(index)`, `text.indexBefore(index)` | the index one code point on, or back; past either end throws |
| `text.codePointAt(index)` | the code point that starts at `index`; at the end it throws |
| `text.find(needle, from)` | where the first `needle` at `from` (the start by default) or after it starts, or null |
| `text.findLast(needle, before)` | where the last `needle` that ends at `before` (the end by default) or earlier starts, or null |
| `text.slice(from, to)` | the text between two indices, `to` the end by default; `to` before `from` throws |
| `text.byteLength()`, `text.codePointCount()` | the size as UTF-8 bytes, and in code points |
| `text.codePoints()`, `text.indices()` | an iterator of the code points, and of the index where each starts |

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

## Numbers from text

| Call | Answers |
| --- | --- |
| `Numbers.parseInt(text, radix = 10)` | the `Int` the whole text is: an optional sign, then digits of the radix (2 to 36, letters of either case past 9) |
| `Numbers.parseFloat(text)` | the `Float` the whole text is: digits with an optional `.` and fraction, an optional exponent, or `inf`, `infinity` or `nan` |

Each answers a `Result`. Its `ParseError` says why the text is not a number: `Empty`, `Invalid(position)` for the first
character that cannot be where it is (a space, a trailing unit as in `"2.5px"`), or `OutOfRange` for a value beyond the
32-bit range or too large to be finite. Haxe's `Std.parseInt` and `Std.parseFloat` stay lenient: they read the number a
text starts with, after spaces, and answer null or NaN when there is none.

## Numbers as text

`Numbers.fixed(value, digits)` writes `value` with exactly `digits` digits after the point (0 to 20), rounded to the
nearest with halves away from zero: `fixed(2.5, 0)` is `"3"`, `fixed(0.5, 3)` is `"0.500"`. It rounds the binary value,
so `fixed(1.005, 2)` is `"1.00"`, as 1.005 is stored a little below it. A value that is not finite, or of 1e21 or more,
is written as `Std.string` writes it. Interpolation (`'$value'`) writes a value's shortest exact form.

## String methods

A `String` has these methods beside Haxe's (`indexOf`, `split`, `substring` and the rest). They count code units, as
`length` does. Whitespace is a space, a tab, a line feed, a vertical tab, a form feed or a carriage return.

| Call | Answers |
| --- | --- |
| `text.startsWith(prefix)`, `text.endsWith(suffix)` | whether `text` begins or ends with it; every text does with `""` |
| `text.isEmpty()` | whether `text` has no code units |
| `text.trim()`, `text.trimStart()`, `text.trimEnd()` | `text` without the whitespace at both ends, its start or its end |
| `text.replace(from, to)` | `text` with every occurrence of `from` replaced, searching on after each one; an empty `from` throws |
| `text.repeat(count)` | `count` copies of `text`; a negative count throws |
| `text.lines()` | the lines, split at each line feed and without a carriage return before it; `"a\nb\n"` has two |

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

Text already as wide is returned as it is, never cut. Widths count code units, as `String.length` does: one for each
character of most text, two for a character beyond the Basic Multilingual Plane, on every target.

