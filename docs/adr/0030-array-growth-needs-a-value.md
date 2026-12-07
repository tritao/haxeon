# 30. Growing an array needs a value for the new elements

Date: 2026-12-07

## Status

Proposed.

## Context

`values.resize(length)` shortens an array, or lengthens it with "default values" (`std.builtin.ArrayMethods`). The default
is whatever the runtime's zeroed storage reads as: 0 for numbers, false for a `Bool`, null for everything else. For half the
element types that is not a value of the type:

- an `Array<String>` or an `Array<Foo>` that is not nullable gets null elements, which null safety says it cannot hold.
  Nothing checks them: a read gives a null where the type promises a value, and the failure comes later, elsewhere;
- an array of structs (a value array) gets zeroed records, which no constructor made. A struct only comes from its
  constructor: the IR verifier rejects an object allocation that does not initialize it, and ADR 0029 kept that rule when
  a removed map entry needed clearing (`__array_clear_slot` clears a value array's element instead of storing a zero
  struct). Growing an array is the one way left to make a struct without its constructor;
- an enum array gets a tag nothing constructed, and an array of a type parameter gets whatever its representation zeroes
  to, which differs between specializations.

The code relies on this today. Of the 305 `resize` calls the compiler and the standard library type, 219 are on an element
with a natural default (`Int`, `Float`, `Bool`, a nullable or `Dynamic`). Of the other 86, 41 are `resize(0)`, which only
empties the array, and 45 take a computed length. Some of those only ever shorten (`HlLower` trimming its instructions,
`TypingSession` popping its context stack); others grow and fill the holes afterwards (`IrBodyBuilder.valueNames`), or
leave them as nulls on purpose (`SourceAnchor` and `IrSymbol` allocate chunks of 4096 slots that their lookups test for
null; `ComputedQueryKind` grows an `Array<T>` of answers). The packages hold about 190 more calls, the tests 32.

## Decision

1. **An element type has a natural default, or none.** The natural default is 0 for every integer and float type (sized
   ones included), false for `Bool`, and null for a nullable type and for `Dynamic`. Every other type has none: `String`,
   classes, interfaces, structs, enums, anonymous structures, maps, functions and type parameters.

2. **`resize(length)` is only for an element type with a natural default.** It shortens the array, or lengthens it with
   the natural default, as now. On any other element type it is a compile error, whether or not the call would grow
   the array at run time, naming the forms below.

3. **`resize(length, fill)` grows any array.** Each new element is `fill`: a copy of it for a struct, the same reference
   for a class instance, as an assignment of `fill` to each would make. Shortening ignores `fill`.

4. **`truncate(length)` shortens any array.** It keeps the first `length` elements; an array already that short is left
   as it is, so it never makes an element. `resize(0)` on an element type with no natural default becomes `truncate(0)`.

5. **Holes are written as nullable elements.** A table that is allocated ahead and filled later, and tested for null
   before a read, is an `Array<Null<T>>`, so the test is one the typer sees. `SourceAnchor`, `IrSymbol` and the query
   answers become that.

6. **Generic code follows the same rule.** A type parameter has no natural default, so `resize(length)` on an
   `Array<T>` is an error in the generic body, not only in some of its specializations.

7. **No grace period.** The old form on an element with no default is an error from the change that lands this; there
   is no deprecation warning and no alias (the project's rule on renames). The error says which form fits:
   `truncate` when the call only shortens, `resize(length, fill)` when it grows, `Array<Null<T>>` for holes.

8. **The runtimes lose the zeroed growth.** A value array grows only by copying `fill` into each new record; the path
   that zero-fills records is removed. HashLink, wasm32, Wasm GC and the AOT backend implement `resize(length, fill)` and
   `truncate` natively, as they implement `resize` now.

## Gates

- `tests/programs/array-resize.hx` covers `resize(length, fill)` and `truncate` for every element kind (numbers, `Bool`,
  `String`, a class, a struct, an enum, a nullable, a type parameter) on HashLink, both Wasm backends and AOT, including
  aliases of the array that see the growth, a struct `fill` copied rather than shared, and a `truncate` past the length.
- A negative program per kind without a natural default checks the compile error and its suggestion.
- The self-compile, the UI suites and the package checks pass after the migration; the self-compile's output may change
  only where a site moved to `Array<Null<T>>`.
- Perf-guard: the migration adds no allocation; a site that grew and then filled each element now fills once.

## Consequences

- An array element is a value of its type, always: null safety holds for arrays, and a struct only comes from its
  constructor, with no exception left.
- About 45 compiler sites and some of the 190 package sites need a decision each (shorten, fill, or nullable). The
  compile error finds every one; none can be missed at run time.
- Code ported from Haxe that grows an array of a non-nullable reference type with `resize(length)` no longer compiles.
  Haxe allows it; Haxeon picks the rule that keeps element types true and documents it here.

## Alternatives considered

- **A zero value for every type.** A zeroed struct, an empty string, a first enum case. Rejected: it gives every struct a
  value its constructor did not make, which is the invariant ADR 0029 kept, and an "empty" value for a class does not
  exist.
- **A run-time check.** `resize(length)` throws when it would grow an array with no natural default. Rejected: the type
  decides the question, so the typer should answer it; a run-time check fails only on the paths a test reaches.
- **Keep the holes.** Leave `resize` as it is and document that the new elements are null. Rejected: it is a hole in
  null safety that every reader of the array has to know about, and it keeps zeroed structs.
- **Only `resize(length, fill)`.** Drop `resize(length)` for every type. Rejected: 219 calls on numbers and flags would
  all spell out a zero that the type already implies.

## Implementation

1. `truncate` and `resize(length, fill)` in `std.builtin.ArrayMethods`, typed by `CallResolver`'s array intrinsics, and
   implemented on each runtime (HashLink natives, the wasm32 and Wasm GC array runtimes, value arrays, AOT).
2. The compile error for `resize(length)` on an element type with no natural default, with its suggestion.
3. The migration of the compiler, the standard library, the packages and the tests, site by site.
4. Removal of the zero-filled growth of value arrays.
