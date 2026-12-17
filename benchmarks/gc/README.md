# Collector comparisons

Run from the checkout after building the release SDK. The runner needs Linux, GNU time,
taskset and Python 3.10 or later. It writes raw samples to `out/gc.json`.

```sh
python3 -B benchmarks/gc/run.py --runs 4 --verify
python3 -B benchmarks/gc/run.py --runs 10 --baseline-vm /path/to/previous/hl
python3 -B benchmarks/gc/run.py --runs 5 --verify --baseline-vm /path/to/previous/hl --baseline-mode age-two
python3 -B -m unittest discover -s benchmarks/gc
```

The runner compares the default collector, young collection (`HL_GC_YOUNG=1`), delayed
promotion (`HL_GC_YOUNG_AGE=2`) and young collection with experimental feedback (`HL_GC_YOUNG_TARGET_PCT=10`). The optional baseline
runs the same bytecode on another VM. It defaults to young mode. Use
`--baseline-mode age-two` to compare delayed promotion across two VMs that support it.
Use a matching bytecode ABI. Set
`--vm` and `--compiler` to select the current VM and compiler bytecode. The runner clears
inherited HL_GC_ and HAXEON_GC_ settings. The default CPU is the first allowed by the
process affinity mask. Use `--cpu` to choose another.

## What runs

The five allocation workloads use the same linked cells and allocation loop so changes in
survival and mutation are easier to compare. They simulate particular allocation patterns.
The request and frame cases do no network I/O or rendering.

| Case | Work |
|---|---|
| transient | Build, traverse and discard batches of 4,096 cells. |
| persistent | Keep a 524,288-cell chain across the same churn, then traverse it. |
| mixed | Keep the last 256 batches in a rotating set of slots. |
| requests | Keep a small result per slot and reread cached results while discarding request data. |
| frames | Retain scene updates and ask the collector to run every 64 batches. |
| compiler | Run the checkout's compiler on a generated project using the compile-speed generator. The default is 300 units. |

Every child runs in a new process. The runner checks each workload's numeric result
against an independent calculation. For the compiler case it runs the emitted program
outside the timer and checks the generator's expected result. The compiler keeps its own
GC settings, so a small compile may never run a young collection. See the young counts
in the JSON. `--verify` adds untimed runs with `HL_GC_YOUNG_VERIFY=2` to check young
marks against full marks.

One warmup per mode precedes rotating rounds. Pick a multiple of the mode count for
equal turns in each position. The table shows median wall and process CPU seconds,
maximum RSS in MiB, median minor faults, median total paused milliseconds and the median
of each process's longest pause. The VM timeline measures stop-the-world intervals,
including shutdown. Logging adds overhead, particularly to modes that collect often.
The JSON includes all samples, VM and compiler hashes, checksums and controller limits.
Each sample's `young_stages` sums the VM's reported milliseconds per stage over young
collections only. For example, `cards_ms` measures scanning dirty cards and `prepare_ms`
includes preparing the survivor and mark bitmaps. These exclude full collections.
Use `total_pause_ms` for the overall cost.

## Experimental delayed promotion

The `age-two` mode sets both `HL_GC_YOUNG=1` and `HL_GC_YOUNG_AGE=2`. Each young
collection traces first survivors again, so objects that die before the next collection
can be reclaimed then. Only promotions count toward the next full collection. Finalizer
blocks promote on first survival. A full collection promotes all live blocks.

This option adds a bit per block and a byte per 512-byte card on pointer pages,
excluding finalizer pages. The collector rescans the previous dirty cards to follow
unchanged references into the surviving generation. Each sample's `age` list records
collection number `n`, first-survivor bytes `survivors` and promoted bytes `promoted`.
See [measurements and costs](../../docs/reports/2026-12-gc-workloads.md#delayed-promotion).

## Experimental feedback

Only the opt-in young collector reads `HL_GC_YOUNG_TARGET_PCT`. An integer from 1 to 99
sets a target share of time spent in automatic young pauses. A positive fixed
`HL_GC_YOUNG_TRIGGER` takes precedence. A full collection resets feedback. A host-requested
collection starts a new timing interval without adjusting the budget.

For an observed allocation rate R, young pause P and target fraction F, the controller
requests R × P × (1 − F) / F bytes before the next pause. It allows at least twice the
surviving bytes, half the previous interval's allocation and one page, subject to the
ordinary byte trigger as an upper bound. The block count and full collection rules still
apply. The target is a heuristic, with no bound on individual pauses. It uses elapsed
time, so scheduling delays and idle time can change its decisions.

The [initial measurements](../../docs/reports/2026-12-gc-workloads.md) support keeping
young collection and feedback opt-in.

[Scalar.hx](Scalar.hx) is a standalone allocation test for the JIT and release
AOT builds with inline allocation. It prints 68702699520. The [initialization
measurements](../../docs/reports/2026-12-gc-workloads.md#redundant-initialization-stores)
compare both backends.

## Mixed nullable records

`NullableRecords.hx` is a standalone compiler layout probe. Build it with each compiler
revision under comparison, using the same VM and CPU. It prints `1000000` after checking
the retained list. The collector comparison runner reuses one bytecode file across VMs,
so it does not run this probe.

```sh
compiler=$(scripts/haxeon dev tool-path compiler.driver.CompilerMain)
hl=$(scripts/hashlink-path.sh)/hl
"$hl" "$compiler" --target=hl --build-mode=release --entry=NullableRecords \
  --root=benchmarks/gc --root=stdlib --output=out/nullable-records.hl benchmarks/gc/NullableRecords.hx
/usr/bin/time -f '%e seconds, %M KiB peak RSS' taskset -c 0 "$hl" out/nullable-records.hl
```

See the [layout measurements](../../docs/reports/2026-12-merkletrees.md#mixed-nullable-scalar-fields).

## Separated nullable fields

[PointerSamples.hx](PointerSamples.hx) retains a million records with nullable values
separated by ordinary numeric fields. It checks every field and prints `1000000`.
Use the commands above with `PointerSamples` in place of `NullableRecords` for both
the entry and the source file. Rebuild the program with each compiler because the
physical layout is chosen when the compiler emits object declarations.

See the [layout and memory measurements](../../docs/reports/2026-12-merkletrees.md#separated-nullable-fields).

## Page utilization

Collect a separate diagnostic run. The measurement walk affects timing.

```sh
HL_GC_MEASURE=1 out/sdk/bin/hl path/to/work.hl requests 2>requests.log
python3 scripts/analysis/gc-measure-report.py --json --drop-last requests.log
```

Use `--drop-last` only when the last major collection is known to run at shutdown.
The threaded JIT runs one when the entry point returns normally. Programs that
call `Sys.exit` can skip it. The default retains all collections.

Under `page_utilization`, `empty_page_share` measures the fraction of page bytes
with no live blocks. For the remaining pages, `live_share_of_nonempty` measures
the fraction occupied by live blocks and `sparse_share_of_nonempty` measures the
fraction on pages with at most 20% of usable space live. These ratios weight
snapshots by bytes. A zero denominator returns zero. `nonempty_slack_bytes_mean`
averages nonempty page bytes minus live block bytes across collections. This
includes reusable space and layout overhead. See the [measurements and limitations](../../docs/reports/2026-12-page-utilization.md).

## Allocation lifetimes

Use a separate diagnostic VM on Linux x86-64. The normal VM has no lifetime
hooks. This build disables thread-local allocation buffers and inline allocation
to observe every fixed-class allocation under the collector lock. It stores a
slot per block outside the heap and captures two managed stack frames per
allocation. Use the default nonmoving collector and one output file per process.
Timing, RSS and exact page placement will differ from a production build.

```sh
cmake -S . -B out/lifetime -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS=-DHL_GC_LIFETIME
cmake --build out/lifetime --target hl
export LIFETIME_VM="$PWD/out/lifetime/hashlink-staging/hl"
export LIFETIME_WORK="$PWD/out/lifetime/work.hl"
out/sdk/bin/hl bootstrap/compiler.hl --target=hl --entry=Workloads --build-mode=release \
  --output="$LIFETIME_WORK" --root=benchmarks/gc --root=stdlib benchmarks/gc/Workloads.hx
HL_GC_LIFETIME_FILE=out/lifetime/frames.tsv "$LIFETIME_VM" "$LIFETIME_WORK" frames
python3 scripts/analysis/gc-lifetime-report.py --drop-last out/lifetime/frames.tsv
python3 scripts/analysis/gc-lifetime-report.py --drop-last --json out/lifetime/frames.tsv > out/lifetime/frames.json
python3 -B -m unittest discover -s benchmarks/gc
```

The report covers intervals ending in a full collection. It excludes later
allocations and variable-size and large pages. As above, use `--drop-last`
only for a known shutdown collection. No collection means no lifetime data.
Reports combine equal frame and caller labels within a size and page kind.
Unresolved frames appear as `?`. Frame labels use the existing census symbol
formatter, which can truncate names and replace non-ASCII characters.

* `allocated` counts blocks and `allocated_bytes` includes size-class rounding.
  Kinds 0 through 3 are dynamic, raw, pointer-free and finalizer pages.
* `first` counts objects reaching their first mark. Of these, `eligible` had
  another collection in the profile and `second` survived it. Explicitly
  freed objects lose their slot immediately.
* `live` counts appearances at marks. A block can contribute repeatedly.
  `mixed_live` counts appearances on pages with blocks that died before
  their first mark. `mixed_old` restricts those appearances to objects also
  live at the previous mark. `mixed_dead` counts first-mark deaths on pages
  with survivors. Explicit frees are excluded from these death counts.
* `slack_bytes_mean` splits each nonempty page's unused bytes equally across
  its live blocks and averages those charges across all collections. The
  charge describes where survivors sit. It cannot establish how much memory
  relocating an object would save.

Use `--sort unmarked_bytes --by-frame` to find allocation frames producing
the most short-lived data. This sums `(allocated - first) * size` across
callers, page kinds and size classes, including explicit frees before the
first mark. Grouped JSON rows have null kind, size and caller. Omit
`--by-frame` to inspect individual callers within each size class.

Sort by `--sort allocated_bytes`, `mixed_dead` or `mixed_old` to investigate
other costs. The default ranks by mean slack. The raw TSV contains site
definitions (S), per-site deltas (D) and numbered end-of-collection records
(C). See the [compiler and workload profiles](../../docs/reports/2026-12-allocation-lifetimes.md).
