# Cross-language benchmarks

Compare Haxeon with stock Haxe/HashLink, .NET, Dart, Go, Rust, Zig, Nim, Blood, Zena, Node, Bun, TypeScript (Porffor) and LuaJIT on the same algorithms, like with like: release native
executables against each other (AOT vs. AOT), and programs run by a JIT or VM against each other (JIT vs. JIT). A third
group, WebAssembly, runs modules under Node: Haxeon's Wasm GC and wasm32 backends (`haxeon-wasm-gc`, `haxeon-wasm32`),
Dart (`dart-wasm`, `dart compile wasm`), [Zena](https://github.com/elematic/zena) (`zena-wasm-gc`), Rust (`rust-wasm32`, `wasm32-wasip1`) and Zig (`zig-wasm32`,
`wasm32-wasi`).

```sh
./benchmarks/cross-lang/run.py --test-only             # build + verify output only
./benchmarks/cross-lang/run.py --runs 10 --size 0      # time everything available
./benchmarks/cross-lang/run.py --langs haxeon-aot,haxe-hlc --problems nbody
./benchmarks/cross-lang/run.py --problems hello        # startup, memory floor, program size and build time
```

The runner uses the toolchains in `.tools/`, then those on `PATH`, and skips a target whose toolchain is missing.
`benchmarks/compile-speed/install-toolchains.sh go dotnet dart zig nim blood porffor zena luajit bun` installs ten of them there; Node and Rust come from the
system, and so do the `gcc` Nim compiles with, the `clang`/`cc` Porffor compiles with, the `make` and C compiler that build LuaJIT, and the `llc-18` and `clang-18` Blood runs (on Ubuntu 24.04,
`apt install clang llvm-18 clang-18`).

## WebAssembly

The Wasm targets need Node 22 or newer (`zena-wasm-gc` Node 24) and are skipped without it. Haxeon's run the same programs with one change: a Wasm GC
program has no `Sys.args()`, so `run.py` replaces it with a module that asks the host for the arguments, which
[`wasm-host.js`](wasm-host.js) gives it over the web SDK's `haxeon-host.js`. Each is built with
`haxeon build --target TARGET --build-mode release`. Program size is the `.wasm` module; Shipped adds the host script, and
Runtime is Node. Times include Node's startup and its compilation of the module.

The external baselines use the same sources as their native targets. `dart-wasm` is built with `-O2`, which keeps the
checks the language requires, and runs over the glue the compiler writes ([`dart-wasm-host.js`](dart-wasm-host.js)).
dart2wasm has no `dart:io`, so `fasta` writes through a stand-in for `stdout` that hands its bytes to the host.
`zena-wasm-gc` compiles each `1.zena` with `zena -O 2 build --target zena-js --no-cache`, using a pinned preview release,
and runs it over [`zena-wasm-host.js`](zena-wasm-host.js), a few imports rather than `@zena-lang/runtime`. That target
is Zena's Wasm GC output for JavaScript hosts: strings are JavaScript strings, through the `js-string` builtins, and
numbers are formatted by the host. The arguments go to the exported `main` as numbers. `fasta` collects its lines in
linear memory, which the host writes out. The programs follow the Go ones, and `lru` follows `lru/1.dart` with Zena's
`OrderedHashMap`.
`rust-wasm32` is built with `-O` for `wasm32-wasip1` (`rustup target add wasm32-wasip1`) and runs under Node's WASI
([`wasi-host.js`](wasi-host.js)). Every host writes stdout synchronously ([`sync-stdout.js`](sync-stdout.js)), so peak
RSS does not count buffered output.

```sh
./benchmarks/cross-lang/run.py --langs haxeon-wasm-gc,haxeon-wasm32,dart-wasm,zena-wasm-gc,rust-wasm32,zig-wasm32 --runs 3
```

## GitHub Actions

[Runtime speed](../../.github/workflows/runtime-speed.yml) runs weekly on Tuesday and on demand.
Choose the candidate branch in **Run workflow**. Leave the baseline blank for the three comparison tables,
or enter a commit SHA to also compare Haxeon's three targets against an earlier revision. For example,

```sh
gh workflow run runtime-speed.yml --ref main -f baseline=41c68debd236d9f75a2e9bc0dae5e50d25eeac06 -f runs=15 -f size=0
```

Each checkout builds its own compiler, SDK, pinned VM and `haxeon-aot`. All targets use the candidate's programs
and expected outputs. The three extra baseline targets join the same rotation on the same CPU.
To reproduce locally, build both checkouts first (`scripts/build-native.sh`, then `scripts/haxeon dev aot`: without
`haxeon-aot` the build times include the VM compiling the compile server as it starts) and pass `--baseline-root ../other-checkout`.

The job summary shows one table of median times and ratios for each group,
then memory and variability for each group, startup and size from `hello`, and build times. Download the `runtime-speed` artifact for individual samples
and host information. The default is 15 samples at size 0, and always 30 of `hello`. A change of 5% or more is highlighted for review. Shared runner timings can vary, so timing
changes never fail the job. CI requires every requested target to build, agree on output and
complete all samples on a pinned CPU.

## Local results

Results go to `out/cross-lang.json`; `report.py out/cross-lang.json` renders them as the job summary does. The default run
includes every target. Ratios are relative to the first target of each group.

`to-site.py` turns a chosen run (this machine's or a downloaded artifact) into `site/src/data/runtime-speed.json`, which
the website's `/benchmarks/` page renders. Label it with the machine it ran on:

```sh
gh run download RUN_ID -n runtime-speed -D out/ci
./benchmarks/cross-lang/to-site.py out/ci/cross-lang.json --label "GitHub-hosted runner (ubuntu-24.04)" \
  --date YYYY-MM-DD --url https://github.com/tritao/haxeon/actions/runs/RUN_ID
```

### AOT vs. AOT (Release)

| Option for `--langs` | Build and execution |
|---|---|
| `haxeon-aot` | `haxeon build --build-mode release`: Haxeon's C, compiled to a native executable |
| `haxe-hlc` | Pinned stock Haxe's C (`haxe --hl app.c`), compiled to a native executable |
| `csharp-aot` | .NET 9 NativeAOT (`dotnet publish -c Release` with `PublishAot`) |
| `dart-aot` | `dart compile exe` (`dart` is accepted as another name) |
| `go` | `go build` |
| `rust` | `rustc -O`, with the standard library only |
| `zig` | `zig build-exe -OReleaseFast -fstrip` |
| `nim` | `nim c -d:release --mm:orc --passC:-O3`, stripped, compiled by the system's `gcc` |
| `blood` | `blood build --release`: Blood's self-hosted compiler at a pinned commit, then LLVM 18's `llc -O2` and `clang` to link, stripped |
| `porffor` | TypeScript ([Porffor](https://github.com/CanadaHonk/porffor)), `porf native -O3 -s`: Porffor's self-hosted JS/TS AOT compiler (pinned release) to C, compiled and linked by `clang` (or `cc`), stripped |

### JIT / VM vs. JIT / VM

| Option for `--langs` | Build and execution |
|---|---|
| `haxeon-jit` | Release bytecode (`haxeon build --compiler-only --build-mode release`), run on the HashLink JIT |
| `haxeon` | Development bytecode (`haxeon build`), run on the same JIT (`haxeon-dev` is accepted as another name) |
| `haxe-hl` | Pinned stock Haxe's bytecode, run on the same JIT |
| `csharp` | .NET 9 release build, run by the .NET JIT with tiered PGO |
| `dart-jit` | `dart compile kernel`, then `dart run app.dill` on the Dart VM |
| `luajit` | [LuaJIT](https://luajit.org/) 2.1 (GC64, a pinned commit of its rolling branch) runs `1.lua`: an interpreter and a tracing JIT, with no build step |
| `node` | `node app.js`: the system's Node (V8), running the JavaScript programs (`1.js`) `porffor` compiles |
| `bun` | `bun app.js`: the pinned Bun release (JavaScriptCore), running the same programs |

Run times exclude the build in every configuration, but JIT compilation happens during the run and counts.

Each program has two sources: `1.hx` for stock Haxe, and `1.haxeon.hx`, the same program on Haxeon's standard library.
Keep the two in step. The generated benchmark project sets `nullSafety` to `"off"` for Haxeon because the imported
programs use implicit nullability, including null children at tree leaves.
`haxeon-aot` and `haxe-hlc` require the native SDK, a C compiler and CMake 3.24 or newer.

- **`haxe-hlc` matches `haxeon-aot`'s build:** the same C compiler, code generation flags and optimization level (the SDK
  compiles release programs with `-O2`) and the same static HashLink runtime (built with `-O3`). The pinned HashLink keeps
  array elements behind a pointer in the array header, where the C stock Haxe writes expects them right after it, so the
  runner rewrites those accesses to the runtime's `hl_aptr`. Nothing else in the generated C changes.
- **`csharp-aot` needs clang or gcc to link** (on Ubuntu, `apt install clang zlib1g-dev`), and its first build downloads
  the NativeAOT compiler from NuGet. Where either is unavailable the target is skipped with a message; `report.py` counts
  a skipped target as an incomplete run, so leave it out of `--langs` there. NativeAOT compiles for a generic x64
  processor, and only `nbody`, whose source calls AVX intrinsics unconditionally, is built with AVX enabled.
- **`dart run` adds** its own startup to `dart-jit`.
- **`luajit` numbers are doubles**, exact to 53 bits, so `lru` multiplies its generator's seed in two halves.
  `spectral-norm` and `fasta` hold their arrays in FFI memory; the trees are plain tables. Its build time is only that of
  copying the source.
- **`node` and `bun` have no build step:** the runner only copies the program, so their build times are not a compiler's, and
  each run includes parsing and compiling the source.
- **`go` collects garbage on other threads**, which the pinned core keeps from running in parallel; `--no-pin` does not.
- **`rust` frees each tree node** through the default allocator, where the other languages collect garbage. So does `blood`.
- **`zig` frees each tree node** as `rust` does, through the standard library's general-purpose allocator. `-OReleaseFast`
  removes the safety checks, which the other native targets keep. `lru` uses the array hash map, whose removals leave no
  tombstones behind.
- **`nim` counts references** (ORC). The tree types are marked `{.acyclic.}`, as a Nim program that knows its trees have
  no cycles would, so the cycle collector does not trace them.
- **`blood` is an early compiler**, and its numbers show it (at the pinned commit). `--release` optimizes in `llc` only; we
  saw no use of LLVM's IR optimizer. A method whose `&self` is passed on to another method moves the reference to the heap
  and does not free it, which is the likely source of `lru`'s memory: it grows with the number of operations (770 MiB
  after a million, 3.1 GB after three million on a larger cache). The
  programs avoid what does not work: `lru` has its own hash map, since the built-in `HashMap` loses inserts once removed
  entries have used up its empty slots (it printed 97/903 for 74/926); the trees use `alloc` and `free`, since a `Box` is
  never freed; `nbody` keeps its bodies in a `Vec`, since a local array of structs overwrites the stack; and `nbody` and
  `spectral-norm` format their own nine decimals, since `println_f64_prec` type-checks but does not link.
- **`porffor` (TypeScript / Porffor) compiles JavaScript (`1.js`) ahead of time to C** and links a native binary with its own GC.
  `fasta` writes its 1,024-line `Uint8Array` buffer through `process.stdout.write` rather than `node:fs` (avoiding a
  `libuv` dependency). It writes a copy of the buffer (`slice`), since Node and Bun may finish a
  write to a pipe after the buffer has been refilled. `lru` uses JavaScript's insertion-ordered `Map` (as `lru/1.dart` uses `LinkedHashMap`).

### Startup, size and build time

`hello` prints one line, so what it measures is the runtime. It is reported apart from the six other problems:

- **Startup** is the median and nearest-rank p95 of 30 runs (`--startup-runs`, whatever `--runs` says), after a discarded
  warmup. Each run is a new process, with the program's files already in the page cache. The runner starts the program
  directly and passes on its own pinning, since `time` and `taskset` would add their startup to about a millisecond.
- **Peak RSS** is the runtime's memory floor, from separate runs under `time`. Readings cannot go below about 1.1 MiB,
  the memory of `time` itself.
- **Executable** is the program file as the toolchain's release build leaves it. Haxeon and Haxe HL/C leave
  symbols or debug information inside it; Go, Rust, Zig, Nim, Blood and TypeScript (Porffor) strip it; .NET writes them to a separate file, which is not counted.
- **Shipped** adds everything beside the executable, such as shared libraries, without separate debug information. For a
  JIT or VM the program is its bytecode (`.hl`, `.dll` or `.dill`; for Node and Bun, the `.js` source), .NET ships its configuration and launcher with it,
  and **Runtime** is what must be installed to run it: `hl`; `dotnet` with its host resolver and
  `Microsoft.NETCore.App`; `dart` with `dartvm` and the snapshot behind `dart run`; or the `node` or `bun` executable.

**Build time** is the wall clock of one whole build of a new project, for every problem: compiling and linking, and for
Haxeon AOT and Haxe HL/C configuring CMake. The runner first builds `hello` once with every target, untimed, so that work
a toolchain does once (Haxeon's compiler worker, NuGet's download of the NativeAOT compiler, Go's standard library) is
not charged to the first problem. Compiler servers that toolchains leave running (Haxeon's, .NET's) stay warm, as they do
in use, and ccache is off. Builds are not pinned and there is one per problem, so read differences between problems as
noise. `--test-only` does not record build times.

Timed runs are pinned to one core with `taskset` (the first P-core on hybrid CPUs;
override with `--cpu N` or disable with `--no-pin`), which also makes the
multi-threaded C# variants single-threaded, matching the single-threaded Haxe.
The load average is printed and saved in the JSON, with a warning on a busy
machine: other builds running alongside skew timings, so compare runs only when
the load is low.

Each build must pass the small expected-output test. After one discarded warmup per
configuration, each round rotates the starting language. The runner compares SHA-256
hashes of stdout with surrounding whitespace stripped across warmups and timed runs.
Any disagreement invalidates the comparison for that problem. Agreement alone cannot
detect an error shared by all implementations.

The JSON records the checkout and VM revisions, VM binary hash, host platform, inputs,
and times in execution order. Times include process startup and JIT warmup. The summary
reports median, median absolute deviation (MAD), nearest-rank p95 and peak RSS.
Every result also has `exe_bytes`, `shipped_bytes`, `build_s` and, for a JIT or VM, `runtime_bytes`. Those of `hello` add
`median_ms`, `p95_ms` and `rss_kib`.
Use at least 20 rounds to distinguish p95 from the slowest sample.

Caveats: the C# `spectral-norm` and `fasta` variants are multi-threaded, so
compare them with that in mind; `size` indexes each problem's two input sizes.

## Results

The [Runtime speed run of 2026-12-28](https://github.com/tritao/haxeon/actions/runs/52218699399) measured all nine
targets of the time at Haxeon `8cbb5d68aa` with HashLink `1f67584ef5`, before Go, Rust and `hello` were added. Median
whole-process milliseconds (startup included), with peak RSS in MiB in parentheses; lower is better for both.

AOT vs. AOT (Release):

| Problem (input) | Haxeon AOT | Haxe HL/C | C# NativeAOT | Dart AOT |
|---|---:|---:|---:|---:|
| binarytrees (18) | 907.3 (97.6) | 1271.2 (92.1) | 855.7 (60.8) | 731.6 (81.2) |
| nbody (5000000) | 365.2 (3.6) | 1009.8 (3.3) | 309.3 (3.9) | 405.1 (6.6) |
| spectral-norm (2000) | 243.9 (4.0) | 247.3 (4.7) | 236.3 (4.7) | 237.8 (6.5) |
| fasta (2500000) | 395.6 (3.8) | 447.6 (3.5) | 414.8 (85.8) | 374.6 (9.6) |
| merkletrees (16) | 297.3 (84.4) | 526.4 (84.4) | 246.4 (44.7) | 192.3 (56.8) |
| lru (100 1000000) | 78.5 (3.8) | 90.1 (5.0) | 89.7 (3.9) | 202.1 (9.6) |

JIT / VM vs. JIT / VM:

| Problem (input) | Haxeon JIT | Haxeon JIT (dev) | Haxe/HL JIT | C# JIT | Dart JIT |
|---|---:|---:|---:|---:|---:|
| binarytrees (18) | 843.3 (93.0) | 866.9 (93.3) | 1006.2 (93.2) | 1492.7 (81.0) | 1020.0 (155.5) |
| nbody (5000000) | 464.6 (4.4) | 456.1 (4.5) | 2012.1 (4.7) | 343.8 (27.0) | 572.8 (59.9) |
| spectral-norm (2000) | 259.2 (4.6) | 285.0 (4.7) | 608.7 (5.9) | 286.0 (28.6) | 417.2 (59.5) |
| fasta (2500000) | 434.8 (4.5) | 428.1 (4.8) | 518.8 (4.7) | 499.3 (112.3) | 593.8 (63.1) |
| merkletrees (16) | 248.3 (75.0) | 261.3 (75.1) | 293.7 (75.3) | 584.7 (81.3) | 353.5 (108.9) |
| lru (100 1000000) | 106.5 (4.4) | 111.7 (4.6) | 111.9 (4.6) | 287.1 (29.6) | 392.8 (62.1) |

- Host: GitHub-hosted `ubuntu-24.04` runner, AMD EPYC 7763, 4 CPUs, Linux 7.0.0-1020-azure.
- Toolchains: Haxe 4.3.7 (on the same HashLink runtime as Haxeon), .NET SDK 9.0.321, Dart 3.14.5, GCC 13.3.0,
  Clang 18.1.3.
- Method: 15 rotating rounds after one discarded warmup, `--size 0`, pinned to CPU 0. Load went from 2.76 to 1.40.
- Every target built, passed its expected-output test and agreed on the output of each timed input. The median absolute
  deviation was at most 1.9% of the median.

These times come from a different machine than the results below, and from a slower processor than the run of 2026-12-27
(AMD EPYC 9V74), whose tables they replace: every target's times rose, Haxeon's or not. Compare within a table only.

### Blood, locally

Blood was added after the run above. Median whole-process milliseconds, with peak RSS in MiB in parentheses, of 3 rounds
at `--size 0` on CPU 0 of a 13th Gen Intel Core i5-13600K, 2026-12-28, load average 3.06 to 2.82, at Haxeon d4494beb44 and Blood 3ceccbd2d0.
Every output agreed.

| Problem (input) | Haxeon AOT | Rust | Blood |
|---|---:|---:|---:|
| binarytrees (18) | 389.4 (67.3) | 769.3 (33.9) | 2350.1 (33.9) |
| nbody (5000000) | 185.3 (2.5) | 163.4 (1.9) | 14680.9 (2.2) |
| spectral-norm (2000) | 137.8 (2.8) | 130.9 (2.0) | 3645.9 (2.2) |
| fasta (2500000) | 228.2 (2.6) | 206.8 (2.0) | 2221.4 (26.1) |
| merkletrees (16) | 123.8 (69.0) | 190.2 (18.0) | 676.0 (18.0) |
| lru (100 1000000) | 47.7 (2.7) | 41.7 (1.9) | 5851.0 (769.7) |

`hello`: Haxeon AOT 0.44 ms startup, 2.5 MiB, 422 KiB executable; Rust 0.32 ms startup, 1.9 MiB, 4,402 KiB executable; Blood 0.31 ms startup, 1.9 MiB, 167 KiB executable.

The [tree memory comparison](../../docs/reports/2026-12-tree-memory.md) records an experiment with a lower collection floor. The default remains 64 MiB.
The [December comparison](../../docs/reports/2026-12-null-initialization.md#five-way-comparison) includes
Haxeon JIT and AOT, stock Haxe, C# and Dart on all six programs on a local machine.

### Earlier four-way baseline

This table and the notes after it are historical. Where they mention the main or cross-language table, they mean this one.

Median of 9 whole-process runs (startup included), pinned to core 0, `--size 0` inputs, load average 3.96 at the start and 6.88 at the end on
20 CPUs (expect roughly ±5% noise). Seconds; peak RSS in MiB in parentheses.

| Problem (input) | Haxeon | Haxe/HL | C# (.NET 9) | Dart AOT |
|---|---|---|---|---|
| binarytrees (18) | 1.246 (95) | 1.235 (95) | 0.992 (93) | 0.636 (72) |
| nbody (5000000) | 0.231 (6) | 0.783 (7) | 0.182 (25) | 0.209 (7) |
| spectral-norm (2000) | 0.180 (7) | 0.269 (8) | 0.170 (27) | 0.132 (6) |
| fasta (2500000) | 0.474 (79) | 0.550 (79) | 0.403 (127) | 0.254 (9) |
| merkletrees (16) | 0.501 (79) | 0.506 (79) | 0.370 (76) | 0.267 (49) |
| lru (100 1000000) | 0.094 (8) | 0.100 (8) | 0.140 (27) | 0.119 (9) |

The spectral-norm and fasta Haxe sources were rewritten to match the C# and Dart variants (a local accumulator per row;
integer generator state, a plain array and a byte buffer per output line). Before that the Haxeon column read 0.359s and
0.831s, and stock Haxe 0.459s and 1.659s. Redirected stdout now buffers by default: fasta makes about 6,200 `write`
calls instead of 416,000, bringing Haxeon from the earlier 0.655s to about 0.502s and stock Haxe from 0.817s to 0.541s.
`HL_STDOUT_FLUSH=1` restores flushing after each print. The remaining gap includes a native call per generated character
and the quality of the JIT's loop code.

### FASTA byte output

The table above predates the shared Haxe source's switch to a reusable 1,024-line byte buffer. Both generated and
repeated sequences now go directly to stdout as bytes. The generator still scans the cumulative probabilities in
order, now inside the loop that fills the buffer. With stdout redirected to /dev/null, strace counted 818 writes
from Haxeon for input 2500000, down from 6,206.

Nine alternating pairs on core 0 using HashLink acb9cac4, after a discarded warmup per build, gave these whole-process
medians and maximum RSS readings. The machine was busy, so compare only the two builds within this run.

| Compiler | Previous time | Buffered time | Previous peak | Buffered peak |
|---|---:|---:|---:|---:|
| Haxeon | 0.878 s | 0.646 s | 72.8 MiB | 8.1 MiB |
| Stock Haxe | 0.972 s | 0.738 s | 77.8 MiB | 8.3 MiB |

Output lengths and SHA-256 digests matched the previous Haxe source and Dart AOT on 31 inputs, including zero,
partial lines, sizes around each section's first buffer boundary and both timed sizes.

### Load/store forwarding

`--no-load-store-forwarding` disables block-local field/array reload forwarding independently of the inliner. A fresh comparison
with the same buffered-stdout runtime (nine runs, core 0, size 0) gives these medians in seconds:

| Problem | Forwarding off | Forwarding on |
|---|---:|---:|
| binarytrees | 1.192 | 1.189 |
| nbody | 0.251 | 0.248 |
| spectral-norm | 0.259 | 0.259 |
| fasta | 0.504 | 0.502 |
| merkletrees | 0.503 | 0.503 |
| lru | 0.090 | 0.090 |

The initial differences are small. Alternating nine on/off pairs on the same core confirmed nbody gains at both sizes:
forwarding was faster in all nine pairs at 5,000,000 steps and all nine at 20,000,000, with median paired improvements
of 3.3% and 4.1%. Fasta showed no repeatable gain (paired differences below 1%). No benchmark regressed beyond noise.
The larger fasta improvement in the main table comes from stdout buffering, which both sides of this A/B use.

The pre-pass post-inliner analysis predicted 9/53 loads removed in nbody (advance 4/23, energy 3/17, offsetMomentum 2/10)
and 2/15 in fasta (genRandom 1/2, randomFasta 1/3). The other totals were binarytrees 0/7, spectral-norm 2/9,
merkletrees 0/19 and lru 2/46. These static counts justified trying the pass; they were not a prediction of runtime gains.

### Exact division strength reduction

`--no-strength-reduction` disables the post-inline rewrite of `x / 2^k` to `x * 2^-k`. The raw IEEE-754 bits must describe a
finite, nonzero normal power of two, and the reciprocal must also be normal and exactly representable. Constants on the
left and divisors such as 3 or 10 remain divides.

Nine alternating pairs on core 0 measured spectral-norm at 0.258599s with the pass off and 0.180365s with it on, a
30.3% improvement. Nbody measured 0.214460s and 0.215242s respectively, a 0.36% difference within noise. In
`App.eval_A`, disassembly changes the constant divide from `vdivsd` to `vmulsd`; the remaining data-dependent `vdivsd`
is unchanged.

Read the Haxe/HL column with care: both HashLink columns in this historical run used the same Haxeon
fork (thread-local allocation buffers, a 64 MB minimum collection trigger, cheaper allocation zeroing, `hl_dyn_castp`,
a `sqrtsd` intrinsic for `Math.sqrt`, constant operands as immediates and division or remainder by a constant as a
multiply). With stock HashLink 1.16 the stock-Haxe column was binarytrees 2.75,
nbody 0.79, spectral-norm 0.47, fasta 2.40, merkletrees 1.01 and lru 0.10. The larger collection trigger traded memory
for speed. Binarytrees peaked at 95 MiB instead of 55. An explicit `HL_GC_MIN_TRIGGER=<bytes>` fixes the floor.

### Native properties, intrinsics and fused array reads

The fork now resolves declared non-returning native markers instead of recognizing a bounds helper by its address.
A signature-checked x86-64 intrinsic table handles sqrt, abs, floor and ceil (with a native fallback without SSE4.1).
Min/max and string operations stay native to preserve their edge-case behavior without branching expansions.
Int, Float and pointer array reads use fused checks and scaled loads through the existing `OGetArray` opcode;
growing writes keep their current path.

Nine alternating before/after pairs, core 0 and size 0, gave these Haxeon medians in seconds. The baseline uses the
existing forwarding pass and buffered stdout; it predates the intrinsic and fused-read changes. Load began at 3.93
and rose to 7.44, so the neutral rows should be read within the usual ±5% noise:

| Problem | Before | After | Change |
|---|---:|---:|---:|
| binarytrees | 1.200 | 1.220 | 1.7% slower |
| nbody | 0.257 | 0.229 | 10.9% faster |
| spectral-norm | 0.262 | 0.261 | 0.2% faster |
| fasta | 0.507 | 0.466 | 8.0% faster |
| merkletrees | 0.507 | 0.513 | 1.3% slower |
| lru | 0.093 | 0.091 | 2.9% faster |

C0 initially measured nbody at 0.252s → 0.217s (13.7%), passing the 8% gate; spectral-norm was neutral at 0.261s.
A later nine-run, three-way comparison at load 3.14–3.37 measured the same baseline at 0.242s, the retained prototype
at 0.216s, and production at 0.215s: production matches the prototype's gain under the same conditions (about 11%).
No other benchmark regressed beyond noise. Fasta improves by about 8% in the alternating comparison; this comes
from fused array reads, since string intrinsics were not added. The full four-language table above is a separate
nine-run measurement, starting at load 3.96; it also verifies every benchmark's output.

Validation passed with the inliner both on and off. Details, mutation evidence and the native audit are in
[`docs/internals/JIT_NATIVE_PROPERTIES.md`](../../docs/internals/JIT_NATIVE_PROPERTIES.md).

Haxeon's IR inliner is on by default (`--no-inline` turns it off). It matters mostly for nbody (0.34s without it)
and spectral-norm (0.295s without it). The HashLink debugger shows inlined callee lines under the caller's frame and a
function breakpoint on a fully inlined function does not stop, so build with `--no-inline` when debugging.

Where the time goes (`perf record` on HashLink, one core, measured before the inliner and JIT changes):

| Problem | JIT code | GC and allocation | Runtime natives | Notes |
|---|---|---|---|---|
| binarytrees, merkletrees | 13% | about 65% | 0% | mark 30%, allocation 20%; limited by cache misses, not instruction count |
| nbody, spectral-norm | 91-98% | 0-3% | 0-5% | IPC 3.8-4.6; the gap to C#/Dart is instruction count in the HL JIT, and for spectral-norm a loop-carried accumulator held in memory |
| fasta | 42% | 19% | 25% | `Float %`, `StringBuf.add`, `String.charAt`, `List` iteration |
| lru | 34% | 57% | 1% | HL's int-keyed hash map and its dynamic casts |

Haxeon is level with or ahead of stock Haxe on this VM on every problem (merkletrees and binarytrees are within 4% and
2%). The merkletrees gap used to be 10%: Haxeon typed `Null<Int>` as a plain dynamic, so every unbox called the runtime
cast, where stock Haxe reads the box inline. The IR now has a nullable primitive type that HashLink lowers to `HNull`.

## Haxeon compile status

`haxeon` and `haxeon-aot` build and verify all six primary benchmark variants
(`binarytrees/1`, `nbody/1`, `spectral-norm/1`, `fasta/1`, `merkletrees/1`, `lru/1`)
as well as the three `using` static-extension alternate variants (`binarytrees/2`,
`nbody/2`, `nbody/3`).

Haxeon deliberately differs from stock Haxe here, so the sources were adapted
(see `NOTICE.md`): value-returning functions and ordinary parameters need type
annotations (signatures are part of live-patch classification), and arithmetic
on a `Null<Int>` needs a null check.

### Small-allocation entry and zeroing

The x86-64 TLAB allocator now handles ready small-allocation slots through a thin entry and clears up to five
words with explicit stores. Special modes share the original full allocator's eligibility policy.
`HL_GC_ALLOC_FAST=0` restores the full entry and original zeroing loop. This changes the shared HashLink runtime;
no new cross-language comparison is implied.

Nine alternating pairs against a frozen unmodified library, identical bytecode, core 0, size-0 inputs and
one-minute load <=4 gave:

| Benchmark | Original (s) | Fast entry + clearing (s) | Improvement | Peak RSS change |
|---|---:|---:|---:|---:|
| binarytrees | 1.210434 | 1.097347 | +9.34% | +0.00% |
| merkletrees | 0.499628 | 0.451617 | +9.61% | +0.00% |
| nbody | 0.215978 | 0.216932 | -0.44% | +0.00% |
| fasta | 0.455936 | 0.451276 | +1.02% | +0.00% |
| spectral-norm | 0.181919 | 0.181254 | +0.37% | +0.00% |
| lru | 0.090623 | 0.089936 | +0.76% | +0.00% |

Both trees improved in all nine pairs. RSS was unchanged, and the sub-1% nbody difference is within noise.
Full validation and the rejected intermediate variants are recorded in
[GC_ALLOCATION_PROFILE.md](../../docs/reports/2026-10-gc-allocation-profile.md).

### Short ASCII byte decoding

The native Bytes-to-String decoder now widens ASCII ranges of at most 128 bytes directly from a stack snapshot taken
before allocating the String. Unicode and larger ranges keep the existing decoder. `HL_TEXT_ASCII=0` restores the
original path. Nine alternating pairs on core 0 measured fasta at 0.454398s before and 0.438277s after (3.55% faster);
the other five benchmarks changed by −0.33% to +1.08%, within noise, with peak RSS level. The snapshot is required
because allocation callbacks and finalizers can mutate or invalidate the input.
See [the measurement and validation report](../../docs/reports/2026-10-fasta-output-profile.md). The cross-language table above was
not regenerated.

### Bounded empty-page retention

The GC now keeps reusable empty pages up to a 64 MiB cap and four times the recent nonempty-page capacity,
aging out old peaks over four collections. It is enabled by default on Linux x86-64; `HL_GC_KEEP_EMPTY=0`
restores immediate release, and `HL_GC_EMPTY_BUDGET=<bytes>` changes the cap.

Nine alternating pairs on core 0, identical bytecode, load <=4, measured binarytrees at 1.082926 → 0.810813 s
(25.13% faster) and merkletrees at 0.448802 → 0.374593 s (16.53%). Their peak RSS was essentially unchanged.
The other benchmarks had no regression beyond noise. Reduced page release/refaulting corrects the earlier
cache-miss explanation. See [the full measurement and validation report](../../docs/reports/2026-10-gc-empty-page-retention.md).
The cross-language table above was not regenerated.

### Guarded JIT object allocation

The JIT allocates eligible objects up to 40 bytes inline on Linux x86-64 SysV and AArch64.
Nine alternating pairs on core 0, identical bytecode and load <=4 measured binarytrees at 0.810601 → 0.574274 s
(29.15% faster) and merkletrees at 0.293442 → 0.248573 s (15.29%). Peak RSS was essentially unchanged and none of
the other four benchmarks regressed. Its per-site cold stubs increase code size. It is on by default; measured again when it was
enabled, against the call path: binarytrees -33% and merkletrees -23% main-thread cycles, the other four within noise.
See [the full report](../../docs/reports/2026-10-jit-inline-allocation.md) for validation, startup limitations and all six results.
The cross-language table above was not regenerated.

### Rejected integer-box allocation experiment

A guarded inline integer-box prototype measured merkletrees at 0.247260 → 0.198725 s (19.63% faster), but repeated
LRU comparisons showed a 1–2% regression against the accepted runtime. It was dropped under the no-regression gate;
that variant was reverted. A follow-up that keeps the cold helpers out of the hot runtime text removes the regression and is
opt-in with `HL_JIT_ALLOC_BOX=1` ([report](../../docs/reports/2026-10-jit-boxed-allocation-layout.md)).
The cross-language table above was not regenerated.

### Corrected integer-box allocation (opt-in; final timing gate pending)

`HL_JIT_ALLOC_BOX=1` enables guarded integer boxing on Linux x86-64 SysV. Isolating cold JIT helpers from hot
runtime text removes the earlier LRU regression. Nine alternating pairs on core 0, load <=4, with object allocation
enabled on both sides measured merkletrees at 0.259076 → 0.207330 s (19.97% faster) and LRU at
0.094389 → 0.093915 s (0.50% faster). The other four benchmarks and RSS showed no meaningful regression.
Correctness validation is complete; compiler and startup/JIT paired timings remain pending due to external load.
See [the follow-up report](../../docs/reports/2026-10-jit-boxed-allocation-layout.md). The cross-language table above was not regenerated.

## Binary size comparability

Native AOT executables are measured with symbol tables stripped (`rustc -O -C strip=symbols`, `go build -ldflags="-s -w"`, and Haxeon/C#/Dart/Blood release defaults) so executable sizes compare actual shipped code and runtime overhead rather than debug symbols.
