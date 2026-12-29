# Haxeon

**A language and runtime for cross-platform apps and tools.**

**[Website](https://haxeon-language.pages.dev/)** · **[Benchmarks](https://haxeon-language.pages.dev/benchmarks/)** · **[Get started](docs/guides/00-get-started.md)** · **[Language](https://haxeon-language.pages.dev/language/)** · **[Download](https://haxeon-language.pages.dev/download/)**

Develop on a live VM that patches your running program as you edit, ship one codebase as native executables or
WebAssembly, and call C and C++ directly. Haxeon is built on Haxe and compiles a growing subset of it.

Haxeon is pre-1.0: the language, the CLI and the packages may change between releases.
To build it from source, use the [Quick start](#-quick-start) below, then follow
[Get started](docs/guides/00-get-started.md).

## 🧱 What you get

| | |
|---|---|
| **One language** | Haxe-compatible syntax with static typing, value structs, `@:noGc` regions, arenas, and checked `Result` errors, served by a self-hosted parallel incremental compiler |
| **Many targets** | Desktop JIT and native AOT executables, Android on HashLink, plus WebAssembly (`wasm32`, `wasm-gc`), all lowered from one SSA IR |
| **Native code, typed** | HXI bindings generated from C and C++ headers, fixed-layout records, raw pointers, and zero-copy arenas |
| **Always on** | Compatible edits patch the running program atomically; a rejected patch leaves live code untouched |
| **Batteries included** | One native CLI (`haxeon`) covering builds, live patching, testing, formatting, workspace linting, API docs, LSP, and native debugging |

## ⚡ Performance at a glance

Measured on GitHub-hosted `ubuntu-24.04` runners against Rust, Go, C#, Java, Dart, Kotlin, Swift, TypeScript 7, `tsrs`, Blood, and Haxe — see the interactive charts and methodology on the **[live benchmarks page](https://haxeon-language.pages.dev/benchmarks/)**:

| Metric | Haxeon | Context |
|---|---|---|
| **Incremental body edit** (82k lines) | **99 ms** CLI / **47 ms** server | vs. Rust `11.07 s`, Go `882 ms`, TS 7 `200 ms`, `tsrs` `63 ms` |
| **No-op rebuild** (82k lines) | **42 ms** CLI / **11 ms** server | Persistent compile server keeps ~444 MiB warm |
| **Native AOT runtime** (6 benchmarks) | **1.00×** geomean | Ties C# NativeAOT (`1.01×`) and Rust (`1.06×`), faster than Go (`1.55×`) |
| **Standalone native executable** | **422 KiB** | Runtime + generational GC included (vs. Go `1.52 MiB`, C# `1.27 MiB`, Rust `329 KiB`) |
| **Native cold startup & memory floor** | **1.22 ms** · **2.7 MiB** RSS | Self-contained release binary, start to exit |

## 🔥 Always on

Traditional development repeatedly stops, rebuilds, and restarts an
application. Haxeon is built around a continuous loop:

1. Edit Haxe-compatible source.
2. Recompile only what changed.
3. Validate the resulting patch.
4. Atomically install it into the running program.
5. Keep existing state, objects, and closures alive.

An incompatible edit can reload the module through an explicit state-transfer
boundary. A compatible patch can even add instance fields within the reserved
space. Give new fields nonthrowing initializers: they run on existing objects
after publication, when the new code can no longer be rolled back.

## 🚀 Quick start

Requirements: a C/C++ toolchain, CMake, and Git. HashLink and Ninja are
installed locally by the setup scripts, and Haxeon builds itself: no `haxe` is needed.

```sh
./scripts/bootstrap-tools.sh     # pinned tools (Windows: scripts/setup.ps1)
cmake --preset release
cmake --build --preset release   # HashLink VM and Haxeon runtime

./scripts/haxeon create hello -t console
export PATH="$PWD/out/sdk/bin:$PATH"
cd hello
haxeon run                       # build and launch
haxeon run --watch               # rebuild on edits: patch the running app, or relaunch it
haxeon --help                    # every command; haxeon help build for one
```

`run --watch` keeps one process alive and applies patches between application
ticks when the entry module defines `start`, `tick`, `saveState`, `close`, and
`restoreState` as module functions or static methods of the entry class. It relaunches the program otherwise
or with `--restart`; see [Project CLI](docs/reference/cli/build-run.md#watch-mode).

| Platform | Status |
|---|---|
| Linux, macOS (x86-64 and Apple Silicon), Windows | Supported host targets |
| Android (`arm64-v8a`, `x86_64`) | Supported, with live patching |
| WebAssembly (`wasm32`, `wasm-gc`) | Self-hosted browser & Wasm bundles |

## 🧬 What Haxeon adds over Haxe

In a source checkout, start with [Coming from Haxe](docs/coming-from/haxe.md) for migration or the
[Haxeon skill](skills/haxeon/SKILL.md) for a standalone guide. To use the skill outside the checkout,
copy or link `skills/haxeon/` into your agent's skills directory.
Haxeon implements a subset of Haxe and adds its own syntax:

| | **Haxe** | **Haxeon** |
|---|---|---|
| Data and errors | Classes, structures and enums | Value structs, named arguments, enum methods, checked `Result` propagation, `scoped` and `defer` |
| Live code changes | Compilation server speeds up rebuilds; the app restarts | Transactional patches applied to the running program |
| Calling C and C++ | A different mechanism per target: hand-written HashLink C glue, hxcpp externs, JS externs | One typed interface format (**HXI**), generated from headers, shared by every target |
| WebAssembly | No official target | Self-hosted `wasm32` and `wasm-gc` backends |
| Native data layout | Target-specific bindings | Flat structs, address-only `@:value @:repr("C")` records, `RawPtr<T>` and arenas, with `sizeof`/`offsetof` folded to constants |
| Native build | Left to the user | Packages declare C/C++ sources or a CMake project; the CLI plans, caches, and builds them |
| Mobile | Via other targets | Android host with the same runtime and live patching |

### HXI: one interface for C and C++

**HXI** is Haxeon's typed description of a native library's ABI: functions,
records and their exact layouts, enums, callbacks, and who owns each pointer.
A Clang-based importer generates it from your C headers (and a deliberately
constrained C++ subset), so you don't hand-write bindings. Haxe code then calls
the library as ordinary typed Haxe, with generated wrappers for out-parameters,
owned handles that you `close()`, and byte buffers.

```text
 C / C++ headers ──► Clang importer ──► HXI (target-specific, deterministic)
                                            │
                  ┌─────────────────────────┼──────────────────────────┐
                  ▼                         ▼                          ▼
        HashLink / desktop             Android                  WebAssembly
        libffi bridge, no          same runtime and       typed Wasm imports using the
        HDLL glue code             native packages        clang/Emscripten C ABI
```

Attach an import to a package manifest (`haxeon.toml`) with a recipe; the build regenerates the HXI when
the recipe or headers change:

```toml
[package]
name = "mylib-bindings"

[ffi]
imports = ["ffi/mylib.ffi.json"]
```

```json
{ "version": 1, "name": "mylib", "language": "c", "header": "../include/mylib.h",
  "includes": ["../include"], "library": "mylib", "interface": "MyLib" }
```

The header and include paths are relative to the recipe (`ffi/mylib.ffi.json`), not the package root.
Unsupported constructs produce explicit diagnostics instead of a guessed
binding. See [`docs/reference/C_HEADER_FFI.md`](docs/reference/C_HEADER_FFI.md) for the supported
subset, C++ profiles, ownership rules, and exception thunks.

### Cross-platform apps, including the browser

The Wasm backends lower the same canonical IR as the HashLink backend, so an
application's Haxe code, its HXI bindings, and its C/C++ library share one
source of truth across desktop, Android, and the web:

- **`wasm32`** uses linear memory with a precise collector. **`wasm-gc`** uses
  the engine's native garbage collector and needs no linear memory unless FFI
  asks for it.
- A guest and its host meet only at C-ABI functions, so one host serves both
  Wasm targets. Compile your C/C++ library with Emscripten; Haxeon's
  `haxeon-host.js` connects the guest to that module and forwards the HXI
  imports to its exports.
- C callbacks, records by value, out-parameters, and owned handles work across
  the boundary; Wasm GC copies records and strings through scratch memory.

Wasm support is experimental and narrower than the desktop target:

- A web app uses an SDK host when it covers the native packages, otherwise
  the web runner builds a host with Emscripten. Use compatible HXI interfaces
  rather than header-import recipes on Wasm. A standalone module needs its
  own host for native imports.
- `wasm-gc` supports a smaller subset of the FFI than `wasm32`, and HXI
  interfaces with 64-bit pointers are rejected for Wasm.
- `wasm64` is rejected as a target until it is implemented. Threads and
  `sys.io.Process` are not available, and file access uses an in-memory store.
- For apps, `haxeon build --target wasm32` or `--target wasm-gc` bundles the app’s
  page, module and SDK loader. Serve the bundle over HTTP to run it in a browser.

See [WebAssembly](docs/reference/WASM_BACKEND.md) for the host ABI and
[WebAssembly backend internals](docs/internals/WASM_BACKEND.md#building-and-testing) for backend tests.

## ⚖️ How it compares

Hot reload is not new. These are the closest widely used tools, and how
Haxeon's approach differs.

| | **Haxeon** | **.NET Hot Reload** | **Dart / Flutter hot reload** |
|---|---|---|---|
| Language | Haxe-compatible subset | C#, F# | Dart |
| Runtime | HashLink (JIT) | CLR (`dotnet watch`, Visual Studio) | Dart VM (JIT, debug mode) |
| How edits apply | Compiler emits a patch of changed function bodies; the runtime validates and JIT-compiles it, then publishes it atomically | Compiler emits metadata/IL deltas applied to the running process | Updated source is compiled and injected into the running VM |
| Granularity | Function bodies, with stable function IDs | Method bodies and some member additions | Classes and functions |
| Failed or incompatible edit | Failed build keeps the previous revision; incompatible edits can reload or be refused in strict mode | Unsupported ("rude") edits require a restart | Reload fails or needs a hot restart |
| Structural changes | Explicit reload boundary; state moves through `saveState`/`restoreState` | Restart | Hot restart (state is lost) |
| Output when not live | Host development `.hl`, desktop release executables, Wasm and Android builds | Normal .NET assemblies | AOT binaries for release |
| Primary use | General applications, tools, and editors | General applications, web, desktop | UI development, mostly Flutter |

.NET Hot Reload and Flutter's hot reload are mature, polished workflows with
large ecosystems behind them. Haxeon's bet is different: make transactional
patching a core compiler and runtime contract rather than an IDE feature, on top
of a language that targets many platforms.

## 📚 Documentation

| Topic | Where |
|---|---|
| Project CLI, manifests, dependencies, workspaces | [`docs/reference/CLI.md`](docs/reference/CLI.md) |
| Supported Haxe subset, FFI, and native bindings | [`docs/reference/LANGUAGE_SUPPORT.md`](docs/reference/LANGUAGE_SUPPORT.md) |
| Iterators, iterable parameters, and allocation behavior | [`docs/reference/ITERATION.md`](docs/reference/ITERATION.md) |
| How patching works, reload rules, artifact builds | [`docs/reference/LIVE_PATCHING.md`](docs/reference/LIVE_PATCHING.md) |
| Compiler pipeline, SSA IR, HLB/HLI/HLP formats | [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) |
| Patch transactions in depth | [`docs/internals/PATCH_TRANSACTIONS.md`](docs/internals/PATCH_TRANSACTIONS.md) |
| WebAssembly targets and host ABI | [`docs/reference/WASM_BACKEND.md`](docs/reference/WASM_BACKEND.md) |
| Android host | [`docs/reference/ANDROID.md`](docs/reference/ANDROID.md) |
| Building, testing, bootstrapping, formatting | [`docs/DEVELOPMENT.md`](docs/DEVELOPMENT.md) |
| Profiling a program or an app | [`docs/reference/PROFILING.md`](docs/reference/PROFILING.md) |
| Live benchmarks (compile, runtime, startup & size) | [haxeon-language.pages.dev/benchmarks](https://haxeon-language.pages.dev/benchmarks/) |
| Benchmarks and profiling the compiler | [`docs/internals/BENCHMARKS.md`](docs/internals/BENCHMARKS.md) |
| Everything else: design notes, decisions, reports | [`docs/README.md`](docs/README.md) |

## 🗺️ Project direction

The long-term goal is practical Haxe source compatibility where it matters,
with realtime behavior treated as a core compiler and runtime constraint rather
than an editor-side workaround.

The staged architecture, reload rules, and Pragtical conversion gates are
tracked in the [roadmap](ROADMAP.md).

## Platform, GPU, and UI libraries

Optional native integration libraries live in [packages/](packages/README.md). NativeKit provides their C ABI; Haxeon owns the managed wrappers, FFI bindings, and integration tooling.

## License

Haxeon is licensed under the [Apache License 2.0](LICENSE); see also
[NOTICE](NOTICE). Files taken from the Haxe standard library keep their MIT
license ([stdlib/LICENSE](stdlib/LICENSE)), and vendored dependencies keep
their own licenses.
