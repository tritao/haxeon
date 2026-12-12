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
