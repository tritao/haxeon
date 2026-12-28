# The parallel frontend: what runs on threads, and what stops it scaling

Status: measured 2026-12-28 (wave 81, track 3). Two serial steps moved onto the worker threads; the rest of this note is measurements, the
shared state, and what to do next.

**In short.** The compiler was already parallel when this work started: parsing, canonicalization, class bodies, IR lowering, most IR
passes and the backend run on `compiler.core.Parallel`. Eight threads make a cold build 1.6x (1,000 units) to 1.9x (the compiler itself)
faster than one, **not the 2x to 4x this work hoped for**. What is left is mostly work the main thread does alone, then the collector. The
two steps moved here make a self-compile about 7% faster and leave 1,000 units unchanged.

## How to measure

```sh
scripts/haxeon dev aot --no-publish
benchmarks/compile-speed/gen.py --units 1000 --out /tmp/cs1000
benchmarks/compile-speed/thread-scaling.py --compiler out/aot/haxeon-aot --program /tmp/cs1000/haxe
benchmarks/compile-speed/thread-scaling.py --compiler out/aot/haxeon-aot --program self --runs 3
```

It fails when two outputs differ. The worker count is `HAXEON_IR_THREADS`, or half the logical processors, from 4 to 8. No new switch was
added: a phase with little to do stays on one thread by itself (24 modules for parsing, 64 functions for most others).

The numbers below are medians of 5 runs (1,000 units) and 3 runs (self) of one-shot release builds to HashLink bytecode. The machine is an
i5-13600K (6 performance cores with two threads each, 8 efficiency cores), 31 GB, and was **not idle**: other builds kept the load average
at 7 to 10. Differences of a few percent mean nothing here. "JIT" is the same compiler as bytecode on the HashLink VM; its wall time
includes compiling the compiler, which the phases do not.

## Scaling

| build | threads | wall ms | speedup | CPU ms | system ms | GC pauses ms | peak RSS MiB |
|---|---:|---:|---:|---:|---:|---:|---:|
| AOT, 1,000 units | 1 | 1,650 | 1.00x | 1,970 | 260 | 186 | 471 |
| AOT, 1,000 units | 2 | 1,340 | 1.23x | 2,320 | 280 | 198 | 477 |
| AOT, 1,000 units | 4 | 1,120 | 1.47x | 2,640 | 370 | 200 | 478 |
| AOT, 1,000 units | 8 | 1,010 | 1.63x | 3,060 | 500 | 190 | 480 |
| AOT, self | 1 | 11,540 | 1.00x | 12,970 | 580 | 692 | 713 |
| AOT, self | 2 | 8,280 | 1.39x | 13,810 | 660 | 661 | 715 |
| AOT, self | 4 | 6,450 | 1.79x | 14,880 | 900 | 619 | 720 |
| AOT, self | 8 | 6,030 | 1.91x | 18,570 | 1,480 | 688 | 755 |
| JIT, 1,000 units | 1 | 2,360 | 1.00x | 3,390 | 350 | 210 | 535 |
| JIT, 1,000 units | 2 | 1,770 | 1.33x | 3,610 | 380 | 206 | 539 |
| JIT, 1,000 units | 4 | 1,490 | 1.58x | 3,990 | 460 | 210 | 540 |
| JIT, 1,000 units | 8 | 1,350 | 1.75x | 4,570 | 560 | 201 | 542 |
| JIT, self | 1 | 14,100 | 1.00x | 16,340 | 680 | 555 | 754 |
| JIT, self | 2 | 9,880 | 1.43x | 17,350 | 810 | 563 | 767 |
| JIT, self | 4 | 7,710 | 1.83x | 18,960 | 980 | 603 | 777 |
| JIT, self | 8 | 7,130 | 1.98x | 23,320 | 1,470 | 688 | 780 |

More CPU time for the same work is contention, more threads per core and slower cores. From 4 to 8 threads a self-compile gains 7% wall
for 25% more CPU. 12 threads were measured before this change: 5% (self) and 3% (1,000 units) faster than 8, for 7% and 10% more CPU, so
the default maximum of 8 stays.

## Where the time goes

"Signatures" is canonicalization, dependencies, declarations and the typer's tables. "Generated functions" are the ones the typer makes.
"IR lowering" includes the demand walk, entry pruning and two compacting collections. "IR passes" is `ir-assembly`.

Ahead of time, 1,000 units:

| phase | 1T ms | 2T ms | 4T ms | 8T ms | % at 1T | % at 8T | 1T/8T |
|---|---:|---:|---:|---:|---:|---:|---:|
| Read sources, prepare | 12 | 12 | 12 | 12 | 0.7 | 1.2 | 1.01x |
| Parse | 128 | 94 | 58 | 50 | 7.9 | 5.1 | 2.57x |
| Signatures | 79 | 73 | 68 | 64 | 4.8 | 6.6 | 1.22x |
| Body typing | 365 | 236 | 153 | 111 | 22.5 | 11.4 | 3.28x |
| Generated functions | 24 | 26 | 26 | 26 | 1.5 | 2.7 | 0.92x |
| IR lowering | 261 | 241 | 223 | 209 | 16.1 | 21.4 | 1.25x |
| IR passes | 462 | 366 | 333 | 310 | 28.5 | 31.8 | 1.49x |
| Backend and output | 221 | 166 | 149 | 126 | 13.6 | 12.9 | 1.75x |
| Not timed on its own | 71 | 91 | 66 | 67 | 4.4 | 6.9 | 1.07x |
| **Compile** | 1,621 | 1,305 | 1,088 | 975 | 100.0 | 100.0 | 1.66x |

Ahead of time, the compiler itself:

| phase | 1T ms | 2T ms | 4T ms | 8T ms | % at 1T | % at 8T | 1T/8T |
|---|---:|---:|---:|---:|---:|---:|---:|
| Read sources, prepare | 50 | 51 | 50 | 54 | 0.4 | 0.9 | 0.92x |
| Parse | 612 | 367 | 211 | 170 | 5.3 | 2.9 | 3.59x |
| Signatures | 380 | 312 | 274 | 316 | 3.3 | 5.4 | 1.20x |
| Body typing | 2,137 | 1,275 | 951 | 941 | 18.6 | 16.0 | 2.27x |
| Generated functions | 406 | 448 | 377 | 487 | 3.5 | 8.3 | 0.83x |
| IR lowering | 1,620 | 1,198 | 1,004 | 797 | 14.1 | 13.5 | 2.03x |
| IR passes | 3,915 | 2,911 | 2,342 | 2,106 | 34.2 | 35.7 | 1.86x |
| Backend and output | 2,067 | 1,408 | 1,044 | 867 | 18.0 | 14.7 | 2.38x |
| Not timed on its own | 274 | 177 | 81 | 160 | 2.4 | 2.7 | 1.71x |
| **Compile** | 11,460 | 8,148 | 6,334 | 5,900 | 100.0 | 100.0 | 1.94x |

JIT, 1,000 units:

| phase | 1T ms | 2T ms | 4T ms | 8T ms | % at 1T | % at 8T | 1T/8T |
|---|---:|---:|---:|---:|---:|---:|---:|
| Read sources, prepare | 14 | 14 | 14 | 14 | 0.7 | 1.3 | 1.00x |
| Parse | 197 | 113 | 80 | 59 | 9.4 | 5.6 | 3.33x |
| Signatures | 90 | 78 | 72 | 66 | 4.3 | 6.3 | 1.35x |
| Body typing | 452 | 253 | 155 | 110 | 21.6 | 10.4 | 4.10x |
| Generated functions | 27 | 29 | 30 | 30 | 1.3 | 2.8 | 0.90x |
| IR lowering | 307 | 258 | 245 | 238 | 14.7 | 22.4 | 1.29x |
| IR passes | 600 | 460 | 376 | 343 | 28.7 | 32.4 | 1.75x |
| Backend and output | 316 | 227 | 186 | 156 | 15.1 | 14.7 | 2.03x |
| Not timed on its own | 88 | 69 | 55 | 45 | 4.2 | 4.2 | 1.95x |
| **Compile** | 2,090 | 1,500 | 1,211 | 1,061 | 100.0 | 100.0 | 1.97x |

JIT, the compiler itself:

| phase | 1T ms | 2T ms | 4T ms | 8T ms | % at 1T | % at 8T | 1T/8T |
|---|---:|---:|---:|---:|---:|---:|---:|
| Read sources, prepare | 67 | 68 | 68 | 67 | 0.5 | 1.0 | 1.00x |
| Parse | 877 | 468 | 298 | 203 | 6.4 | 3.0 | 4.31x |
| Signatures | 423 | 336 | 300 | 320 | 3.1 | 4.7 | 1.32x |
| Body typing | 2,526 | 1,485 | 1,135 | 901 | 18.4 | 13.3 | 2.80x |
| Generated functions | 448 | 455 | 409 | 488 | 3.3 | 7.2 | 0.92x |
| IR lowering | 1,776 | 1,275 | 939 | 905 | 12.9 | 13.4 | 1.96x |
| IR passes | 4,679 | 3,399 | 2,724 | 2,546 | 34.0 | 37.7 | 1.84x |
| Backend and output | 2,695 | 1,769 | 1,264 | 1,094 | 19.6 | 16.2 | 2.46x |
| Not timed on its own | 266 | 251 | 175 | 225 | 1.9 | 3.3 | 1.18x |
| **Compile** | 13,756 | 9,505 | 7,312 | 6,750 | 100.0 | 100.0 | 2.04x |

- **Parsing is not the lever.** It scales well and is 3% to 6% of a build at 8 threads; making it free would save 50 ms of 1,010.
- **Body typing scales** (2.3x to 4.1x) and is already on threads.
- **IR passes and lowering are half the build** at 8 threads and scale 1.3x to 2.0x.
- Generated functions and the typer's tables do not scale: they run on the main thread.

If the 8-thread speedup is read as Amdahl's law, 45% (self) to 56% (1,000 units) of the one-thread build behaves as serial. That
includes contention, so it is not a count of serial code. The profiler agrees: at 8 threads about 65% to 70% of the main thread's samples
are outside any parallel region.

## What changed here

1. `compiler.parallel.PreparedEdges`: the edges of functions (`IrEdges.ofTypes`) are read on the threads before a reachability walk follows
   them. The lowering workers read those of the functions they have just lowered; a one-shot `IrTypeAwareWalk` reads the program's first.
   The walk itself is as before and takes a function's edges by the function, so its order does not depend on the threads.
2. `IrNonNullFields` reads its per-function facts on the threads. Each worker numbers the fields it meets in a table of its own. The main
   thread then renumbers them in function order, so the numbers are those of a serial read. A build with `--check-reuse` stays serial there.

Before and after, ahead of time, 8 threads, alternating runs, median (minimum):

| | self (6 runs each) | 1,000 units (15 runs each) |
|---|---:|---:|
| wall | -7.4% (-6.0%) | +1.0% (-2.1%): no change |
| IR lowering | -12.8% (-3.3%) | -1.9% (-1.5%) |
| IR passes | -3.1% (-5.6%) | +4.1% (-2.0%) |
| backend | -24.6% (-18.3%) | -11.3% (-13.6%) |
| CPU | -1.2% (+0.3%) | +5.6% (+1.4%) |
| peak RSS | -0.1% | -0.1% |

On 1,000 units the backend saves 13 ms, which the noise of the rest hides. The change is kept because it pays on large programs and costs
small ones nothing that could be measured, except possibly some CPU.

## Determinism

SHA-256 of the `.hl` output, the same in every run of every thread count (1, 2, 4 and 8):

| program | runs | output |
|---|---:|---|
| 1,000 units | 40 (20 AOT, 20 JIT) | `2aaa06acf2fb847e2ef780dd430473c4709226c4435d67ac1d4155cf91cc985d` |
| self | 24 (12 AOT, 12 JIT) | `72ee5fecbb49835eae208f46a69b653ae8a0f3571d24ae8fea201a1bda80e1b1` |

The compiler before the change gives the same bytes for the same sources, at 8 threads, for both programs; so does the C of the 1,000
units (1,031 files). `tests/compiler/ThreadInvarianceMain.hx` compares 1 thread with 2, 4 and 8 for one-shot builds, sessions and edited
sessions of 100 modules.

## The collector

Every thread allocates from its own runs, which it refills under one process-wide lock, and a collection stops all threads and marks on at
most four. `benchmarks/compile-speed/alloc-threads` gives every thread the same work; a perfect result is x8 at 8 threads:

| throughput against one thread | 2 | 4 | 8 | 12 |
|---|---:|---:|---:|---:|
| no allocation | 1.84x | 3.20x | 4.65x (5.9x in the second run) | 8.83x |
| allocation, the policy of a one-shot build | 1.27x | 2.01x | 2.98x | 3.46x |
| the same beside a live heap | 1.53x | 1.76x | 2.32x | 2.51x |
| allocation, a collection every 16 MB | 1.17x | 2.06x | 2.26x | 2.20x |
| the same beside a live heap | 1.09x | 1.16x | 1.20x | 1.21x |

These are single short runs; read them as sizes, not to the digit. In the compiler:

- **Pauses** are 190 of 1,010 ms (19%) for 1,000 units and 690 of 6,030 ms (11%) for the compiler, and do not fall with threads.
- **The refill lock**: from 1 to 8 threads voluntary context switches go from 3,100 to 61,000 (1,000 units) and from 11,000 to 320,000
  (self), and system time from 0.6 s to 1.5 s (self). Of the samples where a worker waits inside a parallel region (self), 82% are in the
  collector's lock and refill, and 9% in interning names.
- **Compacting collections at phase ends** (`PhaseCollections`): two are about half of "IR lowering" for 1,000 units. Without them peak
  memory rises 37% (491 to 670 MiB), and the time saved was within the noise. They stay.
- **Longer runs per refill** (64 KB for 16 KB) in a scratch copy of the VM took the allocation benchmark from 3.0x to 5.3x at 8 threads and
  its switches from 1.5 million to 89,000, but gave the compiler nothing that could be measured. A likely reason, not proven: a heap that
  is already fragmented has few long runs to hand out. `vendor/hashlink` was not changed.

## Shared mutable state

From every `static` marked `@:processWide` or `@:threadScoped` under `src/compiler` (the lint rule `shared-mutable-static` requires the
mark) and every static `var`. Empty constants and step declarations, which are never written, are left out.

**Interners: one table per process, locked, only growing.** Safe to use from any thread. Their ids are given in the order names are first
seen, which depends on the threads: **an id must never decide the order of anything in the output.**

| state | guard | waits seen in the profile |
|---|---|---|
| `SymbolTable` (`core/Symbol.hx`) | 16 shards; one lock for new ids; reading a name takes none | yes, about 9% of waits together with `IrSymbol` |
| `IrSymbol` slots and `functionKey` numbers | two locks, for the first use only | as above |
| `IrTypeIds` | **one lock for every lookup** of a type that is not a simple one | yes |
| `IrPosition` | sharded; one lock for new chunks | no |
| `SourceAnchor` | one lock | no |
| `DeclarationIndex`, `CompilerTypes` canonical types | one lock each | no |
| `ModuleState.lastRevision`, `IrFunction` versions | one lock each | no |
| `AstBody` unpacking (two) | one lock each, so one body is unpacked at a time | no |

**One per thread.** Reused between jobs, never shared: `Lexer` tables, `ParserScratch`, `IrPassScratch`, `IrBuilderScratch`,
`IrBodyBuilder`, the scratch of GVN, LICM, SCCP, SROA, bounds checks, devirtualization and the verifier, `IrPackedBody`'s decode cache,
`IrInlineValueLayout`'s names. Workers also get their own typer session (`typeClassBodiesParallel`), `IrGenerator.workerClone`, HashLink
lowering worker, and now `IrFunctionStoresReader`.

**Main thread only, without a lock.** These block running a whole phase, or two compiles, at once:

| state | why it matters |
|---|---|
| `IrWalkTables.lastOf`, `lastDigested`, `sameShapes` and its section caches | caches replaced without a lock |
| `ProgramTyper`'s maps of generated functions, `TypingSession`'s requests, specializations and declaration tables | generators (equality, hashes, codecs, reflection, generic owners) repeat over the whole program until none asks for more: this is why "Generated functions" is serial. Class-body workers fill a session of their own, merged in class order |
| `ModuleState` records, unit tables and `FrontendBuild` | written by the publish loop, after the workers |
| the query database, `IrStageMemos`, `IrFunctionValues`, `IrWalkMemo` | hits are looked up and results stored on the main thread; the workers only compute misses |
| `IrFieldKeys`, `IrProgramIndex`, the reachability walks' sets | built in program order |
| `IrPassContext` output and helper requests | merged in function order after each stage |
| `Parallel.pool`, `poolBusy` | one parallel region at a time; a nested one runs serially |
| `HlRuntimeIdentity.sequence`, `ClangInvocation.hostTargets`, `ClangAstTools` and `CHeaderImporter` header caches | outside the measured phases |
| `SemanticSignature.anonymousSpellings`, `HlLower.skippedKeptTotal`, `ProcessMemory`, `PeakProbe` | diagnostics only |

Diagnostics keep their order because workers record them per item and the main thread reports them in item order.

## Phase 2

In this order. The shares are ceilings: what the step takes on the main thread now, not a forecast.

1. **Move the remaining per-function reads of whole-program steps onto the threads**, as `IrNonNullFields` was: a worker reads a function
   into facts of its own, the main thread merges them in function order. Main-thread shares from the profile of a self-compile: the
   inliner's `inlineCalls` 4.4%, the whole-program null fold 4.3%, initialization calls 2.2%, fresh-argument clones 1.6%; for 1,000 units
   also interface dispatch 3.4% and fresh-argument clones 3.2%. Each is small and separate. Together they are about 12%
   of the main thread's time, which bounds the gain. This is the best return for the risk.
2. **Overlap phases instead of splitting them further.** The backend could encode functions whose passes are done while the rest are being
   optimized. It has the highest ceiling of these items and the highest risk: it needs the main-thread state above split by
   phase, starting with `IrStageMemos` and the pool's one-region rule.
3. **Generate functions on the threads, one round at a time** (8% of a self-compile, serial): split what a round of generators was asked
   for between workers with sessions of their own, and merge by name, as the class bodies' deltas are merged by class.
4. **`IrTypeIds` lookups without a lock**, sharded as `SymbolTable` is. Small, and useful to 1 and 2.
5. **The collector**, which is work in `vendor/hashlink`: find out why longer runs do not reach the compiler, then refill without the
   process-wide lock. Allocating less in the workers helps on every count and needs no VM change.

Not worth doing: more parse parallelism, more than 8 threads by default, or dropping the phase-end collections.

## Not measured

An idle machine, hosted CI runners, macOS and Windows, a compile server's edits (the new code runs there only when at least 64 functions
are read again), and the Wasm target's scaling.
