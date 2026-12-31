# LSP benchmark

How fast Haxeon's language server answers an editor, against the language servers of the other languages in
[compile-speed](../compile-speed/README.md), and how much memory each holds. Every server gets the same synthetic program,
written in its language by compile-speed's `gen.py`, over the Language Server Protocol on stdio as an editor speaks it.

```sh
scripts/build-native.sh && scripts/haxeon dev aot       # once: Haxeon's language server, built ahead of time as a release ships it
./benchmarks/compile-speed/install-toolchains.sh go dotnet dart swift typescript tsrs zig nim zena   # once: the toolchains, into .tools/
./benchmarks/lsp-speed/install-servers.sh               # once: the servers on them, into .tools/ (and rustup's toolchain)
./benchmarks/lsp-speed/run.py                           # 1000 units, every installed server, 3 sessions each
./benchmarks/lsp-speed/run.py --sizes 100 --runs 2 --only haxeon,gopls,tsgo
./benchmarks/lsp-speed/run.py --list                    # server names, and which are installed
./benchmarks/lsp-speed/run.py --mode torture --sizes 100 --only haxeon,tsgo,dart
./benchmarks/lsp-speed/torture.py --sizes 100           # 6-scenario cross-language LSP torture & stress suite
./benchmarks/lsp-speed/to-site.py --label "the machine" # the website's data file from out/lsp-speed.json
./benchmarks/lsp-speed/to-site.py --torture --label "the machine" # the same from out/lsp-torture.json
```

`run.py` is Python's standard library only. Results go to `out/lsp-speed.json` (`--out`): every sample, the medians, why
a scenario has none, versions, machine, date and load. The run ends with the same numbers as Markdown tables
(`--markdown FILE`). A server that is not installed is skipped. The exit status is 1 when a server failed a scenario.
`--keep-work` keeps the generated projects and each server's log (`state/server.log`).

The [LSP speed workflow](../../.github/workflows/lsp-speed.yml) runs it weekly and on demand
(`gh workflow run lsp-speed.yml -f sizes=100,1000 -f only=haxeon,gopls`) and uploads the `lsp-speed` artifact.
`to-site.py` turns a chosen run into `site/src/data/lsp-speed.json`, which the website's `/benchmarks/` page renders;
label it with the machine it ran on.

## Servers

| Name | Server | Diagnostics | What to know |
|---|---|---|---|
| `haxeon` | `haxeon-aot lsp`, else `scripts/haxeon lsp` | pulled | Its pushed ones wait 150 ms; pulled ones do not. No `haxeon check` server is running, so it analyses in its own process. |
| `tsgo` | TypeScript 7's native compiler, `tsc --lsp --stdio` (`tsgo` in the preview package) | pulled | |
| `tsrs` | [tsrs](https://github.com/oxc-project/tsrs), the Rust port of TypeScript 7, `tsrs --lsp --stdio` | pulled | Built at the commit compile-speed pins. `TSRS_FAST=0`. |
| `tsrs-fast` | the same, with `TSRS_FAST=1` | pulled | Its fast preset: adaptive checker counts and more caches, as compile-speed's `tsrs-fast`. |
| `gopls` | `gopls serve` | pushed | Its `diagnosticsDelay` of 1 s stays; the file being edited is diagnosed sooner, files that depend on it after the delay. `semanticTokens` is turned on. |
| `rust-analyzer` | rustup's component | pulled | Its own diagnostics: `cargo check` runs on save, and once at the start. `diagnostics.experimental` is turned on, because an unknown field is among those. |
| `dart` | `dart language-server` | pushed | |
| `csharp` | [csharp-ls](https://github.com/razzmatazz/csharp-language-server), on Roslyn | pulled | Pinned to the last version for .NET 9. The project is restored beforehand. |
| `swift` | SourceKit-LSP | pulled | The sources get a `Package.swift`. It reads the program's other files from the disk, so `signature_diag` saves the edited file. |
| `tsc6` | typescript-language-server, on TypeScript 6's tsserver | pushed | tsserver waits before it diagnoses, which is most of its diagnostics times. |
| `haxe` | haxe-language-server, from the VS Code extension vshaxe, on stock Haxe | pushed | It diagnoses a file on save, so `body_diag` and `signature_diag` save it. It has no semantic tokens. |
| `zls` | [ZLS](https://github.com/zigtools/zls), of Zig's release | pushed | Type errors come from its build-on-save (`enable_build_on_save`), which runs the `check` step of the project's `build.zig` in the Zig compiler, so the diagnostics scenarios save their edits. Its own are syntax errors only, which is why `cold_tokens` and `cold_ready` take so little. |
| `nimlangserver` | [nimlangserver](https://github.com/nim-lang/langserver) over `nimsuggest` | pushed | `src/main.nim` is mapped as the project of every file. It has no semantic tokens. It checks the file that is saved and no other (its check of the whole project on save cancels that one, and is turned off), so `signature_diag` is n/a. |
| `cmake-josetr` | [josetr/cmake-language-support](https://github.com/josetr/cmake-language-support) (`CMake.LSP.dll` on .NET with `DOTNET_ROLL_FORWARD=Major`) | pushed | Uses a synthetic multi-file CMake project (`CMakeLists.txt` + `cmake/common.cmake` + N `cmake/unit_*.cmake`). Bridged from `--socket=<port>` to stdio; syntax/structure diagnostics only (`signature_diag` is n/a) and range semantic tokens. |
| `zena` | [Zena](https://zena-lang.dev)'s built-in `zena lsp` | pushed | It has no semantic tokens. Three answers fail the check and are n/a: `completion` (no items for a `b.` that the next line continues; it completes once the statement ends in `;`), `hover` (over the `b` that begins `b.value + ...` it gives `i32`, the expression's type) and `signature_diag` (an open file is not checked again when a file it imports changes). An empty cache makes it precompile its own compiler, so each session starts from a copy of a cache holding only that and the standard library. |

Settings other than those are each server's defaults.

**Pulled or pushed.** An editor asks a server that offers `textDocument/diagnostic` for a file's errors, and the benchmark
does so right after the edit, so the time is the server's work. A server that only pushes
`textDocument/publishDiagnostics` picks the moment, and most wait to see whether more typing follows; the time then
includes that delay. Both are what the server lets an editor have, but a long pushed time does not mean slow analysis. An
editor may add a delay of its own before it pulls, which is not counted. Each result says which way it was (`how.diagnostics`).

## Scenarios

A run is a session: a fresh copy of the project, empty caches (Go's standard library stays built, as in compile-speed) and
a new server process. The warm scenarios repeat 5 times in a session (`--edits`) after one discarded round (`--warmup`),
and each time starts once the server has stopped working, for longer than its diagnostics delay. A reported time is the
median of all samples of all sessions. Every edit leaves a text the session has not had before.

| Metric | From | Until |
|---|---|---|
| `cold_tokens` | the server process starts | the first semantic tokens of the open file (the program's middle unit) arrive |
| `cold_ready` | the same | the server's progress reports have ended and the open file's diagnostics are clean, whichever is later |
| `body_tokens` | a literal in a function body changes | the file's semantic tokens arrive: the faster of `full` and `full/delta` where both are offered (`how.body_tokens`) |
| `body_diag` | a type error is typed into a function body | an error is reported on that line. `body_diag_clear` is the way back, from the revert to no errors |
| `error_edit_tokens` | the `body_tokens` edit, while another function of the file has a type error | the file's full semantic tokens arrive |
| `completion` | `b.` is typed on a local `Holder<T>` | the list of members arrives |
| `definition` | the request, on a call to another package's function | the location arrives |
| `hover` | the request, on a local of an inferred type | its contents arrive |
| `signature_diag` | the shared `Holder<T>`, which every unit uses, gains a public field | the open file, which already uses that field, is free of errors |
| `peak_mib` | | the most resident memory the server's processes had together, polled every 20 ms |
| `resident_mib` | | what they hold at the end, edits reverted and settled |

A server that reports neither progress nor a clean file is `cold_ready` when its processes stop working. Memory is the
sum of the resident set (RSS) of every process in the server's systemd scope, so it includes the ones it starts and
detaches, and counts pages two of them share twice. RSS also has the parts of program files that are mapped in. Without a
systemd user session it covers the server's descendants only, and the run says so.

**First colors can be incomplete.** The client says it can refresh colors (`workspace/semanticTokens/refresh`), as VS Code
does, so a server may color a file before it has loaded the program: rust-analyzer leaves out what it does not know yet, and
Haxeon colors the file from its text alone. `cold_tokens` is then the time of an incomplete answer; `how.cold_partial` says
how many of the tokens it had, and the tables mark it. Compare `cold_ready` for the time to complete results.

## What is checked

A number is only reported when every answer behind it, in every session, passed:

- Semantic tokens are not empty, and after an edit there are at least 90% as many as the loaded file has. Once a session, a
  line is put before the first token and the answer has to have moved with it, so it is not the one for an older text.
- `body_diag` has to see an error on the line of the type error, then none after the revert.
- `error_edit_tokens` starts once the error is reported, and the error has to be there still after the edits.
- `completion` has to list `value` and `map` (Go has `Value` only: its `Map` is a function).
- `definition` has to be the line that declares the function, in its file.
- `hover` has to name `Holder`.
- `signature_diag` has to see an error for the unknown field before the field is declared, and none after.
- The open file has no errors once the project is loaded.
- `cold_tokens` counts only when `body_tokens` passed, and `cold_ready` only when `body_diag` did: a server that never reports
  an error would look clean at once.

Otherwise the scenario has the reason in `reasons` instead of a time (`unsupported: ...` when the server does not offer the
feature), and the next one starts from the unedited program. An answer has 120 s (`--timeout`).

## Reading the results

The program is regular and its files are small (about 80 lines), so the times say how a server scales with the number of
files, not how it copes with a very large file or with heavy use of dependencies. Requests that take a millisecond or two
are near the cost of the pipe and of Python reading the answer; differences there mean little. Run on a quiet machine: the
load average is printed and saved.

The website sums each server up as a geometric mean of its times over Haxeon's (1.00x is Haxeon, lower is faster):
*warm* over `body_diag`, `completion`, `definition`, `hover` and `signature_diag`, and *full*
over all nine timings, for the servers with semantic tokens. A server missing a timing of a set gets no figure for it.
The page computes these from `site/src/data/lsp-speed.json`; `to-site.py` does not store them.

## Torture & Stress Suite

`torture.py` (also reachable via `run.py --mode torture`) reuses `run.py`'s `Server` adapters, stdio
JSON-RPC harness, `compile-speed/gen.py` projects, and systemd scope RSS tracking to stress-test LSP 3.17 reliability
and tail latency under adversarial editor workloads. Every request is capability-gated and accounted for by ID:

| Scenario | Stress pattern | What is enforced / measured |
|---|---|---|
| `s1` | **Tab-Open Pipeline Storm**: `didOpen` + concurrent `documentSymbol`, `foldingRange`, `semanticTokens`, `inlayHint`, `textDocument/diagnostic`, `workspace/diagnostic`, `hover`, `completion` (cold tab + warm second tab) | 100% response-ID accounting, 0 hangs, 0 `-32603`, 0 crashes, storm hover p95 |
| `s2` | **Preemption Under Load**: wide `Holder<T>` signature edit (+ `workspace/diagnostic` when offered) with 10 interactive `hover`/`completion` probes every 150 ms | Tail hover p95/max under load, 0 hangs/crashes/`-32603` |
| `s3` | **`$/cancelRequest` + Broken-Syntax Storm**: 30 rapid cycles of unclosed `{`/`(`/`"`/`b.` + pipelined requests + immediate `$/cancelRequest` + clean revert | 0 hangs/`-32603`/crashes, clean recovery ms to valid hover + 0 diagnostics |
| `s4` | **200-Edit Non-Stop Soak + RSS Curve**: 200 back-to-back edits interleaved with `hover`/`completion`/`references`/`semanticTokens` with zero idle pause | `hover` p50/p95/max, RSS sampled every 20 edits (20→200 growth, slope per 100 edits, peak MiB) |
| `s5` | **Disk Storm (`git checkout` simulation)**: mutate and revert closed `Holder<T>` and peer unit on disk + `workspace/didChangeWatchedFiles` | Dependent errors appear and clear across both open and closed units |
| `s6` | **UTF-16 Emoji + CRLF + OOB Fuzz**: astral emoji + accents + CRLF before target + incremental UTF-16 edit + mid-surrogate, EOF, huge, and negative position fuzzing | Exact UTF-16 post-emoji hover accuracy, 0 `-32603`/hangs/crashes |

A scenario a server cannot be judged on is `n/a`, and counts neither as a pass nor in the total: `s5` where the server
does not check an open file again when a file it imports changes (Zena, nimlangserver, CMake). It still runs, so a crash,
hang or `-32603` in it fails. Zena's hover gives the expression's type, so its hovers are only checked to contain `i32`.

`gh workflow run lsp-speed.yml -f mode=torture` runs it on a hosted runner (100 units unless `sizes` says otherwise) and
uploads the `lsp-torture` artifact. `to-site.py --torture` turns a chosen run into `site/src/data/lsp-torture.json`, the
scorecard on the website's `/benchmarks/` page.

Results are written as JSON (`out/lsp-torture.json`, `--out`) and printed as a Markdown Stress Scorecard (`--markdown FILE`).
Use `--scenarios s1,s2,...`, `--cycles N`, `--soak-edits N`, `--preempt-probes N`, and `--keep-work` to customize runs.
