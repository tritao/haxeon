# Young collections that turn themselves on

Status: built, in the HashLink fork (branch `feat/nursery-gc`). On by default for programs compiled ahead of time on
Linux x86-64 and, since December 2026, for those the JIT compiles on Linux and macOS ([JIT](#what-was-built)). It builds on the young collector of
[COLLECTOR_PLAN.md](COLLECTOR_PLAN.md) phase 2.

## Summary

- `binarytrees` compiled ahead of time takes 12% less time at depth 18 and 29% less at depth 20. `merkletrees` is level at
  depth 16 and takes 8% less at depth 18.
- The cost is memory: +5% peak RSS on `binarytrees` 18, up to +8% on `merkletrees` 18 (whose peak also varied between 158
  and 170 MiB before the change), and +5% on a one-shot self-compile with the compiler built ahead of time (740 to
  775 MB), which does not get faster.
- Programs that seldom collect (`lru`, `nbody`) are unchanged.
- The compile server gained nothing from the automatic policy: it marked concurrently, which keeps young collections off, and
  its edits do not collect. Since, a server compiled ahead of time asks for them itself; see [The compile
  server](#the-compile-server).
- Nothing moves. A moving nursery is still ahead; [Phase 2](#phase-2-a-moving-nursery) lists what it needs.

## Where the work started

The task assumed a runtime without write barriers or a bump-pointer path, two to three times behind C# NativeAOT. The fork
already had:

- inline allocation from per-thread buffers, in the JIT and in compiled C;
- a write barrier on every pointer store in both, plus the runtime's natives, checked by mutation tests;
- a non-moving young collector: surviving blocks keep their mark and count as old, and a card table finds the old blocks
  that were stored into. It was off unless `HL_GC_YOUNG=1`.

CI run 52187359492 (EPYC 9V74) does not show a gap of two to three times either:

| CI, ms | Haxeon AOT | C# NativeAOT | Dart AOT |
|---|---:|---:|---:|
| binarytrees | 760 | 718 | 590 |
| merkletrees | 249 | 208 | 164.5 |

On the machine used here Haxeon AOT was ahead of both before this change. The two machines disagree on the order, so the
CI table has to be measured again before claiming that the gap there is closed.

## What the time goes to

Before the change, ahead of time, one core, `HL_GC_MEASURE=1`:

| | binarytrees 18 | merkletrees 16 | lru |
|---|---:|---:|---:|
| Allocated | 1,611 MB | 537 MB | |
| Collections (all full) | 24 | 8 | 0 |
| Pauses, total | 104.6 ms | 12.0 ms | 0 |
| of which marking | 103.3 ms | | 0 |
| Longest pause | 11.7 ms | 3.7 ms | 0 |
| Giving pages back, after the pause | 8.4 ms | 3.7 ms | 0 |
| Lazy sweep, while allocating | 1.5 ms | | 0 |
| Marked, of which young | 336 MB, 46 MB | 64 MB, 28 MB | 0 |
| Largest live set, largest heap | 25.3 MB, 92.9 MB | | |

About 23% of `binarytrees` is pauses, nearly all of it marking the same long-lived tree again. Roots take 0.05 ms and
sweeping almost nothing, so neither was worth work. The rest is the program and its inline allocation. This cannot be split
further here: `perf` is not permitted on the machine, and timing single allocations would swamp them.

`merkletrees` 16 spends under a tenth of its time in pauses, so a better collector can win little there.

Tried and slower: collecting every 1 to 8 MB (blocks are promoted before they die, and three to six times the page
faults), concurrent marking, and keeping no empty pages.

### The compile server

The frozen compiler sources, server on the JIT, a cold build and five body edits. One run each on a busy machine: read the
counts and proportions, not the wall times.

| | Concurrent marking (the default) | Serial marking | Serial, `HL_GC_YOUNG=auto` |
|---|---:|---:|---:|
| Cold build: allocated | 5.6 GB | 5.6 GB | 5.6 GB |
| Cold build: collections | 26 | 34 | 34 |
| Cold build: collecting | 2.4 s of 24.4 | 4.6 s of 25.6 | 4.8 s of 28.0 |
| Median stop | 0.9 ms | 125 ms | 108 ms |
| Longest stop | 544 ms | 514 ms | 560 ms |
| Body edit: allocated | 68–118 MB | 68–118 MB | 68–118 MB |
| Body edit: collections | 0 | 0 | 0 |

An edit never collects; the server collects between requests. A cold build mostly keeps what it allocates and stores into
old objects everywhere: its one young collection scanned 109,000 dirty cards and paused for 51 ms against 69 ms for a full
one, and the policy turned itself off. What helps this server is a smaller live set, not a nursery. The stop of about
half a second under every setting is worth a look of its own.

Those figures leave out the collection between requests, which was most of a body edit's server CPU. After its first request a
server now asks for young collections to stay on (`Collector.keepYoungCollections`, `ProcessMemory.betweenRequests`), in
place of concurrent marking: the collection after a small edit is a young one, and a full one comes once what survived passes
max(64 MiB, 0.4 x what is alive), after a large request, or once the server is idle. On a 1,000-unit program compiled ahead of
time, a body edit's server CPU went from 60–70 ms to about 15 ms with the same peak; resident memory during a long run of edits
rises by up to about 55 MiB until a full collection. A server on the JIT keeps marking concurrently: `haxeon` runs it with
`--gc-full-only`.

## What was built

A process starts with full collections only, so its stores cost what they did. The collector turns young collections on
once four automatic collections in a row each paused the program for at least 10% of the time since the one before.

**Switching.** Only inside a full collection, with the world stopped, before its mark. Turning on sets the card table and
the barrier flag; the mark that follows makes every live block old and gives it a card, so stores made earlier do not matter.
Turning off clears both, and the mark starts from scratch.

**Turning off.** When two or more young collections paused for over half as long as the same number of full ones
would have, or when under 1 MB is alive. Each time it does not pay, the next attempt waits for twice as many costly collections, up to 64.

**Memory.** A full collection comes once promoted blocks exceed an eighth of the trigger, and after eight young ones in any
case. That bounds the extra heap, and how long a dead old block or its finalizer waits. The minimum trigger a program sets is
never undercut. An earlier version did undercut it, using no extra memory, and broke what
`Collector.minimumTriggerBytes` promises; `gc-collection-pacing` caught it under a lowered trigger.

**Compiled C.** Its barrier already tested the card table at run time, so its code did not change.

**JIT.** A card path has to be compiled into every pointer store. On the compiler, that cost about 2% of a self-compile and
20 MB even with young collections never on, and 15% of a one-file compile, most of whose time is compiling the compiler's own
code. At first the JIT emitted it only with `HL_GC_YOUNG=auto`. Now it does by default, decided once per process before it
compiles the first function, so that live patches get the same stores as the code they replace. It does not:

- with `hl --gc-full-only`, which every process of the compiler's own programs is started with
  (`build.HashLinkPath.compilerVm`): one-shot compiles, compile servers, the language server and the CLI;
- when concurrent marking is on before the program is compiled, or a loaded native library bars young collections;
- on Windows, where no suite checks young collections, on Android, and in line-page builds.

A program that turns concurrent marking on once it runs, as `haxeon-ui` hosts do, has the longer stores and no use for them.
What small JIT programs save is in
[the idle-release report](../reports/2026-12-gc-idle-release.md#the-jit-too).

`Collector`'s counts and pause times now include young collections.

| Setting | Effect |
|---|---|
| `HL_GC_YOUNG` unset | Automatic, compiled C on Linux x86-64 and the JIT on Linux and macOS |
| `hl --gc-full-only` | JIT: off, with shorter stores |
| `HL_GC_YOUNG=auto` | Automatic everywhere, whatever the option says |
| `HL_GC_YOUNG=0` | Off |
| `HL_GC_YOUNG=1` | Always on, as before |
| `HL_GC_YOUNG_AUTO_TEST=1` | For tests: switches on and off regardless of what it costs |
| `HL_GC_YOUNG_LOG=FILE` | Logs collections and `GC-YOUNG-AUTO,on=0\|1`; `%p` in the name is the process |

## Why it is sound

- **No store is missed.** Compiled code reads the barrier flag on every pointer store, and there is no safepoint between
  that test and the store, so no thread is halfway through one when the switch happens.
- **Natives without the barrier.** A native library that does not declare `HL_GC_BARRIER_STORES` bars young collections for
  the process, as do such natives of the host program. If they are on, the next collection is full and turns them off. JIT
  code compiled without the card path bars them too. Android is left out, as nothing checks its host library's natives.
- **Other modes.** They never turn on with concurrent marking, and turning that on turns them off first. Line-page builds
  and evacuation are left out of the default.
- **Nothing moves**, so conservative stack roots, interior pointers and addresses held by C stay valid.

### Natives

An earlier version of this document said that our packages' `.hdll`s keep programs on full collections. They do not:
the packages have none.

| Natives | How they are called | Checked by the loader | Stores into collector blocks |
|---|---|---|---|
| NativeKit and the packages over it (platform, http, gpu, canvas, audio, ui, credentials, animation) | `@:cNative`: plain C functions in `.so` files | no, and need not be | none: they see numbers and addresses, never a HashLink value |
| The runtime (`native/runtime`, `native/ffi`) and `std` | compiled into the VM and every program | no | many; audited, below |
| A package's own `[native] sources` with `DEFINE_PRIM` | a `.hdll` | yes | the package's to declare; the only ones here are test fixtures |

The runtime therefore has to be right without anyone checking its declaration. It does not make one: the symbol would be
the executable's, where the loader looks for the declaration of a host program's own natives and would take it for theirs.

Reading every store of `native/runtime`, `native/ffi`, `native/watch` and `native/aot` found two that could lose blocks, both a
primitive that allocates, allocates again and stores the second block into the first, which a collection in between had made
old:

- `__fs_list` stored each name into the listing without the barrier. `HL_GC_YOUNG_VERIFY=2` reported it.
- `__runtime_fail` stored its converted message into a box the same way. Found by reading; no run showed a loss.

Three more overwrote or moved references without the barrier: `__net_poll`, `structCopy` and `__store_unmap`. A young
collection does not lose anything by those; a concurrent mark could. All five now use `hl_gc_store_ref`. The rest either
used the helpers, stored into memory outside the collector, or filled a block with no allocation since it was made.

The card checker could not find the first two: it looks at collections between primitives.
`tests/integration/test-gc-young-natives.sh` runs them with a collection every few allocations, and a program over http,
platform and a package with a `.hdll`, both compiled ahead of time and on the JIT.

### Evidence

`HL_GC_YOUNG_VERIFY=2` repeats each young collection as a full mark and stops the process if a live block was missed.

| Check | Result |
|---|---|
| Card-store, native-thread and line fixtures on the JIT, card-store ahead of time; 1 and 4 mark threads; triggers from 16 KB | 64 runs, 1,253 switches on, 22,845 young collections, 0 misses |
| Self-compile, JIT and ahead of time, switching throughout | byte-identical, 100 young collections, 0 misses |
| AOT programs in release, built by the AOT compiler, all switching and verified | 731 of 731 pass, 3,800 switches on, 713 young collections, 0 misses |
| The card path broken on purpose | misses reported in every JIT program |
| A library with and without the declaration, JIT and ahead of time | on only with it |
| The 17 collector scripts (`test-gc-*`, `test-map-compaction`) | pass |
| `self-build`, `differential-tests`, `driver-default` | pass (`driver-default` 1,608 of 1,608) |
| `aot-programs`, `aot-programs-release` | 731 of 731 pass in each |
| `aot-programs-sanitized` (ASan and UBSan) | 730 pass, 1 skipped by the suite |

`tests/integration/test-gc-young-natives.sh` is the permanent test for switching: 0 misses, ahead of time and on the JIT.
`tests/integration/test-gc-young-jit.sh` checks the JIT's default, also in functions patched while they run.

## Results

i5-13600K, one pinned core, rotating rounds, each started when few other tasks were running. Each cell is
the fastest run in ms, then the largest peak RSS in MiB. The machine was shared with other builds, which moved medians by up
to 10% between sessions and the fastest runs by about 2%; differences smaller than that mean nothing.

Default sizes, 11 rounds:

| | AOT before | AOT after | JIT before | JIT after | JIT `auto` | C# AOT | Dart AOT |
|---|---:|---:|---:|---:|---:|---:|---:|
| binarytrees 18 | 467, 93 | 410, 97 | 476, 93 | 463, 93 | 435, 98 | 636, 73 | 593, 72 |
| merkletrees 16 | 132, 84 | 132, 84 | 129, 75 | 128, 75 | 131, 75 | 172, 36 | 264, 49 |
| lru | 48.5, 4 | 48.5, 4 | 61.2, 4 | 60.9, 4 | 61.5, 4 | 59.8, 3 | 107, 9 |
| nbody | 185, 3 | 184, 3 | 207, 4 | 208, 4 | 207, 4 | 156, 3 | 188, 6 |

Larger sizes, 5 rounds for `binarytrees` and 9 for the others:

| | AOT before | AOT after | JIT before | JIT `auto` | C# AOT |
|---|---:|---:|---:|---:|---:|
| binarytrees 20 | 3168, 197 | 2255, 199 | 3235, 198 | 2356, 199 | 4322, 284 |
| merkletrees 18 | 720, 158 | 659, 170 | 680, 106 | 605, 111 | 1130, 137 |
| lru | 159, 4 | 158, 4 | 197, 5 | 197, 5 | 177, 3 |
| nbody | 732, 3 | 733, 3 | 820, 4 | 819, 4 | 620, 3 |

Pauses, ahead of time:

| | Before: total, longest | After: total, longest | Young of all collections |
|---|---:|---:|---:|
| binarytrees 18 | 89.6 ms, 7.3 ms | 41.0 ms, 8.2 ms | 17 of 24 |
| merkletrees 16 | 11.1 ms, 3.6 ms | 11.3 ms, 3.6 ms | 0 of 8 |
| binarytrees 20 | 1565 ms, 36.6 ms | 719 ms, 46.0 ms | 80 of 109 |
| merkletrees 18 | 247 ms, 19.9 ms | 181 ms, 17.2 ms | 23 of 40 |

The total falls by about half on `binarytrees`, but its longest pause gets longer.

Self-compile, wall time and peak RSS:

| | Before, or `HL_GC_YOUNG=0` | After | `HL_GC_YOUNG=auto` |
|---|---:|---:|---:|
| Compiler on the JIT (medians of 4) | 6.82 s, 795 MB | 6.98 s, 793 MB | 6.93 s, 852 MB |
| Compiler ahead of time (fastest of 7) | 5.69 s, 740 MB | 5.86 s, 774 MB | the default |

The JIT row was measured just before the last change to the policy's memory bound; repeated after it on a busier machine, the
default VM was again level with the old one. It runs the same code as before, so the difference is noise. The output is
identical in every mode.

The lifetime workloads of `benchmarks/gc` collect six times each (`frames` 64 times, on request), too few to turn on for
long. Their times are level within the 10 ms resolution of the timer. `mixed`, whose blocks die just after they
are promoted, turned on once and saw no gain.

### Running it again

```sh
CCACHE_DISABLE=1 python3 benchmarks/cross-lang/run.py --help   # binarytrees, merkletrees, lru, nbody
HL_GC_YOUNG=0 ./program                                        # full collections only
HL_GC_YOUNG_LOG=/tmp/young-%p.log ./program                    # what the policy did
HL_GC_YOUNG_AUTO_TEST=1 HL_GC_YOUNG_VERIFY=2 HL_GC_MIN_TRIGGER=262144 HLC_BUILD_MODE=release \
	tests/aot/test-aot-programs.sh --aot-compiler              # every AOT program, switching and verified
```

## Phase 2: a moving nursery

A copying nursery would reclaim dead young blocks for free and keep allocation on contiguous memory. Barriers are not what
is missing. In order of value for the effort:

1. **Audit the natives.** Done: [Natives](#natives).
2. **Skip the barrier for stores into a fresh object** (`src/compiler`, `CFunctionLower.hx`, `jit_emit.c`). A constructor's
   stores cannot make an old-to-young pointer if no safepoint lies between the allocation and the store. The barrier cost
   6% (ahead of time) to 12% (JIT) of a program that does little but store pointers. This also makes a lower switching
   threshold worthwhile.
3. **Decide between pinning and precise stacks.** Stacks and registers are scanned conservatively, so a block one of their
   words might point to cannot move.
   - *Mostly copying:* pin what stacks reach, copy the rest. It needs no compiler support; the fork has the pin table, stable
     identity hashes and movability classes for it (`gc_move.c`). Pinned blocks leave holes in the nursery.
   - *Precise:* stack maps at every safepoint. `jit_emit.c` would record the registers and slots holding pointers, derived
     ones included. `CFunctionLower.hx` would keep roots in a shadow stack or spill them around calls, as a C compiler
     gives no maps. The cost of that in compute-heavy code has to be measured first.
4. **Precise layouts for every young kind**, or allocation of the rest outside the nursery. Natives that keep an address
   across an allocation must pin it.
5. **Contiguous nursery blocks per thread**, about the size of the L2 cache, with an address-range test in the barrier.

Recommended: 2 first, then a mostly-copying prototype. Measure how much stacks pin before paying for stack maps.
Go on only if it beats this version on `binarytrees` 18: with 17 of its 24 collections already young, what is left to win is
mostly allocation locality.
