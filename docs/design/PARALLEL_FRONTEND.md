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

1. `compiler.ir.analysis.PreparedEdges`: the edges of functions (`IrEdges.ofTypes`) are read on the threads before a reachability walk follows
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
  memory rises 37% (491 to 670 MiB), and the time saved was within the noise. They stay where the peak depends on them: a
  one-shot compile no longer collects at the ends of the IR passes and the backend (`PhaseCollections`), which left the peak
  within 3% on the synthetic programs and the compiler.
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
| `IrPosition` | 128 shards (16 before wave 99); one lock for new chunks | yes: about a quarter of IR generation at 8 threads with 16 shards ("Wave 99") |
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
| `ProgramTyper`'s maps of generated functions, `TypingSession`'s requests, specializations and declaration tables | generators (equality, hashes, codecs, reflection, generic owners) repeat over the whole program until none asks for more. Class-body workers fill a session of their own, merged in class order; since wave 99 so do the workers that type generic owners, merged in request order |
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

## Wave 82 Multi-Thread GC Results

`vendor/hashlink` now makes allocating threads wait for each other less and shares marking evenly. Before that, compiling the compiler on
8 threads took the global lock 1.84 million times. 417,000 of those found it taken, and every one of them slept: 3.0 s of waiting summed
over the threads, and as much again behind collections. What changed:

- **Refills.** A thread that finds the lock taken tries again for a few microseconds before it sleeps. A refill that had to wait takes
  twice as much the next time, from 4 KB (not the 16 KB given above) up to 64 KB, until the next collection. A program's only thread never
  waits, so it keeps the small runs. A thread that ends gives back what it holds, and the sweeper unmaps pages after it lets go of the lock.
- **Marking.** A mark thread without work gets the oldest half of a busy one's stack, or sleeps when there is none. Before, a busy thread
  looked for idle ones once in 65,536 blocks. Heaps of 128 MB and more are marked on half the processors, 4 to 8; smaller ones on 4 at most.
  `HL_GC_THREADS` still sets the number. Counters of an evacuating mark no longer share cache lines.
- **After the pause.** With triggers sized by the live heap, as in a one-shot build, every page's free list is rebuilt while all allocating
  threads wait. That took 291 ms of a self-compile and is in no pause figure. The mark threads do it now, in about 55 ms.

Medians of 3 to 7 runs, with the old and new collector taking turns in the same minutes, and a load average of 4 to 11 from other work.
The compiler and its arguments are those of `thread-scaling.py`; the runs were driven by a script that alternates the two. All outputs
were identical, for both collectors and every thread count.

| build | threads | wall ms before | after | | GC pauses ms before | after | context switches before | after | peak RSS MiB before | after |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| AOT, 1,000 units | 1 | 1,641 | 1,543 | -6% | 175 | 102 | 3,000 | 2,500 | 476 | 477 |
| AOT, 1,000 units | 2 | 1,324 | 1,133 | -14% | 201 | 97 | 9,500 | 3,400 | 482 | 484 |
| AOT, 1,000 units | 4 | 1,083 | 923 | -15% | 192 | 104 | 25,700 | 6,300 | 482 | 485 |
| AOT, 1,000 units | 8 | 922 | 819 | -11% | 179 | 106 | 61,500 | 17,300 | 484 | 487 |
| AOT, self | 1 | 11,683 | 10,653 | -9% | 620 | 292 | 10,700 | 4,600 | 699 | 708 |
| AOT, self | 2 | 7,913 | 7,311 | -8% | 578 | 306 | 47,200 | 8,300 | 729 | 729 |
| AOT, self | 4 | 6,295 | 5,697 | -9% | 610 | 354 | 150,000 | 18,900 | 733 | 739 |
| AOT, self | 8 | 5,829 | 5,089 | -13% | 637 | 373 | 357,800 | 56,100 | 758 | 738 |
| JIT, 1,000 units | 1 | 2,474 | 2,295 | -7% | 191 | 101 | 2,900 | 2,400 | 534 | 535 |
| JIT, 1,000 units | 2 | 2,158 | 1,907 | -12% | 204 | 101 | 8,200 | 4,000 | 538 | 540 |
| JIT, 1,000 units | 4 | 1,752 | 1,445 | -18% | 197 | 98 | 23,000 | 7,800 | 539 | 539 |
| JIT, 1,000 units | 8 | 1,566 | 1,343 | -14% | 200 | 105 | 53,900 | 21,000 | 541 | 541 |
| JIT, self | 1 | 14,075 | 13,810 | -2% | 532 | 284 | 8,900 | 4,000 | 753 | 760 |
| JIT, self | 2 | 9,778 | 9,231 | -6% | 541 | 302 | 32,600 | 8,900 | 768 | 777 |
| JIT, self | 4 | 7,939 | 7,428 | -6% | 578 | 338 | 98,700 | 23,000 | 775 | 786 |
| JIT, self | 8 | 6,826 | 6,249 | -8% | 615 | 346 | 269,700 | 65,200 | 780 | 781 |

The gain at one compiler thread is mostly the shorter pauses. **The compiler's own scaling hardly moved** (AOT self at 8 threads: 2.00x to
2.09x), because what runs on its main thread alone still bounds it. The 1,000-unit JIT rows at 2 to 8 threads are the noisiest: the
fastest runs at 8 threads were equal (1,287 and 1,304 ms).

`alloc-threads`, ms for the same work on every thread and throughput against one thread (medians of 7):

| | 1 | 2 | 4 | 8 |
|---|---:|---:|---:|---:|
| AOT, no allocation | 24 | 2.00x | 3.56x | 31 ms, 6.19x |
| AOT, allocation, before | 57 | 1.65x | 2.48x | 157 ms, 2.90x |
| AOT, allocation, after | 54 | 1.83x | 3.43x | 106 ms, **4.08x** |
| AOT, beside a live heap, before | 58 | 1.66x | 2.25x | 169 ms, 2.75x |
| AOT, beside a live heap, after | 53 | 1.83x | 2.44x | 109 ms, **3.89x** |
| JIT, allocation, before | 41 | 1.37x | 1.80x | 119 ms, 2.76x |
| JIT, allocation, after | 39 | 1.70x | 2.89x | 89 ms, **3.51x** |
| JIT, beside a live heap, before | 44 | 1.47x | 1.66x | 158 ms, 2.23x |
| JIT, beside a live heap, after | 41 | 1.74x | 2.41x | 107 ms, **3.07x** |

**The goal of 5x to 7x at 8 threads was not reached.** On this machine it cannot be for fresh memory: a C loop that only touches new pages,
with no collector, scales 3.68x at 8 threads, as the kernel's page faults do not scale; over memory it already has, 5.96x. Going further
means handing out memory the process already has instead of new pages.

Programs with one thread (medians of 11):

| program | wall ms before | after | CPU ms before | after |
|---|---:|---:|---:|---:|
| binarytrees 18, AOT | 656 | 630 (-4%) | 692 | 774 (**+12%**) |
| binarytrees 18, JIT | 487 | 430 (-12%) | 539 | 553 (+3%) |
| merkletrees 17, AOT | 355 | 347 (-2%) | 364 | 400 (**+10%**) |
| merkletrees 17, JIT | 298 | 283 (-5%) | 315 | 346 (+10%) |
| lru 100 6000000, AOT | 280 | 279 | 279 | 279 |
| lru 100 6000000, JIT | 356 | 356 | 356 | 355 |

None got slower, but the two that collect often use more processor time. Their pauses are now under the 10% of the time at which young
collections turn themselves on, so ahead of time they keep to full collections, marked on 4 threads that are all busy.

What it costs, and what was tried:

- Starting up to four more mark threads added about 0.2 ms to an empty program on the JIT (1.37 to 1.58 ms).
- Eight mark threads on a small heap took more processor time than four and paused no less, hence the limit at 128 MB.
- Mark threads that spin for work instead of sleeping used 8 times the processor time on one long list.
- Giving emptied pages back to the system on several threads within the pause (49 ms for 1,000 units) saved nothing, and was dropped.

Checked with the GC scripts on 4 and 8 mark threads, and the native GC tests under the thread, address and undefined-behaviour sanitizers
against the old collector. Two tests fail there with both: `gc_move_stress`, and `gc_owner_tlab` under the address sanitizer, which fills
typed blocks with garbage and leaves a pointer to one on its stack (with the old collector, only when marking concurrently).

Not measured: macOS and Windows, where this was not even compiled, machines with fewer or many more processors, and an idle machine.

## Wave 96: the inliner's serial tail

Measured on the same busy machine (load average 4 to 17), alternating the compiler before and after on one frozen copy of its own
sources, release, to HashLink bytecode. Every run below, before and after, ahead of time on 1, 2, 4 and 8 threads and on the JIT on
1, 4 and 8, wrote the same bytes (SHA-256 `38d075cb94b69657...`).

Before, ahead of time, minimum of 3 runs (8 threads: of the 7 paired runs, the quietest), ms:

| phase | 1T | 2T | 4T | 8T | 1T/8T | % at 8T |
|---|---:|---:|---:|---:|---:|---:|
| Parse | 613 | 329 | 199 | 134 | 4.6x | 3 |
| Semantic assembly | 443 | 298 | 213 | 184 | 2.4x | 4 |
| Class bodies | 1,854 | 1,034 | 591 | 390 | 4.8x | 8 |
| Generated functions (serial) | 333 | 349 | 328 | 355 | 0.9x | 7 |
| IR generation | 1,354 | 877 | 649 | 566 | 2.4x | 12 |
| **IR passes** | 3,748 | 2,743 | 2,201 | **1,974** | **1.9x** | **41** |
| Backend | 1,958 | 1,207 | 803 | 620 | 3.2x | 13 |
| **Wall** | 10,910 | 7,410 | 5,580 | 4,850 | 2.25x | 100 |
| GC pauses (collections) | 267 (17) | 268 (18) | 274 (18) | 289 (19) | 0.9x | 6 |

**What was serial.** The inliner runs in waves by call depth, but stopped at eight: the 7,078 functions of the compiler (17%) that lie
deeper were inlined on the main thread, about 420 ms at any thread count, while the eight waves before them took 70 ms together at 8
threads. There are now as many waves as the graph is deep (21 here), and the tail takes about 115 ms. A session's waves had the same
limit and share the change. The null folds after it (`post-inline-prune`) read every function twice on the main thread, 120 ms; a
one-shot build now reads them on the threads, in 30 ms.

| build | threads | wall ms before | after | | IR passes before | after | runs |
|---|---:|---:|---:|---:|---:|---:|---:|
| AOT, self | 1 | 11,430 | 11,470 | 0% | 3,919 | 3,944 | 3 |
| AOT, self | 2 | 7,415 | 7,305 | -1% | 2,746 | 2,577 | 2 |
| AOT, self | 4 | 6,060 | 5,560 | -8% | 2,308 | 1,994 | 5 |
| AOT, self | 8 | 4,900 | 4,700 | -4% | 2,015 | 1,707 (-15%) | 7 |
| JIT, self | 1 | 14,415 | 14,435 | 0% | 4,790 | 4,799 | 2 |
| JIT, self | 4 | 6,905 | 6,515 | -6% | 2,669 | 2,281 | 2 |
| JIT, self | 8 | 6,030 | 5,550 | -8% | 2,367 | 1,962 (-17%) | 3 |

Medians. All 7 AOT pairs at 8 threads were faster after, by 280 ms in the median pair. Peak RSS and collections did not change.

**What was looked at and left alone:**

- **Ending the workers at each phase's end** takes 0.2 to 0.6 ms, 1.5 ms a build over the four ends. Parking them with scrubbed stacks
  could save no more. The compacting collections there take about 200 ms and are what holds the peak down.
- **The collector's lock.** An instrumented VM counted, at 8 threads, 1.03 million takes, of which 143,000 waited: 676 ms summed over
  the threads, about 85 ms each, and 535 ms summed behind collections. Runs of 16 KB for 4 KB waited as often (143,000, 646 ms) and gave
  no wall time that could be told from noise. `vendor/hashlink` was not changed.
- **`PreparedEdges` for the null folds' reachability walks**: 69 to about 65 ms each. The walk itself takes the time, not the reading.

**Young collections on the JIT** exist behind `HL_GC_YOUNG=auto`, which makes compiled code mark cards and also turns on the 32 MB trigger
of small heaps. They were off by default when this was measured, because code compiled without the barrier could never use them. Medians of 9 alternating runs:

| JIT program | wall ms default | auto | CPU ms default | auto | peak RSS MiB default | auto |
|---|---:|---:|---:|---:|---:|---:|
| binarytrees 18 | 370 | 380 | 490 | 480 | 93.4 | 69.1 (-26%) |
| merkletrees 16 | 110 | 110 | 120 | 130 | 74.2 | 46.2 (-38%) |
| merkletrees 18 | 560 | 570 | 780 | 780 | 106.6 | 85.3 (-20%) |
| lru 4,000,000 | 240 | 230 | 230 | 230 | 4.7 | 4.7 |
| the compiler, 8 threads (3 runs) | 5,550 | 5,620 | 21,040 | 21,470 | 783 | 801 (+2%) |

`HL_GC_YOUNG_VERIFY=2` found no missed block in either tree program, nor in a self-compile on 8 threads forced through 6 young collections.
`auto` has since become the JIT's default on Linux and macOS, with the compiler's own processes left out (`hl --gc-full-only`):
[measurements](../reports/2026-12-gc-idle-release.md#the-jit-too).

**Next** (generated functions, first on this list, are in "Wave 99"), by what is still serial at 8 threads: inline enum lowering's eligibility (113 ms) and typed dispatch
(113 ms), and the two walks of the null folds (about 135 ms).

Not measured: a compile server's cold build, whose waves changed too, an idle machine, macOS and Windows.

## Wave 99: generated functions and IR generation

The goals were 355 ms to about 90 ms for generated functions and 566 ms to 250-300 ms for IR generation, at 8 threads. **Neither was
reached**: generated functions take about 30% less and IR generation about 19% less.

Measured ahead of time on the compiler's own sources (one frozen copy, release, to HashLink bytecode), alternating the compiler before
and after. The machine was busier than in wave 96 (load average 9 to 17), so compare columns here, not with the tables above. All 30
compiles wrote the same bytes (SHA-256 `b1937b9b79bcd99c...`), before and after, on 1, 4 and 8 threads. Median (minimum), ms:

| phase | threads | before | after | median | pairs faster after |
|---|---:|---:|---:|---:|---:|
| Generated functions | 1 | 347 (342) | 332 (313) | -4% | 2 of 3 |
| Generated functions | 4 | 381 (350) | 266 (219) | -30% | 5 of 5 |
| Generated functions | 8 | 465 (389) | 326 (231) | -30% | 7 of 7 |
| IR generation | 1 | 1,434 (1,408) | 1,435 (1,300) | 0% | 2 of 3 |
| IR generation | 4 | 1,045 (800) | 821 (796) | -21% | 4 of 5 |
| IR generation | 8 | 935 (725) | 762 (672) | -19% | 5 of 7 |
| Wall | 1 | 12,180 (11,220) | 12,480 (11,180) | +2% | 2 of 3 |
| Wall | 4 | 7,040 (6,250) | 6,750 (6,530) | -4% | 4 of 5 |
| Wall | 8 | 6,830 (5,280) | 6,320 (5,130) | -7% | 5 of 7 |

By the minimums, the runs least disturbed, IR generation gains 7% at 8 threads and nothing at 4, and wall time 3% at 8 and nothing at 4.
Only the gain in generated functions is well clear of the noise. Peak RSS is about 24 MiB higher at 4 threads and 15 MiB at 8 (medians).

**What was serial in generated functions.** Not the generators of equality, hashes, codecs and reflection, which hardly show in a
profile. It was typing the 366 specializations of generic owners (40%), reading the types each function uses (24%), reading which
members the program reaches (16%) and which bodies are missing (12%).

- **Generic owners** pending together, when 24 or more, are typed on the threads (`OwnerBatch`). Each unit's additions to the session are
  drained apart and merged where one thread would have typed it, so requests keep their order. A failure is thrown at its merge, after
  what precedes it. A build that keeps specializations of an earlier one, or keeps checked bodies, types them serially as before.
- **Type uses** are read on the threads (`TypedProgramAssembler.registerFunctions`, `OwnerWork.uses`) and registered in order.
- **Reached names** are collected per thread and joined (`ReachedNames`). Missing bodies are asked for in name order.

**What slowed IR generation.** Lowering runs in about 44 waves, as each finds the functions of the next.

- `IrPosition.intern` was contended: 128 shards rather than 16.
- A wave ended waiting for its largest function: the largest now go first, two at a time.
- `followErasedGeneric` scanned every object for each owner: one index of specializations by origin replaces it.
- Every expression lowered set up a `try` that only threw its error again: removed.

**What is left.** In generated functions: setting up the workers' sessions, merging and registering in order, and later rounds with too few
owners to share out. In IR generation: waits for the collector's lock (see wave 96), the reachability walk between waves, publishing
objects and the compacting collection at the end, which holds the peak down. The last two were not changed.

Not measured: an idle machine, a compile server's cold build, macOS and Windows.

## Wave 99: the serial IR passes

Measured on a busy machine (other builds ran throughout; load average about 7 in the 4- and 8-thread sets, 9 in the 1-thread one),
alternating the compiler before and after, ahead of time, on one frozen copy of its own sources, release, to HashLink bytecode. Every run,
before and after, on 1, 4 and 8 threads wrote the same bytes (SHA-256 `ddf7cf7fe95955553dc200846dff9929...`).

| threads | runs | IR passes ms before | after | | wall ms before | after | | median pair, IR | median pair, wall |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1, minimum | 4 | 4,039 | 3,748 | -7% | 11,129 | 10,927 | -2% | | |
| 4, median | 9 | 2,023 | 1,640 | -19% | 5,469 | 5,367 | -2% | -463 | -427 |
| 4, minimum | 9 | 1,963 | 1,504 | -23% | 5,292 | 4,840 | -9% | | |
| 8, median | 8 | 1,868 | 1,473 | -21% | 5,102 | 4,832 | -5% | -436 | -185 |
| 8, minimum | 8 | 1,740 | 1,258 | -28% | 4,847 | 4,198 | -13% | | |

The IR passes now scale 3.0x from 1 to 8 threads by the minima, 2.3x before. Wall time is much noisier than the passes: 3 of the 9 pairs on 4
threads and 2 of the 8 on 8 were slower after. The medians of the 1-thread runs (4,703 to 3,826 ms) say more about the load than about the
change, so only the minima are given.

By stage, ms, minimum of 3 runs on 8 threads and of 2 on 1:

| stage | 1T before | after | 8T before | after |
|---|---:|---:|---:|---:|
| inline-enum-lowering | 173 | 154 | 135 | 76 |
| post-inline-prune (the null folds) | 227 | 121 | 132 | 68 |
| fresh-argument-clones | 90 | 89 | 93 | 26 |
| static-null-checks | 122 | 86 | 93 | 29 |
| enum-dynamic-dispatch | 74 | 72 | 66 | 32 |
| typed-interface-dispatch | 64 | 54 | 64 | 25 |
| enum-tag-lowering | 89 | 90 | 60 | 30 |
| runtime-surface | 37 | 43 | 40 | 9 |
| uninstantiated-type-nulls | 36 | 39 | 30 | 9 |
| scalar-closures | 54 | 55 | 34 | 16 |
| interface-dispatch | | | 24 | 8 |
| enum-specializations | | | 18 | 5 |
| post-inline-cleanup | 832 | 765 | 135 | 140 |
| inliner | 920 | 887 | 203 | 214 |

**What changed.** What a stage reads of each function alone is read on the IR threads in a one-shot build and put together in program order
(`IrColdReads`), so no output depends on which thread came first. Three kinds of work went with it:

- **Typed dispatch** plans every dispatcher first, then makes their bodies on the threads (`IrDerivedHelpers.makeAll`); object reflection
  makes its per-layout helpers the same way.
- **The null folds** read each function's facts and its walk edges in one sweep, and a later round reads only what the last one changed.
- **The walks** look less up: a class that is made visits the calls on its own receivers and not every dispatch in the program
  (`IrReachability`, `IrTypeAwareWalk`), and calls from initializers are followed level by level.

A session's builds keep the paths and memos they had.

**Fusing passes.** Most per-function stages with no whole-program step were already run in one sweep (`IrFunctionStages.runColdWindow`),
and the pairs left cannot be: the second needs the whole output of the first, or the first drops functions (`enum-dynamic-dispatch`).
Going over the function table is not what costs. What was repeated was inside the largest fused stage: bounds checks, value numbering,
loop-invariant code motion and the second round of the first two each built the control-flow graph, dominators and loops of the same body.
None of them changes a block or a terminator, so they now share one, which takes 7 to 8% off `post-inline-cleanup` on 1 thread. On 8
threads it is within the noise.

**Next**, by what is still serial at 8 threads, from a profile of the JIT build before the last step (645 ms in all, 1,574 before this wave):
the null folds' walks (58 ms), the escape walks and the decision of inline enum eligibility (57), the dispatch walk (57), the entry prune's
walk (47) and the inliner (46). These are worklists over the whole program; each would need rounds of its own, as the initializers have.

Warm builds: three of the compiler's own commits rebuilt in one session, and two by a server restarted from its store, both with
`--check-reuse`, each wrote the bytes of a fresh build (`tests/integration/test-edit-replay.py`).

Not measured: a compile server's cold build, the Wasm targets' compile time, peak memory, an idle machine, macOS and Windows.

## Wave 103: two more serial walks, and per-body allocations

Measured ahead of time on a busy machine (load average 7 to 17), alternating the compiler before and after on one frozen copy of its own
sources and on the 1,000 units, release, to HashLink bytecode. Every output, before and after, on 1, 4 and 8 threads, was the same
bytes (self SHA-256 `60ba3ffcd8b3277b...`, 1,000 units `9a01e602aca6...`).

**What changed.**

- **Trimming the tables** of a one-shot build (`IrReachability.trimTablesFromProgram`, in the backend) read every body on the main
  thread. It reads them on the IR threads, each into sets of its own, and looks into each value type once.
- **The enum escape walk** (`IrEnumEscapeReach`) turned the `SymbolId` of a type into its name and interned or looked up the name
  again. It uses the id.
- **`MapEscapeAnalysis`** made its arrays and maps for every body. A body that declares no new map, which is most, makes none.
- **`LocalBindingChecker`** made three tables for every body that are now made with their first entry.

Main thread time at 8 threads, from three alternating sampled profiles of the compiler as bytecode (the only profiler this machine
allows; ahead of time the same work is shorter): the table trim 44-48 ms before and 14-18 after, the escape walk 71-88 and 45-50.

| program | threads | runs | wall ms median before | after | minimum before | after | front-end allocation MB before | after |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| self | 1 | 9 | 11,720 | 12,180 | 11,340 | 11,470 | 1,549 | 1,534 |
| self | 4 | 9 | 6,410 | 6,150 | 6,240 | 5,570 | 1,677 | 1,660 |
| self | 8 | 9 | 4,540 | 4,780 | 4,150 | 4,040 | 1,754 | 1,736 |
| 1,000 units | 1 | 9 | 1,990 | 1,980 | 1,750 | 1,730 | 409 | 403 |
| 1,000 units | 4 | 31 | 1,050 | 1,060 | 860 | 880 | 421 | 416 |
| 1,000 units | 8 | 9 | 970 | 970 | 920 | 900 | 426 | 421 |

**No change in wall time can be told from the noise.** Front-end allocation is about 1% lower, and peak RSS of the 1,000 units about 5 MiB
lower (CPU time did not move). `haxeon check` of the 1,000 units (`compile-speed/run.py --only haxeon-check`) takes 1.16 to 1.25 s and 3.7
to 3.9 CPU seconds both before and after, but for one outlier after (1.49 s), with a peak of 579-583 MiB of anonymous memory before and
574-576 after.

**Where the front end's allocations are** (1,000 units, a sample of one allocation in 67): no expression or call site stands out. By
count the largest are `BodyResolution.detachColumns`, lambdas (`ClosureTyper.typeLambdaParts`), the typed body's columns,
`QualifiedName.parent` (called mostly by the purity solver), the local scopes and the signature arrays, each 1 to 2%. A cut much larger
than this one needs a change of representation, not a pool.

`hlprof-live --alloc-interval N` samples one allocation in N and weights it by N, so one large array can look like megabytes of churn:
rank by sample count too.

**Still serial**, on the same profiles: the null folds' reachability walks, the type-aware walk (its prepared edges are put in a map on the
main thread) and the inliner's setup. These are worklists whose order decides what is followed, and were left alone.

Not measured: an idle machine, a compile server's build, the Wasm targets, macOS and Windows.
