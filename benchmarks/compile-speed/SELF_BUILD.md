# Compiler self-build comparison

In **Compile speed**, supply a trusted Git ref or SHA in `self_build_baseline` to
run this comparison instead of the synthetic suite. Both revisions execute code
on the runner. For a local Linux run, build the native tools with
`scripts/build-native.sh`, then run

```sh
git worktree add --detach ../baseline "$BASELINE_SHA"
python3 benchmarks/compile-speed/self-build.py --baseline-root ../baseline --runs 3
```

The current bootstrap and VM build both compilers. Both then compile the same
baseline source tree pinned to one CPU. Each compiler gets a warmup and a smoke
test of its generated compiler. Measured pairs alternate order. Output hashes
must repeat within each revision. Two separate 250 Hz sampling passes follow.

`out/self-build-comparison/` contains the raw logs, GC timelines, CPU captures and reports,
`results.json` (fractional changes) and `summary.md`. Allocated MiB counts
cumulative VM allocations. Peak RSS includes native memory. Pause totals use
stop/resume events. Mark time overlaps those pauses. IR assembly includes
optimization. Phase timings are diagnostic and do not sum to elapsed time.
Compare medians and inspect individual runs for noise before interpreting small
changes. A revision range includes every intervening change.
