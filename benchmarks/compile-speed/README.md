# Compile-speed benchmark

Compile time and peak memory of Haxeon against stock Haxe and other languages' compilers, on the same synthetic
program written in each language: cold builds, and rebuilds after an edit in each toolchain's resident or incremental
mode.

```sh
./benchmarks/compile-speed/run.py --mode incremental --sizes 1000   # warm rebuilds only, 5 runs per edit
./benchmarks/compile-speed/install-toolchains.sh       # once: Go, .NET 9, Dart, Kotlin, Swift, TypeScript 7 and 6, tsrs, Blood, Zig, Nim, Porffor into .tools/
scripts/haxeon dev aot                                 # once: the CLI and compile server built ahead of time, as users run them
./benchmarks/compile-speed/run.py                      # 100, 1000 and 3000 units, every installed toolchain, 3 runs each
./benchmarks/compile-speed/run.py --mode both          # the same, then the edit sessions
./benchmarks/compile-speed/run.py --mode incremental --sizes 3000 --only haxeon,haxeon-server,haxeon-live,csharp,rust,rust-check,dart-kernel,go
./benchmarks/compile-speed/run.py --sizes 2000 --only haxeon,haxe-hl,go,csharp --runs 5
./benchmarks/compile-speed/run.py --list               # entry names and edit modes
./benchmarks/compile-speed/gen.py --units 200 --out /tmp/cs [--edit body:1]   # just the sources, to read or build by hand
./benchmarks/compile-speed/to-site.py --label "the machine"                 # the website's data file from out/compile-speed.json
```

Results go to `out/compile-speed.json` (per-run samples, medians, toolchain versions, machine, date, load; the edit
sessions under `edits`, each row's medians in flat fields under `incremental`). The run ends with the same numbers as
Markdown tables, which `--markdown FILE` also writes to a file. Rust and Java come from the system; a toolchain that is missing is skipped. 3000 units is
about the size of Haxeon's own sources (about 245,000 lines of Haxe).

The [Compile speed workflow](../../.github/workflows/compile-speed.yml) runs the cold builds and the edit sessions at
100 and 1000 units on a hosted runner, weekly and on demand (`gh workflow run compile-speed.yml -f sizes=1000 -f runs=3`), and
uploads the JSON as the `compile-speed` artifact. `to-site.py` turns a chosen run (this machine's or a downloaded
artifact) into `site/src/data/compile-speed.json`, which the website's `/benchmarks/` page renders; label it with the
machine it ran on.

`thread-scaling.py` measures one compiler at several worker counts (`HAXEON_IR_THREADS`) and fails when the output depends on them;
`alloc-threads/` is a small program that shows how allocation alone scales. Results are in
[PARALLEL_FRONTEND.md](../../docs/design/PARALLEL_FRONTEND.md).

## The program

`gen.py` writes the same program in Haxe, Go, Rust, Java, C#, Dart, Kotlin, Swift, TypeScript, Blood, Zig and Nim. A *unit* is one
source file with:

- an interface and two classes implementing it, used through a list of the interface type;
- a four-case algebraic data type (Haxe `enum`, Rust `enum`, Swift `indirect enum`, sealed hierarchies in
  Java/C#/Kotlin/Dart, a tagged union in TypeScript, a sealed interface in Go) and a recursive evaluator that
  pattern-matches on it;
- a generic function, and a shared generic `Holder<T>` whose generic `map` takes a closure (`Holder<Int>` and
  `Holder<String>`);
- a string-keyed hash map, a string builder, integer arithmetic, and a call into the previous unit, which is in
  another package every 50 units.

Units sit in packages of 50, each with a `runAll`, and `main` runs them all and prints a checksum. Every program
must print the checksum `gen.py` computes, so each run checks that the languages really did the same work. Each
language uses its own idioms for these features (records in Java, primary constructors in C#, `object` in Kotlin),
which makes the per-unit line counts differ: about 80 lines a unit, Kotlin about 60. The tables give each
language's own line count.

Zig has neither interfaces nor closures: its shapes are a tagged union that dispatches with `inline else`, and `map` takes a
function and the value it captures. Its `build.zig`, like Cargo's manifest, is not counted. Nim's shapes are an object
variant too: `nimsuggest`, which lsp-speed asks, reports a module's `method`s as errors when it checks it again.

## What is measured

| entry | command |
|---|---|
| haxeon | `scripts/haxeon build` (HashLink bytecode, development mode), whose compile server stays for the next edit |
| haxeon-one-shot | the same without a server, as a build in a CI job runs: the one to compare with compilers that exit |
| haxeon-check | `scripts/haxeon check`: type-checks the project and writes nothing |
| haxeon-self-hosted | the same with `--self-hosted`: compiled by the self-hosted compiler (`bootstrap/compiler.hl`) |
| haxe-hl, haxe-js | stock Haxe 4.3 `--hl` / `--js` |
| haxe-hl-check | stock Haxe `--hl --no-output`: the front end only |
| go | `go build` |
| rust, rust-check | `cargo build` (debug), `cargo check` |
| java | `javac` |
| csharp | `dotnet build` (Debug, restore done beforehand) |
| dart-kernel, dart-exe | `dart compile kernel` (what `dart run` compiles), `dart compile exe` (AOT) |
| kotlin | `kotlinc` (K2, the JVM's default heap) |
| swift, swift-check | `swiftc -Onone -g -j<cores>`, `swiftc -typecheck` |
| tsc, tsc-check | TypeScript 7 (the native compiler) with and without `--noEmit` |
| tsc6, tsc6-check | TypeScript 6, the last compiler written in JavaScript, the same way, on `node --stack-size=3900` (see Results) |
| tsrs, tsrs-check | [tsrs](https://github.com/oxc-project/tsrs), the Rust port of TypeScript 7, on the same sources: `tsrs -p . --fast false`, with and without `--noEmit` |
| tsrs-fast, tsrs-fast-check | the same with `--fast true` |
| blood | [Blood](https://github.com/jkindrix/blood)'s self-hosted compiler: `blood build --no-parallel --build-dir build src/main.blood -o out/app`, unoptimized; up to 100 units |
| blood-check | `blood check src/main.blood`: the front end only; up to 100 units |
| zig, zig-check | `zig build-exe src/main.zig` (Debug, the self-hosted x86_64 backend), with and without `-fno-emit-bin`; from a global cache holding only `compiler_rt`, as Go's holds the standard packages |
| nim, nim-check | `nim c --mm:orc` (debug), which compiles the generated C with `gcc` on all cores; `nim check`: the front end only |
| porffor | TypeScript ([Porffor](https://github.com/CanadaHonk/porffor)'s AOT JS/TS compiler) on the same TypeScript sources: `porf native -O0 src/main.ts -o out/app` (strips TS types without type-checking, emits split C units, compiles and links with `clang` or `cc`) |

### tsrs and Blood

`install-toolchains.sh` pins both to a commit and installs again when the pin changes; `install-toolchains.sh --pins` prints
the commits, which the workflows use as cache keys.

**tsrs** is v7.1.0, built here with `cargo build --release --locked`; rustup installs the Rust version its
`rust-toolchain.toml` names. Its published binaries are further optimized with PGO and BOLT, so they may be faster than
these rows. It takes `tsc`'s command line. `--fast` is its own: adaptive checker counts and more caches, which "may differ
from pinned TypeScript behavior" in its words, so it has rows of its own and the plain ones say `--fast false`.

**Blood** is a commit of its main branch. Its compiler is written in Blood, and the repository carries it as a binary
(`bootstrap/seed`) with the runtime its programs link. The script downloads those two files and checks their SHA-256.
They are not built with cargo: the Rust compiler in `src/bootstrap` is a legacy fallback, and compiling the seed again
peaks above 20 GB. Every build runs LLVM 18's `llc-18` and `clang-18`, which Ubuntu 24.04 packages
(`apt install llvm-18 clang-18`); without them Blood is skipped. At this commit:

- **`--no-parallel`** is needed. Code generation on several threads, the default above 200 functions, writes LLVM IR that
  `llc` rejects for this program (`'%tmp69' defined with type '{ ptr, i32 }' but expected '{ ptr, ptr, i32 }'`, at a
  `&dyn` cast).
- **100 units is the largest size measured.** Time and memory grow faster than the program: 200 units took 70 s and 4.9 GB
  to build and 21 s and 6.1 GB to check, so 1000 units would not fit a hosted runner. Larger sizes are listed as skipped.
- **The program** keeps its files in one directory, since `mod name;` looks beside the entry file only, and uses `&dyn`
  for the interface, since `Box<dyn Trait>` does not compile.
- **A type error in an imported module is only a warning**, so a `blood-check` that succeeds says less than another
  compiler's; the built program's checksum is what shows the work was done.

Every run is a cold build of the project:

- Outputs and project caches are removed first. Go starts from a build cache that holds only the standard packages
  the program uses, because every other toolchain ships its standard library prebuilt.
- Each run happens in a transient systemd scope (its own cgroup), which is stopped afterwards. Anything the build
  started is stopped with it: the Haxeon compiler worker, the .NET build server, MSBuild nodes.
- Toolchains' own installation caches are kept, such as Haxeon's compiled compiler in `~/.cache/haxeon`. One discarded
  warm-up run comes first.

Columns:

- **wall**: the build command's elapsed time.
- **cpu**: user + system time of every process in the scope, detached workers included. Above wall means the
  compiler ran in parallel; builds are not pinned to a core.
- **anon MiB**: peak anonymous memory of the whole scope (all heaps and stacks together), polled every 5 ms.
  Page cache is left out, because reading sources and writing outputs would otherwise count (`peak_total_mib` in the
  JSON includes it).
- **klines/s**: the language's non-blank source lines divided by wall time.

Caveats: the cold builds are whole-project builds; the edit sessions below measure warm servers and incremental
rebuilds. The machine should be otherwise idle; the load average is printed and saved, and a warning is given above a
quarter of the cores.

## Edit mode

`--mode incremental` (or `--mode both`, after the cold builds) runs one session per edit mode and size on a fresh copy of the program, all of it in one transient systemd
scope, so the servers a session starts stay alive between its builds and are counted with them:

1. the first build of the session (reported as `first`, not compared: the cold table covers cold builds);
2. one no-op rebuild, discarded;
3. `--runs` no-op rebuilds: nothing changed (steps 2 and 3 are left out for `haxeon-live`, where nothing changed starts
   no build);
4. body edits: the literal `k` is given in the middle unit's `run` changes;
5. signature edits: the middle unit's `run` gains one or two parameters, in turn, and its caller, the package's
   `runAll`, passes them: two files, with nothing else to compile again but what the toolchain's granularity adds;
6. shared type edits: `Holder<T>`, which every unit uses, gains a public field (written in each language's idiom, in
   that one file), and the middle unit's `k` changes too.

Each kind has `--warmup` discarded edits (1), then `--runs` measured ones (5 with `--mode`). `--edits` is the older
spelling of `--mode both`, with 3 runs, and `--no-cold` leaves out its cold builds.

The names in the JSON need care: `gen.py` and the `edits` rows call step 5 `parameter` and step 6 `signature`, the name
it had when it was the only signature edit, which the website's data still uses. A row's `incremental` fields use the
names of this list:

| build | `incremental` fields | the row's samples |
|---|---|---|
| no-op | `noop_ms`, `noop_cpu_ms`, `noop_peak_anon_mib` | `noop` |
| body edit | `body_edit_ms`, `body_edit_cpu_ms`, `body_edit_peak_anon_mib` | `body` |
| signature edit | `signature_edit_ms`, `signature_edit_cpu_ms`, `signature_edit_peak_anon_mib` | `parameter` |
| shared type edit | `shared_type_edit_ms`, `shared_type_edit_cpu_ms`, `shared_type_edit_peak_anon_mib` | `signature` |
| the session | `peak_anon_mib`, `steady_anon_mib` | |

The edits come from `gen.py --edit body:N|parameter:N|signature:N`, so they are the same in every language and
deterministic; an edit writes only the files it changes. Edit N moves `k` by N and names its parameter or field after N,
and no number is used twice, so every edit makes a program the session has not built before: a toolchain with
a content-addressed cache (Go's) cannot answer an edit from outputs it built earlier, as it could if edits alternated
between two states. After every build its output is run (untimed) and must print the checksum `gen.py` predicts for that
edit. The program drops `k` when the value it went into is odd, so about half of all numbers would leave the checksum as
it was; a session uses only numbers whose checksums differ from each other and from the unedited program's
(`gen.distinct_edits`), so a build that missed an edit fails the session.

A session's servers and caches are its own. Haxeon's query store and unit cache and the .NET servers are otherwise shared
between a user's builds: an earlier run of this benchmark could answer Haxeon's edits, and a Roslyn server another build
started would compile C#'s outside the scope that counts it. Edits are at least 1.1 s apart, as
a user's are: stock Haxe's compile server reads modification times to the second and misses a file written twice
within one.

Columns, per build (medians in the table, every sample in the JSON):

- **wall**: from writing the edit's files to having the new output: the build command's exit, or the server's answer.
- **cpu**: user + system time of every process in the scope over the build, servers included.
- **peak MiB**: peak anonymous memory of the scope over the build: the servers and the build command together.
- **resident MiB**: the scope's anonymous memory after the session's last build: what the servers keep between
  builds; near zero for the incremental tools, which keep no process.
- **instructions** (Haxeon only, where perf can count): the compile server's main-thread `instructions:u`, counted as
  `scripts/perf-guard.py` counts its edit-cost session: the server settled first (a ping it answers once its work
  between requests is done), then `perf stat --per-thread` attached to it around the build. On a hybrid CPU every
  session runs on the performance cores, as perf-guard pins its server, since the counter it reads is that core type's.

What each mode measures, and where it stops:

Haxeon has four rows. `haxeon` is what `haxeon build` feels like: each build starts the CLI, which fingerprints the
inputs and asks the server. `haxeon-live` is what `haxeon run --watch` feels like: the program keeps running and each
save patches it, which compares with what the Dart frontend server's delta is for (a hot reload), and goes one step
further, since the patch is applied. `haxeon-server` leaves the CLI out and talks to the server directly, which compares like for
like with the Dart frontend server's open pipe; the Go, Rust and TypeScript rows start a compiler process per build
because those tools work that way. perf-guard's edit-cost session times the server the same way, on the compiler's own
sources.

| entry | kind | the timed build | stops at |
|---|---|---|---|
| haxeon | resident | `scripts/haxeon build` with the project's compile server (`haxeon-aot serve`) kept alive and its digest store with the project | `build/host/main.hl`, the whole program's bytecode, written by the server; a no-op is answered by the CLI from its digest store without asking the server (0 server instructions) |
| haxeon-server | resident | the same server (`haxeon-aot serve`), started by the benchmark and sent the compile request `haxeon build` sends for this project, over the server's protocol (one local connection per request, as the protocol has it): no process starts per edit | `build/host/main.hl`, as above; a no-op is a real request, which the server answers from what it kept |
| haxeon-server-vm | resident | the same requests to the same server as bytecode on the VM (`cli.CompilerServer`, built by `haxeon dev tool-path`), which serves a checkout without `haxeon-aot` | as `haxeon-server` |
| haxeon-live | live | `haxeon run --watch` on the program, given the live entry points (`start`, `tick`, `liveRebuild` and the rest, `gen.haxe_main` with `live`): the program keeps running, and the watch compiles each save on the project's compile server into a patch (HLP 12: the sections whose digests changed, with renames and guards) that the running program applies between two ticks without compiling its unchanged functions again. Read as `scripts/perf-guard.py`'s live part reads a watch (its `LiveWatch`): the watch-events file and the live host's patch timings. The first build is the watch's start, up to the program running | the running program's patch-applied event; cpu and peak run on to the end of the build, which writes the full `build/host/main.hl` after the patch is applied. A save that changes nothing starts no build, so there is no no-op. To check an edit, the program prints the checksum from the patched code on its next tick, untimed; an edit that reloads or restarts instead of patching fails the session. The JSON keeps each edit's stages (watch, client, compile, pickup, apply, rest) |
| haxe-hl | resident | `haxe --connect PORT ...` against a `haxe --wait PORT` server kept alive | `out.hl`, the whole program's bytecode |
| go | incremental | `go build -o app .` with the build cache kept | the linked executable; packages whose sources and dependencies' export data are unchanged come from the cache |
| rust | incremental | `cargo build` (debug, incremental compilation on) | the linked debug executable |
| rust-check | incremental | `cargo check` | diagnostics and metadata only, no code generated |
| csharp | resident | `dotnet build --no-restore` with the .NET build servers kept alive: the MSBuild server (`DOTNET_CLI_USE_MSBUILD_SERVER=1`, which keeps the project evaluated) and the Roslyn compiler server (VBCSCompiler) | `bin/Debug/net9.0/bench.dll`; MSBuild skips the compile on a no-op, and any edit recompiles the whole project, on a warm compiler |
| dart-kernel | resident | the Dart frontend server (`frontend_server_aot.dart.snapshot`, what `dart run` and Flutter's hot reload use) in incremental mode: `recompile` naming the changed files, then `accept` | a kernel delta of the recompiled libraries (`out/delta.dill`), not a runnable program: the step before the VM hot-reloads it. To check it, an untimed `reset` and empty `recompile` write the server's whole program as a full kernel, which is run |
| swift | incremental | `swiftc -incremental` with batch mode and an output file map: the driver's own incremental mode, which SwiftPM uses, without SwiftPM | the linked debug executable |
| java, kotlin | n/a | `javac` and `kotlinc` have no resident or incremental mode of their own; it is Gradle's and Maven's. Listed as n/a | |
| tsc, tsc6 | incremental | `tsc -p . --incremental`: TypeScript 7 (native) and 6 (JavaScript), each a new process reading `tsconfig.tsbuildinfo` | JavaScript emitted for the changed files; every file is still read and hashed |
| tsrs, tsrs-fast | incremental | `tsrs -p . --fast false --incremental` and `--fast true`: a new process reading `tsconfig.tsbuildinfo`, as `tsc` does | JavaScript emitted for the changed files |
| blood | incremental | `blood build --no-parallel` with its cache (`BLOOD_CACHE`) kept with the project | the linked debug executable. The cache holds the whole program's LLVM IR, so a no-op runs `llc` and `clang` again and any edit compiles everything. `--split-modules`, which caches each module, writes IR `llc` rejects for this program (`use of undefined value '@blood_closure_…'`) |
| zig | resident | the compiler kept running with incremental compilation (`zig build-exe -fincremental --listen=-`, what `zig build --watch -fincremental` runs), sent an `update` for each build over `std.zig.Client`'s protocol | the debug executable, patched in the compiler's cache. A `zig build-exe` without it would compile the whole program on every edit |
| nim | incremental | `nim c` again, a new process, with `nimcache` kept | the linked debug executable; the front end runs over the whole program, and `gcc` compiles the C files that changed |
| porffor | incremental | `porf native -O0` again (TypeScript via Porffor), a new process, with its C-unit cache (`$HOME/.cache/porffor/build`) kept with the project | the linked native executable; TypeScript types are stripped without type-checking, unchanged C units keep their object files, and only changed units recompile before linking |

Not measured, so the comparison stays like for like:

- `dotnet watch` hot reload applies edit-and-continue deltas to a running process; the benchmark's program runs for
  milliseconds and exits, and a delta produces no assembly to check, so there is nothing comparable to time. A Roslyn
  workspace harness would time what an IDE does in memory, not a build.
- `tsc --watch` would keep the TypeScript program in memory; its rebuilds wait out a fixed debounce after a change,
  which would dominate an edit's time here. `tsrs --watch` is left out to match.

## Results

The first run of the Compile speed workflow (https://github.com/tritao/haxeon/actions/runs/46286144105), on 2026-11-29
at Haxeon be3d120: a GitHub-hosted ubuntu-24.04 runner, AMD EPYC 7763 with 4 cores, 15.6 GiB, Linux 7.0 (Azure), load
average 3.4 at the start and 2.1 at the end; 1000 and 3000 units, every toolchain, medians of 3 runs.
Versions: Haxe 4.3.7, Go 1.27.4, rustc 1.100.0, javac 21.0.13, .NET SDK 9.0.321, Dart
3.14.1, Kotlin 2.4.21, Swift 6.4.3, TypeScript 7.0.2 and 6.0.3. perf counted nothing on the runner, so Haxeon's
instructions are missing from this run.

The website's /benchmarks/ page shows a later run, also at 1000 and 3000 units
(https://github.com/tritao/haxeon/actions/runs/52201879159), on 2026-12-28 at Haxeon 1f0a611, on a different processor
(AMD EPYC 9V45), so do not compare its times with the tables below.

Cold, 1000 units:

| entry | lines | wall | cpu | anon MiB |
|---|---:|---:|---:|---:|
| tsc-check | 82,127 | 702 ms | 2.34 s | 198 |
| tsc | 82,127 | 901 ms | 3.24 s | 279 |
| haxe-hl-check | 82,158 | 1.81 s | 1.81 s | 199 |
| haxe-js | 82,158 | 1.94 s | 1.94 s | 187 |
| dart-kernel | 78,107 | 2.33 s | 3.41 s | 280 |
| haxe-hl | 82,158 | 2.87 s | 2.87 s | 214 |
| tsc6-check | 82,127 | 3.69 s | 6.80 s | 415 |
| tsc6 | 82,127 | 4.88 s | 8.76 s | 468 |
| rust-check | 90,116 | 5.59 s | 5.60 s | 524 |
| haxeon | 82,158 | 5.99 s | 7.65 s | 953 |
| go | 91,156 | 7.40 s | 15.67 s | 90 |
| java | 85,156 | 10.42 s | 32.38 s | 432 |
| rust | 90,116 | 13.24 s | 22.92 s | 1120 |
| csharp | 95,191 | 13.88 s | 40.96 s | 557 |
| dart-exe | 78,107 | 14.98 s | 17.12 s | 376 |
| kotlin | 59,127 | 55.04 s | 166.62 s | 1732 |
| swift | 80,110 | 101.81 s | 389.56 s | 476 |

Cold, 3000 units:

| entry | lines | wall | cpu | anon MiB |
|---|---:|---:|---:|---:|
| tsc-check | 246,367 | 1.79 s | 6.63 s | 533 |
| tsc | 246,367 | 2.44 s | 9.06 s | 779 |
| haxe-hl-check | 246,438 | 5.25 s | 5.25 s | 549 |
| haxe-js | 246,438 | 5.86 s | 5.87 s | 549 |
| dart-kernel | 234,307 | 6.78 s | 9.93 s | 611 |
| tsc6-check | 246,367 | 8.05 s | 12.50 s | 830 |
| haxe-hl | 246,438 | 9.40 s | 9.40 s | 587 |
| tsc6 | 246,367 | 10.85 s | 16.40 s | 1003 |
| rust-check | 270,316 | 17.48 s | 17.48 s | 1528 |
| haxeon | 246,438 | 20.58 s | 27.03 s | 2886 |
| java | 255,436 | 21.12 s | 56.03 s | 866 |
| go | 273,436 | 21.89 s | 46.17 s | 156 |
| csharp | 285,551 | 31.73 s | 105.29 s | 1551 |
| rust | 270,316 | 41.79 s | 71.87 s | 3263 |
| dart-exe | 234,307 | 48.72 s | 56.11 s | 786 |
| kotlin | 177,367 | 96.76 s | 250.21 s | 3168 |
| swift | 240,310 | 557.20 s | 2167.61 s | 1540 |

The edit tables are from before the signature edit of a single function was measured: their "signature edit" is what is now
the shared type edit, and their samples had no discarded edit first. Some of their checksums could not tell an edit from the
unedited program (see Edit mode).

Edits, 1000 units:

| entry | kind | no-op | body edit | signature edit | peak MiB | resident MiB |
|---|---|---:|---:|---:|---:|---:|
| dart-kernel | resident | 6 ms | 22 ms | 2.34 s | 362 | 345 |
| tsc | incremental | 308 ms | 329 ms | 1.29 s | 313 | 0 |
| haxeon-server | resident | 148 ms | 443 ms | 3.67 s | 1389 | 1128 |
| haxeon | resident | 110 ms | 666 ms | 3.80 s | 1436 | 1135 |
| go | incremental | 71 ms | 1.21 s | 8.18 s | 91 | 0 |
| tsc6 | incremental | 1.24 s | 1.38 s | 5.16 s | 479 | 0 |
| haxe-hl | resident | 271 ms | 3.46 s | 2.56 s | 422 | 413 |
| csharp | resident | 297 ms | 5.05 s | 4.29 s | 945 | 928 |
| rust-check | incremental | 23 ms | 5.91 s | 5.89 s | 524 | 0 |
| rust | incremental | 24 ms | 14.29 s | 14.35 s | 1149 | 0 |

Edits, 3000 units:

| entry | kind | no-op | body edit | signature edit | peak MiB | resident MiB |
|---|---|---:|---:|---:|---:|---:|
| dart-kernel | resident | 11 ms | 53 ms | 6.87 s | 964 | 887 |
| tsc | incremental | 768 ms | 855 ms | 3.37 s | 853 | 0 |
| haxeon-server | resident | 429 ms | 1.53 s | 12.65 s | 4221 | 3104 |
| go | incremental | 113 ms | 1.63 s | 21.94 s | 161 | 0 |
| haxeon | resident | 141 ms | 1.68 s | 12.86 s | 4273 | 3102 |
| csharp | resident | 320 ms | 12.64 s | 12.21 s | 2116 | 1712 |
| rust-check | incremental | 33 ms | 17.58 s | 17.22 s | 1529 | 0 |
| rust | incremental | 32 ms | 42.51 s | 42.66 s | 3470 | 0 |
| haxe-hl | resident | 687 ms | 58.11 s | 8.04 s | 1258 | 1249 |

Three rows failed, and the job with them. `haxeon-self-hosted` failed at both sizes: `bootstrap/compiler.hl` calls a
runtime function the VM lacks (`haxeon_runtime@__sys_stderr`). `tsc6`'s edit session at 3000 units crashed inside
TypeScript 6's incremental rebuild, with a stack overflow in `handleDtsMayChangeOfFileAndExportsOfFile`. The website
shows each failed row with its reason.

That `tsc6` session failed again in the run of 2026-12-28, the only failure in it: the signature edit at 3000 units recurses
past V8's default stack of about 1 MB. `run.py` now starts TypeScript 6 with `node --stack-size=3900`, and the session passes
on Node 22 and 24. TypeScript 6 as a user starts it still crashes there. A row that fails still makes the run exit 1, after
the JSON with every other row is written; the workflow uploads it either way.

### tsrs and Blood, locally

Medians on a 13th Gen Intel Core i5-13600K with 20 threads, 2026-12-28 to 29, at Haxeon d4494beb44 plus these entries:
tsc 7.1.2, tsrs 7.1.0, Blood 3ceccbd2d0, load average 1.9 to 4.9. 3 runs per build; Blood's rows are one run each. Compare them with each other
only: times of tens of milliseconds vary from run to run by as much as these rows differ.

Cold:

| entry | units | wall | cpu | anon MiB |
|---|---:|---:|---:|---:|
| haxeon | 100 | 334 ms | 712 ms | 201 |
| haxeon-one-shot | 100 | 226 ms | 515 ms | 171 |
| tsc | 100 | 72 ms | 302 ms | 29 |
| tsc-check | 100 | 64 ms | 185 ms | 22 |
| tsrs | 100 | 34 ms | 182 ms | 16 |
| tsrs-check | 100 | 45 ms | 217 ms | 13 |
| tsrs-fast | 100 | 19 ms | 87 ms | 16 |
| tsrs-fast-check | 100 | 18 ms | 85 ms | 14 |
| blood | 100 | 24.80 s | 24.79 s | 1753 |
| blood-check | 100 | 6.95 s | 6.95 s | 2359 |
| haxeon-one-shot | 1000 | 1.04 s | 3.07 s | 559 |
| tsc | 1000 | 208 ms | 1.28 s | 201 |
| tsrs | 1000 | 106 ms | 565 ms | 89 |
| tsrs-check | 1000 | 66 ms | 314 ms | 90 |
| tsrs-fast | 1000 | 59 ms | 600 ms | 93 |
| tsrs-fast-check | 1000 | 33 ms | 355 ms | 88 |

Edits (wall):

| entry | units | no-op | body edit | signature edit | shared type edit | peak MiB |
|---|---:|---:|---:|---:|---:|---:|
| haxeon | 100 | 28 ms | 37 ms | 43 ms | 65 ms | 128 |
| tsc | 100 | 40 ms | 42 ms | 39 ms | 50 ms | 34 |
| tsrs | 100 | 20 ms | 32 ms | 38 ms | 45 ms | 15 |
| tsrs-fast | 100 | 28 ms | 36 ms | 40 ms | 41 ms | 16 |
| blood | 100 | 1.24 s | 24.86 s | 25.05 s | 24.87 s | 1753 |
| tsc | 1000 | 83 ms | 88 ms | 118 ms | 275 ms | 224 |
| tsrs | 1000 | 39 ms | 45 ms | 40 ms | 105 ms | 82 |
| tsrs-fast | 1000 | 40 ms | 66 ms | 45 ms | 86 ms | 119 |
