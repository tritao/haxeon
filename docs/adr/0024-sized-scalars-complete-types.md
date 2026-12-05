# 24. A sized scalar is a complete number type, and `Float64` and `Int32` are `Float` and `Int`

Date: 2026-12-04

## Status

Proposed. Step 1 (`Float64` and `Int32` are `Float` and `Int`) is implemented: the parser reads either name, unqualified
in a type, as the type it names, so nothing after it sees a second name. Step 2 is implemented: both Wasm backends
keep a `Float32` in an f32 local and in 4 bytes of linear memory, and widen it only to box it or to pass it where a
`Float` is expected. Step 3 is implemented (arithmetic, comparison, bitwise operators, `++`, compound assignment,
implicit widening, literals that must fit). `UInt32` and `UInt64` compare, divide, take remainders and shift right as
unsigned, through IR operations of their own. A Float cast to one truncates as unsigned. A hexadecimal literal gives
one its bits. Text prints the unsigned value, and a boxed `UInt32`, or `Null<UInt32>`, is the `Int64` that holds it.
Step 4 is implemented for every sized scalar: arguments, results, class fields and statics, interface methods, function
types, captured variables and `Null<T>`; a boxed one compares by value with any other number on HashLink too. One gap
is left: a `UInt32` field read through HashLink's runtime reflection (`Reflect.field`) is boxed as the field is stored,
a 32-bit Int, so one past 2^31 reads negative. Step 5 is implemented for arrays: every sized scalar is an array kind
of its own width on every target (decision 7), and an element reads back with its sign. An `Array<UInt64>` whose type is
known prints its elements unsigned; read through `Dynamic`, each is the `Int64` of its bits (decision 5), and prints as
one. A map of a sized scalar is still rejected.

## Context

The sized scalars (`Int8`, `UInt8`, `Int16`, `UInt16`, `Int32`, `UInt32`, `UInt64`, `Float32`, `Float64`, named in
`NativeLayout.scalarTag`) came with the native memory work, to state the layout of value structs, native records, raw
memory and foreign calls. They are storage types, and the typer keeps them there:

- They may be fields of value structs and native records only; a class field is an error (E1022).
- An ordinary function may not take or return one by value, `UInt32` aside (E1022, "yet").
- They have no arithmetic: `a + b` on two `Float32`s is an error (E1010).
- None converts implicitly, not even one that loses nothing: a `Float32` compared with a `Float` needs a `cast`.

Two of them duplicate the language's own types: `Float64` is the same 64-bit double as `Float`, and `Int32` the same
32-bit integer as `Int`, yet each is a separate storage type with the limits above, and `haxe.Int32` is a third spelling
of `Int`. `Int64` is already complete ([ADR 0019](0019-int64-primitive.md)) and is not among them.

Each part of the compiler that meets a sized scalar handles it on its own, and the targets differ where one forgot.
wasm32 boxed a `Float32` as if it were a reference, until it was made to box one as a `Float`, so reflecting on a struct
with a `Float32` field crashed the compiler; generated reflection was the only code that boxed one, because typed code
cannot reach `Dynamic` with a `Float32` without a `cast` to `Float` first. wasm32 also holds a `Float32` widened in an
f64 local and rounds it only when it is stored: harmless with no arithmetic, but each operation would need its own
rounding once there is.

`docs/design/STRUCTS.md` already writes `new(value:Float32)` and `damage(amount:Float32)`: the restrictions are gaps, not
the design.

## Decision

1. **A sized scalar is a number type of its own width.** Arithmetic and comparison work on it, at its width: a
   `Float32` operation rounds to `Float32`, an `Int8` or `UInt16` one wraps at 8 or 16 bits, as `Int` wraps at 32.
2. **Conversions.** One that loses nothing is implicit, as `Int` to `Float` is now: `Float32` to `Float`, and an integer
   to any integer type that holds all its values (`Int8`, `Int16`, `UInt8` and `UInt16` to `Int`; an unsigned type to a
   wider unsigned one; `Int` and `UInt32` to `Int64`). Narrowing is explicit. A literal takes the type expected of it
   and must fit it: `var x:Float32 = 0.1` rounds once, when it is compiled, and `var b:UInt8 = 300` is an error; a
   literal operand takes the other operand's type, so `x * 2.0` on a `Float32` is a `Float32`. An operation on two
   different number types has the type that holds both: `Float32 + Float` is a `Float`, and so is `Float32 + Int`, as a
   `Float32` cannot hold every `Int`; `Int + UInt32` is an `Int64`, and `Int64 + UInt64`, which no type holds, needs an
   explicit conversion, as does a `Float` with either 64-bit integer. A 64-bit integer divides as an integer, as `Int64`
   does; the others divide into a `Float`. A constant folded when the program is compiled rounds as the operation would.
3. **Everywhere a scalar goes:** arguments, results, locals, class fields, captured variables, generic arguments and
   `Null<T>` ([ADR 0023](0023-nullable-scalars-unboxed.md) splits a `Null<Float32>` as it does a `Null<Float>`). E1022's
   restrictions on functions and class fields are lifted. The C types (`CInt`, `CLong`, ...) stay what they are: their
   width depends on the platform, so they remain distinct types for foreign calls and native records.
4. **One width in every register.** The IR already has `F32`, and each target keeps a `Float32` at its width: an f32
   local on Wasm and an f32 register on HashLink, not a widened f64, so rounding needs no rule of its own and the targets
   agree by construction. The narrow integers compute in `I32` (`UInt32` in `I32` too, read unsigned), and an operation
   on one wraps its result to the width where the IR makes it, as a store into narrow storage narrows it now; no target
   needs registers narrower than 32 bits.
5. **`Dynamic` holds the compute type.** A sized scalar boxed to `Dynamic` is a `Float` (`Float32`) or an `Int` or
   `Int64` (the integers; a `UInt32` is the `Int64` that holds its value, a `UInt64` the `Int64` of its bits): `is Float`
   is true for a boxed `Float32`, on every target, as it already is. A cast from
   `Dynamic` to a sized scalar converts as decision 2's explicit narrowing does. The width is a property of where a
   value is kept, not of the value, so no target needs a box kind per width.
6. **`Float64` is `Float`, and `Int32` is `Int`:** the same types under a second name, not abstracts or wrappers, so
   they mix with no conversion and none of decisions 1 to 5 applies to them separately. Code writes `Float` and `Int`,
   and `Float64` or `Int32` where the width is the point (a vertex layout, a wire format). `haxe.Int32` moves to the
   compatibility package of [ADR 0007](0007-standard-library-layout.md) as a name of `Int`. There is no `Double`.
7. **Arrays.** An array of a sized scalar stores elements of its width: each width is a runtime array kind, as `Int`,
   `Float` and `Bool` are, with the same operations (`push`, `insert`, `splice` and the rest). HashLink allocates the
   array with the width's element type, Wasm GC uses a packed or `f32` array, and wasm32 a byte stride per kind. A read
   gives the compute type of decision 4, and a read through `Dynamic` boxes it as decision 5 does. The value-array
   lanes were considered and rejected: they lay out structs, and pad every element that is not a C record to a word.

## Order

1. `Float64` and `Int32` become `Float` and `Int` (decision 6).
2. Each target keeps a sized scalar at its own width (decision 4), with no source change, so the targets agree before
   there is arithmetic to differ on.
3. Typing: arithmetic, comparison, conversions and literals (decisions 1, 2 and 5).
4. Functions and class fields (decision 3).
5. Generics and arrays (decisions 3 and 7).

Each step lands alone, with program cases run on HashLink, HL/C, wasm32 and Wasm GC.

## Consequences

- The sized scalars stop being a separate kind of type in the typer: they are numbers, with the C types the only
  storage-only scalars left.
- Code that wrote `cast` to move between `Float32` and `Float` keeps working; the widening casts become unnecessary.
- `Float64`/`Float` and `Int32`/`Int` mismatches in signatures disappear, and with them the casts at FFI boundaries.
- A struct of `Float32`s can have methods that compute in `Float32`, as GPU and simulation code expects.

## Considered

- **Keep them storage types and close each gap as it is found.** Every new path that meets one (reflection, generics,
  closures) needs its own conversion, on each target, and a target that misses one differs from the others, as wasm32
  did. It is also not where `STRUCTS.md` is going.
- **A `Float32` that computes as a `Float`.** Simpler, but wrong for code that depends on `Float32` rounding, and a value
  would not survive a round trip through its own type.
- **A box kind per width in `Dynamic`.** `is Float32` on a `Dynamic` would answer, but every target would need new box
  types and every dynamic operation new cases, for a question about storage that a value does not carry.
- **`Double` as a name of `Float`.** It names no width, only one relative to C's `float`, and would be a third name for
  one type. A C `double` is a `Float64`.
