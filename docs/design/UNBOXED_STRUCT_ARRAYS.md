# Unboxed struct arrays

Status: the storage is in use on every target; phase 1 below, access at the cost of a field, is done on HashLink's JIT and in AOT C,
and reading one field without copying the element is done on every target. Phase 2, one comparison to check an element, inline
reference writes, loops without an iterator and the elements as `Bytes`, is done on HashLink; what is left is at the end.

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

On HashLink the header also keeps `present`, a number of leading elements known to be written (phase 2).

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

A read proves presence, a write only the index. `__value_array_mark` is skipped for a present element and otherwise tests for it before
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

### One comparison proves an element

An array of non-null structs with an unwritten element is rare, but possible: between an insertion and its mark, after
`__array_clear_slot` (which maps use), and where an `Array<Dynamic>` that holds nulls enters typed code. Phase 1 therefore loaded and
tested a bit for every element checked. Now the header has `present`: every element below it was written. The runtime keeps it where it
sets and clears the bits (`hx_value_array_set_valid`) and where it publishes a length, with the invariants

- `present <= size`, and every bit below `present` is set;
- `present == size` whenever no element is unwritten, which it knows from a count of the bits set.

So `index < present`, unsigned, proves both the index and the element, and is the only test a dense array takes. When it fails, compiled
code tests the size and the bit as before, so an element after a hole is still read inline, and a hole still throws `Null access`. A
hole ends when it is written; the array is dense again when its last one is, or when it is cut off.

On the JIT two more things had to change for this to show. The call that a failed check makes is written after the function's body, so
that a loop has no call in it and its values stay in registers; a function with a `try` keeps it in place, as the VM asks that the code
of a try be written between the try and its handler. And an element's offset in its lane, `index * stride`, is kept for the blocks that
only the one that computed it leads to.

### Reference writes

`items[i].owner = value` stores into the reference lane inline, with the collector's write barrier: `OSetMem` of a pointer on the JIT,
`hl_gc_store_ref` in C. The index is checked as for any write.

### Loops

`for (p in points)` and `for (i => p in points)` already were loops over the index wherever the function has no `try`
(`IrIteratorReplacement`), which this note had wrong. In a function with a `try`, and for arrays of enums and nullable structs, each step
called two natives. `IrValueArrayIteration` now replaces those iterators too, on every target, when one `hasNext` and one `next` are all
that uses the iterator and every way round the loop is past the read, a handler's included. The length and the element are read at each
step, as the iterator reads them, so a body that grows or shortens the array sees the same elements. An iterator that is stored, passed
on or advanced twice stays one.

### The elements as bytes

```haxe
struct Instance { public var x:Float32; public var y:Float32; public var color:Int; }

buffer.update(Bytes.viewStructs(instances)); // the array's own memory
buffer.update(Bytes.ofStructs(instances));   // a copy, on every target
```

`Bytes.viewStructs` is a `Bytes` over the scalar lane: `length * Bytes.sizeOf<T>()` bytes, each element in its C layout. It is a
`Bytes` because that is what the graphics packages and C imports take already.

- **Only flat structs.** `T:Portable` rejects a struct with a reference or a nullable field when it is compiled, and names the field.
  The runtime checks again: an array of numbers, a reference lane or another stride is an error.
- **Only whole arrays.** An array with an unwritten element throws `Null access`, as reading it does.
- **It cannot dangle.** The view keeps the lane alive and follows it when the collector moves it. Growth, which otherwise frees the old
  lane at once, leaves a lane that was viewed to the collector.
- **It is a view until the array grows.** Writes are seen both ways; after growth the array's elements are elsewhere and the view has
  the old ones. So a view is made where it is used. Its bounds are fixed when it is made: elements removed later read as zeros.

Only HashLink has it (`@:only(hl)`). Wasm GC cannot, as its lanes are not in linear memory; Wasm32 could, but its runtime has no such
function yet. `Bytes.ofStructs` gives the same bytes everywhere.

### Results

Median ms of a round and, in parentheses, the fastest sample; 13 samples of 10 rounds, 2026-12-28, x86-64 Linux, both builds of the
compiler in one rotation on one pinned CPU. "Before" is phase 1. Other work kept the machine at a load of 19 to 26 on 20 CPUs, so a
difference of a few percent is noise.

| Workload | Target | Before | After | Class instances | Flat `Array<Float>` |
|---|---|---|---|---|---|
| `vec3` | AOT | 5.37 (4.47) | 5.47 (3.98) | 8.20 (7.58) | 5.75 (4.60) |
| `vec3` | JIT | 8.36 (8.06) | 7.36 (6.81) | 8.62 (7.36) | 6.17 (4.98) |
| `bbox` | AOT | 22.50 (21.65) | 20.49 (19.86) | 20.44 (20.10) | – |
| `bbox` | JIT | 37.03 (34.79) | 32.27 (30.80) | 32.31 (31.00) | – |
| `ui` | AOT | 0.66 (0.61) | 0.58 (0.53) | 0.72 (0.54) | – |
| `ui` | JIT | 1.30 (1.23) | 1.03 (1.01) | 0.85 (0.65) | – |
| `forin` | AOT | 2.64 (1.92) | 2.50 (1.69) | 4.17 (3.81) | – |
| `forin` | JIT | 3.89 (3.51) | 3.31 (2.80) | 4.21 (3.53) | – |
| `pairs` | AOT | 2.90 (1.91) | 2.45 (1.97) | 3.83 (3.30) | – |
| `pairs` | JIT | 3.65 (3.31) | 3.03 (2.68) | 3.93 (3.42) | – |
| `guarded` | AOT | 3.50 (3.25) | 3.49 (3.21) | 3.94 (3.78) | – |
| `guarded` | JIT | 7.40 (6.80) | 5.26 (5.00) | 4.22 (3.93) | – |
| `refs` | AOT | 0.88 (0.88) | 0.30 (0.29) | 0.32 (0.30) | – |
| `refs` | JIT | 0.97 (0.96) | 0.34 (0.34) | 0.29 (0.25) | – |

What it says:

- **`vec3`** is ahead of classes on both targets, by a third in C and by about a seventh on the JIT, which phase 1 left level. In C phase
  2 changes nothing measurable here, and it is as fast as the flat floats.
- **`bbox`** no longer trails classes but does not beat them: they are level, on both targets. The sweep's time is mostly mispredicted
  branches on where boxes end, which no layout changes.
- **`refs`** is about three times faster, and level with classes in C; on the JIT classes are still a little faster.
- **`forin`** and **`pairs`** gain from the cheaper check on the JIT and are ahead of classes. **`guarded`** gains on the JIT, where
  classes stay ahead: a function with a `try` keeps its values in memory and the failed checks' calls in its loop.
- **`ui`** on the JIT is still behind classes: its elements use both lanes, and each address is computed with a stride read from the header.

Memory and allocations did not change.

`tests/programs/struct-array-iteration.hx` covers loops (in a `try`, nested, left early, over an array that changes), unwritten elements
and their filling, reference writes across collections, and the bytes: their layout, sharing, growth and life. `BytesStructMain` covers
the types `viewStructs` and `ofStructs` reject.

### What is left

1. **The stride as a constant.** It is loaded from the header, though the element type fixes it. As a constant it lets the C compiler
   strength-reduce the index and vectorize; it needs the layout on the IR operation (step 5 of VALUE_ARRAY_ACCESS.md).
2. **`viewStructs` on Wasm32**, as above.
3. **A loop's check once.** A loop to `points.length` whose body keeps the array could check that the array is dense before it and
   nothing inside.
