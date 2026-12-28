# Arena adoption in the compiler

Status: phase 1 done (2026-12-28). `portable.Arena` holds the scratch of four IR passes. A self-compile allocates 78 MiB (2.0%) less at one
thread and 80 MiB (1.9%) less at eight. Wall time and peak memory did not change measurably; on the C target the peak is about 1% higher.

The arena is `std.memory.Arena` ([reference](../reference/ARENAS.md)), a bump allocator whose views are structs. Before this the compiler
used it in `WasmLocalCoalescing` and `HlValidator` only.

## Where the compiler allocates

Measured with the allocation census (`Collector.startCensus`, stacks sampled every 256 KB) on one thread, at `b7a77e2d56`. The input is the
compiler's own sources at that commit, a release build to HashLink bytecode. Total: 3,936 MiB, of which:

| Phase | MiB |
|---|---:|
| typing | 1,207 |
| IR assembly (the passes) | 1,254 |
| IR generation and publication | 411 |
| backend assembly (lowering, sections) | 378 |
| parsing and the module graph | 263 |
| semantic assembly | 264 |

(The phases are not exhaustive: preparing, writing and the rest make up the remainder.)

The tables an arena could hold are a small part of this, because most were already kept from one function to the next (`IrPassScratch`,
`HlLowerScratch`, `HlRegisterAllocation`). The highest sites that make flat memory, or that pass-local scratch makes:

| Site | MiB | What it is | Outcome |
|---|---:|---|---|
| `IrBody.relayOut` | 452 | blocks of a body that grows during edits (266), and the exact copy when it is frozen (186) | not scratch of one function; see below |
| `IrBody.layOutFull` | 133 | a finished body's block | output |
| `IntColumn.reserve` | 123 | builder columns and typed bodies | mostly output |
| `NonNullBodyFlow` | 59 | non-null facts per block, tests, worklist | converted: 33 left |
| `IrWholeProgramNullFold.collect` | 54 | a map, a read list and flags per function | converted: 24 left |
| `HlRegisterAllocation` | 44 | four live sets (30), the rest per-function lists | tried, taken back |
| `HlLower.elementOffsets` | 18 | records made by clearing an empty map per block | fixed without an arena |
| `IrClosureUses.read` | 13 | event lists | converted: 9 left, the results |
| `IrBodyLicm`, `IrBodyGvn` | 11, 10 | tables kept in fields | views cannot be kept in fields |
| `IrCallEdges.read` | 7 | call site lists | converted: 5 left, the results |
| `IrBodyGraph`, `TokenTable`, `IrLoopBounds`, dominators | 3, 2, 0, 0 | already reused | nothing to gain |

- **Lexer and parser.** Parsing allocates 152 MiB under `Parser`, almost all of it syntax that outlives the parse. Token columns are reused.
- **Typer.** Its largest sites are objects, maps keyed by name, closures and strings (`Scope` 171 MiB, `PurityWalker` 58, `FlowFacts` 54), not
  flat tables. An arena cannot hold a reference the collector must see.
- **C lowering** does not run in this build, but a self-compile with `--target=hlc` allocates 8,822 MiB, more than twice as much, nearly all of
  the difference in C text: 2,068 MiB in `CFunctionLower` and 1,145 in `CModule.withDeclarations`. This is text, not tables.

The 1,000-unit benchmark program (`benchmarks/compile-speed/gen.py`) shows the same shape: of 795 MiB on one thread, `IrBody.relayOut` is 47,
`NonNullBodyFlow` 2, and the null folds and register allocation, which only a release build runs, 0.

## What changed

- `compiler.ir.analysis.IrScratchArena` gives each thread one arena. An analysis saves a mark, allocates and releases to the mark, so analyses
  nest. Past 1 MiB the arena drops back to its first chunk, so one huge function pins nothing. It is per thread rather than per
  `Parallel.forEachWith` state because these analyses are reached from several drivers, serial and parallel.
- `IrNonNullFacts`: facts in and out of each block, known null values, tests, worklist and ranks.
- `IrWholeProgramNullFold.collect`: the distinct reads, found through 64 chained buckets instead of a map per function; the constant flags.
- `IrScalarClosures` and `IrInliner` (`IrCallEdges`): lists built in the arena and copied out at their exact length.
- `HlLower`: a map that is empty for nearly every block is no longer cleared for every block. `HashMap.clear` makes a new record once a
  loop has walked the map. This is 18 of the 78 MiB.

## Results

Same input for both compilers. i5-13600K, 20 threads, **not idle** (load average 15 to 35 from other builds). Allocation repeats to about 0.3%; wall
times do not.

| Self-compile | Before | After | Change |
|---|---:|---:|---:|
| allocated, 1 thread | 3,936.3 MiB | 3,858.5 MiB | -77.8 MiB (-2.0%) |
| allocated, 2 threads | 4,062.8 MiB | 3,984.0 MiB | -78.8 MiB (-1.9%) |
| allocated, 4 threads | 4,145.0 MiB | 4,067.3 MiB | -77.7 MiB (-1.9%) |
| allocated, 8 threads (median of 4) | 4,248.8 MiB | 4,168.5 MiB | -80.3 MiB (-1.9%) |
| allocations, 1 thread | 65.38 M | 64.36 M | -1.03 M |
| collections, 1 thread | 19 | 18 | -1 |
| peak resident, 8 threads (median of 4) | 780 MiB | 781 MiB | none |
| CPU, 1 thread (median of 4, pinned) | 19.4 s | 19.1 s | within noise |
| wall, 8 threads (median of 4) | 6.99 s | 6.96 s | within noise |

| 1,000 units, 8 threads (median of 3) | Before | After | Change |
|---|---:|---:|---:|
| cold build, allocated | 1,200.0 MiB | 1,199.1 MiB | none |
| cold build, peak resident | 630 MiB | 625 MiB | within noise |
| cold build, wall | 2.54 s | 1.82 s | noise: single runs span 1.80 to 3.82 s |
| signature edit, allocated | 254.6 MiB | 254.6 MiB | none |
| signature edit, peak resident | 547 MiB | 545 MiB | within noise |
| signature edit, wall | 0.51 s | 0.49 s | within noise |

| Self-compile to C (`--target=hlc`), peak resident | Before | After | Change |
|---|---:|---:|---:|
| 1 thread (mean of 2) | 1,575 MiB | 1,601 MiB | +26 MiB (+1.7%) |
| 8 threads (median of 3) | 1,726 MiB | 1,740 MiB | +14 MiB (+0.8%) |

The peak was higher in every pair. The cause was not found; wall and CPU time were the same within noise.

The output is byte for byte the same: the self-compiled `.hl` at 1, 2, 4 and 8 threads, all 1,098 files of the C output, and the `.hl` of the
1,000-unit program after the cold build and after the edit.

## What did not pay

### Checked views in a hot loop

`HlRegisterAllocation`'s live sets were converted first and saved about 30 MiB more. Lowering then took 3.74 s instead of 2.65 s on one
thread, and the whole compile 6 to 7% more CPU. The sets are read word by word in a fixed point over every block, and each access
to an `ArenaInts` checks the view and then the chunk. The arrays they replaced grow by half and are reused, so their 30 MiB is paid once per worker, on the
way to the largest function. The conversion was taken back.

So: put a table in the arena when it is made per function and read a few times. Leave one that is already reused and read in an
inner loop as an array. Measure CPU time as well as bytes.

### Joining a C file's text once

`CModule.withDeclarations` adds a file's whole text to a growing buffer and then copies it out. Joining the two strings instead, together with the
changes above, took a self-compile to C from 8,822 to 8,286 MiB allocated on one thread (-6.1%). But it raised the peak by a further 90 MiB on one
thread and 42 MiB on eight, and saved no measurable time. It was taken back too: fewer bytes allocated is not a gain by itself.

## Next

1. **`IrBody`'s spare blocks, the largest single gain found.** `IrEditBlock` keeps spare blocks for bodies that grow, up to 8,192 words; a larger
   block is allocated each time. Raising `CLASSES` from 8 to 13 (262,144 words) in a scratch copy saved a further 93 MiB on one thread, more than all of
   the above, with the same output and peak. `src/compiler/ir/IrBody.hx` was outside this work's scope. What the spares hold on a
   compile server between builds needs checking first.
2. **Unused fields.** `IrNonNullScratch` (`IrPassScratch.hx`, also out of scope) still declares the tables that moved: `nulls`, `testValue`,
   `testOnTrue`, `incoming`, `outgoing`, `pending`, `rank`, `blockProvenStart`, `blockProvenCount`.
3. **C text.** `CFunctionLower.line` and its callers make a string for every C line and then copy it into a growing buffer, about 2 GiB. Writing the
   parts straight into a buffer each worker reuses would remove most of it. Watch the peak: see above.
4. **A cheaper view.** One bounds check per access instead of two would allow the hot tables. That is a change to `std.memory.Arena`.

### Phase 2: syntax and typed bodies in arenas

The idea: a parsed or typed body lives in arena slices, with names and types as interned ids (`StringId`, `TypeId`), and goes in one `reset`.
Part of the way is done: `AstBody` and `TypedBody` already hold their nodes in integer columns.

- **What it could save.** The body builders allocate 58 MiB (`AstBodyBuilder`), 96 MiB (`TypedBodyBuilder`) and 44 MiB (`ColumnarPatcher`): about
  200 MiB, or 5%, as an upper bound and before counting what must be copied out. This is an estimate from the census, not a measurement.
- **What it could not.** The other 1.1 GiB of typing is scopes, flow facts, closures and strings around the bodies. Those need ids in
  place of references first; the arena is the smaller step after that.
- **What stands in the way.** A view may not be kept in a field, so a body would hold its arena and offsets and make views as it is read, at
  the access cost above. Bodies also outlive their function: they pass between threads, and a compile server keeps them for the next
  build. Each body kept would be copied out, or its arena kept whole.
- **First step.** Replace the per-node type and string lists with ids and measure that alone. Move the columns only if they still rank.
