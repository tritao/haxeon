# Why 1,004 functions regenerate after a field edit

2026-12-15 · Review of the incremental compilation plan of that date, now part of
[Compiler foundations](../design/COMPILER_FOUNDATIONS.md)

The change set expands at the inliner. In the 1,000-unit live workload, editing only the
shared generic class retypes **8 functions on insertion and 1 on rename**. Both edits
regenerate 1,004 functions. Reducing the number retyped alone leaves most of the patch
pipeline's input intact.

## Separate two edits

`benchmarks/compile-speed/gen.py` changes the middle unit's constant through `k_literal`
on every numbered edit, including signature edits. This gives a visible checksum change.
To isolate the field edit, generate the initial project once and change only `Holder.hx`.
Insert `public var revision2:Int = 0;` after `value`, then replace `revision2` with
`revision3` on the next build. Leave every caller file unchanged.

| Input and units | Insertion retyped | Rename retyped | Regenerated on either edit |
| --- | ---: | ---: | ---: |
| Standard, 20 | 13 | 6 | 24 |
| Standard, 50 | 13 | 6 | 54 |
| Standard, 1,000 (previous baseline) | 13 | 6 | 1,004 |
| Holder only, 40 | 8 | 1 | 44 |
| Holder only, 1,000 | 8 | 1 | 1,004 |

The standard body-only control regenerated one function. Standard small probes used
`451eeed59`, the previous baseline used `d8de3a453`, and isolated runs used the reviewed
sources at `b78420f5e` with temporary diagnostics. Each isolated run completed three
successful requests to a single HashLink compile server with `--live --verify-ir --check-reuse`.
These are compiler counts. No runtime patch size or latency was measured by these probes.

## Where the list grows

In the small probes the immediate publication loop in `FrontendLoweringPhase.publishFunctions`
reported two changed functions on insertion. That counter excludes pending generation.
The inliner compares each published result with the prior result using
`IrFunctionStateEquality.same`. `FrontendIrAssemblyPhase.selectChangedFunctions` includes the
inliner's changed names in its final list. The recurring four are the two `Holder.map`
specializations, `Holder.new` and `Holder.__liveinit`. Each unit contributes its `run`.

The first difference reported on insertion was often a debug binding. On rename it was
often provenance. To see past those, a second diagnostic skipped binding comparisons and
row positions in the diagnostic, including the nested position check in `sameRow`.
The actual reuse predicate still checked both. On the isolated 1,000-unit run the results were as follows.

- Insertion changed the opcode sequence in three functions (`FieldSet` versus `ConstInt`).
  All 1,000 callers first differed at `NewObject` values or auxiliary data. The inserted
  field includes an initializer, so the constructor body changes.
- Rename produced a `FieldSet` value or auxiliary-data difference in all 1,004 functions.
  Ignoring positions alone would leave those differences. This comparison still observes
  value identities and symbolic operands. It cannot establish whether encoded instructions differ.

## Next measurement

Compare the resolved field slots, value operands, backend bytecode and relocations for one
representative caller before and after the rename. Count identical encoded functions separately
from descriptor and debug updates. Confirm live compatibility and runtime behavior before
changing equality or inlining policy. Preserve the standard checksum workload alongside
the isolated fixture.
