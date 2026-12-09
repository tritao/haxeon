# Numbers

An `Int` and a `Float` have methods for what Haxe's `Math` and `Std.int` did, and the constants are the types' own:
`Float.PI`, `Int.MAX`, `Int64.MIN`. The methods answer what arithmetic answers: an `Int`'s wrap as 32-bit integers do, a `Float`'s are NaN in and
NaN out.

```haxe

function main():Int {
	var angle = Float.PI / 4;
	var length = 3.0.pow(2).sqrt();
	var steps = (length * 10).floor().toInt();
	return steps.clamp(0, 100) == 30 && angle.sin().isFinite() ? 0 : 1;
}
```

| On | Methods |
| --- | --- |
| `Int` | `abs()`, `min(other)`, `max(other)`, `clamp(low, high)`, `sign()` |
| `Int64` | `abs()`, `min(other)`, `max(other)`, `clamp(low, high)`, `sign()`, `toInt()`, `toFloat()`, and the fields `high` and `low` |
| `Float` | `abs()`, `min(other)`, `max(other)`, `clamp(low, high)`, `floor()`, `ceil()`, `round()`, `truncate()`, `toInt()`, `toInt64()`, `sqrt()`, `pow(exponent)`, `exp()`, `log()`, `sin()`, `cos()`, `tan()`, `atan2(x)`, `isNaN()`, `isFinite()` |

Each sized integer type names its bounds the same way: `Int8.MIN`, `UInt8.MAX`, and likewise for `Int16`, `UInt16`,
`UInt32` and `UInt64`.

`clamp` with its low bound above its high bound throws. A `Float`'s `min` and `max` answer NaN when either value is NaN,
and put `-0.0` below `0.0`.

## Rounding and converting

`floor`, `ceil`, `round` and `truncate` answer a whole `Float`, so they are exact however large the value is: `round` takes
a half up (`2.5` is 3, `-2.5` is -2), `truncate` goes toward zero. `toInt()` is the one conversion to an `Int`: toward
zero, a value beyond the `Int` range giving the nearest bound and NaN giving 0. Say both steps where both are meant:
`value.floor().toInt()`. `toInt64()` does the same for an `Int64`.

## Int64

`Int64` is a 64-bit integer with the same operators as `Int` (`/` divides whole numbers), wrapping on overflow. An `Int`
becomes one where an `Int64` is expected, and a literal beyond the 32-bit range is one:
`var big = 5000000000;`. The other way is said: `value.toInt()` keeps the low 32 bits, `value.toFloat()` is exact below
2^53. `Int64.parse` reads one from text, as `Int.parse` does an `Int`.

| Constant | Value |
| --- | --- |
| `Float.PI` | π |
| `Float.E` | e, the base of the natural logarithm |
| `Float.POSITIVE_INFINITY`, `Float.NEGATIVE_INFINITY` | the values beyond every finite one |
| `Float.NaN` | not a number, the one value not equal to itself |
