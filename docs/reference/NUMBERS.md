# Numbers

An `Int` and a `Float` have methods for what Haxe's `Math` and `Std.int` did, and `std.math.Constants` holds the
constants. The methods answer what arithmetic answers: an `Int`'s wrap as 32-bit integers do, a `Float`'s are NaN in and
NaN out.

```haxe
import std.math.Constants;

function main():Int {
	var angle = Constants.PI / 4;
	var length = 3.0.pow(2).sqrt();
	var steps = (length * 10).floor().toInt();
	return steps.clamp(0, 100) == 30 && angle.sin().isFinite() ? 0 : 1;
}
```

| On | Methods |
| --- | --- |
| `Int` | `abs()`, `min(other)`, `max(other)`, `clamp(low, high)`, `sign()` |
| `Float` | `abs()`, `min(other)`, `max(other)`, `clamp(low, high)`, `floor()`, `ceil()`, `round()`, `truncate()`, `toInt()`, `sqrt()`, `pow(exponent)`, `exp()`, `log()`, `sin()`, `cos()`, `tan()`, `atan2(x)`, `isNaN()`, `isFinite()` |

`clamp` with its low bound above its high bound throws. A `Float`'s `min` and `max` answer NaN when either value is NaN,
and put `-0.0` below `0.0`.

## Rounding and converting

`floor`, `ceil`, `round` and `truncate` answer a whole `Float`, so they are exact however large the value is: `round` takes
a half up (`2.5` is 3, `-2.5` is -2), `truncate` goes toward zero. `toInt()` is the one conversion to an `Int`: toward
zero, a value beyond the `Int` range giving the nearest bound and NaN giving 0. Say both steps where both are meant:
`value.floor().toInt()`.

| Constant | Value |
| --- | --- |
| `Constants.PI` | π |
| `Constants.E` | e, the base of the natural logarithm |
| `Constants.POSITIVE_INFINITY`, `Constants.NEGATIVE_INFINITY` | the values beyond every finite one |
| `Constants.NaN` | not a number, the one value not equal to itself |
