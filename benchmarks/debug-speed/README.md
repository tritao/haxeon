# Debugger benchmark

How fast Haxeon's debug adapter answers an editor, against the debuggers of other languages, and how each holds up when
things go wrong. Every debugger speaks the Debug Adapter Protocol, so one client measures all of them, on the same
program written in each language.

```sh
scripts/build-native.sh && scripts/haxeon dev aot        # once: Haxeon and its debug adapter, built ahead of time
./benchmarks/compile-speed/install-toolchains.sh go dotnet zig   # once: the toolchains, into .tools/
./benchmarks/debug-speed/install-adapters.sh             # once: dlv, debugpy and netcoredbg, into .tools/debug/
sudo apt-get install gdb lldb-18 clang-18                # once: the system's debuggers
./benchmarks/debug-speed/run.py                          # every installed debugger, 5 sessions each
./benchmarks/debug-speed/run.py --only haxeon,c-gdb --runs 3
./benchmarks/debug-speed/run.py --list                   # target names, and which are installed
./benchmarks/debug-speed/run.py --mode torture           # reliability; also torture.py, with --scenarios s1,s4
./benchmarks/debug-speed/to-site.py --label "the machine"            # site/src/data/debug-speed.json
./benchmarks/debug-speed/to-site.py --torture --label "the machine"  # site/src/data/debug-torture.json
```

The scripts use Python's standard library only. Results go to `out/debug-speed.json` or `out/debug-torture.json`
(`--out`), with every sample, and as Markdown tables (`--markdown FILE`). A debugger that is not installed is skipped.
The exit status is 1 when one failed or answered wrongly. `--keep-work` keeps the built programs and adapter logs.
`LLDB_DAP` names an lldb-dap elsewhere, and `DEBUG_SPEED_TOOLS` a directory of adapters other than `.tools/debug`.

The [Debugger speed workflow](../../.github/workflows/debug-speed.yml) runs it on demand
(`gh workflow run debug-speed.yml -f mode=torture -f only=haxeon,c-gdb`), and uploads the raw results and the site's data.

## Debuggers

| Name | Program built with | Adapter |
|---|---|---|
| `haxeon` | `haxeon run`, development | `haxeon debug-adapter` (HashLink JIT) |
| `haxeon-aot-gdb` | `haxeon dev aot --development --no-inline --c-flag=-g` | `gdb -i=dap` |
| `c-gdb`, `c-lldb` | `gcc -g -O0`, `clang -g -O0` | `gdb -i=dap`, `lldb-dap` |
| `rust-gdb`, `rust-lldb` | `rustc -g -C opt-level=0` | `rust-gdb -i=dap`, `lldb-dap` with Rust's formatters |
| `zig-gdb` | `zig build-exe -O Debug -fllvm` | `gdb -i=dap` |
| `go` | `go build -gcflags=all=-N -l` | `dlv dap` |
| `python` | none | `python -m debugpy.adapter` |
| `csharp` | `dotnet build -c Debug` | `netcoredbg --interpreter=vscode` |

Each run records the exact versions in `versions`. Delve 1.28.0, debugpy 1.8.23 and netcoredbg 3.2.0-1092 are pinned by
`install-adapters.sh`, Zig by compile-speed's installer; Go and .NET 9 are the current releases; gdb, LLDB 18, GCC,
Clang, Rust and Python are the machine's.

## The program

`programs/<language>/`: `main` → `simulate` → `advance` → `weigh`, and `weigh` → `clampValue`, over 200 iterations of a
loop. `weigh` has a struct, an array, integers, a float and a string in its locals. The languages differ only where they
must: Haxeon's `Particle` is a class whose copies are written out, since it has no pointer to a struct.

## Metrics

Milliseconds from sending the request until what an editor waits for is read. Medians over all samples of all sessions,
and 95th percentiles, after one discarded session (`--warmup`).

| Metric | What it times |
|---|---|
| `cold_stop_ms` | the adapter's process starts → `initialize` → `launch` → `setBreakpoints` → `configurationDone` → `stopped` |
| `step_over_ms` | `next` → `stopped`, 50 in a row in `main`'s loop |
| `bp_hit_ms` | `continue` → `stopped` at a breakpoint in `weigh`, 30 times |
| `inspect_ms` | at each of those stops: `stackTrace`, `scopes`, `variables` of the locals, the struct and the array, `evaluate`, one after another |
| `peak_rss_mib` | the most resident memory of the adapter, debugger and debuggee together, polled every 10 ms |

## Fairness

- The same client, program, breakpoints and requests for all. The adapter and debuggee share one CPU (a fast core, not
  CPU 0), and the client has another.
- Programs are built before the clock starts. Haxeon's `launch` always asks its build first, so `haxeon` *attaches* to a
  program started held for the debugger, and the start of that process is inside `cold_stop_ms`, as it is where a native
  debugger launches one. `live_launch_ms` is the same through `launch`. Python compiles, and .NET JIT-compiles, as they
  start: that is part of their stop.
- GDB before 16 runs the program as soon as `launch` arrives, so gdb's targets send it after `configurationDone`, which
  DAP allows. Delve speaks DAP over TCP only.
- The compile server a Haxeon build leaves running is neither counted as a session's memory nor as a leak.
- `inspect_ms` is what each debugger shows, which is not the same amount of data. The AOT build's debugger sees C:
  dozens of numbered locals, a struct behind a pointer (one more `variables` request) and an array as its header.

## What is checked

A metric has a number only when the answers behind it were right; otherwise it has a reason in `reasons`.

- The first stop is at the marked line in `main`. Every `next` stays in `main`'s loop, and the lines advance.
- Every `continue` stops at the marked line with `i` one greater than before.
- The stack has at least 4 frames, the struct shows its 4 fields, the array expands, and
  `snapshot.id + window[2]` (written for C's names in the AOT build) evaluates to 11.
- Every request is answered once, and no process is left after `disconnect`.

## Torture

Every scenario is a new session started with `launch`, and fails on a request left unanswered or answered twice, a process
left behind, or an adapter that does not end.

| Scenario | What happens | Enforced |
|---|---|---|
| `s1` | 25 bursts of `stackTrace` + `scopes` + `variables` + `evaluate` without waiting, at each of 4 stops | every answer, equal to the one given alone |
| `s2` | unknown identifier, syntax error, missing field; then empty, deeply nested, 64 KiB, Unicode and NUL expressions, bad frame and reference ids, a breakpoint in no file; then an unknown command | the first three answer `success: false`; all are answered and the session goes on. The unknown command's outcome is only noted |
| `s3` | the adapter's input closes at a stop | the adapter and debuggee are gone |
| `s4` | the debuggee gets SIGKILL at a stop, then `continue` | everything is answered and `disconnect` cleans up. What the editor was told is noted |
| `s5` | `disconnect` at a stop | the adapter and debuggee are gone |

`s4` does not require a `terminated` event: with GDB 15 and Haxeon none comes, and Delve reports a stop. The notes say
which. An adapter that aborts as it exits, after its work is done, is noted too (lldb-dap 18 always does).

## Known results

Found by this suite on Linux x86_64, and reported as they are:

- `haxeon` `inspect_ms`: the debug adapter reads arrays as if their elements followed the header, so `window[2]` is wrong.
- `haxeon` `s2`: what cannot be evaluated answers `success: true` with the error as the value, and an expression of one
  NUL byte gets no answer.
- `haxeon` `bp_hit_ms`: `continue` only sets a flag that a 16 ms timer acts on.
- `haxeon-aot-gdb`: `haxeon dev aot --development` compiles C with `-g1` and inlines in the IR, so it needs `--c-flag=-g`
  and `--no-inline` here; locals are numbered (ADR 0026 is not implemented).
- `c-lldb`, `rust-lldb` `s4`: lldb-dap 18 can leave before answering once its debuggee is killed.

## Reading the results

A request that takes under a millisecond is near the cost of the pipe and of Python reading the answer; differences there
mean little. Run on a quiet machine: the load average is printed and saved.
