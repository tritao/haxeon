# 14. Read-only values in the language

Date: 2026-12-01

## Status

Proposed: a stub that records the question and the options. Nothing is decided. It builds on
[ADR 0007](0007-standard-library-layout.md), which gives the standard library its own clean API.

## Context

Haxe has one kind of `Array` and one kind of `Map`, and both are writable. Read-only views exist only as library abstracts:
`haxe.ds.ReadOnlyArray`, and `compiler.core.ReadOnlyMap` in the compiler, since stock Haxe has no read-only map. Each view is
an abstract over the writable type: it hides the writing methods, costs nothing at runtime, and a cast turns it back.

The compiler uses them for values many owners share: an empty list that every owner without entries points to, or a view
of an instruction's own arguments. The type keeps a caller from writing into what the others see. `CompilerStaticsMain`
accepts a shared `static final` declared read-only without a reason. Its other shared statics must say why they may be
shared (`@:processWide`).

The compiler's sources must keep building with stock Haxe, so whatever the language adds here, the compiler cannot use
it until that changes. The question is about Haxeon programs.

## Questions

1. **What read-only means:** "this reference cannot write", like Kotlin's `List` against `MutableList` or TypeScript's
   `readonly T[]`; or "no one can write", an immutable value that can be shared freely. The first is cheap and is what
   the library abstracts give. The second needs ownership or copying rules.
2. **Where it lives:** in the standard library's collection types (ADR 0007's `std.*`): a read-only interface or view per
   collection, with the writable one converting to it. Or in the type system: a modifier any type can take, with rules
   for generics (is a `ReadOnly<Array<Child>>` a `ReadOnly<Array<Parent>>`?), conversions and nullability.
3. **How deep it goes:** only the collection itself, or its elements too (a read-only list of mutable objects).
4. **Haxe code:** what the compatibility package's `Array` and `Map` become toward the read-only views, and whether
   `haxe.ds.ReadOnlyArray` maps onto the new view.

## Options

- **A. Library views only.** Read-only views for each `std` collection type, as abstracts or interfaces. Covers the
  common case (returning a view of internal state) with no typer rules. A cast still turns a view back.
- **B. Views plus checked conversions.** As A, but the compiler refuses the cast from a view back to the writable type
  outside the collection's own module.
- **C. A type modifier.** A language-level `readonly` (or `const`) on any type, checked by the typer. This needs
  variance rules for generics and the most work, and it brings the most surprises for Haxe code.

## Consequences

To be written with the decision.
