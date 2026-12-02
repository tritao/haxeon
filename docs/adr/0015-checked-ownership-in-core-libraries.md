# 15. Checked ownership annotations in the core libraries

Date: 2026-12-02

## Status

Proposed. Nothing is implemented. It narrows two entries of [LANGUAGE_ROADMAP.md](../design/LANGUAGE_ROADMAP.md)
("Move-only types and parameter ownership", "A collector-free subset") to what the core libraries need, and it is the
compile-time track of [COLLECTOR_PLAN.md](../design/COLLECTOR_PLAN.md) (decision 10).

## Context

The aim is memory management with the least overhead, at least in the core libraries (the standard library, the UI
framework, the compiler's own data structures), where annotations written by hand are acceptable.

Every runtime scheme pays on every program:

- **Tracing** pays in pauses proportional to the live data that holds pointers, and in memory held between
  collections. On the UI a collection is a fixed mark of the live heap. Making `Bytes` pointer-free, so the marker
  skips it, cut that mark by about a third: data the marker does not scan costs nothing.
- **Reference counting** pays on every pointer store, through a barrier that logs or counts, plus a tracer for cycles.
  C++- and Swift-style counting of locals is ruled out (COLLECTOR_PLAN decision 1).

Only work the compiler does ahead of time costs nothing at run time: values that are never allocated, allocations proven
not to escape, buffers whose single owner frees them. The compiler already does part of this. Scalar replacement removes
non-escaping value-class instances (INLINING_AND_VALUE_TYPES.md), flat structs are stored inline, and `scoped var` and
`defer` give deterministic cleanup.

Two things stop it going further:

- **Escape facts end at calls the compiler cannot see through:** interface and virtual calls, natives, recursion,
  and functions not inlined. An argument passed to such a call counts as escaped.
- **Large buffers become garbage when they are replaced,** and only a collection reclaims them. Examples: an array's
  storage when it grows, a map's table when it rehashes, a string builder's buffer, a frame's vertex data. Nothing
  says these buffers have one owner.

ARENAS.md considered explicit container ownership and set it aside, because it needed non-escape annotations across the
compiler and the standard library. This ADR limits the annotations to the core libraries, and keeps every other piece
of code collected, unannotated and unchanged.

## Decision

1. **An annotation is a claim the compiler checks, never a fact it trusts.** A wrong annotation is a compile error.
   Code generation acts only on proven facts, as with null safety. The one unchecked form is item 5, and it is confined.

2. **Non-escaping parameters: `@:noEscape`.** A parameter so marked may be read, passed on to other `@:noEscape`
   parameters, and used as a call receiver whose method's `this` does not escape. It may not be stored in a field, array
   or global, returned, thrown, captured by a closure that escapes, or converted to `Dynamic` or an interface.
   - The callee's body is checked against this. Interface and abstract methods carry it as part of their signature,
     and every implementation is checked.
   - Callers may then treat an argument passed only to such parameters as not escaping. Scalar replacement and stack or
     frame placement then apply across the call.
   - The annotation is also the incremental contract: a body edit that keeps the signature does not change any
     caller's code.
   - Inferred escape summaries (ARENAS.md, open decision 1) cover direct calls. The annotation is needed only where
     inference stops.
   - `this` takes the same rule through a method annotation, `@:noEscapeThis`.

3. **Owned storage: `@:owned` on a field.** The field holds the only reference to its block: an array storage, a
   `Bytes`, a native buffer. Reads of the field may only index it, pass it to `@:noEscape` parameters, or move it out
   with an explicit `take()`, which leaves the field empty. Assigning the field frees the block it replaces, and
   `dispose` (via `Disposable`) frees the current block. The checks are local to the declaring class: the field is
   private, and its value never leaves the class except through those three uses. Freeing uses a new runtime call
   (`hl_gc_free_block`). It returns the block to its page's free list, or to the line heap after COLLECTOR_PLAN
   phase 3, with no collection.

4. **Pointer-free layouts are a design rule, measured rather than annotated.**
   - Long-lived data in the core libraries is kept as flat arrays of scalars and structs, with indices or handles
     (the roadmap's generational handles) instead of object graphs.
   - The heap census reports live bytes by type and whether each is scanned. The largest scanned types are the work
     list.
   - No new annotation is needed: the types say it, since `Bytes` and arrays of Flat structs are allocated without
     pointers.

5. **`hl_gc_free_block` is also callable from natives and from `unsafe` code**, for the few buffers whose ownership the
   checks of item 3 cannot express. A verify mode, like `HL_GC_YOUNG_VERIFY`, poisons freed blocks and fails the next
   collection if any reference reaches one. The test suites and the UI soak run with it on.

6. **Not in this ADR:**
   - Move-only types as a language feature, `inout`, borrowed views stored in locals, owned strings and a second set
     of containers. These stay roadmap entries, each taken up on its own need.
   - Annotations outside the core libraries.
   - Any change to what unannotated code means.

7. **Syntax is metadata for now.** The compiler's own sources still build with stock Haxe until ADR 0006's migration
   completes, and stock Haxe ignores unknown metadata. So the compiler can use the annotations on its own data
   structures, which is the compile server's workload, before that migration. Whether they become keywords (`borrowing`, `owned`) is decided with ADR 0007's clean standard
   library, once the metadata forms have users.

## Consequences

- **Run time:** no barrier, count or check is added. The costs are a free call where an owned field is replaced, and
  fewer allocations where an escape is now disproved.
- **Collector:**
  - Owned buffers no longer wait for a collection, so the heap reaches the trigger less often.
  - Pointer-free live data shortens every mark, young or full.
  - Both help tracing now and would help counting later. If counting is ever adopted, a pointer-free block is never
    counted, and an owned block never needs a count.
- **Language:** core-library code carries annotations that ordinary code does not need. Errors in it are compile
  errors, apart from item 5, whose errors the verify mode finds.
- **Compiler:** needs an escape checker for annotated bodies, and use of the facts in scalar replacement and placement.
  The checker is a pass over IR facts the compiler already records (allocation sites, boxing rows, stores).
- **Targets:**
  - On Wasm GC, `hl_gc_free_block` is a no-op: the engine owns the heap. The checks still run, so code means the same
    on every target.
  - On Linear32, the free goes to its own collector's free list.

## Alternatives considered

- **Deferred reference counting (LXR, COLLECTOR_PLAN phase 5b):** safe and needs no annotations, but every pointer
  store pays. It stays the plan's option after phase 4, decided by measurement.
- **C++- or Swift-style counting of locals:** COLLECTOR_PLAN decision 1.
- **Trusted annotations without checks:** the cheapest to build, but one mistake is a use-after-free in a core
  library, and every program inherits it.
- **Full ownership for the language (Rust-like):** a second language beside Haxe's. The roadmap's collector-free subset
  records it as not planned as a whole.
- **Checked arenas for the compiler's temporaries:** built, measured, and not paying (ARENAS.md). Item 2's escape facts
  are what an unchecked arena release would need, if that is ever revisited.

## Implementation

Ordered by measured return, each step measured before the next. The steps, their gates and their estimates are in
COLLECTOR_PLAN.md, section "Overhead below the collector", steps O1–O5.

Not verified while writing:

- Whether Haxeon's parser keeps metadata on function arguments as stock Haxe does.
- Where array, map and buffer growth happen on each target, which is the list of first `@:owned` sites.
- How much of the UI's scanned live data is in types the core libraries own.
