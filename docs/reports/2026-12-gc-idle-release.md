# Releasing reusable GC pages when idle, and a lower trigger for small AOT heaps

HashLink already unmapped empty pages past a 64 MiB budget, released dedicated large blocks at the next sweep and
returned everything on an explicit collection. Two gaps were left:

- **Idle programs kept the budget.** Pages kept for reuse were offered to Linux with `MADV_FREE`, which leaves them
  resident until memory runs short, and nothing looked at them again until the next collection.
- **A small program's peak was mostly garbage.** It is what is alive plus the 64 MiB allocated between collections.

## Policy

**Reuse and idle release.** An automatic collection now only notes the empty fixed-size pages it keeps, without a system
call for each. The next sweep discards those that were not reused, as before. When no collection follows for
`HL_GC_IDLE_SECONDS` (default 1), the sweeper thread discards the rest with `MADV_DONTNEED` and keeps their mappings.
`HL_GC_IDLE_SECONDS=0`, or no sweeper thread, restores `MADV_FREE`. While a program keeps collecting, Linux can no longer
take those pages under memory pressure without swapping. Retention remains off by default outside Linux x86-64, where
every empty page is still released at each sweep.

**Trigger.** In programs compiled ahead of time on Linux x86-64, which can turn young collections on, the default least
trigger is 32 MiB while up to 32 MiB is alive, and rises to 64 MiB at 48 MiB alive. Bytes promoted by young collections
count against it. A trigger set by the program or by `HL_GC_MIN_TRIGGER`, the JIT, concurrent marking and live-sized
triggers are unchanged. (The JIT has it too now: [below](#the-jit-too).)

An [earlier adaptive floor](2026-12-tree-memory.md) was reverted because larger inputs slowed down. This one leaves
heaps over 48 MiB alone, and needs young collections: with them off, binarytrees 18 and merkletrees 18 took about 10%
more CPU time than the previous runtime. A floor of twice what is alive was also tried. It saved nothing on
binarytrees 18, whose temporary first tree raised the next allowance.

## Measurements

Linux x86-64, i5-13600K, release runtimes, one core for each configuration, builds interleaved: 15 runs at size 0, 9 (AOT)
or 7 (JIT) at the larger size. The machine was busy (load about 45 on 20 threads), so CPU time is given rather than
elapsed time. Every output matched.

| Program | Median CPU s before | after | Peak MiB before | after |
|---|---:|---:|---:|---:|
| binarytrees 18, AOT | 0.671 | 0.625 | 97.5 | 67.5 |
| merkletrees 16, AOT | 0.220 | 0.199 | 85.9 | 73.3 |
| binarytrees 20, AOT | 3.793 | 3.307 | 198.6 | 196.4 |
| merkletrees 18, AOT | 1.064 | 1.066 | 169.0 | 185.1 |
| binarytrees 18, JIT | 0.737 | 0.663 | 94.3 | 93.2 |
| merkletrees 16, JIT | 0.216 | 0.188 | 74.8 | 74.8 |
| binarytrees 20, JIT | 5.121 | 4.821 | 197.7 | 198.0 |
| merkletrees 18, JIT | 1.118 | 0.918 | 106.3 | 106.2 |

Peak is the maximum of the runs. Merkletrees varies between runs on both builds, as young collections turn on by time.
Over 16 further AOT runs its median peak went from 87 to 57 MiB at size 16, and from 153 to 149 MiB at size 18
(maximum 204 and 201).

The two changes pull in opposite directions on time. The first is faster than the previous runtime everywhere, and the
lower trigger spends part of that on memory. AOT, median CPU s, in a later run at the same load:

| Program (runs) | Before | Idle release only | Both |
|---|---:|---:|---:|
| merkletrees 16 (40) | 0.201 | 0.178 | 0.185 |
| binarytrees 18 (20) | 0.643 | 0.561 | 0.627 |
| merkletrees 18 (48) | 1.10 | 0.94 | 1.09 |
| binarytrees 20 (10) | 3.68 | 3.24 | 3.30 |

Elapsed time was too noisy at that load to settle small differences: binarytrees 18 went from a median of 0.671 s to
0.704 s while its minimum went from 0.575 s to 0.566 s. `HL_GC_MIN_TRIGGER=67108864` gives the middle column.

A program that allocates about 160 MiB of small objects, drops them and then allocates garbage until it has collected
six times (AOT, resident MiB):

| | Before | After |
|---|---:|---:|
| After an explicit collection | 3 | 3 |
| After six automatic collections | 68 | 36 |
| One second idle after that | 68 | 5 |

`tests/native/gc_empty_pages.c` checks that kept pages stay resident at first, leave memory without another collection,
and are zeroed on reuse.

## The JIT too

Young collections now turn themselves on in programs the JIT compiles as well, on Linux and macOS
([design](../design/GENERATIONAL_NURSERY_GC.md#what-was-built)), and the lower trigger comes with them. Medians of 11
rotating runs, release bytecode, on the same machine at a load of 9 to 12:

| Program | Wall ms before | after | CPU ms before | after | Peak MiB before | after |
|---|---:|---:|---:|---:|---:|---:|
| binarytrees 18 | 390 | 409 | 538 | 544 | 93.1 | 68.9 (-26%) |
| merkletrees 16 | 114 | 107 | 130 | 126 | 74.1 | 46.0 (-38%) |
| merkletrees 18 | 547 | 543 | 799 | 732 | 106.3 | 85.1 (-20%) |
| binarytrees 20 (5 runs) | 2,266 | 1,854 | 4,467 | 2,733 | 197.8 | 198.0 |
| lru 4,000,000 | 239 | 239 | 239 | 239 | 12.2 | 12.2 |

Binarytrees 18 took 5% longer in this session, and 1% in one before it. `HL_GC_YOUNG_VERIFY=2` found no missed block in these
programs (binarytrees 20 aside, which was not checked), nor in 13,636 young collections of 104 processes of the program,
runtime and tooling tests, live patching's among them, which switched throughout.

The compiler gains nothing from it, so its processes run with `hl --gc-full-only`. Compiled by the checked-in compiler on
four cores, medians of 9 runs (one file) and 3 (the compiler's sources), with identical output:

| Compile | Before | JIT default | `--gc-full-only` |
|---|---:|---:|---:|
| One file: wall ms | 460 | 529 | 465 |
| One file: CPU ms | 1,237 | 1,445 | 1,228 |
| One file: peak MiB | 234.6 | 259.0 | 234.2 |
| The compiler: wall ms | 8,928 | 9,085 | 8,892 |
| The compiler: CPU ms | 24,119 | 24,507 | 24,049 |
| The compiler: peak MiB | 790.2 | 804.4 | 785.8 |

The cost is the longer code of each pointer store, paid when the JIT compiles it. Other large JIT programs pay it as well
when they start; `--gc-full-only` or `HL_GC_YOUNG=0` takes it away. macOS and Linux arm64 were not measured.

## A trigger under 32 MiB: tried, not kept

A program with 2 to 14 MiB alive still allocates 32 MiB between collections. A lower trigger was tried: a least value up to 8 MiB
alive, rising to 32 MiB at 16 MiB alive, unchanged above. No value kept every program within 2% of its CPU time, so the runtime
is unchanged.

Same machine at a load of 10 to 22, runs interleaved, one core each. CPU time is the fastest run against the fastest of the
32 MiB trigger. Medians of two identical configurations differed by up to 10% in these runs and 19% in shorter ones; their
fastest runs mostly agreed within 1%, but by 4.6 and 5.5% in two of twelve comparisons, so single small differences prove little. `Steady N` keeps N MiB of small objects and drops 200 objects per request. Peak is the median in MiB.

| Program | Peak at 32 | 28 | 24 | 16 | CPU at 28 | 24 | 16 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Steady 2, AOT | 37 | 34 | 30 | 22 | +3.0% | +4.8% | +9.9% |
| Steady 6, AOT | 41 | 37 | 35 | 26 | -0.5% | +10.3% | +20.8% |
| Steady 12, AOT | 46 | 43 | 41 | 34 | +5.0% | +2.5% | +9.0% |
| Steady 6, JIT | 43 | 38 | 36 | 27 | -0.8% | +8.2% | +18.4% |
| merkletrees 16, AOT | 69 | 53 | 60 | 58 | +2.5% | +0.8% | +11.8% |
| merkletrees 16, JIT | 46 | 42 | 40 | 32 | -0.5% | -0.1% | +6.0% |
| binarytrees 18, AOT | 67 | 63 | 61 | 54 | +0.3% | +0.2% | -1.5% |
| binarytrees 18, JIT | 69 | 65 | 62 | 55 | +0.5% | -0.2% | -2.1% |

These include a full collection every 256 MiB rather than every eight young ones, which the lower triggers need. At 8 MiB,
merkletrees 16 took 17 to 25% more. With 28 MiB the median of paired runs for Steady 12 was 4.0% higher (95% interval 1.3 to
7.8%), and merkletrees 18 on the JIT peaked at 129 MiB instead of 83. Binarytrees 20 showed no difference beyond the noise.
`lru` stays under 5 MiB and never collects.

- **The cost is collecting more often, not how young collections switch on.** With them always on (`HL_GC_YOUNG=1`), going from
  32 to 16 MiB still took 11 to 19% more CPU time on these programs. With full collections only it took 4 to 26% more.
- **Lowering it only once young collections are on saves nothing.** The trees' peak comes before that.
- **A first collection at 16 MiB, then 32, looked free and was chance.** It took merkletrees 16 (AOT) from 69 to 52 MiB with no
  more CPU time, but merkletrees 17 from 78 to 87 and binarytrees 17 from 47 to 51: it moves where the collections fall.

A program that prefers memory to time can call `Collector.setMinimumTriggerBytes` or set `HL_GC_MIN_TRIGGER`. The compiler
sets its own triggers and runs with `--gc-full-only`, so none of this reaches it, and it was not measured.
