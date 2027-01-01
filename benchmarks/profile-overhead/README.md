# Profiler overhead

What turning a runtime's profiler on costs: the slowdown, the memory it adds to the program, and whether it leaves a
capture that holds what was asked for.

```sh
python3 benchmarks/profile-overhead/run.py                              # every target this machine can run
python3 benchmarks/profile-overhead/run.py --only haxeon-hl,node --runs 3
python3 benchmarks/profile-overhead/run.py --modes cpu --json out/profile-overhead.json
```

`--only` picks targets, `--modes` picks `cpu`, `cpu_alloc` or both, `--runs` the measured runs (default 5) and `--cpus`
the `taskset` list. Linux only: it uses `taskset`, `/proc` and GNU `/usr/bin/time`. A target whose tools are missing is
skipped with the reason, and a run with a failed target or mode exits 1.

## Workload

The same work in the same order in every language (`workloads/`): a tree of depth 16 kept until the program exits, then
250 rounds of building a balanced tree of depth 14 (32,767 objects), summing it, doing 20,000 hash-map updates and then
20,000 lookups over at most 50,000 keys. Values come from one small linear congruential generator, and all arithmetic fits
in 32 bits. Every run, profiled or not, must print the checksum `921733`.

It takes roughly 150 to 350 ms unprofiled in the compiled and JIT targets, and several seconds in CPython, on a desktop
core. Compare a target with itself, not one language's milliseconds with another's.

## What is measured

Three configurations of each target: `baseline` (no profiler), `cpu` and `cpu_alloc`.

| Column | Meaning |
| --- | --- |
| `off ms`, `on ms` | Wall time from starting the processes until the program has exited and the capture is written. This includes the profiler's startup, attaching and writing the file. |
| `overhead` | `on ms / off ms - 1`. |
| `in workload` | The same ratio of the time the program measures around the workload itself: the steady-state slowdown, without startup and writing out. |
| `off`/`on RSS MiB`, `RSS added` | Peak resident set size of the program's process. |
| `recorder RSS MiB` | Peak of a profiler that is a process of its own (`hlprof-live`, `dotnet-trace`), not counted in the program's. Not measured for `perf`. |
| `capture KiB`, `samples`, `alloc samples` | What the capture holds (medians). |

Exporting or viewing a capture afterwards is not timed, including the Perfetto export `haxeon run --profile` does after
recording.

## Fairness

- Each target's baseline is the same binary or bytecode as its profiled runs, with the same arguments.
- The program and its profiler are held to the same four CPUs (distinct physical cores, the fastest first). One CPU would
  charge a profiler's own threads to the program.
- Runs are interleaved: each round runs every target in every mode, rotating the order of the modes, so a change in the
  machine's load falls on all alike. A first round is discarded as warmup. Results are medians.
- Sampling profilers sample at 1 kHz (`perf` at 999 Hz) where the rate can be set.
- Every profiled run's capture is read back. It must hold CPU samples (and, where names are kept, a function of the
  workload) and, in `cpu_alloc`, allocation records. A run that does not fails.

## Profilers

The modes of different runtimes **do not record the same thing**. Read an overhead with what it bought.

| Target | `cpu` | `cpu_alloc` adds | Notes |
| --- | --- | --- | --- |
| `haxeon-hl` | `hl --diagnostics PORT --diagnostics-wait` with `hlprof-live --sources sampling --rate 1000` | `--sources sampling,alloc --alloc-interval 65536` (one sample per 65,536 allocations) | The commands `haxeon run --profile=sampling` (`,alloc`) runs, on the development build it profiles. Without a list, `--profile` records `instrument`, which is not measured here. |
| `haxeon-aot` | `perf record -F 999 --call-graph=fp` | not supported | **Haxeon's AOT runtime has no profiler**: only `hl` serves the diagnostics port. This is an external native sampler over the release executable. |
| `node` | `--cpu-prof --cpu-prof-interval=1000` | `--heap-prof --heap-prof-interval=65536` | A heap profile records only objects still alive at exit. At the default interval of 512 KiB it often records nothing here, so it is lowered. |
| `go` | `pprof.StartCPUProfile` with `runtime.SetCPUProfileRate(1000)` | `pprof.WriteHeapProfile` at exit, `MemProfileRate` 512 KiB | Go samples allocations by default once a program can write a heap profile; the other modes set `MemProfileRate = 0`. |
| `python` | `cProfile` | `tracemalloc` (1 frame), snapshot dumped at exit | **Not sampling**: `cProfile` hooks every call and `tracemalloc` every allocation. `samples` is the number of calls; `alloc samples` the blocks alive in the snapshot. |
| `rust` | `perf record -F 999 --call-graph=fp` on `rustc -O -C debuginfo=1 -C force-frame-pointers=yes` | not supported | An external native sampler: Rust has no in-process profiler. |
| `csharp` | `dotnet-trace collect --providers Microsoft-DotNETCore-SampleProfiler` | `Microsoft-Windows-DotNETRuntime:0x1:5` (GC keyword, verbose: an allocation tick about every 100 KiB) | The program starts suspended until the recorder connects. `verify-nettrace/` counts the events in the capture. |

`perf` needs `kernel.perf_event_paranoid` low enough to record (1 works); otherwise `haxeon-aot` and `rust` are skipped.

## Tools

`haxeon-hl` and `haxeon-aot` need the native build (`scripts/build-native.sh`; build `haxeon-aot` too with
`scripts/haxeon dev aot` for quicker builds). The others come from `.tools/` or `PATH`: Node, Go, Rust, Python, the .NET 9
SDK (`benchmarks/compile-speed/install-toolchains.sh go dotnet`) and `dotnet-trace`:

```sh
.tools/dotnet/dotnet tool install --tool-path .tools/dotnet-trace dotnet-trace
```

The C# verifier restores `Microsoft.Diagnostics.Tracing.TraceEvent` from NuGet on its first build.

## GitHub Actions and the website

[Profiler overhead](../../.github/workflows/profile-overhead.yml) runs on demand, requires every target, and uploads the
`profile-overhead` artifact with the raw run and the site's data. To make the site's data from a run:

```sh
gh run download RUN_ID -n profile-overhead -D out/ci
./benchmarks/profile-overhead/to-site.py out/ci/profile-overhead.json --label "GitHub-hosted runner (ubuntu-24.04)" \
  --url https://github.com/tritao/haxeon/actions/runs/RUN_ID
```

This writes `site/src/data/profile-overhead.json`. Publish only a real run, labelled with the machine it ran on.
