# 23. A nullable scalar is a flag and a value, boxed only where it meets a boundary

Date: 2026-12-04

## Status

Proposed.

## Context

`Null<Float>`, `Null<Int>`, `Null<Bool>`, `Null<Int64>` and the nullable native scalars are boxed on every target: a
non-null value is a heap object holding the scalar. Measured on HashLink, 1,000 iterations of each:

| Operation | Allocations |
|---|---:|
| A function returning `Null<Float>`, its result tested in a local (two thirds non-null) | 666 |
| Storing a `Float` into a `Null<Float>` field | 1,000 |
| Storing an `Int64` into a `Null<Int64>` field | 1,000 |
| Reading that field into a local and testing it | 0 |

The last row is free only because it reads the box the store made. Two of the eleven allocations left in an idle UI
frame are these stores (`AppLoop`'s last frame time and pending frame token); any code that remembers "a time, or none"
pays the same.

Parts of an unboxed form exist, each with its own rule:

- `IrNullableScalarFlow` keeps a nullable scalar as a presence flag and a payload across joins, on every target, but only
  when no value of its phi group escapes: one return, field store or call to a function that is not specialized
  rejects the whole group, and every value in it is boxed.
- Its candidates take nullable scalar arguments split (`$nullable-scalar:arguments:` clones), so arguments of direct
  calls cross unboxed.
- `IrOptionalFieldStorage` stores a `Null<V>` field of a value class `V` as a flag and the value's slots, so an optional
  struct field allocates nothing. Scalars are not planned.
- HashLink calls a scalar clone with its results in an area of the caller's frame (`IrHlFrameStorage.RESULT_AREA`), so a
  struct result comes back without allocating. A nullable scalar result is not one of its shapes.

So the same value is unboxed in one place and boxed the moment it reaches another, and which happens depends on what
else its phi group touches.

## Decision

1. **One representation.** On every target, a value of type `Null<S>`, for a scalar `S`, is a presence flag and a
   payload of type `S` wherever the compiler knows its place: locals, arguments, results, fields of classes, captured
   variables. It is a box only at a **boundary**, where the value's type is not known as `Null<S>`:
   - conversion to `Dynamic`, `Any`, or a type parameter whose code is shared across instances;
   - an element of an `Array<Null<S>>` or another generic container;
   - a field of a class whose instances reach `Dynamic` anywhere in the program (decision 3), or of an anonymous
     structure;
   - an argument or result of a call the compiler does not resolve to one function: a virtual method with more than one
     implementation, a closure value, an interface method, an extern.

   Reading from a boundary unboxes in the same place.

2. **Never more boxes than today.** A value that reaches a boundary keeps its box where it is made, as now: boxing at
   the boundary instead would box once per use, and a value made before a loop and stored in it would box on every
   iteration. What changes is what counts as a boundary: a field of a class that is not reflectable (decision 3) and the
   result of a direct call (decision 4) no longer do, so `IrNullableScalarFlow` splits the groups that only reach them,
   and a field read and a direct call's result become values it can split.

3. **Fields.** A `Null<S>` field is two physical fields, the flag and the payload, planned as `IrOptionalFieldStorage`
   plans a value class (`IrInlineValueLayout` slots), when no instance of its class or a subclass reaches `Dynamic`
   (converted to it, to `Any`, or to an interface or type parameter that is): HashLink reads a field by name through its
   runtime type, which would see the two physical fields, and every class is listed as reflectable, so that list cannot
   decide. Whether instances reach `Dynamic` is a whole-program fact, as inline enum eligibility's is. A store writes
   both fields; a read gives the pair.

4. **Results.** A function returning `Null<S>` that its callers call directly returns the flag and the payload: on
   HashLink and HL/C through the caller's result area, as a struct result does; on Wasm as two results. Calls the
   compiler does not resolve keep the boxed result, through the function's dispatch entry, as default arguments do
   today.

5. **Arguments** keep the existing split clones, which become the general rule's argument case.

Equality, `??`, `!`, and `if (x != null)` read the flag and the payload; none of them makes a box.

## Order

1. Fields (decision 3), in `IrOptionalFieldStorage`'s plan, for classes whose instances never reach `Dynamic`; a read is
   a `make(present, payload)` and a store a `payload or zero`, two operations `IrNullableScalarFlow` splits and
   otherwise turns into helpers, as it does its `require` and `equal` ones.
2. Results on HashLink and HL/C (decision 4), through result areas, which also lets field accessors return the pair.
3. Results on Wasm32 and Wasm GC.

Each step lands alone, with its row of the measurement at zero.

## Acceptance

- A test program, run on the VM, HL/C, wasm32 and Wasm GC, for each row of the measurement and for a field of every
  scalar width, asserting zero allocations for 1,000 iterations; and the same program through `Dynamic`, reflection, a
  generic container and a virtual call, asserting the values survive the boxes.
- `nativekit_ui_host_idle` loses `AppLoop`'s two allocations.
- The self-compile, the FFI suites and Wasm parity pass; the perf guard's metrics move only by what the commit records.

## Consequences

- An object with a `Null<S>` field is larger by the flag (the payload replaces the box pointer), and loses the box.
- `IrNullableScalarFlow` keeps its rule; fields and direct results stop being reasons to reject a group.
- Hot reload and debug metadata see the physical fields of a split field, as they already do for an optional value field.
- Library code stops needing hand-made presence flags (`hasLastFrame` beside a `Float`) to avoid allocating.

## Considered

- **Box at each escaping use.** Splits every group, but boxes once per use instead of once per value, which costs more
  in a loop than today.
- **Split fields only.** Removes the store's box and moves it to the first read into a local that reaches a return or a
  call: the measurement's last row becomes the cost.
- **A sentinel value** (NaN for `Float`, a reserved value for `Int`). `Int` and `Int64` have no spare value, and a NaN
  sentinel makes a stored NaN read back as null.
- **Small-box caches** (shared boxes for common values). Removes some allocations for small integers and none for floats,
  and makes identity of boxes observable.
- **Hand-written flags in library code.** What the language should do for every program; the reason this ADR exists.
