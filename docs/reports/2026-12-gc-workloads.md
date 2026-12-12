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
