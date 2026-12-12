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

## Keeping the common allocation path short

The [first hosted comparison](https://github.com/tritao/haxeon/actions/runs/48985531101)
on AMD EPYC 7763 put AOT behind JIT on binarytrees and merkletrees. The ordering depended on the host.
On a local Intel Core Ultra 9 285H, AOT was already ahead. The local GC timeline showed 168 ms
of pauses for AOT versus 172 ms for JIT on binarytrees and 18 versus 23 ms on merkletrees.
These local measurements cannot establish where the AMD runner spent its extra time.

Local cycle samples concentrated in the fixed-size allocator. GCC 13.3 emitted a shared helper
for the two allocation sites in the recursive tree builder. Its successful path jumped around a
fallback call and back to the return sequence. It also reloaded the descriptor's type after the
payload clear. The C compiler has to allow for the clear aliasing the descriptor.

HashLink `79629642` saves the type when checking the descriptor and marks fallback branches
unlikely. GCC can then keep the type in a register and let successful allocations fall through
to the return. The guard list, live reads, initialization rules and collector policies stay the same.
Nine alternating local pairs reduced median user cycles by 2.3% on binarytrees and 0.9% on
merkletrees with GCC. Clang 18 changed by less than 0.5% in seven pairs.

### Why leave inlining to the C compiler

[Forcing inlining](https://github.com/tritao/haxeon/actions/runs/48987391015) in addition to
the layout change reduced local instruction counts but increased AOT elapsed time by 3.3% and
1.4% respectively on EPYC 7763. The code size cost was substantial. For a stress test we generated
the Haxeon compiler with the optional `--inline-allocation` flag. We sampled 20 generated C files
with 2,412 allocation sites, including four files with over 500 sites each. GCC 13.3 at `-O2`
produced the following total text sizes as reported by GNU `size`.

| Variant | Text bytes |
|---|---:|
| Original | 854,621 |
| Forced inline with layout change | 1,995,080 |
| Layout change alone | 853,229 |

This sample deliberately overrepresents large numbers of allocation sites. It measures the risk
of duplication in generated modules. The normal compiler build leaves this flag off.

### Same-runner comparisons

Each job compared `0228eaedf` (HashLink `a7f48c3f`) with `175c89d53` (HashLink `79629642`).
The VM pin was the only change. The runtime workflow used GCC 13.3, size 0, one warmup and 15
timed runs per target in rotating order on one CPU. Times are medians in milliseconds.
Compare the two AOT columns within each row because hosted runner hardware varies.

| Runner | Problem | Original AOT | Revised AOT | Change | Revised JIT |
|---|---|---:|---:|---:|---:|
| [Xeon 6975P-C](https://github.com/tritao/haxeon/actions/runs/48987625284) | binarytrees | 663.43 | 615.10 | −7.3% | 637.68 |
| Xeon 6975P-C | merkletrees | 182.62 | 173.78 | −4.8% | 179.14 |
| [Xeon 6975P-C repeat](https://github.com/tritao/haxeon/actions/runs/48988615046) | binarytrees | 628.11 | 578.93 | −7.8% | 605.06 |
| Xeon 6975P-C repeat | merkletrees | 173.62 | 163.31 | −5.9% | 168.12 |

AOT finished ahead of JIT on both trees in both jobs. AOT LRU took about 0.5% longer
in each job. The other three AOT medians moved by at most 0.2%. Both jobs used the same
CPU model, so whether this change closes the original EPYC gap remains open.

All 42 configurations in each job produced matching output per problem. Local validation
covered the native allocation path tests, five sanitized AOT programs and 16 additional runs
of the shared graph and inline allocation tests with one and four workers. These exercised
stress collections, young and concurrent verification, and the disabled fast allocator.
