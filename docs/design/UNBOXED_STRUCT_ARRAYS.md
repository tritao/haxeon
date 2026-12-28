# Unboxed struct arrays

Status: the storage is in use on every target; phase 1 below, access at the cost of a field, is done on HashLink's JIT and in AOT C,
and reading one field without copying the element is done on every target. Phase 2 is open.

This note answers two questions: how `Array<S>` of a `struct` is held, and what using an element costs. It continues
[VALUE_ARRAY_ACCESS.md](VALUE_ARRAY_ACCESS.md), which has the history of the inline reads, and [STRUCTS.md](STRUCTS.md), which has the
semantics of structs. The benchmark is [`benchmarks/struct-arrays`](../../benchmarks/struct-arrays/README.md).

## What was wrong

The work began from the belief that `Array<Vec3>` boxes its elements. It does not: `IrValueArrayProgramRewrite` gives every array of
structs flat storage, on all four backends, and a push or a write allocates nothing for the element. What was slow was reaching it. On
the benchmark, struct arrays were 3 to 37 times slower than arrays of class instances holding the same data, for two reasons:

1. **Only `Int` reads were inline.** A `Float`, `Float32`, `Int64`, `Bool` or reference field called a native, which found the array
   behind its header, checked the index and the presence bit and computed the slot, for each field. So did the check before a write in
   place, and the mark after a whole element's write.
2. **Reading one field copied the element.** `nodes[i].frame.x` called the element's getter, which loaded every field and returned
   them through a result area. Only writes went to the field in place.

## Layout

A value array has a header and up to three separately allocated lanes (`native/runtime/value_arrays.c`, `IrValueLaneLayout`):

| Lane | Holds | Collector |
|---|---|---|
| scalar | the numbers, Bools, tags and raw pointers of element 0, then of element 1, … | `MEM_KIND_NOPTR`: never scanned |
| reference | the managed references of element 0, then of element 1, … ; absent when the struct has none | traced |
| validity | one bit per element: whether it was written; only for arrays of non-null structs | `MEM_KIND_NOPTR` |

Each lane starts with an 8-byte type word. A nested struct's fields are leaves of the element, at any depth. For a **flat** struct
(numbers, Bools, raw pointers and structs of them), the element has exactly its C layout, padding included, and the stride is its
`sizeof`. For a struct that has references, the scalars are packed in 32- or 64-bit words. A nullable field has a presence byte.

Bytes for each element, against a class with the same fields:

| Element | Struct array, scalar + references | Indirections to a field | Array of class instances | Indirections |
|---|---|---|---|---|
| `Vec3` (3 `Float`) | 24 + 0 | 1, the lane | 8 + 32 | 2 |
| `BBox` (2 `Vec3`) | 48 + 0 | 1 | 8 + 24 + 2 × 32 | 3 |
| `UiNode` (`Rect` of 4 `Float32`, `Float`, `Int`, `Bool`, `String`, class) | 32 + 16 | 1 | 8 + 48 + 24 | 3 for `frame.x` |

Object sizes are the fields and the type word, before the allocator rounds them. Struct arrays add an eighth of a byte for validity.

By target:

| Target | Header | Lanes |
|---|---|---|
| HashLink JIT, AOT C | `hx_value_array`: a `varray` with an `HARRAY` type of its own, 32 bytes, then the lanes, strides and `Dynamic` bridges | as above |
| Wasm32 | 56 bytes: a marker, strides and lane pointers | the same shape, with 32-bit references |
| Wasm GC | a struct type that extends the array wrapper | `(array i32)` or `(array i64)` for scalars, `(array (mut anyref))` for references: the engine traces only the latter |

### HashLink's own support is not used

An `HSTRUCT` type in HashLink is an object without a header, held inline in its owner only through `HPACKED`. `hl_alloc_array` sizes
elements with `hl_type_size`, which for `HSTRUCT` is a pointer: a `varray` of it is an array of pointers. `hl_alloc_carray` does
allocate structs in a row, but as one untyped block with no length, capacity or growth, which the collector scans conservatively when
the struct has any reference. Neither can express growth, bounds, aliasing by `Dynamic` or a separate traced lane, so the storage is
Haxeon's own and needs no change to the VM. There is no `NativeArray` or `Vector` in the standard library; `Array` is the container,
and `ArenaSlice<T>` the one for scratch memory.

## Semantics

- **An element read is a copy.** `var v = points[i]; v.x = 99.0;` leaves `points[i]` as it was (and is reported as a lost change,
  W1004). This is what makes separate lanes and growth safe: no pointer into a lane is ever a value of the program.
- **An element expression is a place.** `points[i].x = 1.0`, `boxes[i].min.y += d` and `boxes[i].grow(0.5)` write the element. The
  array and index are kept, and each access computes the address again, so a call on the right that grows the array is safe.
- **Reads and writes stay inside the array** (ADR 0031): any other index throws `Array index out of bounds`, also for a read whose
  value nothing uses. An element that was never written throws `Null access`.
- **`Array<T>` in generic code.** Specialized generics see the struct array itself. Erased code and `Dynamic` go through the header's
  bridges, which box a copy of an element and check what is stored. An `Array<Dynamic>` that enters typed code keeps its identity: its
  header becomes a *forwarding header* that leads to the lanes.

The collector never scans an array of flat structs. With references it scans the reference lane only, so a `UiNode` costs it two words
and not the whole element. Reference writes go through the write barrier (`hl_gc_store_ref`).

## Phase 1

### Reading a field reads the field

`IrValueArrayProjection`, an IR rewrite that serves every target, replaces an element read by a check of the element and one read for
each field used, when

- every use of the element is a read of a field, directly or through struct fields of it, in the same block;
- between the element read and the last field read nothing writes an element or a field, or calls code of the program;
- each field is held in one slot, so not a nullable or an inline enum;
- no debug binding names the value, so a development build's debugger still shows the local.

Otherwise the copy stays. The generator emits a field read right after its element read, so the second condition holds for `a[i].f`
and is there for what other passes may put between.

### An element is checked once

Both HashLink backends lower an access as a check of the element followed by a plain load or store. The check is: the header leads to a
value array (resolved once for each array value, where it is defined), the index is below the size, and the presence bit is set. When it
fails, the row's own native is called, which finds the same and raises its error, so messages and stack traces are unchanged.

`HlArrayBounds` records the element, by array and index value, as proved. Later accesses of it skip the check:

- until a row that may run code of the program or shorten an array (`IrLoopBounds.keepsArrays`). Writes into an element do neither
  (`IrEffectQueries.keepsValueArrayElements`), so a read, an update and another field's read are checked once;
- into a block entered only from the one that proved it, so `if (boxes[j].min.x <= x && boxes[j].max.y >= y)` checks once. A block that
  begins a `try` hands nothing on: its handler can be entered after the array shrank.

A read proves presence, a write only the index. `__value_array_mark` is skipped for a present element and otherwise tests the bit before
calling the native.

The lane's address is loaded again for each access, on purpose: a push may move the lanes without shortening the array, so the proof
outlives an address.

### Results

Median ms of a round, 5 samples of 10 rounds, 2026-12-28, x86-64 Linux, both builds of the compiler in one rotation on one pinned CPU.
Other work kept the machine at a load near 20 of 20 CPUs, so read the ratios and not the digits; the `ui` times under 2 ms vary by a third.

| Workload | Target | Before | After | Speedup | Class instances | Flat `Array<Float>` | Peak RSS, before and after |
|---|---|---|---|---|---|---|---|
| `vec3` | AOT | 27.1 | 6.5 | 4.2× | 8.5 | 7.2 | 41.3, 41.4 MiB |
| `vec3` | JIT | 32.0 | 8.7 | 3.7× | 9.0 | 6.2 | 42.2, 42.2 MiB |
| `bbox` | AOT | 263.7 | 23.4 | 11.3× | 21.0 | – | 23.4, 23.3 MiB |
| `bbox` | JIT | 299.9 | 35.7 | 8.4× | 32.8 | – | 24.2, 24.1 MiB |
| `ui` | AOT | 34.8 | 1.0 | 35.3× | 1.1 | – | 20.6, 20.6 MiB |
| `ui` | JIT | 38.1 | 1.5 | 24.6× | 1.1 | – | 21.3, 21.2 MiB |

Allocations and peak memory did not change, as the storage did not.

`tests/programs/struct-array-element-access.hx` covers values, copies, growth, errors, forwarding headers and liveness of references on
all targets. Its `stale` cases were checked by breaking the rules above: a compiler that keeps proofs across a shrinking call, or hands
them to a handler, fails them.

## Phase 2

In the order of what they should give:

1. **Drop the presence test.** Since ADRs 0030 and 0031 a program cannot make an unwritten element by growing an array; what is left is
   the moment between an insertion and its mark, and `__array_clear_slot`. An array that knows it has no holes (a null validity lane)
   would make the check a bounds check, which a counted loop already proves.
2. **The stride as a constant.** It is loaded from the header, though the element type fixes it. As a constant it lets the C compiler
   strength-reduce the index and vectorize; it needs the layout on the IR operation (step 5 of VALUE_ARRAY_ACCESS.md).
3. **Inline reference writes**, with the barrier, in place of `__value_array_write_ref`.
4. **Zero-copy views for native code.** The scalar lane of a flat struct array already is a C array of the struct: `data + 8`, `length`
   elements, `Bytes.sizeOf<S>()` apart. A view for a vertex or uniform upload needs an API that keeps the lane alive and forbids growth
   while it is borrowed (a scoped span, ADR 0029), and that Wasm GC cannot offer, as its lanes are not in linear memory. Until then an
   `ArenaSlice<S>`, or `Bytes` with `setStruct`, is the way to fill a buffer without a copy.
5. **Iteration.** `for (p in points)` advances an iterator through two natives for each element. Lowering it to an index loop gives it
   the checks above.
