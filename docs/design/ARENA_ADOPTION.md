# Arena adoption in the compiler

Status: phase 1 done (2026-12-28), and what it left: C text, the typer's scratch and a cheaper view ([below](#c-text-the-typers-scratch-and-a-cheaper-view)). `portable.Arena` holds the scratch of four IR passes. A self-compile allocates 78 MiB (2.0%) less at one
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
| `IrBody.relayOut` | 452 | blocks of a body that grows during edits (266), and the exact copy when it is frozen (186) | larger blocks reused without an arena: 94 less, see below; later [less of the copy](#scopes-frozen-blocks-and-body-pools) |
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

## `IrBody`'s spare blocks

Done 2026-12-28, at `b768fe07f9`. `IrEditBlock` keeps blocks for bodies that grow, four in each power of two. The largest class was 8,192 words,
and a larger block was allocated each time; now it is 262,144 words (`CLASSES` 13, was 8). A thread's spares are 8 MiB at most, was 256 KiB.

The input is the compiler's sources at that commit. The output has the same SHA-256 in every run, before and after.

| Self-compile | Before | After | Change |
|---|---:|---:|---:|
| allocated, 1 thread | 3,868.5 MiB | 3,774.8 MiB | -93.7 MiB (-2.4%) |
| allocated, 4 threads (median of 3) | 4,068.4 MiB | 3,977.9 MiB | -90.5 MiB (-2.2%) |
| peak resident, 1 thread | 772 MiB | 778 MiB | single runs |
| peak resident, 4 threads (median of 3) | 784 MiB | 786 MiB | within noise |
| wall and CPU | | | within noise |

| Compile server, live data after each build | Before | After |
|---|---:|---:|
| cold | 1,442.6 MiB | 1,443.1 MiB |
| no-op | 818.9 MiB | 818.9 MiB |
| body edits 1 to 4 | 825.9, 828.4, 828.6, 828.6 MiB | 825.8, 828.4, 828.5, 828.6 MiB |
| signature edit | 1,161.0 MiB | 1,159.2 MiB |
| two more body edits | 844.7, 840.7 MiB | 844.7, 840.7 MiB |

**Nothing is kept between builds.** The main thread frees its spares when the IR phase ends (`IrBody.releaseEditScratch`), and again between a
server's requests (`ProcessMemory.betweenRequests`), as a Wasm backend edits bodies after that phase. A pool worker's end with its thread, which
every phase's end stops. One spare in each of the large classes instead of four would hold 2 MiB a thread and saved 78 MiB instead of 94; the peak was the same.

## C text, the typer's scratch and a cheaper view

Done 2026-12-28, after `1c39361695`. Input: the compiler's sources at that commit, a release build. Each figure is the median of three runs at 8
threads and the range of two at 1. The machine was shared (load 15 to 22), so wall time and CPU are only good for seeing a large change.

| Self-compile | Threads | Allocated before | After | Peak resident before | After |
|---|---:|---:|---:|---:|---:|
| `--target=hlc` | 1 | 8,502 MiB | 4,176 MiB (-51%) | 1,605 to 1,610 MiB | 960 to 965 MiB (-40%) |
| `--target=hlc` | 8 | 8,780 MiB | 4,475 MiB (-49%) | 1,694 MiB | 1,034 MiB (-39%) |
| `--target=hl` | 1 | 3,778 MiB | 3,687 MiB (-2.4%) | 778 to 780 MiB | 770 to 771 MiB |
| `--target=hl` | 8 | 4,094 MiB | 3,999 MiB (-2.3%) | 785 MiB | 791 MiB |

| Wall, seconds | Before | After |
|---|---|---|
| `hlc`, 1 thread | 20.7, 22.2 | 21.6, 25.4 |
| `hlc`, 8 threads | 8.3, 8.8, 9.7 | 7.9, 8.1, 11.0 |
| `hl`, 1 thread | 23.4, 25.9 | 16.2, 24.9 |
| `hl`, 8 threads | 6.5, 6.9, 12.8 | 6.9, 7.2, 9.7 |

No wall time change can be claimed from these. CPU of the C build at 8 threads went from 30.5 to 27.6 s (medians). The output is the same byte for
byte: all 1,102 `.c` and `.h` files and `natives.txt`, and the `.hl`, before and after and at 1 and 8 threads.

### C text

Each thread that lowers writes into buffers of its own (`CText`), which it empties for the next function and file. A file goes to disk from its
buffer (`HlcFile.of`, `HlcDirectory`), so a compile that keeps no session holds no C text once it is written; this is where the peak went. A buffer
past 1 MiB is dropped after its file. A session still keeps its files' bytes, for the next build. If a one-shot compile fails while emitting, some
of its files are already written; the next one that succeeds makes the directory whole.

### The typer's scratch

This gave 92 MiB, not the 200 to 300 its sites add up to. What is reused is what no one can keep:

- `PurityWalker`'s scopes, dependencies and stores (`PurityWalkTables`), and one shared fact for each kind of local of no known class.
- `ScopeScratch`: the visible locals, the names and places seen, the keys of a join, and what a loop's entry asks for.

Each thread has one of each. They are emptied after every use, so nothing passes from one function to the next, and a server's main thread drops
them between builds (`CompilerSession.betweenBuilds`), as its workers end. The server's live memory was not measured. `Scope` and `FlowFacts`
themselves were left alone here, as a deferred closure keeps its scope (`LocalFunction.declaredIn`); the next section reuses them where none does.

### Scopes, frozen blocks and body pools

Three changes without an arena, measured together on a self-compile of the same sources (`--target=hl`, release), the output byte for byte the same:

| Threads | Allocated before | After | Peak RSS before | After |
|---|---:|---:|---:|---:|
| 1 | 3,721 MiB | 3,480 MiB (-6.5%) | 772 MiB | 766 MiB |
| 8 | 4,040 MiB | 3,799 MiB (-6.0%) | 791 to 793 MiB | 778 to 784 MiB |

- **Scopes.** `ScopePool` gives a function's scopes, with their maps and flow facts, to the next function of the thread. A function that types a
  closure, or anything else that reads a scope later, keeps all of its own (`ScopePool.keep`). A thread holds at most 256 of them.
- **Frozen blocks.** An edited body that no cache will hold keeps its block when at most a quarter of it is spare, or takes a spare block of the worker's
  that fits as well, and is copied to the exact size only otherwise. Half instead of a quarter allocated 46 MiB less but held about 16 MB more. A body
  a session may keep is still exact, as one with room has no packed form (`IrPackedBody`). `live_bytes_ir` at the end of the IR stages is 2 to 6 MB higher
  (250 to 254 before, 255 to 256 after; it varies by a few between runs), and `live_bytes_tables` is the same, 175.3.
- **Body pools.** The nodes of `AstBody` and `TypedBody` already named types and strings by ids into pools of the body. What was left was around
  the pools: a pool list copied with room to grow, a list of one file for each body, a type entered again beside an equal one, and a new block for each
  body `ColumnarPatcher` patches. This gave about 54 MiB.

### A cheaper view

`ArenaSlice.get` and `set` checked the index, then the value's range in the chunk, and then the runtime's accessor checked again. Now they check the index, and
once that the chunk still reaches the slice's end (`__bytes_held`); the value is then a plain load or store. The second test cannot go:
`trim` and `dispose` leave a chunk empty, and it may be filled again with a smaller one. It does not depend on the index.

It also closes a hole. The optimizer takes `__bytes_length` of one `Bytes` to never change, so in a release build a read, a `dispose()` in another function and
a second read gave 0 instead of throwing. The runtime's own check kept it inside memory. `__bytes_held` is asked at every access (but see
[below](#the-held-test-before-the-loop)), and
`std-memory-arena` tests this. `BytesView`, which `asView()` and a mapped file's `view()` give, asks it at every read too (`BytesView.at`), and so does what
reads through one, as `StringView` does; `std-memory-arena` and `std-mapped-file` test it. On 64 KiB of plain `Bytes`, ns for each read, before and after:
`get` 0.39 and 0.39 ahead of time, 1.50 and 1.98 on the JIT; `getInt32` 0.53 and 0.60, 3.41 and 3.59.

65,536 elements, 2,000 rounds, pinned to one CPU, median of five, ns for each element:

| Loop | AOT before | AOT after | JIT before | JIT after |
|---|---:|---:|---:|---:|
| `set` each `Int` | 0.50 | 0.43 | 3.08 | 1.74 |
| `get` each `Int` | 0.39 | 0.40 | 4.75 | 2.38 |
| `get` and `set` each `Int` | 0.50 | 0.40 | 6.30 | 4.06 |
| `get` a struct of two `Float` | 0.79 | 0.45 | 6.30 | 2.58 |
| `get` the `Int` the last one names | 3.23 | 3.45 | 5.40 | 3.67 |
| `Array<Int>`, each | 0.20 | 0.20 | 0.40 | 0.40 |

Dependent reads ahead of time are 7% slower. On the JIT, where the compiler runs, a view still cost several times an array's read then ([no longer](#checks-a-loop-proves) in a loop that proves its checks).

### The held test before the loop

Done 2026-12-28, after `b77791907c`. `IrLicm` asks `__bytes_held` once before a loop when the `Bytes` and the end do not change in it and nothing in it
can give the memory back; `IrGvn` makes two that ask the same in one block into one, as for a `get` and a `set`. What throws on a null answer stays in
the loop. `IrEffectQueries.heldEffect` judges each instruction:

- **It may give the memory back**: every call that is not a runtime function known not to. Such a loop asks at each access, as before. A call of a
  function of the program counts for [what that function does](#what-the-functions-a-loop-calls-do).
- **It may collect**: an allocation. A raw pointer does not keep the arena, whose finalizer frees the chunk, so the test moves only when its answer is
  compared to null and never read through. That is `BytesView`'s use of it, not `ArenaSlice`'s.
- **Neither**: arithmetic, loads and stores, `Bytes` accessors. A thread stops for another's collection only where it allocates or blocks.

A slice's access also counts its place from the chunk's start in one step. In two, HashLink made the first a native call for each element.

`std-memory-arena` and `std-mapped-file` end the memory in the middle of a loop, in another function, and the next access throws. With calls taken as
harmless, the first crashes. This runs in release builds, and in development on `@:noGc` functions only: other loops of a plain `haxeon run` ask each time.

The same loops, before and after on one machine **under load** (load average 40 to 55). Each figure is the lowest of the batches of 2,000 rounds, 40 on the
JIT and 30 ahead of time, taken in turns, so they do not compare with the medians above. `Array<Int>`, whose code is the same, shows how far to trust them: 0.39 and 0.60 on the JIT.

| Loop | AOT before | AOT after | JIT before | JIT after |
|---|---:|---:|---:|---:|
| `set` each `Int` | 0.48 | 0.32 | 2.34 | 1.11 |
| `get` each `Int` | 0.48 | 0.35 | 3.04 | 1.25 |
| `get` and `set` each `Int` | 0.44 | 0.35 | 4.72 | 1.43 |
| `get` a struct of two `Float` | 0.49 | 0.39 | 3.64 | 2.58 |
| `get` the `Int` the last one names | 1.78 | 1.61 | 2.86 | 2.08 |
| `BytesView.get` each byte | 0.43 | 0.36 | 2.70 | 1.26 |
| `BytesView.getInt32` each `Int` | 0.64 | 0.53 | 4.93 | 3.76 |
| `Array<Int>`, each | 0.20 | 0.20 | 0.60 | 0.39 |

Ahead of time the difference is within noise. On the JIT a view of `Int` now costs about three times an array's read.

### What the functions a loop calls do

Done 2026-12-28, after `be3ddd1df9`. A call that was not inlined kept the held test in its loop, however harmless. `IrFunctionEffects` now says what a
call of each function may do before it returns: free, allocate, write fields or memory, resize an array, or read anything but its arguments. A function has the
bits of its own body and of every function it calls; those that call each other share theirs. A method call, a closure, a C function, a native no pass
knows or a `try` makes it unknown, which may do anything. What it does only on its way to a throw does not count, as that leaves the loop too.

`IrLicm` uses it for the held test, fields, globals and array lengths. A callee that allocates still keeps a pointer that is read through in the loop.
`IrGvn` uses it for the same loads, and drops a call of one or two scalars that repeats an earlier one when the function reads nothing else. Neither moves a
call out of a loop, and an unused call is not removed: the bits do not say whether a call throws or ends.

It runs in release builds that are not live, where a patch could replace a callee under a running loop. A session keeps each body's record and the solved
effects in its query store, and each callee asked about is a fact of the function that asked, so an edit redoes the callers whose answer changed
(`CalleeEffectsWarmEditMain`). A self-compile takes the same time, within noise, and peaks about 2% higher (919 to 937 MB).

The address of a struct with several fields was a native call on the JIT (`bytes_offset`), as only one load or store could fold it. `HlLower` makes it
with `ORefOffset` on a reference to a one-byte type: one address instruction. No access of a slice calls a native for its address now.

65,536 elements, 150 rounds, the lowest of 25 batches, ns for each element, one benchmark built by both compilers. The JIT figures are the median of three
runs and those ahead of time the lower of two, at a load average of 6 to 11 on 20 threads:

| Loop | AOT before | AOT after | JIT before | JIT after |
|---|---:|---:|---:|---:|
| `get` a struct of two `Float` | 0.39 | 0.39 | 1.85 | 1.58 |
| `get` a struct of three `Float` | 0.45 | 0.45 | 2.05 | 1.59 |
| `set` a struct of three `Float` | 0.42 | 0.41 | 2.15 | 1.36 |
| `get` and `set` a struct of three `Float` | 0.39 | 0.39 | 3.72 | 1.58 |
| `get` each `Float`, for comparison | 0.39 | 0.39 | 1.58 | 1.58 |
| `get` each `Int`, and call a function that is not inlined | 0.68 | 0.55 | 1.48 | 1.09 |
| The same calls without the slice | 0.30 | 0.29 | 0.79 | 0.72 |

A sum of structs now costs what a sum of single `Float` values does. These do not compare with the tables above, taken under another load.

### Checks a loop proves

Done 2026-12-29, after `d4147fcb15`. What was left of each access was three branches: `index < 0`, `length <= index`, and whether the held pointer is null.
`IrProvenTraps`, the last step of a release build's cleanup, takes them out of a loop:

- **The index.** A check goes when the branches that dominate it decide it: the loop's own test, `n <= view.length` before the loop, or a limit that is the
  smaller of two lengths. A counter is known not to be negative when it starts so and a branch keeps it below something before it is counted up, as
  `i <= n` alone would let it pass the greatest `Int`. A check that nothing decides stays, as does one that always fails.
- **The null test.** It gives the same answer in every iteration once the held test is before the loop, so it is made there too. The loop's condition is
  asked first, so a loop of no iterations over a disposed arena still throws nothing. It stays where the first iteration does something that can be
  observed before it, such as a call or a store.

Three changes go with it:

- `RawPtr.offset` scales its count as wide as a pointer in C (`IrBody.ELEMENT_OFFSET`). In wrapping 32-bit arithmetic GCC cannot tell that a loop's
  addresses are evenly apart, and it vectorized no loop over a slice. A slice's access now moves to the slice's start, which `IrLicm` does before the loop, and
  from there by elements.
- `BytesView` reads its numbers through the pointer it was given, as `ArenaSlice` does. The runtime's accessor checked the range again, and was a call on the JIT.
- An array's check goes too in `for (j in i + 1...a.length)` inside `for (i in 0...a.length)`, which the array passes did not know.

65,536 elements, 150 rounds, the lowest of 25 batches, ns for each element. i5-13600K, one benchmark built by both compilers, each target pinned to a
core, at a load average of 2 to 12 on 20 threads. Two more runs after the change were within 0.01.

| Loop | AOT before | AOT after | JIT before | JIT after |
|---|---:|---:|---:|---:|
| `set` each `Int` | 0.30 | 0.20 | 0.70 | 0.46 |
| `get` each `Int` | 0.33 | 0.20 | 0.69 | 0.46 |
| `get` and `set` each `Int` | 0.32 | 0.15 | 0.98 | 0.47 |
| `get` each `Float` | 0.39 | 0.39 | 1.58 | 0.39 |
| `get` and `set` each `Float` | 0.35 | 0.19 | 0.98 | 0.52 |
| `get` a struct of three `Float` | 0.40 | 0.40 | 1.59 | 0.72 |
| `get` and `set` a struct of three `Float` | 0.39 | 0.30 | 1.67 | 1.07 |
| `BytesView.get` each byte | 0.33 | 0.20 | 1.18 | 0.39 |
| `BytesView.getInt32` at `i * 4`, whose checks stay | 0.59 | 0.30 | 3.35 | 0.67 |
| `Array<Int>`, `get` each | 0.20 | 0.20 | 0.39 | 0.39 |
| `Array<Int>`, `get` and `set` each | 0.20 | 0.20 | 0.50 | 0.50 |
| `Array<Float>`, `get` each | 0.39 | 0.39 | 0.39 | 0.39 |

A view now costs what an array does, or within a fifth of it. A sum of `Float` is bound by the latency of one addition, which is why it does not gain ahead of time.
A self-compile takes the same time and memory within noise (25.7 to 28.9 s of CPU before, 26.6 to 28.4 after), and its output is 12 KB smaller.

`IrProvenTrapsMain` and `proven-view-checks` hold the cases that must still throw, at the iteration they did.

**`restrict` was tried and is not emitted.** No type of the language says that two pointers do not overlap: two slices may lie over each other, and two
elements of an array may be one object. Nor would it pay. The C of three cross-language benchmarks was edited by hand and timed against itself, GCC 13 at
`-O2`, median of 7: `nbody` with the fields of the outer body read once, as if nothing aliased it, 186.3 ms against 186.2; `spectral-norm` with no
array check at all 135.1 against 134.8; `fasta` the same way 229.4 against 229.9. Built with clang, unedited, `nbody` and `lru` run about as fast as Rust (0.99
to 1.03 and 1.00 times its time, 1.12 and 1.05 with GCC), so that part of the gap is the C compiler's; `fasta` is slower with clang (1.18 against 1.11).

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
thread and 42 MiB on eight, and saved no measurable time. It was taken back too: fewer bytes allocated is not a gain by itself. Writing each
file out as it is made, which came later, removed both.

## Next

1. **A view as cheap as an array on the JIT.** Done where the loop [proves its checks](#checks-a-loop-proves). What is left is an index computed
   from the counter, as `i * 4`, which is tested each time.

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
- **First step.** Done: the nodes already held ids, and what the pools around them wasted [is gone](#scopes-frozen-blocks-and-body-pools), about 54 MiB.
  What the builders still allocate is mostly the finished columns, which outlive the function.
