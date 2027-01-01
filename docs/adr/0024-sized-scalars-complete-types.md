# 24. A sized scalar is a complete number type, and `Float64` and `Int32` are `Float` and `Int`

Date: 2026-12-04

## Status

Accepted and implemented: steps 1 to 6 of [Order](#order), with the three slices of step 6, on HashLink, HL/C, wasm32 and
Wasm GC. Decision 5 was amended (a value keeps its width; it held the compute type before), and step 6 added for it.
Step 1 (`Float64` and `Int32` are `Float` and `Int`) is implemented: the parser reads either name, unqualified
in a type, as the type it names, so nothing after it sees a second name. Step 2 is implemented: both Wasm backends
keep a `Float32` in an f32 local and in 4 bytes of linear memory, and widen it only to box it or to pass it where a
`Float` is expected. Step 3 is implemented (arithmetic, comparison, bitwise operators, `++`, compound assignment,
implicit widening, literals that must fit). `UInt32` and `UInt64` compare, divide, take remainders and shift right as
unsigned, through IR operations of their own. A Float cast to one truncates as unsigned. A hexadecimal literal gives
one its bits: `0xFFFFFFFF` is 4294967295 where a `UInt32`, `UInt64` or `Int64` takes it, declared or beside one as an
operand, and -1 where an `Int` does. Text prints the unsigned value, boxed or not.
Step 4 is implemented for every sized scalar: arguments, results, class fields and statics, interface methods, function
types, captured variables and `Null<T>`; a boxed one compares by value with any other number on HashLink too. A class's
sized field reads and writes as its value through reflection and `Dynamic` on every target: on HashLink its declared type
is a flavored scalar (a signed `ui8` or `ui16`, an unsigned `i32`), which the runtime boxes, converts and prints as the
value its bits hold. Step 6's first slice is implemented: a function's result and a structure's field keep the width, so
a result through a dynamic call or a closure, and a structure's field, box as the value too. Its second slice is
implemented on HashLink and HL/C: a box keeps the width (the runtime's flavored per-width types), `Null<UInt32>`
included, and compares, tests equal and takes part in arithmetic by value; a byte or short box is an `Int` and a
`Float`, a `UInt32` box an `Int64` only; an Int64 box compares and tests equal by value with Int and Float boxes on
every target. Its third slice is implemented on all four targets: each sized number is a runtime type, `value is T`
holds when the box's own type widens to `T` without loss (an `Int` is an `Int64` too), and Wasm boxes each width in its
family's layout (wasm32 a type id per width, Wasm GC a struct subtype of the Int, Int64 or Float box), which the readers
of a box take as their family's. A `Float32` box is a `Float32` and a `Float`; a `UInt64` box is only a `UInt64`, and
one past the Int64 range prints, compares, tests equal and converts to a `Float` as unsigned. Every reader of a number
box goes through one box reader per runtime, which answers an integer, a Float or an unsigned integer past the Int64
range: HashLink's `hl_box_number` over the unsigned i64 kind, and on each Wasm backend a reader `WasmNumberBoxes`
describes; the IR interpreter reads its boxes the same way. A `Null` of any sized integer boxes at its width, or is null, and an
element of a sized array read through `Dynamic` and a class's sized field read through reflection box at theirs.
`Type.typeof` of a `UInt32` or `UInt64` box is `TObject`, as for an `Int64`. An enum payload may be a sized scalar: the
IR keeps its width in the constructor's declaration and holds it in its compute type, as a result is held (HashLink's
payload is register-wide, flavored unsigned for a `UInt32` or `UInt64`), so a payload matches, compares and prints as
its value and reads through reflection as it. How the IR records a declared width is one form, a width type, for fields
as for every other declaration ([DECLARED_WIDTHS](../design/DECLARED_WIDTHS.md), implemented). Step 5 is implemented: every sized scalar
is an array kind of its own width on every target (decision 7), and an element reads back with its sign; a type
parameter, a generic class's field and the standard library's generic methods hold one at its width; a map's keys and
values may be sized scalars; and an array of them nests in arrays and maps and comes back from `Dynamic` checked
against its own element type.

Where the text below names Haxe 4 APIs, it predates the removal of the compatibility modules
([ADR 0047](0047-std-namespace-and-haxe-compat.md)): there is no `Type.typeof` or `Std.downcast` for a program to call,
so decision 5's `Type.typeof` answers have nothing to apply to, and decision 6's `haxe.Int32` is gone rather than moved.
A sized type is named by `is`, but is not yet a value (`TypeValue<Int16>` is an error, E1016), unlike `Int` and `Float`.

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
5. **A value keeps its width.** A sized scalar boxed to `Dynamic` is a box of its own type, as an `Int` or a `Float` is,
   on every target: a boxed `Float32` is a `Float32`, a boxed `UInt32` a `UInt32`. So each sized scalar is a runtime type
   (docs/design/TYPE_VALUES.md), and the width survives every path through `Dynamic`: reflection, generics through
   `Dynamic`, printing (a `Float32` prints the same typed or boxed), arrays read through `Dynamic`.
   - **A type test is lossless widening.** `value is T` holds when the value's own type converts to `T` implicitly
     (decision 2), as `is Float` holds for an `Int` now: a boxed `Int16` is an `Int16`, an `Int` and a `Float`; a boxed
     `UInt32` is a `UInt32` and an `Int64`, not an `Int`; a boxed `Float32` a `Float32` and a `Float`. A test against a
     width answers only for a value of it: an `Int` 5 is not an `Int16`. `Std.downcast` and narrowing follow the test.
   - **A cast from `Dynamic`** to a number type converts as decision 2 does: implicitly where the box widens to the
     target, as an explicit narrowing otherwise.
   - **Dynamic operations** (arithmetic, comparison, equality, hashing a map key, text) take each box at its type: an
     operation on two boxes has the type decision 2 gives its operands, and equality and hashing compare numbers by
     value, whatever box holds them, so a boxed `Int16` 5 and an `Int` 5 are one key.
   - **Haxe's `Type.typeof`** answers `TInt` for a boxed integer that an `Int` holds, `TFloat` for a boxed `Float32`, and
     for a `UInt32`, `UInt64` or `Int64` what it answers for an `Int64` now (`TObject`).
6. **`Float64` is `Float`, and `Int32` is `Int`:** the same types under a second name, not abstracts or wrappers, so
   they mix with no conversion and none of decisions 1 to 5 applies to them separately. The number types are one family,
   `Int8` to `Int64`, the unsigned ones and `Float32` and `Float64`, in which `Int` and `Float` are the names programs
   write, and diagnostics and reflection print, for `Int32` and `Float64`. Code writes `Float` and `Int`,
   and `Float64` or `Int32` where the width is the point (a vertex layout, a wire format). `haxe.Int32` moves to the
   compatibility package of [ADR 0007](0007-standard-library-layout.md) as a name of `Int`. There is no `Double`.
7. **Arrays.** An array of a sized scalar stores elements of its width: each width is a runtime array kind, as `Int`,
   `Float` and `Bool` are, with the same operations (`push`, `insert`, `splice` and the rest). HashLink allocates the
   array with the width's element type, Wasm GC uses a packed or `f32` array, and wasm32 a byte stride per kind. A read
   gives the compute type of decision 4, and a read through `Dynamic` boxes it at its width (decision 5). The value-array
   lanes were considered and rejected: they lay out structs, and pad every element that is not a C record to a word.

## Order

1. `Float64` and `Int32` become `Float` and `Int` (decision 6).
2. Each target keeps a sized scalar at its own width (decision 4), with no source change, so the targets agree before
   there is arithmetic to differ on.
3. Typing: arithmetic, comparison, conversions and literals (decisions 1, 2 and 5).
4. Functions and class fields (decision 3).
5. Generics and arrays (decisions 3 and 7).
6. A box per width and the dynamic operations on it (decision 5, as amended); then the sized scalars join the runtime
   types of `TYPE_VALUES.md`, and a type test can name one.

Each step lands alone, with program cases run on HashLink, HL/C, wasm32 and Wasm GC.

### Step 6

A register holds a sized scalar in its compute type (decision 4); what forgets its width is every place the IR names a
value's type by its register. Storage already keeps it: an array element is `I8` to `U64`, a field records its
`{size, signed}`, and HashLink declares such a field with a type whose value kind says the bits are signed or unsigned.
The rule step 6 adds: **a slot names the width, a register the compute type**, and a box is made from the width.

- **Slots.** A function's parameters and result and a structure's fields are slots too: IR generation lowers a sized
  type there as it lowers an array element (`I8` to `U64`, `F32`), and a call or read converts at the slot as a field
  read does now. `ToDyn` carries the width of a sized value, set from the typed expression, so boxing never reads the
  register's type.
- **HashLink.** A value kind on `i32` (and `i64`) names any sized integer a 32-bit (64-bit) register holds: `Int8`,
  `UInt8`, `Int16`, `UInt16`, `UInt32`, `UInt64`. Function types and virtual fields use them, so a dynamic call's wrapper
  and a structure's field box the value from its type; registers stay `i32`, so the JIT, HL/C and the calling convention
  are unchanged. `ui8`, `ui16` and `f32` storage keep the types they have.
- **A box per width.** `hl_make_dyn` boxes a sized value with its own type instead of converting it (`ui8`, `ui16` and
  `f32` already have boxes of their own). wasm32 gives each width a box type id, its payload in the compute type; Wasm GC
  a box struct per width. The dynamic operations read every box through one function per target (HashLink's
  `hl_flavored_value`, which the casts already use): equality and hashing compare by value, so a boxed `Int16` 5 and an
  `Int` 5 are one map key; comparison and arithmetic take decision 2's type; text prints the value.
- **Typing.** The `UInt32`-to-`Int64` box and the boxing of a `Null<UInt32>` go: each was the compute-type rule of the
  first decision 5. The sized scalars join `RuntimeTypes`: `is` and `Std.downcast` test by lossless widening, and
  `Type.typeof` answers as decision 5 says.

In three slices, each on all four targets:

1. **Widths reach the boxes.** Slots and `ToDyn` keep the width, HashLink declares them with value kinds; boxes still
   hold the compute type. This alone makes a `UInt32` read the same through a dynamic call or a structure's field as
   through a class field.
2. **A box per width** and the dynamic operations by value; the typer's compute-type boxing goes.
3. **Type tests and `typeof`** for the sized scalars, and `TYPE_VALUES.md` loses its exception.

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
- **`Dynamic` holds the compute type** (decision 5 as first taken). A boxed `Float32` was a `Float` and a `UInt32` the
  `Int64` that holds it, so no target needed a box per width. But a complete number type then had no runtime identity:
  `is Float32` had no answer, a `Float32` printed differently once boxed, a `UInt32` read through reflection past 2^31
  came back negative, and the runtime-type rule of `TYPE_VALUES.md` needed an exception for every sized scalar. HashLink
  already has type kinds for several widths, so the cost is mostly the Wasm boxes and the dynamic operations, paid once.
- **`Double` as a name of `Float`.** It names no width, only one relative to C's `float`, and would be a third name for
  one type. A C `double` is a `Float64`.
