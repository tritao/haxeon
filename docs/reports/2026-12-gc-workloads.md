# GC behavior across allocation lifetimes

Keep the default collector and its 64 MiB minimum. The young collector helped with a
persistent graph, but retained substantially more memory for mixed lifetimes and frame
updates. Feedback did not show a consistent advantage.

## Method

The [GC runner](../../benchmarks/gc/README.md) used Linux x86-64 on CPU 0, four rotating
rounds after a warmup, and a 300-unit compile. The one-minute load average rose from 37.6
to 43.7 on 16 CPUs. This is a diagnostic run. Scheduling affects wall time, pauses and
the controller's timing inputs. CPU and fault counts help separate those effects.

HashLink 52880012 restored the 64 MiB minimum and retained the same-page mark optimization.
The comparison VM a0b44081 includes young page reuse and experimental feedback.
The compiler was built from Haxeon d447db0b4. The table gives maximum RSS and median
total pause time per process. Feedback requested a 10% young pause share.

| Workload | Default MiB | Young MiB | Feedback MiB | Default ms | Young ms | Feedback ms |
|---|---:|---:|---:|---:|---:|---:|
| Short-lived | 72.2 | 72.8 | 75.0 | 8.6 | 34.7 | 33.6 |
| Persistent graph | 84.3 | 85.5 | 86.3 | 63.2 | 31.7 | 43.3 |
| Mixed lifetimes | 96.4 | 145.1 | 145.0 | 90.0 | 122.9 | 109.7 |
| Request simulation | 73.7 | 81.2 | 82.6 | 17.2 | 31.3 | 31.6 |
| Frame simulation | 15.4 | 43.8 | 43.7 | 78.0 | 143.6 | 134.3 |
| Compiler | 330.2 | 330.5 | 330.5 | 63.3 | 98.4 | 101.0 |

The frame simulation requested all 64 young collections explicitly. The compiler performed
four full collections and no young ones in every timed run. Neither workload activated
feedback. The timing differences between their young and feedback columns illustrate the
noise in this run.

## Reusing empty pages

The previous young collector discarded the contents of cached empty pages immediately.
On Linux x86-64, HashLink f9622a45 extends the existing automatic collector's lazy release
policy to young mode. Under memory pressure Linux can reclaim those pages. The next sweep
charges still-empty pages to the existing budget and discards or unmaps them. Reallocation
cancels the release state. Host-requested collections still release unused pages immediately.

Median minor faults per process in young mode fell from 95,443 to 17,986 on short-lived
cells and from 99,588 to 21,220 on the persistent graph. Median CPU time fell from 0.43
to 0.26 seconds and from 0.38 to 0.25 seconds respectively. Young collection with mixed
lifetimes still reached about 145 MiB on both builds. Old blocks that die wait for a full
collection, so page reuse alone cannot solve that retention problem.

## Correctness checks

Each process's result matched an independent checksum. A separate verified run compared
young marks against full marks on all five synthetic workloads. The 300-unit compiler
also ran with `HAXEON_GC_MIN_TRIGGER_MB=32`, `HL_GC_YOUNG=1`, `HL_GC_YOUNG_TARGET_PCT=10`
and `HL_GC_YOUNG_VERIFY=2`. It completed five young collections without a missed block
and the generated program returned the expected checksum of 595104. The lower trigger
was used only for that check.

## Delayed promotion

Keep delayed promotion opt-in. It brings mixed-lifetime memory use close to the
default collector's, at a cost in tracing and pause time. It does less for frame
updates whose objects often survive twice.

The [runner](../../benchmarks/gc/README.md) compared all four modes in rotating
order on CPU 0 with four measured runs per mode after warmup. The one-minute load
average fell from 47.9 to 37.1 on 16 CPUs. Treat timing differences as provisional.
The measured build of the change in HashLink eb09577b preceded a flag reset on VM
reinitialization. Each sample ran in a fresh process. Values below give maximum
RSS, median process CPU seconds and median total milliseconds paused. Young promotes
after one survival and age two after two. Neither mode used feedback here.

| Workload | Default MiB | Young MiB | Age two MiB | Young CPU s | Age two CPU s | Young ms | Age two ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| Short-lived | 72.2 | 72.8 | 72.9 | 0.26 | 0.27 | 20.4 | 31.0 |
| Persistent graph | 84.4 | 85.6 | 85.1 | 0.26 | 0.29 | 30.1 | 47.8 |
| Mixed lifetimes | 96.5 | 145.1 | 97.4 | 0.40 | 0.42 | 125.6 | 176.3 |
| Request simulation | 73.8 | 81.2 | 74.3 | 0.26 | 0.29 | 36.1 | 45.6 |
| Frame simulation | 15.5 | 43.8 | 38.2 | 0.33 | 0.39 | 130.6 | 188.3 |
| Compiler | 330.2 | 330.6 | 330.5 | 3.82 | 3.92 | 109.5 | 92.0 |

Each mixed run promoted only 9,112 bytes across six young collections with delayed
promotion. Frame updates promoted 23.6 MiB over 64 collections. The timed 300-unit
compiler runs had zero young collections. A separate correctness run with a 32 MiB
compiler minimum exercised six young collections with full-mark verification.

## Cost of tracing first survivors

HashLink 04e8757d keeps the promotion rule from eb09577b. When a page has no
remaining marks after clearing first survivors, the collector can skip searching
its dirty cards for old blocks. It still saves the page's writes for the next
collection, when a newly promoted parent may be the only reference to a young
child. The logged dirty card count now excludes cards skipped this way. Fixed-size
pages also count marks in whole words with a separate loop for the last few bytes.

The [runner](../../benchmarks/gc/README.md) used `--baseline-mode age-two` on CPU 5
with five rotating rounds after warmup and a separate verification pass. Both
columns for delayed promotion use the same settings. The default column uses
04e8757d. CPU figures are median process seconds and pauses are median total
milliseconds per process, including full collections.

| Workload | Previous CPU s | Updated CPU s | Previous ms | Updated ms | Default ms |
|---|---:|---:|---:|---:|---:|
| Short-lived | 0.27 | 0.25 | 39.7 | 15.5 | 8.0 |
| Persistent graph | 0.28 | 0.27 | 83.4 | 45.7 | 95.9 |
| Mixed lifetimes | 0.43 | 0.38 | 242.8 | 149.6 | 141.7 |
| Request simulation | 0.28 | 0.26 | 56.9 | 25.3 | 18.9 |
| Frame simulation | 0.42 | 0.34 | 353.5 | 174.4 | 108.3 |
| Compiler | 3.48 | 3.63 | 76.8 | 79.0 | 65.2 |

The one-minute load average went from 35.0 to 38.9 on 16 CPUs. Scheduling noise
affects pauses especially. The timed compiler had zero young collections and its
CPU time increased by 0.15 s. It provides no evidence of a compile speedup.

Every allocation workload produced identical per-collection survivor and promotion
records across both builds. Peak RSS differed by at most 0.1 MiB at the displayed
precision. Median young card scanning across the mixed workload fell from 53.39 to
0.49 ms. Frame preparation fell from 55.08 to 13.42 ms. Frame updates still spent
more CPU and pause time than the default collector, so keep delayed promotion
opt-in. Tracing reachable blocks now accounts for most of the young pause time
in both the mixed and frame workloads.

## Tracing reachable objects

HashLink 2537230a carries a child's page address through the prefetch queue.
The marker can skip a stack round trip and a second page-map lookup when a
queue slot is free. To find an exact block start the allocator multiplies by a
reciprocal computed once per page, then checks the slot bound and multiplies
back to reject interior addresses. Interior root lookup keeps its existing rules.
Both changes apply to the ordinary marker without enabling young collection.

The comparison used Linux x86-64, HashLink 04e8757d as the baseline, one warmup
per VM and six measured runs per VM in alternating order. Linux perf counted
user-space cycles and instructions for the whole process. The table shows median
cycles in millions and the change in each median. A negative value means less work.
The shared machine was busy, so small changes are inconclusive.

| Workload | Previous M cycles | Updated M cycles | Cycles | Instructions |
|---|---:|---:|---:|---:|
| binarytrees | 2129.7 | 2044.2 | -4.0% | -1.7% |
| merkletrees | 688.6 | 679.9 | -1.3% | -0.5% |
| lru | 276.5 | 275.4 | -0.4% | +0.0% |
| mixed | 595.8 | 555.9 | -6.7% | -5.4% |
| frames | 560.6 | 544.2 | -2.9% | -2.2% |
| persistent | 433.1 | 429.9 | -0.7% | -1.4% |
| transient | 387.8 | 390.3 | +0.6% | -0.1% |
| requests | 411.3 | 407.5 | -0.9% | -0.6% |
| compiler | 6344.0 | 6385.0 | +0.6% | -0.2% |

CPU 4 ran the three cross-language programs with Haxeon JIT bytecode at size
index 0 under the default collector. It also ran the five GC workloads with
delayed promotion and young logging enabled. CPU 2 ran the 300-unit compile
under the default collector. All paired program outputs matched and each
generated application returned 595104.

Mixed lifetimes and binarytrees showed the clearest cycle reductions. Transient
allocation and compilation each used 0.6% more cycles. The results support keeping
the tracing changes and leaving the collector policy unchanged.

## Inline allocation in generated C

The binarytrees node fits its 24-byte class exactly on Linux x86-64. Its type
pointer and two child pointers leave no padding to remove. The generated allocation
code did load a mask from the runtime descriptor for every guard on every object.
HashLink ea31cafc validates each mask against the shared policy at startup and
uses constants for those masks in generated C. Each allocation still reads the
current flags, callback and safepoint state. A descriptor mismatch disables
inline allocation for that type.

The comparison used release AOT with inline allocation enabled, the default
collector and identical generated C for each pair. The baseline used the
2537230a header. Linux perf counted user-space cycles and instructions on CPU 4.
Each build ran once to warm up and six more times in alternating order. The
first three rows use size index 0 from the cross-language runner. The remaining
rows use Workloads.hx. Each percentage compares the two medians. Negative
values indicate a reduction. The host was shared and small differences are
inconclusive.

| Workload | Previous M cycles | Updated M cycles | Cycles | Instructions |
|---|---:|---:|---:|---:|
| binarytrees | 2034.2 | 1929.7 | -5.1% | -5.3% |
| merkletrees | 586.0 | 582.6 | -0.6% | -1.5% |
| lru | 246.2 | 248.0 | +0.7% | 0.0% |
| transient | 372.4 | 352.9 | -5.3% | -2.6% |
| persistent | 455.5 | 437.2 | -4.0% | -1.9% |
| mixed | 500.9 | 482.7 | -3.6% | -1.5% |
| requests | 385.8 | 361.8 | -6.2% | -2.5% |
| frames | 401.9 | 366.0 | -8.9% | -1.8% |

The five cell workloads exercise variations of the same allocation pattern.
Results for other object layouts may differ. The two x86-64 JIT experiments
tested flags directly in memory, with separate or shared base addresses.
Both reduced instruction counts but increased cycles for binarytrees,
merkletrees and mixed lifetimes. We dropped both. The final VM executable
matched the baseline byte for byte, including the JIT used to run the compiler.

## Redundant initialization stores

HashLink 1f22fb43 skips a clearing store when the JIT proves the entire word
will be written to the same new object before anything can observe it. The
proof stops at block boundaries, reads and calls. This preserves the old value
read by a concurrent pre-write barrier. The C backend can skip an initial run
of numeric fields written in order. It checks the generated C layout for padding
and clears the remaining bytes. All slow allocation paths keep normal zeroing.

The [scalar workload](../../benchmarks/gc/Scalar.hx) replaces an array of points
with two floating-point coordinates per point. Both builds printed 68702699520.
The baseline used the previous release SDK and HashLink ea31cafc. The comparison
used Linux x86-64, release builds with inline allocation, the default collector,
one warmup and six timed runs per build in alternating order. Linux perf counted
user-space cycles and instructions on CPU 3, with the separate 300-unit compiler
comparison on CPU 2. The compiler runs used the same compiler bytecode to isolate
VM costs. The cross-language programs used size index 0.

| Workload | Previous M cycles | Updated M cycles | Cycles | Instructions |
|---|---:|---:|---:|---:|
| scalar-jit | 398.8 | 373.3 | -6.4% | -3.8% |
| scalar-aot | 332.3 | 318.0 | -4.3% | -2.2% |
| mixed-jit | 520.7 | 495.9 | -4.8% | -1.4% |
| frames-jit | 376.2 | 365.3 | -2.9% | -1.6% |
| transient-jit | 386.9 | 358.1 | -7.5% | -2.3% |
| binarytrees-jit | 2102.2 | 2070.4 | -1.5% | -0.7% |
| merkletrees-jit | 708.2 | 713.2 | +0.7% | 0.0% |
| lru-jit | 274.8 | 275.6 | +0.3% | 0.0% |
| compiler-jit | 6029.6 | 6078.1 | +0.8% | 0.0% |

Small differences on the shared machine are inconclusive. The clearest gains
were in loops that immediately initialize most fields. In binarytrees the
parent allocation precedes the recursive calls, so those fields still need
their initial values.

The allocation regression ran under the default, young and concurrent collectors.
For sanitized C use the settings in tests/aot/test-aot-programs.sh. A separate
stress run with AddressSanitizer's fake stack enabled crashed at an array push
with both the previous and updated compiler. The suite disables that feature
because the conservative collector scans the native stack.
