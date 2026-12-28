# 18. Small arrays: fixed arrays, `BoundedArray` and `SmallArray`

Date: 2026-12-02

## Status

Accepted, staged, except decision 5: `SmallArray` waits for the census (Order, step 1) to show the arrays it is for.
Nothing is implemented beyond what [STRUCTS.md](../design/STRUCTS.md) already records. It builds on
[ADR 0007](0007-standard-library-layout.md) (`std.collections`) and on the struct design's fixed arrays and generic
structs. [ADR 0015](0015-non-escaping-closures-and-owned-storage.md) is the collector's side of the
same cost: it frees storage replaced on growth; this record avoids allocating it for short lists.

## Context

An `Array` costs two allocations on HashLink, the array object and its backing store, and the same or more on the Wasm
targets. Many arrays never hold more than a few elements: a node's handful of children, a style's few shadows, an
instruction's arguments, a lookup's candidates. Other languages keep the first few elements inside the value or object
that holds the list (Rust's `smallvec` and `arrayvec`, C++26's `std::inplace_vector`, LLVM's `SmallVector`, Swift's
`InlineArray`), and allocate only past them.

The growth policy cannot do this. STRUCTS.md ("Array capacity policy") requires the next policy to "resolve the
small-array allocation and memory cost", and every candidate so far (factor 2, factor 1.5, a minimum first capacity)
raised HashLink memory ([VALUE_TYPES.md](../../packages/ui/docs/VALUE_TYPES.md#rejected-growth-policies)). A policy
can only choose the backing store's size; it cannot remove the store.

Three things stand in the way today:

1. **Fixed arrays are designed, not built.** STRUCTS.md describes `var slots:Int32[4];` in a flat struct. Nothing in the
   compiler implements it, and the design covers flat element types only.
2. **Generic structs share one layout.** A field of a type parameter holds a reference, so a number or a struct in it
   is boxed: one allocation per element, which defeats the purpose. Generic classes already get specialized layouts for
   struct arguments (GENERIC_SPECIALIZATION.md, `layout`); generic structs do not, and neither gets one for scalars.
3. **There is no way to write the capacity as part of the type.** A library type would need one declaration per size.

A fourth constraint decides the shape: **struct bindings copy.** A struct holding its first N elements inline and a
heap `Array` past them would, when copied, share that array between the two copies. A write through one would show
through the other for long lists and not for short ones. Making the copy deep hides an O(n) cost in every binding, and
copy-on-write needs a uniqueness check the collector does not give. A value type with a spill array is therefore not
on offer; Rust's `smallvec` gets away with it only because Rust moves values rather than copying them.

## Decision

1. **Fixed arrays for any element type.** `T[N]` is a field type in structs and classes, and a local type. `N` is a
   compile-time constant and `length` folds. Indexing is bounds-checked. Elements are stored inline using the same scalar
   and reference lanes as an `Array` of structs, so managed elements are traced and scalar ones are not. Flat and
   portable when its element type is, as STRUCTS.md already says. Copying the holder copies the elements.

2. **Integer type parameters.** A type parameter may be declared as an integer, `struct BoundedArray<T, N:Int>`, and used
   only as a fixed array's length or read as a constant inside the body. An argument is an integer literal, a named
   integer constant or another integer parameter; there is no arithmetic on them and no inference of them from values.
   Each value of `N` is a distinct type. This is all `BoundedArray` and fixed arrays need, and not general const
   generics. This follows Swift's integer generic
   parameters (`let N: Int`), with a narrower use, and is not Haxe's.

3. **Generic structs and classes get one layout per instantiation when a type parameter shapes their layout**: when it
   is a fixed array's element type or length, or a struct or scalar stored in a field. This extends the existing
   `layout` specialization from class owners with struct arguments to structs and scalars. Bodies follow their layout,
   as they do for classes today. A type parameter used only behind references keeps the shared layout and body.
   *Built for structs and scalars stored in a field ([STRUCTS.md](../design/STRUCTS.md#generic-structs)); fixed arrays and integer
   parameters are not.*

4. **`std.collections.BoundedArray<T, N:Int>`, a struct.** Up to `N` elements inline plus a length, no heap storage.
   Pushing past `N` is an error the caller sees (`push` returns a must-use `Result`, as C++'s `try_push_back` or
   `arrayvec`'s `try_push`). Copies are independent. This is the type for lists with a known bound.

5. **Deferred: `std.collections.SmallArray<T, N:Int>`, a class.** The first `N` elements live in the object itself, past
   them a heap array holds all of them (the inline slots are then unused, as in `smallvec`). It is one allocation for up
   to `N` elements, against an `Array`'s two. Being a class, it is shared by reference like `Array`, so there is no copy
   question. This is the type for lists usually small but unbounded. It saves one allocation while the list stays small,
   but every access pays a branch on where the elements are, and it is a second growable-array API beside `Array`. The
   collector's measurements so far (young collections did not pay on the UI) suggest short-lived small arrays already
   cost little, so it is built only if the census finds many arrays that usually stay below a few elements yet sometimes
   grow.

6. **`BoundedArray` (and `SmallArray`, if built) takes `Array`'s method names** where the meaning is the same
   (`length`, `push`, `pop`, indexing, `for` over elements, `resize`, `clear`) and converts to an `Array` explicitly
   (`toArray()`), never implicitly.

## Order

1. **Measure first.** A HashLink allocation census of arrays by their largest length over their lifetime, for the UI
   showcase, the editor actions and a self-compile. It says which holders are worth converting and what `N` to try. If
   few arrays stay small, stop here and record why.
2. Fixed arrays (decision 1), with fixtures on HashLink, Wasm32 and Wasm GC.
3. Per-instantiation layouts (decision 3), then integer parameters (decision 2).
4. `BoundedArray`, then convert the holders the census found, measured with the census and perf-guard. `SmallArray`
   (decision 5) is decided again with the census's numbers.

## Consequences

- Allocations drop where lists are short; each conversion is justified by the census, not done wholesale.
- More code: each instantiation of a layout-shaped generic is its own body. The census decides where that is worth it,
  and the compiler's own sources cannot use these types while they must build with stock Haxe.
- **Backend cost of indexing.** HashLink has no indexed access into an object's fields, and Wasm GC struct fields have
  static indices. Expanding `T[N]` into `N` fields makes a dynamic index a branch table. That is cheap for small `N`
  and is what these types are for; a large `N` belongs in an `Array`. Wasm32 and flat layouts index by address.
- `BoundedArray` makes overflow a visible result instead of a silent allocation, which is the point of choosing it.

## Considered

- **A struct with a spill array** (Rust's `smallvec` as a value): rejected for the copy aliasing above.
- **Deep copy or copy-on-write for that struct:** a hidden O(n) per binding, or a uniqueness check the runtime lacks.
- **One type per capacity** (`SmallArray4<T>`, `SmallArray8<T>`) instead of integer parameters: no language change, but
  a family of near-identical declarations and no way for user code to pick another size.
- **A better growth policy:** cannot remove the backing store, and every candidate measured so far raised memory.
- **A class-only `SmallArray` now, without the compiler work:** possible today, but its type-parameter fields would box
  numbers (classes get specialized layouts for struct arguments only), costing an allocation per element instead of
  saving one, and it needs one declaration per capacity.
