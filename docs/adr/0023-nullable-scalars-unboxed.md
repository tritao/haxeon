# 23. A nullable scalar is a flag and a value, boxed only where it meets a boundary

Date: 2026-12-04

## Status

Implemented: steps 1 (fields), 2 (results on HashLink and HL/C), 3 (results on Wasm) and 4 (captured variables).
Arguments of direct calls (decision 5) came with step 2 on HashLink and HL/C and step 3 on Wasm. See
[As built](#as-built).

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
- Its candidates take nullable scalar arguments split (specializations, now `$nullable-scalar:split:`), so arguments of direct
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
   - a field of a value, of a native layout or of an anonymous structure (decision 3);
   - an argument or result of a call the compiler does not resolve to one function: a virtual method with more than one
     implementation, a closure value, an interface method, an extern.

   Reading from a boundary unboxes in the same place.

2. **Never more boxes than today.** A value that reaches a boundary keeps its box where it is made, as now: boxing at
   the boundary instead would box once per use, and a value made before a loop and stored in it would box on every
   iteration. What changes is what counts as a boundary: a field of a class (decision 3) and the result of a direct call
   (decision 4) no longer do, so `IrNullableScalarFlow` splits the groups that only reach them,
   and a field read and a direct call's result become values it can split.

3. **Fields.** A `Null<S>` field of a class is two physical fields, the flag and the payload, named as
   `IrInlineValueLayout` names an optional value's slots (`$inline:<length>:<name>:present` and `:value`). The layout is
   decided where the class's object is made (`IrProgramAssembler.classObject`) and the accesses where they are generated
   (`IrBuilder`): a store writes both, a read gives the pair. No later stage rewrites bodies or declarations for it,
   so a compile server keeps one body per function and one table of objects per build. Reflection keeps seeing one field
   by its declared name: on Wasm the generated reflection reads the declared fields back from the slots, and on HashLink
   every dynamic field access goes through the runtime's reflection natives, which look for the two slots when an instance
   has no field of the name, and list the field once. Interface fields are reached through generated accessors, and a
   structure is a record of its own (a cast from `Dynamic` copies), so neither sees the physical fields.

   A late stage that rewrote the declarations and every access (in `IrOptionalFieldStorage`'s plan, as optional value
   fields are) was built first: it kept a second body of each function that touches such a field and made the program's
   object table again on every build, which a compile server pays on every edit.

   A rule that kept a field boxed unless no instance of its class reaches `Dynamic` was measured first: in the idle UI
   program that whole-program reach covers every class, `AppLoop` included, so it would split nothing.

4. **Results.** A function returning `Null<S>` that its callers call directly returns the flag and the payload: on
   HashLink and HL/C through the caller's result area, as a struct result does; on Wasm as a pair value, which Wasm's
   scalar ABI returns as two results, as it returns a struct. A call of an overridden method goes through its class's
   entry (`$class-call:C:m`, docs/design/INTERFACE_VALUES.md), whose arms call each override directly, so its
   specialization splits as any function's does. Method values, reflection and a live HashLink build's class calls keep
   the boxed result and arguments, through the method's dispatch entry.

   A function's specialization (`IrNullableScalarFlow.SPLIT_PREFIX`) takes the arguments it can split and, when every value it
   returns is split in it, stores the result's flag and payload into the caller's result area before it returns; one that
   returns a box it was given or read would make its caller box it again, so it keeps the boxed result. A call that resolves to
   the function and passes a split value for each argument the specialization splits calls the specialization, and its result
   is a flag and a payload the flow splits in the caller, or made one value (the make helper of decision 3) where the caller
   needs the box: there the box is made where the function would have made it. The function itself stays, boxed, for every
   other call.

5. **Arguments** keep the existing split clones, which become the general rule's argument case: a specialization splits each
   argument it can, not all or none.

6. **Captured variables.** A closure's cell and its environment are classes the compiler makes, and a `Null<S>` in one is
   stored as a field of any class is (decision 3): the cell of a captured local that is written (or that a handler reads),
   and an environment's field for a value captured without a write. Nothing asks what class they are or reflects on them,
   so only their layout changes (`IrProgramDeclarations.closureObjectsFrom`). As with a field, a read that goes straight to
   a boundary (`() -> last`, whose result a closure call boxes) boxes on each read, where the boxed cell boxed on each
   write: a captured value read that way more often than it is written allocates more than it did.

Equality, `??`, `!`, and `if (x != null)` read the flag and the payload; none of them makes a box.

## Order

1. Fields (decision 3), at generation, with reflection in `native/runtime/reflection.c`; a read is a
   `make(present, payload)` and a store a presence test and a `payload or zero`, helpers `IrNullableScalarFlow` splits
   where the value is split (`MAKE_PREFIX`, `PAYLOAD_PREFIX`).
2. Results on HashLink and HL/C (decision 4), through result areas, in the specializations of `IrNullableScalarFlow`: a
   specialization that returns through an area takes the private scalar ABI's name (`IrScalarArguments.PREFIX`), the only
   one the verifier lets a result area cross.
3. Results on Wasm32 and Wasm GC: a specialization returns a value of its scalar's pair
   (`IrNullableScalarFlow.RESULT_OBJECTS`, `$nullable-scalar:result:<scalar>`, a flag and a payload), which
   `WasmScalarAbi` returns as one Wasm result per field and the caller reads back without a box. The pairs are declared
   with every Wasm program, the same five whatever it returns, so a compile server's object table does not change with
   what a build splits; reflection leaves them out, since no program sees one as a value. How a split result crosses a
   call is the target's (`IrNullableScalarFlow.NullableScalarResults`); what is split is decided once for both.

4. Captured variables (decision 6).

Each step lands alone, with its row of the measurement at zero. Measured on HashLink for steps 4 and 5, 1,000 iterations
of each:

| Operation | Before | After |
|---|---:|---:|
| A captured `Null<Int>` written each iteration, read and tested through a closure | 979 | 0 |
| Passing `Null<Int>`, `Null<Float>`, `Null<Bool>` or `Null<Int64>` to a direct call | 0 | 0 |
| A captured `Null<Int>` written once, returned by a closure each iteration | 0 | 1,000 |

(The first row's 979 beside 1,000 iterations is the values HashLink does not box afresh; the closure, its environment and
the cell are still made, once.) What still boxes a nullable scalar passed between functions is the boundaries of decision 1:
a closure value's arguments and result among them.

## Acceptance

- A test program, run on the VM, HL/C, wasm32 and Wasm GC, for each row of the measurement, for arguments, for captured
  variables and for a field of every
  scalar width, asserting zero allocations for 1,000 iterations; and the same program through `Dynamic`, reflection, a
  generic container and a virtual call, asserting the values survive the boxes.
- `nativekit_ui_host_idle` loses `AppLoop`'s two allocations.
- The self-compile, the FFI suites and Wasm parity pass; the perf guard's metrics move only by what the commit records.

## As built

Checked 2027-01-02 against the implementation.

- **Every scalar width.** `IrNullableScalarFlow.inner` splits by compute type (`I32`, `I64`, `F32`, `F64`, `Bool`), and a
  field's layout is decided on the compute type of what it declares, so the sized scalars of
  [ADR 0024](0024-sized-scalars-complete-types.md) split too. Measured on HashLink, 1,000 iterations each, 0 allocations: stores into
  `Null<Int8>`, `Null<UInt8>`, `Null<Int16>`, `Null<UInt16>`, `Null<UInt32>`, `Null<Float32>` and `Null<Int>` fields, and
  tested results of `Null<Int16>`, `Null<UInt32>` and `Null<Float32>`.
  `tests/programs/nullable-scalar-fields.hx` holds the sized fields.
- **`IrNullableScalarFields` is not a leftover of the boxed form.** Reference classes split
  `Null<Int8/UInt8/Int16/UInt16/UInt32>` at layout time (`IrObjectLayout`), so their payload fields narrow as ordinary
  scalar fields; `IrNullableScalarFields` remains required for unsplit narrow nullable scalar fields on value classes
  (`struct`) and native layouts (decision 1's boundaries), narrowing the stored boxed payload to the declared width.
- **Dead helper cleanup.** Removed unreferenced helpers left over from earlier revisions: `IrOptionalValueFlow.isCopyName`,
  `IrOptionalValueFlow.addHelpers`, `IrOptionalValueFlow.helperValue`, and `IrOptionalFieldStorage.isHelperName`.
- **The idle UI frame.** Step 1 removed `AppLoop`'s two allocations and lowered `nativekit_ui_host_idle`'s budget from
  11 to 9.
- **The boxed result that remains** is the function itself, which stays for the calls decision 1 calls boundaries.
  `NullableScalarResults.Boxed` (no result split) is chosen by no pipeline target; it is `IrNullableScalarFlow.rewrite`'s
  default, which tests call.

## Consequences

- An object with a `Null<S>` field is larger by the flag (the payload replaces the box pointer), and loses the box.
- `IrNullableScalarFlow` keeps its rule; fields, captured variables and direct results stop being reasons to reject a group.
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
