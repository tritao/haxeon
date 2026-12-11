# 39. Parallel closures check mutations and static state by inference

Date: 2026-12-10

## Status

Accepted, and built (*As built*, below).

## Context

Parallelizing compiler phases on HashLink (`HlSectionWriter`, `IrFunctionStages`, `IrVerifyStage`, `HlValidator`,
`IrGenerator`) surfaced the same class of data race repeatedly, in each case only at runtime:

- **Shared `static final` mutable buffers** (`ByteSink.scratch:Bytes`, `IrVerifyScratch` static fields): `final`
  freezes the binding, not the pointed-to object, so concurrent writers silently corrupted 4-byte headers or scratch
  arrays.
- **Unsynchronized `static var` counters and tables** (`IrFunction.lastVersion`, `IrSymbol.byFunctionKey` read
  without `lock` in `ofFunctionKey`, `SourceAnchors.find`): nothing checked that a function called from a worker
  thread avoided unsynchronized process-wide state, even though Haxeon already marks that state `@:processWide` for
  session isolation.
- **Captured mutable locals** (`IrVerifier.prepare`'s `made:Map<String, IrSignature>` lazily populated inside
  `signature(name)`): concurrent `StringMap.set` on HashLink corrupted hash bucket chains into an infinite loop
  (100% CPU hang with no error).

Every one of these bugs is static in nature: a function passed to `Parallel.forEach`, `Parallel.forEachWith`, or
`Thread.create` either mutated a captured non-thread-safe reference or reached unsynchronized mutable `static` state
transitively.

Considered and not chosen:

- **Explicit transitive `readonly` type qualifiers across the whole language (C++/D `const`, Pony `val`).**
  While sound, explicit `readonly` is viral: calling ordinary helpers from `@:parallel` forces `readonly`
  annotations onto hundreds of single-threaded methods and duplicates mutable vs `readonly` container overloads. It
  also adds a heavy new qualifier dimension alongside `Null<T>`, `struct`, generics, and stock-Haxe compatibility.
- **Actors / isolated heaps only.** Clean for coarse-grained server concurrency, but a poor fit for zero-copy
  shared-memory data parallelism (`Parallel.forEach` reading a 100 MB `ProgramFacts` or game scene graph) unless
  paired with immutable sharing anyway.
- **Runtime-only detection (TSan / debug map locks).** Useful as a safety net for C natives, but ships latent races
  on untested paths.

Haxeon already infers per-function effects and properties (`@:escaping`, purity, escape analysis) and enforces
`@:nullSafety(Strict)` and `@:processWide`. Inferring read-only / mutation effects at `@:parallel` boundaries avoids
the `const` virus while catching the same 100% of data races — and produces the exact borrowing/immutability facts
needed by both tracing GC optimizations and any future reference-counted collector (to elide retain/release and
avoid atomic refcounts on shared read-only graphs).

## Decision

1. **Data-owning `Mutex<T>` and `@:threadSafe` primitives in stdlib.**
   - Add a data-owning `Mutex<T>` (e.g., `locked.with(value -> ...)`) so protected data cannot be read or written
     without holding its lock (eliminating `IrSymbol.ofFunctionKey`-style mistakes by construction).
   - Mark intrinsically thread-safe types `@:threadSafe`: `AtomicInt`, `AtomicBool`, `Tls<T>`, `Lock`, `Semaphore`,
     and `Mutex<T>`.

2. **`@:parallel` closure boundary with inferred mutation and `static` checking.**
   Mark the work callback parameter of `Parallel.forEach`, `Parallel.forEachWith`, and `Thread.create` with
   `@:parallel`. For every `@:parallel` closure, the compiler checks two rules transitively across its call graph:
   - **No mutation of captured state:** The closure (and direct callees it invokes) must not mutate any captured
     local variable, its fields, or its elements, unless the capture is a `@:threadSafe` type or a disjoint
     per-index output slot (e.g., `ParallelOutput<T>` writing only at `index`). Ordinary single-threaded helper
     methods need **no** `readonly` annotation: the compiler infers whether a direct callee mutates its receiver or
     arguments. Only virtual/interface/extern/dynamic calls reached with a captured reference require an explicit
     `@:readOnly` (or `@:pure`) contract on the target declaration.
   - **No unsynchronized `static` mutable state:** No function reachable from a `@:parallel` closure may read or
     write a `static var`, or mutate a `static final` object, unless that `static` is deeply immutable (primitives,
     immutable enums/structs, unmutated `static final` tables) or typed as `@:threadSafe`.

3. **Debug-mode runtime safety net on HashLink.**
   Support a TSan build preset for native tests and parallel self-compile, plus optional debug concurrent-modification
   checks on `hl_hmap` / `hl_varray` so any race across C natives or unsafe FFI fails loudly with a stack trace
   instead of hanging.

## Consequences

- **Catches 100% of the races hit in Parallelism Slices 1–3 at compile time** (`ByteSink.scratch`,
  `IrVerifier.made`, `IrVerifyScratch`, `IrFunction.lastVersion`, `IrSymbol.byFunctionKey`, `SourceAnchors`).
- **Zero `const` virus:** Ordinary single-threaded code and collections need no `readonly` qualifiers; stock Haxe
  compatibility stays intact (metadata-only surface).
- **Zero runtime overhead** and **RC-ready:** Inferred read-only captures and non-escaping borrows give the IR
  optimizer aliasing/immutability proofs today and allow a future RC collector to skip atomic refcount ops on
  read-only shared graphs.

## Steps

1. **Stdlib `Mutex<T>` and `@:threadSafe` metadata.** Add `Mutex<T>`, annotate `AtomicInt`/`AtomicBool`/`Tls`/`Lock`,
   and migrate `IrSymbol`, `IrFunction.versionLock`, and `SourceAnchors`.
2. **Inferred mutation & `static`-state checker for `@:parallel`.** Walk `@:parallel` closures and their direct
   callees in the typer/analyzer to reject captured mutations and unsynchronized `static` access; support `@:readOnly`
   at virtual/interface/extern boundaries.
3. **Adopt across all parallel compiler stages** (`HlSectionWriter`, `IrFunctionStages`, `IrVerifyStage`,
   `HlValidator`, `IrGenerator`) and verify zero false positives.
4. **HashLink TSan preset.** Add a TSan build/test preset for native tests and parallel self-compile.

## As built

- **Stdlib `@:threadSafe` and `std.thread.Guarded<T>`:** `std.thread.Guarded<T>` (`stdlib/std/thread/Guarded.hx`) wraps
  shared mutable state behind a recursive `Mutex` with `with`, `withVoid`, `tryWith`, and `replace` (releasing via
  `defer`). `std.thread.{Mutex,Condition,Semaphore,Channel,ThreadLocal,Thread,Guarded}` and
  `sys.thread.{Mutex,Condition,Lock,Tls}` are annotated `@:threadSafe`.
- **Compile-time `@:parallel` checker:** `compiler.types.analysis.ParallelSafetyChecker` enforces captured-variable
  immutability (allowing disjoint `out[index] = ...` writes and `@:threadSafe` captures) and transitive
  unsynchronized `static` mutation checks on every closure passed to a `@:parallel` parameter, with tests in
  `tests/compiler/ParallelSafetyMain.hx` and `tests/programs/thread-guarded.hx`.
- **Adopted across parallel compiler stages:** `Parallel.forEach` and `Parallel.forEachWith` mark their `work` callback
  `@:parallel`, checking all parallel compiler phases (`FrontendGraphPhase`, `FrontendLoweringPhase`, `IrFunctionStages`,
  `IrVerifyStage`, `HlLower`, `HlSectionWriter`, `HlValidator`, `HlcModule`, `Wasm*`) on every self-compile.
- **TSan build preset:** `CMakePresets.json` provides the `tsan` configure and build preset (`-fsanitize=thread
  -fno-omit-frame-pointer -g1`) on Linux and macOS.
