# 47. Canonical `std.*` namespace and opt-in Haxe 4 compatibility

Date: 2026-12-19

## Status

Accepted. Builds on [ADR 0007](0007-standard-library-layout.md) and establishes the compiler-enforced boundary between the canonical `std.*` standard library and opt-in Haxe 4 compatibility APIs.

## Context

[ADR 0007](0007-standard-library-layout.md) defined the `std.*` standard library layout by domain (`std.fs`, `std.io`, `std.json`, `std.net`, `std.process`, `std.thread`, `std.time`, `std.text`, `std.collections`, `std.bytes`, `std.crypto`, `std.encoding`, `std.random`, `std.regex`, `std.async`, `std.reactive`, `std.wire`, `std.memory`, `std.log`, `std.test`, `std.ffi`, `std.toml`).

While `std.*` was being built, the compiler continued exposing legacy Haxe 4 modules (`haxe.*`, `sys.*`, and legacy top-level modules) unconditionally to every project. That created two problems:

- **Silent drift back to legacy APIs.** New Haxeon projects, packages, and examples could accidentally import `haxe.Json`, `haxe.io.Bytes`, `sys.FileSystem`, or `sys.io.File` instead of `std.json.Json`, `std.bytes.Bytes`, and `std.fs.Files`, reintroducing string-throwing error handling and Haxe-specific target splits.
- **Ambiguous public surface.** Readers and tooling could not tell from the compiler alone whether `std.*`, `haxeon.*`, `runtime.*`, `haxe.*`, or `sys.*` was the intended public API for Haxeon code.

At the same time, Haxeon still needs clean support for:

- Ported Haxe 4 codebases and Haxelib dependencies.
- Legacy `.hxml` / Haxe CLI invocations.
- Differential tests (`tests/programs/`) that compare Haxeon against stock Haxe 4.
- The compiler's own sources (`src/`) until [ADR 0006](0006-haxeon-only-compiler-source.md) completes.

## Decision

### 1. `std.*` is the single canonical standard library namespace

All public standard library APIs live under `std.*` (plus the compiler-known prelude in `StdlibNames.PRELUDE`, whose declarations themselves live in `std.*`).

`runtime.*` is internal runtime and compiler-lowering support (`runtime.DynamicAccess`, `runtime.TypeTest`, `runtime.ValueText`, `runtime.WasmStrings`, `runtime.WasmArrays`, `runtime.memory.*`, etc.). It is not part of the general public standard library surface; any user-facing capability that starts in `runtime.*` graduates into `std.*` when stabilized.

### 2. Legacy Haxe 4 compatibility APIs are opt-in (`--compat=haxe` / `compat = ["haxe"]`)

Legacy Haxe 4 compatibility APIs — `haxe.*`, `sys.*`, and legacy top-level Haxe 4 compatibility modules (such as `EReg`, `DateTools`, `Std`, `Sys`, `Math`, `StringTools`, `Lambda`, `Reflect`, `Date`, `List`, `StringBuf`, `Type`, `Xml`) — are opt-in and **disabled by default** for Haxeon projects:

- **Manifest (`haxeon.toml` / `haxeon.json`):** `compat = ["haxe"]` enables Haxe 4 compatibility for the project. When omitted, `compat` defaults to `[]` (`compatHaxe == false`).
- **CLI / Compiler flags:** `--compat=haxe` enables Haxe 4 compatibility; `--no-compat=haxe` disables it (overriding the manifest). The last flag wins.
- **Diagnostics:** When `compatHaxe == false`, user code that imports or references a gated legacy `haxe.*` or `sys.*` module receives a clear `E2001` diagnostic naming the canonical `std.*` replacement (when known) and explaining how to opt in via `--compat=haxe` or `compat = ["haxe"]` in `haxeon.toml`.
- **Legacy top-level modules:** Gating covers `haxe.*`, `sys.*`, and the first wave of legacy top-level compatibility modules (`EReg`, `DateTools`, `Xml`, `List`, `StringBuf`). Remaining top-level compatibility modules (`Std`, `Sys`, `Math`, `StringTools`, `Lambda`, `Reflect`, `Date`, `Type`) follow under the same `--compat=haxe` / `compat = ["haxe"]` gate as remaining call sites migrate to `std.*` and built-in methods.
- **Physical separation (`stdlib/compat/`):** Legacy Haxe 4 compatibility modules (`haxe/`, `sys/`, `EReg.hx`, `DateTools.hx`, `Xml.hx`, `List.hx`, `StringBuf.hx`) live under `stdlib/compat/` rather than at the top level of `stdlib/`. `ModuleSourceLoader.addStandardLibraryRoot` automatically registers `stdlib/compat/` as a standard-library root (while excluding `compat` as a package segment under `stdlib/`), so those modules resolve under their canonical names (`haxe.*`, `sys.*`, `EReg`, etc.) with `isStandardLibrarySource = true` and remain gated by `--compat=haxe` / `compat = ["haxe"]`, while `compat.*` is never exposed as a module namespace. `CompilationUnitBuilder.computeStdlibSourceDigest`, `DiagnosticPrinter`, `InputsReport`, `TypedLint`, and `LspProtocol` mirror this layout, and self-hosted bootstrap/manifest builds pass `--root=stdlib/compat` alongside `--root=stdlib` for stage0 compatibility and explicit manifest resolution.

### 3. Compiler-internal bridge types (transitional exemption)

A small set of `haxe.*` types are still referenced directly by compiler lowering, runtime support, or transitional `stdlib/` bridges:

- `haxe.PosInfos` (migrating to `std.SourceLocation`)
- `haxe.CallStack` (canonical Haxeon stack capture now lives in `std.StackTrace` and `Exception.stackTrace`; `haxe.CallStack` remains temporarily exempt while `Exception.stack` and Wasm uncaught stack reporting finish migrating)
- `haxe.Int64` (built-in `Int64` is already primitive per ADR 0007 §26; `haxe.Int64` hosts legacy static helpers and internal lowering hooks)
- `haxe.Exception` and `haxe.ValueException` (compatibility aliases for prelude `std.Exception` and `std.ValueException`)
- `haxe.Rest` (rest-parameter representation)

These six types remain temporarily exempt from the `compatHaxe == false` gate while compiler internals and `stdlib/` complete their migration to `std.*`. Once each internal dependency is moved to `std.*` / `runtime.*`, its exemption is removed.

Similarly, modules loaded from the standard library root (`isStandardLibrarySource`) are exempt so `stdlib/` itself and `haxeon doc --standard-library` continue to work with `compatHaxe == false` while internal stdlib references finish migrating.

### 4. Retirement plan for `stdlib/haxeon/` into `std.*`

`stdlib/haxeon/` predates the `std.*` namespace (ADR 0007). Its remaining modules retire into `std.*` (or internal `runtime.*` where not user-facing):

1. **RPC (`haxeon.rpc.*`) -> `std.rpc.*`**: move RPC transport, handshake, connection, and wire-method APIs into `std.rpc.*` and update `StdlibNames`.
2. **Profiling (`haxeon.Profile*`) -> `std.profile.*`**: move `ProfileSpan`, `ProfileCounter`, `ProfileFrame` into `std.profile.*`.
3. **Wasm host bridge (`haxeon.wasm.*`) -> `std.wasm.*` / `runtime.wasm.*`**: move public guest/host helpers into `std.wasm.*` and internal host error/uncaught hooks into `runtime.*` or `std.wasm.*`.
4. **Compiler-synthesized helpers (`haxeon.Equality`, `haxeon.Hashing`, `haxeon.Diff`, `haxeon.UnmatchedValue`) -> `std.*` / `runtime.*`**: move user-facing `Diff` to `std.Diff` (beside `std.Diffable` and `std.Comparison`) and internal equality/hashing/exhaustiveness helpers to `runtime.*` or `std.*`.
5. **Build & scripting (`haxeon.build.*`, `haxeon.Script`) -> `std.build.*` / `std.process.*`**: fold remaining `haxeon.build` entries into `std.build` and retire `haxeon.Script` onto `std.process` / `std.fs`.
6. **Delete `stdlib/haxeon/`** once all first-party packages, tests, and compiler references use `std.*`.

### 5. Cache and session soundness

`compatHaxe` is stored on `CompileOptions` (and surfaced on `CompilerRequest`) and serialized in `CompileOptions.arguments()`, `CompileOptions.key()`, and `CompileOptions.baseKey()`. As a result:

- `CompilerSession` resets when `compatHaxe` changes.
- Persisted `QueryStore` directories isolate compat and non-compat builds.
- `CompilationUnitSession` (`.hxcu` unit cache keys) includes `compatHaxe` via `options.baseKey()`, so a cached unit compiled with `--compat=haxe` is never reused for a build without it, or vice versa.
- `BuildInputs` invalidates cached results when `compatHaxe` toggles.

### 6. Explicit opt-in for legacy builds and tests

- Legacy `.hxml` / Haxe-CLI builds (`haxeon ... -main ...`) enable `compatHaxe` automatically.
- Self-hosted compiler builds (`scripts/bootstrap-compiler.sh`, `haxeon dev aot`, `tests/integration/test-self-build.sh`), differential tests (`tests/driver/TestRunner.hx` running `tests/programs/`), and frozen performance-guard inputs (`scripts/perf-guard.py`) pass `--compat=haxe` explicitly.
- New Haxeon projects (`haxeon create`) and pure `std.*` packages leave `compat` unset and compile cleanly with `compatHaxe == false`.

## Consequences

- Pure Haxeon projects get immediate, actionable feedback if they accidentally import legacy `haxe.*` or `sys.*` modules.
- Existing Haxe 4 codebases can opt in with a single line (`compat = ["haxe"]` in `haxeon.toml` or `--compat=haxe` on the command line) without blocking adoption.
- Standard library documentation (`haxeon doc --standard-library`) and pure `std.*` builds work out of the box with `compatHaxe == false`.
- Compilation unit caches and query stores remain sound across compat and non-compat builds.
