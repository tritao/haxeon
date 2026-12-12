# Allocator page utilization and cache misses

The compiler self-build is the strongest candidate for investigating object lifetimes.
The trees already pack live objects densely. The request simulation scatters live
cells across sparse pages but records few cache misses. These measurements give
no reason to change global page sizes or collection thresholds.

## Space at major collections

One diagnostic process per row with `HL_GC_MEASURE=1`. Empty is the share of all
page bytes on completely empty pages. Live and sparse use only nonempty pages as
their denominator. Sparse counts the entire size of pages with at most 20% of
usable space live. Slack is mean nonempty page space minus live block bytes per
snapshot. This includes reusable holes, unused tails and page overhead. The
collector samples before it releases empty pages. These numbers cannot predict
resident memory savings or how much space could safely be compacted.

| Workload | Collections | Empty | Live | Sparse | Slack MiB |
|---|---:|---:|---:|---:|---:|
| binarytrees 18 JIT | 24 | 81.5% | 92.8% | 3.2% | 1.04 |
| binarytrees 18 AOT | 24 | 81.3% | 91.8% | 4.1% | 1.18 |
| merkletrees 16 JIT | 8 | 91.4% | 86.3% | 8.7% | 0.83 |
| merkletrees 16 AOT | 8 | 90.0% | 86.7% | 8.5% | 0.92 |
| mixed JIT | 6 | 70.5% | 96.1% | 2.7% | 0.98 |
| requests JIT | 6 | 58.9% | 6.1% | 98.8% | 25.47 |
| frames JIT | 64 | 0.8% | 18.6% | 84.1% | 6.87 |
| compiler self-build JIT | 9 | 8.3% | 33.7% | 48.4% | 425.14 |

The threaded JIT runs an extra major collection on normal return. We omitted
that snapshot with `scripts/gc-measure-report.py --drop-last` for the trees
and the three simulations. LRU 100 1000000 had only that shutdown snapshot,
so it gives no evidence about occupancy during execution. We kept every
snapshot for AOT and for the compiler, which calls `Sys.exit`.

## Where the slack comes from

A separate local diagnostic build recorded nonempty pages in
`gc_measure_page_tally` after counting live bytes. To repeat the breakdown,
group by page kind and integer page size divided by block count, sum
`page_size - live` per group and divide by the number of collections.
The 24, 32 and 40 byte groups below are fixed classes on this VM.
The diagnostic and stock VMs produced byte-identical compiler output.

* Dynamic 32-byte pages accounted for 101.8 MiB of compiler slack and
  40-byte pages for 57.5 MiB. Together they explain 37.4% of the total.
  The next experiment should identify which allocation sites keep blocks
  alive across compiler phases in these classes, then test lifetime
  separation against peak RSS, CPU time and faults. Page totals alone
  cannot identify the responsible types or show which holes get reused.
* Dynamic 24-byte pages accounted for 25.0 MiB in requests and 6.4 MiB
  in frames. Both simulations interleave 4,096 temporary cells with
  256 retained cells of the same size. The implied survivor fraction
  of 5.9% explains why requests leaves so many sparse pages. Mixed
  retains whole batches and uses the same class densely.

## Hardware counters

Median events per 1,000 retired user instructions across five separate
runs without GC diagnostics, three for the compiler. Each run matched
the corresponding diagnostic stdout. Tree JIT and AOT outputs matched.
These counters cover the whole process including the application, VM
and startup. They cannot attribute misses to the allocator alone.

| Workload | L1 load misses | L3 load misses | Completed load DTLB walks |
|---|---:|---:|---:|
| binarytrees JIT | 0.431 | 0.0068 | 0.0106 |
| binarytrees AOT | 1.184 | 0.0124 | 0.0116 |
| merkletrees JIT | 0.580 | 0.0061 | 0.0097 |
| merkletrees AOT | 0.923 | 0.0062 | 0.0118 |
| mixed JIT | 0.053 | 0.0053 | 0.0074 |
| requests JIT | 0.069 | 0.0070 | 0.0099 |
| frames JIT | 0.088 | 0.0004 | 0.0052 |
| compiler self-build JIT | 1.244 | 0.2056 | 0.3775 |

Linux x86-64, Intel Core Ultra 9 285H, shared load, CPU 3, HashLink
55613863. The tree artifacts came from the [layout comparison](2026-12-merkletrees.md#separated-nullable-fields).
The simulations used release bytecode from Workloads.hx. The compiler
was built from 0832b1a3b with bootstrap/compiler.hl and compiled its own
compiler.tools.HaxeonCompiler entry with the default build mode and
roots src, lib/portable and stdlib. To repeat the counter pass on this CPU,
append the program and arguments to the following command.

```sh
taskset -c 3 perf stat -x, -e cpu_core/instructions/u,cpu_core/mem_load_retired.l1_miss/u,cpu_core/mem_load_retired.l3_miss/u,cpu_core/dtlb_load_misses.walk_completed/u -- PROGRAM ARGS
```
