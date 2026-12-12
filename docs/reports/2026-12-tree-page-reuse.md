# Reusing empty pages during tree construction

Both tree benchmarks allocate their nodes inline on Linux x86-64. Disassembly of App.make showed the parent allocation
before the two recursive calls, followed by stores of both child references. A trial shortened the JIT allocation checks
and shared a zero register across initialization stores. Median elapsed time changed by less than 2% in nine alternating
pairs on both workloads, so the JIT is unchanged.

User CPU profiles missed a larger cost. An automatic collection discarded the contents of empty pages even when
the allocator kept their mappings. Rewriting them faulted the pages back in. System CPU time accounted for roughly
half the process time on both workloads.

## Policy

HashLink acb9cac4 uses MADV_FREE on Linux x86-64 for newly empty fixed-size pages within the existing retention
budget during allocation-triggered major collections in the default collector. Linux may reclaim them under pressure.
Reusing a page clears its release state. A page still empty at the following full sweep gets MADV_DONTNEED or is
unmapped. An explicit major collection still drops unused pages immediately. If MADV_FREE is unavailable or fails,
the VM uses MADV_DONTNEED.

An idle process may report more resident memory until the next collection or OS reclamation, up to the retained
empty-page budget (64 MiB by default). For applications prioritizing immediate release, HL_GC_EMPTY_BUDGET=0
disables retention. The budget, collection triggers and policies for other platforms are unchanged.

## Measurements

Haxeon size-0 bytecode, release VMs, Intel Core Ultra 9 285H, core 0. One discarded warmup per VM, then nine pairs
alternating which VM ran first. Every measured output matched the baseline. Times and minor faults are medians,
peak RSS is the maximum across runs. The shared machine was busy, so these results compare the two revisions
within this run only.

| Problem | HashLink | Wall s | User s | System s | Minor faults | Peak MiB |
|---|---|---:|---:|---:|---:|---:|
| binarytrees 18 | 3740c4e5 | 1.774 | 0.930 | 0.856 | 357,041 | 96.9 |
| binarytrees 18 | acb9cac4 | 1.158 | 1.056 | 0.100 | 24,799 | 96.8 |
| merkletrees 16 | 3740c4e5 | 0.585 | 0.250 | 0.336 | 132,083 | 78.5 |
| merkletrees 16 | acb9cac4 | 0.376 | 0.310 | 0.065 | 19,453 | 78.6 |

The new build was faster in all 18 pairs. User CPU time rose on both workloads, outweighed by lower system CPU time.
The native empty-page test now also follows an automatic sweep with an explicit major collection and checks
residency with mincore. With the sweeper disabled and a 4 MiB budget, tracing confirmed that all eight retained
512 KiB pages received MADV_FREE followed by MADV_DONTNEED.
