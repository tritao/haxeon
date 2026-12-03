# 20. Declarations available on some targets: `@:only`

Date: 2026-12-03

## Status

Accepted. Decisions 1 to 4 are implemented, with `std.memory.Collector` the first user; decision 5 is later work.

## Context

Some declarations exist on some targets only. `std.memory.Collector` collects on every target with a collector, but its
controls and counters are HashLink's; Wasm GC leaves collection to the engine. Code said so with `#if`: the members in
`#if !wasm`, and a module that is no use on a target in `#if wasmgc #error ... #end`.

`#if` removes text before the parser sees it, so nothing downstream knows the declaration was there. A call to a member
another target has reads `Class<std.memory.Collector> has no field triggerFraction`, as if it were a typo; documentation
and completion built for one target never show the others' members; and which target has what is wherever the `#if`
lines happen to be, not part of any declaration.

## Decision

1. **`@:only(TARGET, ...)` on a declaration** says the targets it exists on. It goes on a type (class, interface, enum,
   abstract, typedef), on a member of a class, interface or abstract, and on a module-level function or variable. The
   targets are `hl` (HashLink, JIT and C), `hlc` (HashLink compiled to C), `wasm` (every Wasm target), `wasm32`, `wasm64`
   and `wasmgc`: the names `#if` tests for them. Any other name, or no name, is an error on every target.
2. **On any other target the declaration is not there**, as if `#if` had left it out: its signature and body are not
   typed, and nothing is generated for it. A body may use what only its targets have. The rule applies before any other
   check, so a declaration that is left out cannot conflict with one that is kept.
3. **What is left out is remembered for errors.** A use of it is `E1005`:
   `std.memory.Collector.triggerFraction is only available on hl`, and for a type, `app.Overlay is only available on hl
   and wasm32`, wherever a name means it: an import, a type annotation, a call, a read. A module that uses `@:only` is
   parsed again when the target changes.
4. **`#if` stays for the rest.** A module that is no use on a target keeps `#if TARGET #error "..." #end`, whose message
   says why (`std.net`: a Wasm module has no sockets until its host offers them); `@:only` is for declarations in a module
   that is of use there. `#if` also stays for what is finer than a declaration (statements, expressions, an import a
   target lacks) and for the rare declaration whose signature differs per target.
5. **Later: tools see every declaration.** The record of what was left out carries its span and targets, so completion
   and documentation can list a member with the targets it is on; they read only the kept declarations today.

## Not chosen

- **Explaining `#if` after the fact.** On an unknown member, find the branch `#if` left out that declares it and name
  its condition. It needs the left-out text parsed again on the error path, which fails where a branch splits a
  declaration, and it helps errors only.
- **A define expression as the argument** (`@:only(!wasm)`). A list of targets says where a declaration is, so an error
  and a document can say it; an expression says only where it is not.
- **Keeping the declaration and rejecting each use.** Its body would still be resolved and typed on every target, so it
  could not use what only its targets have, which is the reason to mark it.

## Consequences

- `std.memory.Collector`'s controls and counters are `@:only(hl)`; wasm32 has its `collect`, `collectFully` and
  `collections`, and on Wasm GC the module is an `#error`.
- The Wasm parity suite's `native-only` mode expects a program to stop at an "is only available on" error, or at a
  module's `#error`.
- The typer does not see target-only declarations at all, so a target-only member of an interface is left out of what
  implementing classes must provide on the other targets.
