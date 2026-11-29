# Compile-speed benchmark

Compile time and peak memory of Haxeon against stock Haxe and other languages' compilers, on the same synthetic
program written in each language.

```sh
./benchmarks/compile-speed/install-toolchains.sh       # once: Go, .NET 9, Dart, Kotlin, Swift, TypeScript 7 and 6 into .tools/
./benchmarks/compile-speed/run.py                      # 100 and 1000 units, every installed toolchain, 3 runs each
./benchmarks/compile-speed/run.py --sizes 2000 --only haxeon,haxe-hl,go,csharp --runs 5
./benchmarks/compile-speed/gen.py --units 200 --out /tmp/cs   # just the sources, to read or build by hand
```

Results go to `out/compile-speed.json` (per-run samples, medians, toolchain versions, machine, load). Rust and Java
come from the system; a toolchain that is missing is skipped.

## The program

`gen.py` writes the same program in Haxe, Go, Rust, Java, C#, Dart, Kotlin, Swift and TypeScript. A *unit* is one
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

## What is measured

| entry | command |
|---|---|
| haxeon | `scripts/haxeon build` (HashLink bytecode, development mode) |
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
| tsc6, tsc6-check | TypeScript 6, the last compiler written in JavaScript, the same way |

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

Caveats: this is a cold, whole-project build. Warm compile servers and incremental rebuilds after an edit are not
measured yet. The machine should be otherwise idle; the load average is printed and saved, and a warning is given
above a quarter of the cores.
