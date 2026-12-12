# Allocation sites and lifetimes

**Try separating allocations by lifetime before experimenting with evacuation.**
Two callers of the same allocation function in the request simulation have
very different survival rates. In the compiler, earlier marks also distinguish
some durable sites from transient ones. The evidence supports a controlled
experiment. No placement policy or GC threshold changed.

## What we measured

One Linux x86-64 JIT run per case on CPU 3, using the
[diagnostic build](../../benchmarks/gc/README.md#allocation-lifetimes)
from HashLink a3633bd3. We reused the bytecode and inputs from the
[page utilization study](2026-12-page-utilization.md), including the compiler
built from 0832b1a3b. The simulations and trees exclude the shutdown mark.
The compiler calls Sys.exit and retains every mark in the report. All
workload outputs matched the ordinary VM and the self-build emitted
byte-identical compiler bytecode.

| Workload | Marks | Fixed blocks allocated | First survivors | Second survivors | Mean slack MiB |
|---|---:|---:|---:|---:|---:|
| Compiler self-build | 9 | 57,912,258 | 6,037,476 | 4,444,433 | 329.73 |
| Requests | 6 | 16,777,103 | 428,055 | 266 | 25.54 |
| Frames | 64 | 17,826,060 | 1,310,986 | 1,032,458 | 6.73 |
| Mixed | 6 | 16,777,104 | 6,305,821 | 266 | 0.84 |
| Binarytrees 18 | 24 | 67,108,815 | 1,916,661 | 524,308 | 0.95 |
| Merkletrees 16 | 8 | 13,421,777 | 148,021 | 131,082 | 0.76 |

Counts cover fixed-size allocations through the last included collection.
Only first survivors with another observation can reach their second mark.
The diagnostic VM bypasses thread-local allocation buffers. The earlier
425 MiB compiler figure included all page classes with buffers enabled.
Subtracting the two figures would give a misleading estimate of savings.

## Which sites share pages

In requests, Workloads.chain called at line 36 allocated 15,790,080 temporary
cells. Only 34,397 reached a mark (0.22%). The same function called at
line 45 allocated 986,755 result cells, of which 393,392 reached a mark
(39.9%). Those results accounted for 25.02 MiB of mean slack. None survived
a second collection. Looking only for objects that survive twice would miss
this source of sparse pages.

Frames showed a longer lifetime. Every one of the 1,032,192 retained cells
eligible to reach a second collection did so. The temporary batch site
had zero second survivors. Mixed and both trees left less than 1 MiB of
mean slack each. They provide useful controls for any proposed change.

The compiler's dynamic 32- and 40-byte pages accounted for 158.02 MiB of
mean slack. Of 10,148,505 live block observations in these classes, 7,601,792
shared pages with newly dead blocks. The two largest individual charges were
at Scope.defineAs (Scope.hx line 622), called by Scope.define (7.45 MiB)
and StatementTyper.typeLocalDeclaration (6.21 MiB). These charges split
unused space across live blocks. They do not measure the cost of the
source expression or show that removing it would reclaim that space.

## Can history predict survival?

For each compiler collection, we grouped dynamic 32- and 40-byte allocations
by the site's first-mark survival in strictly earlier intervals. The site key
includes both frames, kind and size. We combined counts across earlier
intervals before dividing. These exploratory cutoffs are analysis choices.

| Earlier evidence | Later allocations | Reached first mark | Rate |
|---|---:|---:|---:|
| Fewer than 100 allocations | 18,055,435 | 2,174,318 | 12.04% |
| At most 1% survival | 11,189,869 | 60,143 | 0.54% |
| Between 1% and 25% | 1,562,052 | 46,825 | 3.00% |
| At least 25% survival | 1,477,050 | 908,189 | 61.49% |

The low-survival group accounts for 10,918,318 first-mark deaths on pages
with survivors. A useful first experiment would separate only confidently
short-lived sites, leaving new and uncertain sites on the existing path.
More than half of allocations lacked enough history. A production design
would need cheap site identifiers and a fallback for phase changes.
Capturing stacks on every allocation is only viable for diagnostics.

Compare peak RSS, page utilization, CPU time, faults and pause distributions
on the compiler and simulations, with the trees as controls. Consider
evacuation if sparse pages persist after separating predictable lifetimes.
The current measurements establish neither an RSS reduction nor a speedup.
