# 36. A function is lowered to IR as soon as it is typed

Date: 2026-12-08

## Status

Proposed.

## Context

A build types the whole program, then publishes it: `FrontendCompilation.publishFunctions` walks the typed functions, files
each into its module's state and lowers it to IR (`IrGenerator.generateFunction`). IR generation waits for the end of
typing because it reads `ProgramFacts`, which is derived once from the finished typed program (`ProgramFacts.of`), and the
objects the program declares (`IrProgramAssembler.objectsFrom`).

So at the end of typing the typed body of every function is alive at once, and that is where a cold build's memory peaks. A
heap census at each collection of the frozen self-compile (`HL_GC_CENSUS_AT=0`, after ADR 0034 and the allocation cuts of
2026-12-08) shows:

| collection | when | live |
|---|---|---|
| 1 | after semantic analysis | 297 MB |
| 2 | at the end of typing, before publication | 351 MB |
| 3 | after publication | 208 MB |
| 4 | in the IR passes | 233 MB |
| 5 | in HashLink lowering | 221 MB |

Resident memory peaks at collection 2. Of its live data, typed trees hold about 70 MB by nearest owner (expression kinds 34,
expressions 28, statements 9), with their arrays and strings on top; by collection 3 they are gone. A collection runs after
every gigabyte allocated, so peak is about the data live at a collection plus that gigabyte: the typed trees of the whole
program are the largest part of the peak that no later phase needs.

What IR generation of one function reads is mostly settled before any body is typed: enum layouts, class bases, value
classes, equatable and observable hierarchies and interface contracts come from declarations. Two kinds of fact are made
while bodies are typed: the specialized owners of generic classes (`genericOwnerAliases`) and the objects closures need
(closure environments and cells). A function's own typing makes the ones it uses, or the typing of something it called first
(demand-driven typing types a callee before its caller reads its signature).

## Decision

1. **A function is lowered when its body is typed.** Typing hands each finished function (with its lambdas) to publication
   at once: the per-function part of `publishFunctions` (module state, edges, reuse of the IR a function had, regenerated
   names) runs then, in typing order, not in a pass after typing. Generated helpers are lowered when they are typed, as now
   at the end.
2. **The facts IR generation reads grow as typing makes them.** `ProgramFacts` takes the declaration facts before bodies are
   typed and adds a generic owner alias or a closure object when typing makes it. IR generation of a function may read only
   facts that exist when it runs; a read of a fact that is not there yet is an internal error, so an ordering mistake fails
   loudly instead of lowering against an incomplete table.
3. **A typed body is released once lowered,** unless something keeps it: the compile session keeps typed functions for warm
   reuse and for the semantic index exactly as it keeps them now (`keepSession`, `indexSemantics`). A one-shot build keeps
   none.
4. **The output does not change.** Same functions, same IR, same order of everything a build writes: the byte-identical
   self-compile is the oracle for each step.

## Consequences

- The typed trees of the whole program are never live at once in a one-shot build; the census at the end of typing should
  lose most of the 70 MB they hold, and the peak with it. Warm and server builds that keep typed bodies gain nothing here.
- Publication stops being a phase of its own for functions: what it does per function moves into typing's loop, and what
  it does for the whole program (unit reads, structures, digests, inferred signatures) stays after typing.
- `ProgramFacts` stops being immutable once built; `--check-reuse` compares the finished facts as now.
- Anything else that reads all typed bodies after typing must be found first; each becomes a per-function step or is shown
  not to need the bodies.

## Steps

1. Audit what IR generation of a function reads that typing of other bodies makes, and what reads the typed program after
   typing; record each with the step that settles it.
2. `ProgramFacts` grows as typing makes facts, with the missing-fact error; output byte-identical.
3. Publication per function in typing's loop; output byte-identical.
4. Release typed bodies after lowering in one-shot builds; measure the census at each collection, the peak and allocation.
