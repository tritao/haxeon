# Demand typing (design note)

Status: proposed 2026-11-28. Chosen over raising the small-project perf baseline when the standard streams moved onto
`std.io` ([ADR 0007](../adr/0007-standard-library-layout.md) section 10).

## Problem

A build types and lowers the body of every function of every module it loads, and then prunes what the entry does not
reach ([REACHABILITY_WALK.md](REACHABILITY_WALK.md)). Loading follows imports and mentions, so a program pays for every
function of every class it names, called or not. `Sys` names its streams, its streams name `std.io` and `std.fs`, and a
program that only calls `Sys.println` types all of them.

Measured on `tests/perf/small-project` (five sources, `Sys.println`, `sys.io.File.getContent`) after the standard
streams moved: 430 functions typed and lowered; the type-aware walk reaches 84 of them at the prune point, and 65 reach
the output. Four functions in five are typed, lowered, checked and thrown away. The standard library grows by package
(ADR 0007), and each package adds to what every program types.

## Decision

A build types a library function's body when the program reaches it, not when its module is loaded.

- **The project's own sources are typed whole**, as now: every error in code its author wrote is reported, reached or
  not. `haxeon check` of a package types every source of that package, the standard library's included.
- **A library's bodies are typed on demand**: the standard library and every dependency. A body nothing reaches is not
  typed, lowered or emitted, and a type error in it is not reported to a program that does not reach it. Its own
  package's check reports it; CI checks the standard library and each first-party package whole.
- **Signatures stay eager.** Every loaded declaration's signature, fields and layout are typed as now: overload choice,
  conformance, conversions and the live layout need them. Only bodies move.

## Reached

A body is reached by the rules of the type-aware walk, applied while typing instead of after it, so typing and the prune
agree by construction:

1. **Roots**: the entry; every function of the project's own sources; the static initializers of every class whose
   statics are read; `@:keep` and `@:expose` functions; native callbacks; the functions the compiler itself names
   (`StdlibNames`), which lowering may call without the source naming them.
2. **Direct edges**: a call, a closure or a field read of a static, by name.
3. **Created classes keep all their methods**: a class is created when a reached function constructs it or mentions its
   type, as the walk counts it. Its methods, instance initializers and those of its bases are reached, since dispatch,
   `toString` and reflection reach a method by name.
4. **Generated functions** (wire codecs, flags, enum providers) are reached through what reached their subject.

The walk runs over each function's IR as it is generated: a typed body is lowered, its edges added to the worklist, and
the worklist typed until it is empty. A function typed in an earlier build and kept contributes its recorded edges
without being typed again.

## Incremental builds

What is typed is a function of the program, not of the build's history: an edit that reaches a new library function
types it; one that stops reaching a function drops it, as the prune does now. `--check-reuse` (a warm build equals a
cold one) and the warm-edit sweep must hold with demand typing on. A live module's layout keeps every declared method as
a stub ([LIVE_PRUNING.md](LIVE_PRUNING.md)), so reaching a body later fills a stub and moves no layout.

## Gates

- Self-compile byte-identical before and after: the compiler is a project whose output already equals what the walk
  reaches, so typing less must change no byte.
- The driver (plain and live), Wasm parity, the differential suite, `--check-reuse` and `--elaborate-generics`, and a
  whole-package check of the standard library and the first-party packages.
- `scripts/perf-guard.py`: the small-project metrics return under their baseline without a raise. The self-compile
  barely moves, since the compiler reaches 93% of what it types.

## Steps

1. **Record**: count, per build, the bodies typed and the bodies the walk reaches (the report above), on the corpus, the
   self-hosting project and the app.
2. **Demand**: type library bodies through the worklist; the project's own bodies are roots.
3. **Check whole**: a CI step that types the standard library and each first-party package whole, so a body no test
   reaches still has its errors reported.
