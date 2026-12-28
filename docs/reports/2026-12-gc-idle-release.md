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
triggers are unchanged.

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
