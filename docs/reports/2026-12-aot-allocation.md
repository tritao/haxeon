# Linux AOT allocation and dynamic casts

On Linux x86-64, samples from the previous release binaries put more than half of user CPU time in allocation
on binarytrees and merkletrees. LRU spent about a quarter in `hl_dyn_castp`. The AOT backend now handles
exact dynamic object matches directly. Linux release builds also use the thread allocation buffer for eligible
objects. Checking the descriptor layout once at startup avoids interpreting guard widths on each allocation.
The guards themselves remain live, including the stop-the-world check.

## Median wall time in milliseconds

Nine runs after warmup, rotating the three configurations on CPU 0, first input in
`benchmarks/cross-lang/run.py`. The previous AOT and JIT binaries came from the b6a878853 benchmark run.
The candidate used the compiler changes on 432974922, release C output with `--inline-allocation` and
the SDK's cmake/aot build. All used HashLink acb9cac4. All timed outputs matched the previous checksums
after trimming whitespace. System load averaged roughly 13 to 15 on 16 logical CPUs. Small differences
are uncertain, and these comparisons include intervening standard library changes.

| Problem | Previous AOT | New AOT | JIT | AOT time change |
|---|---:|---:|---:|---:|
| binarytrees | 1482.8 | 1172.8 | 1154.8 | −20.9% |
| merkletrees | 433.7 | 395.3 | 381.0 | −8.8% |
| lru | 151.3 | 116.4 | 131.6 | −23.0% |
| nbody | 406.8 | 406.6 | 435.8 | <0.1% |
| spectral-norm | 273.6 | 273.9 | 352.9 | +0.1% |
| fasta | 586.6 | 604.8 | 652.9 | +3.1% |

FASTA's difference did not repeat in 11 alternating runs of the two AOT binaries.
Their medians were 585.1 and 585.5 ms. Peak RSS for the new AOT binaries stayed within 1 MiB of
the previous AOT results on all six problems.

## Follow-up on tree allocation and marking

HashLink 3b442992 checks the calling thread's affinity at collector startup on Linux x86-64.
With just one available CPU, the collector marks on the collecting thread and can claim bits without
atomic operations. Workers would inherit the same affinity. Explicit `HL_GC_THREADS` settings take
precedence, and `HL_GC_MARK_SERIAL=0` keeps atomic claims. Multiple available CPUs and failed affinity
queries retain the previous defaults. The AOT backend also supplies the object size to the allocator.
GCC 13 clears the two pointer fields of the binary tree node with one 16-byte store.

Nine rotating runs on CPU 0 after warmup, first input, elapsed time in milliseconds, load around 13 on
16 CPUs. Both configurations used the same bytecode for JIT. AOT used 07dd2ebc4 before and that revision
with the sized allocation change after. The VM changed from acb9cac4 to 3b442992 in both comparisons.

| Problem | Previous AOT | New AOT | Previous JIT | New JIT |
|---|---:|---:|---:|---:|
| binarytrees | 1181.0 | 1104.1 | 1168.5 | 1122.8 |
| merkletrees | 391.0 | 371.5 | 385.4 | 390.2 |

Peak RSS changed by less than 0.3 MiB in every comparison. All output hashes matched.

Five alternating diagnostic pairs with `HL_GC_MEASURE=1` isolated the worker change with identical
generated C. On CPU 0, median total marking time per invocation fell from 318.7 to 261.9 ms on
binarytrees and from 35.3 to 30.4 ms on merkletrees. With CPUs 0–3 available, both versions used
four workers. These diagnostics are separate from the elapsed times above.

JIT merkletrees showed a small whole-process regression despite shorter marking. In 15 additional alternating
pairs, the median rose from 383.0 to 388.5 ms. A separate 13-pair control using the new VM for both
configurations measured 398.7 ms with `HL_GC_THREADS=4` and 422.6 ms with automatic selection under
higher load (18 on 16 CPUs). The size of this cost remains uncertain. The single-CPU policy favors the
larger measured savings on binarytrees.
