# 19. `Int64` is a primitive

Date: 2026-12-03

## Status

Accepted. Decisions 1 to 3 are implemented; decision 4 waits for the compatibility package of
[ADR 0007](0007-standard-library-layout.md) (section 9).

## Context

The compiler already treats a 64-bit integer as native: the typer has `TInt64`, the IR has `I64`, HashLink and both
Wasm targets have 64-bit integers, and the Wasm backends lower its operations inline. A bare `Int64` names it, an `Int`
converts to it implicitly, and the operators (`+`, `/` as integer division, `>>>`, `<`, ...) and interpolation work
on it.

Two things were missing. A literal wider than 32 bits was rejected even where an `Int64` was expected
(`var big:Int64 = 5000000000;`), so code wrote `Int64.make(1, 705032704)`. And the only functions were Haxe's statics
on `haxe.Int64` (`Int64.toInt(value)`, `Int64.compare(a, b)`), written for targets that emulate 64 bits.

## Decision

1. **A literal beyond the 32-bit range is an `Int64`**, as in Kotlin: `var big = 5000000000;` infers `Int64`. Where a
   `Float` is expected it is that `Float`; where an `Int` or a narrower integer is expected it is an error that says the
   literal is an `Int64`. There is no suffix. Within the 32-bit range a literal is an `Int`, or the type expected of it.
   A hexadecimal literal of `0x80000000` to `0xFFFFFFFF` is an `Int`'s bits where an `Int` takes it (`0xFFFFFFFF` is -1,
   as in Haxe), and the value its digits write where an `Int64` takes it: expected there, or beside an `Int64` operand
   (`bits & 0xFFFFFFFF` keeps the low 32 bits).
2. **Methods by name, as `Int` has** (`std.builtin.Int64Methods`): `abs`, `min`, `max`, `clamp`, `sign`, `toInt` (the
   low 32 bits, wrapping as `Int` arithmetic wraps) and `toFloat` (exact below 2^53). `x.toInt64()` on a `Float`
   truncates toward zero and, like `toInt`, gives the nearest bound beyond the range and 0 for NaN.
3. **Parsing is `std.text.Numbers.parseInt64`**, returning a `Result`, as `parseInt` does.
4. **Later, with the compatibility package:** `Int64` stops being spelled `haxe.Int64` anywhere outside it. The runtime
   operations the compiler lowers to move to an internal module, `haxe.Int64` keeps Haxe's statics as module functions
   over the primitive, the FFI generators write `Int64` and the operators, and std and the packages move off Haxe's
   statics (about 200 calls).

## Not chosen

- **A 64-bit `Int`.** It would double every `Int` array and field, HashLink's lengths and indices are 32-bit, and every
  FFI and struct layout would change.
- **A suffix (`5000000000L`).** The type is already clear from the value or the context.

## Consequences

- `5000000000`, `a + b`, `a < b` and `value.toInt()` replace `Int64.make(1, 705032704)`, `Int64.add(a, b)`,
  `Int64.compare(a, b) < 0` and `Int64.toInt(value)` in new code.
- `Int64Methods` is typed by name like the other number methods, which costs a little in builds that call one of its
  names.
