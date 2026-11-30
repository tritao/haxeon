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

## Laying text out

`Format` lays text out to a width and writes numbers for people, called as `Format.padStart(text, 8)` after
`import std.text.Format;`. It composes with interpolation: `Format.padStart('$count', 6)`.

| Call | Answers |
| --- | --- |
| `Format.padStart(text, width, fill = " ")` | `text` with `fill` before it to `width` (`"  7"`, or `"007"` with `"0"`) |
| `Format.padEnd(text, width, fill = " ")` | `text` with `fill` after it to `width` |
| `Format.center(text, width, fill = " ")` | `text` in the middle of `width`, one more fill after than before when the space is odd |
| `Format.grouped(value, separator = ",")` | an `Int` with its digits in groups of three: `1,234,567` |
| `Format.hex(value, digits = 1)` | an `Int`'s 32 bits in lowercase hexadecimal, zeros before to `digits`: `-1` is `ffffffff` |

Text already as wide is returned as it is, never cut. Widths count code units, as `String.length` does: one for each
character of most text, two for a character beyond the Basic Multilingual Plane on HashLink.

