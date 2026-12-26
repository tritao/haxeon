# Haxeon follow-ups

Concrete open gaps, follow-ups, and deferred work. Longer-term direction is in
[ROADMAP.md](ROADMAP.md).

## Platform & ecosystem

- **Spike: bundle a C compiler with Haxeon.** Apps using native packages build C
  and C++ with the user's toolchain ([docs/design/WEBSITE.md](docs/design/WEBSITE.md)),
  which on Windows means Visual Studio Build Tools. Test building NativeKit and
  an ahead-of-time app with a pinned `zig cc` on Linux and Windows: correctness,
  bundle size, and whether its GNU ABI mixes with the MSVC-built VM and runtime.
  macOS keeps Xcode tools (Apple's SDK is not redistributable) and Android keeps
  the NDK.
- **HTTP server (`nk_http_server`).** NativeKit has `nk_http` (client) and
  `nk_transport` listeners, but nothing serves HTTP. Needed for Beartooth's game
  server asset endpoint and asset service:
  - HTTP/1.1 with keep-alive, request/header size limits, streamed request bodies,
    and file responses with `Range`;
  - Server-Sent Events (or long-poll) for watching channel heads;
  - polled from the host event loop like `haxeon.rpc`, with bounded queues;
  - no TLS (terminated by a reverse proxy).
  Belongs in NativeKit as `nk_http_server` (llhttp on a private libuv I/O loop,
  file responses on the I/O thread; NativeKit ADR 0020, proposed pending spike),
  bound in Haxeon via HXI. HashLink's `uv.hdll` must share NativeKit's libuv or
  be disabled so the process links one copy.
- **BLAKE3 SIMD bindings.** `std.crypto.Blake3` (one-shot and streaming, tested
  in [tests/programs/std-crypto.hx](tests/programs/std-crypto.hx)) currently uses
  a portable scalar C implementation (`native/shared/blake3.h` + Wasm bindings).
  Bind the official C implementation with its SIMD paths through HXI (checked
  against official test vectors) when asset-hashing throughput requires it.
- **Simplify NativeKit shader reflection.** Upstream `bare_json` and declared
  uniform layout patches to `sokol-shdc`, plus live shader replacement and
  precompiled DXBC/metallib, are tracked in
  [docs/design/APP_PLATFORM_CLEANUP.md](docs/design/APP_PLATFORM_CLEANUP.md).
  Writing shaders in Haxeon itself is deferred to
  [docs/design/SHADERS.md](docs/design/SHADERS.md).
- **Upstream HashLink fork fixes (waiting on user go-ahead).** Offer patches
  upstream so merges stay easy: self-looping block (`696b2c1`), catch slots
  (`56f9452`), referenced registers in one stack home (`e289d5c`), and
  trap-region validation (`621c7ed`).

## Tooling & packages

- **Publishable toolchain packages (`haxeon-syntax`, `haxeon-project`).** Once
  `src/` drops stock-Haxe compilation (`common.hxml` / `lib/portable/`) and
  syntax settles, consider extracting [src/compiler/syntax/](src/compiler/syntax/)
  + [src/compiler/formatter/](src/compiler/formatter/) as `haxeon-syntax` (Lexer,
  Parser, AST, Formatter for third-party tools) and [src/project/](src/project/)
  as `haxeon-project` (`haxeon.toml` / `haxeon.lock` parsing and workspace
  resolution), keeping the rest of `src/` internal.
- **Rename internal `@:hlNative` metadata.** Once `lib/portable/` drops
  stock-Haxe compilation, alias `@:hlNative("haxeon_runtime", ...)` in
  `stdlib/` to a target-neutral name such as `@:runtimeNative` (keeping
  `@:hlNative` as a `--compat=haxe` alias).
- **Project tools (waiting on user go-ahead).** Packages providing per-project
  pinned commands (`.NET` local tools model: `[commands]`, `[tools]`, lockfile
  pinning, content-addressed restore built on `ToolArtifacts`, `haxeon tool run`).
  Design and open questions: [docs/design/PROJECT_TOOLS.md](docs/design/PROJECT_TOOLS.md).
- **Language-service memory & latency benchmarking (extended app + check session).**
  Deterministic `.hx` (multi-file incremental edits, diagnostics, hover, completion,
  definition) and zero-compiler `.hxon` (diagnostics, `#ref` hover, completion,
  formatting) LSP memory & latency guards are landed in
  [scripts/perf-guard.py](scripts/perf-guard.py) (`--only=lsp`,
  [tests/perf/lsp-baseline.json](tests/perf/lsp-baseline.json)). Remaining: measure
  LSP memory and latency with an editor and `haxeon check` check-session delegation
  open simultaneously on the full `app` / `haxeon-ui` workspace.

## Compiler

### Architecture & reachability

- **Reachability: remaining liveness-flip cases.** Per-function liveness
  (`IrLiveness`), inert flips (`IrWalkMemo.inertWhen`), `IrVerifyFunctions`,
  presence-tracked walks, key-indexed incremental `inliner-components` (inert
  leaf flips + singleton-preserving caller edge flips), and inert dead-to-live
  method flips in `inline-enum-eligibility` are landed
  ([docs/design/REACHABILITY_WALK.md](docs/design/REACHABILITY_WALK.md#steps-after-the-prune-a-flip-costs-only-the-steps-it-gives-something-to)).
  Left: method-removal liveness flips for passes whose tables still depend on
  class method lists.
- **Architecture plan §13 steps 4 & 5.** Held on typer drain order (step 4) and
  live pruning (step 5); see
  [docs/reports/2026-11-architecture-review.md](docs/reports/2026-11-architecture-review.md).
- **Decompose remaining large compiler files.** Main candidates:
  [src/compiler/ir/gen/IrGenerator.hx](src/compiler/ir/gen/IrGenerator.hx)
  (~1,325 lines) and
  [src/compiler/types/typing/BodyTyper.hx](src/compiler/types/typing/BodyTyper.hx)
  (~5,778 lines).
- **Retire remaining `nullSafety` manifest toggle (post-ADR 0006).** Strict
  null safety, sound non-null IR Stages 2–3
  ([docs/adr/0041-sound-non-null-ir.md](docs/adr/0041-sound-non-null-ir.md)),
  and retirement of `Loose` and `warn` (`W1003`) modes are landed; manifests
  currently accept only `"strict"` (default), `"strict-threaded"`, and legacy
  `"off"` (with boundary null checks). Once stock-Haxe Stage 1 bootstrap is
  dropped ([docs/adr/0006-haxeon-only-compiler-source.md](docs/adr/0006-haxeon-only-compiler-source.md)),
  decide whether to also drop the `"nullSafety"` manifest key once existing
  workspace defaults stop naming `"strict"` (keeping legacy-compat `off` for
  Haxelib packages and `IrNonNullFacts` for `Null<T>` flow narrowing).

### Incremental compiler

The design and the order are in
[docs/design/COMPILER_FOUNDATIONS.md](docs/design/COMPILER_FOUNDATIONS.md). Next
steps, in order:

- [ ] **List what a member edit makes again, and why (gap 2).**
- [ ] **Pass the change through the pipeline (gap 1).** *Partial:* `IrStageChanges`
  now flows continuously from `IrPipeline.assembly` through `IrPipeline.target`
  with zero stages losing changes on body edits (compared `513,419 -> 237,746`
  `-53.7%`, copied `442,915 -> 134,116` `-69.7%`), line edits (compared
  `404,889 -> 164,746`, copied `405,323 -> 96,524` `-76.2%`), and call edits
  (compared `589,002 -> 216,516`, copied `496,199 -> 96,524` `-80.5%`, alloc
  `117.8 MB -> 102.9 MB`), with zero-copy baseline borrowing for `finishAppends()`
  and cache-hit passes, `SKIPPED <-> active` fast-path slot transitions with
  sweep-safe live holding, SCC-preserving call edits in `IrInliner.runFast`, and
  `IrStageRun` tracking in `post-inline-prune`, `runtime-surface`,
  `closed-enum-tag-abi`, `inline-enum-payloads`, and `value-constructor-joins`
  (`nullable-scalar-flow` left `WHOLE_IN_A_BODY_EDIT`). *Remaining:* grow
  `ProgramChange` out of `IrStageChanges` so the front end states it and the
  backend consumes it directly, then add the two-size test.
- [ ] **Facts per member, field place and method entry past the front end (gap 2).**
- [ ] **Memory by kind (gap 3).** *Partial:* Heap census found 50,578 unpacked
  `IrBody`s (121.16 MB) in the plain server and 28.88 MB `IrBody` + 15.10 MB
  `IntColumnStorage` + 7.16 MB unpacked `HlFunction` in the live UI server.
  Input IR (`startBuild`), shared-stage IR (`ir-derived`/`ir-added`/`ir-settled`),
  `IrInlinedForm.known`, live `HlFunction` bodies, and RLE `HlFunction.debugLocations`
  are now packed between builds (with `UnitIrFacts.keepingLatest()` fixing
  body-edit sweep eviction of all 27k `UnitIrFacts`). Plain server live memory
  dropped `1,250.0 MB -> 1,213.3 MB` (`-36.7 MB`; `late_server_live_bytes`
  `1,255.0 MB -> 1,218.0 MB`, `-3.1%`; `IrBody` `121.16 MB -> < 1 MB`); live UI
  server live memory dropped `346.97 MB -> 327.47 MB` (`-19.5 MB / -5.54%`, peak
  RSS `902 MB -> 667 MB`, `IrBody` `28.88 MB -> < 1 MB`, `IntColumnStorage`
  `15.10 MB -> 3.83 MB`). *Remaining:* explain the remaining UI memory above
  299 MB (dominated by `HashMap` tables, `AstBody`, `DeclarationFacts`,
  `IrPackedBody`), declare per-kind memory classes with server reporting by kind,
  and share publications as differences.
- [ ] **Move the remaining reuse mechanisms (gap 4)** to one of the three ways, or
  name them exceptions.

Known costs and leftovers:

- **Body edit:** remaining non-borrowed output copies (`copyFrom` cut 70–80% by
  borrowing `finishAppends()` and cache-hit baselines); typing (~19M insns) and
  semantic assembly (~15M insns) at 1,200 units; the first warm build after a
  cold one compares the full outputs of stages that created entries, and rebuilds
  the read filters of `DeclarationFacts` once.
- **Signature edit:** mostly per changed function; load/store forwarding's field
  dataflow is the inliner's largest part. *(Done: finding callers of moved slots
  in live mode now reads cached `HlFunction.referencedSlots()` instead of scanning
  lowered bytecode in `HlModuleAssembler.referencesAny`, cutting live UI
  signature-edit `incremental-backend` from 18 ms to 14 ms.)*
- **Live server:** `IrStageEntry.output`, `InlineMemo` and copied publication tables
  hold functions of earlier builds. If publications are shared, share whole ones,
  with no cost per lookup.
- **Edit replay server:** the collector keeps ~2.4 GB resident for 1.25 GB live
  (measure against the heap census); retired source versions keep line tables and
  declarations (~8 KB a file); a failed build holds its stage-memo writes (~36 MB on
  self-compile) until the next build rolls back.
- **Per-function scratch:** mostly debug local records, and phis past
  `IrBuilderScratch`'s pool of 128.
- **To measure:** small-project VM allocation after `SpecializationMembers`
  ([docs/design/DEMAND_TYPING.md](docs/design/DEMAND_TYPING.md)), and generic
  typing's allocation on the UI showcase.

### Generated code & VM optimizations

- **Benchmarking & census.** *Partial:* deterministic generated-code benchmarks
  and HL / Wasm-GC codegen census guards (`numeric`, `trees`, `dispatch`,
  `closures`, `collections`) are landed in
  [scripts/perf-guard.py](scripts/perf-guard.py) (`--only=codegen`,
  [tests/perf/codegen-baseline.json](tests/perf/codegen-baseline.json)) and
  enforced in `.github/workflows/compiler-guards.yml` via `--machine-independent`
  (gating bytecode bytes, opcodes, registers, Wasm-GC bytes/locals, dynamic/boxing
  and closure opcode counts, and exact runtime allocations while tracking local
  runtimes). *Remaining:* run `IrOpportunityCensus` over large real programs
  (compiler, UI apps) to rank candidate IR passes by measured impact.
- **JIT / VM and candidate HL fork opcodes (measure first).** Keep values in
  machine registers across operations; evaluate fused `OIsExactType` (replaces
  4-op exact-type guards) and fused bounds-checked `OGetArrayChecked` /
  `OSpanGet` (especially on ARM64).
- **Code size.** UI builders (`build`/`plan` methods) are large by their own
  source, not by inlining: splitting or outlining them is what remains.

### Known differences from Haxe still open

See also [docs/reference/LANGUAGE_SUPPORT.md](docs/reference/LANGUAGE_SUPPORT.md#not-yet-supported).

- **Accessor (`get`, `set`) fields in structures.** Slice 4 of
  [docs/design/STRUCTURE_VALUES.md](docs/design/STRUCTURE_VALUES.md) (class,
  interface, and `Dynamic` values as structure views) has landed; accessor
  fields in structures remain open.
- **Import order decides bare value names.** Without an expected type, the last
  import wins for enum constructors / enum abstract values (matching stock
  Haxe). Decide whether to extend the order-independent `E1029` tie rule from
  types to values (check frozen perf inputs).
- **`haxe.io.Bytes.ofData` and `fastGet`.** Decide on a `BytesData` type (which
  must keep owning `Bytes` alive) and on `getData`'s return type.
- **Display names in `CompilerType`.** Decide whether to carry parameter names
  on `TFunction` and typedef names on resolved structures for error messages.
- **Enum-keyed `Map` iteration order.** Iterates in insertion order rather than
  stock HashLink's declaration order.
- **Bounds-check error line on HashLink JIT (VM limitation).**
  `vendor/hashlink/src/jit_x86_64.c:1119` (`OJitArrayGet`) shares one cold OOB
  stub per function past the last PC, reporting the function's `return` line.
  Requires per-op OOB stubs or a PC-to-line override in `vendor/hashlink`.
- **Anonymous structure field order.** Decide what Haxeon guarantees and whether
  to match stock HashLink where visible (e.g. `haxe.Json`).
- **Non-`Void` function where `... -> Void` is expected.** Decide whether to
  keep rejecting (with `Void` as unit per
  [docs/design/ERROR_MODEL.md](docs/design/ERROR_MODEL.md)) or match stock Haxe.

## Long-term / deferred

- **Persistent standard-library cache.** Low value today (small stdlib programs
  compile in ~0.1 s in the worker). Measure stdlib's share of large programs
  (self-compile, app) before planning a typed/early-IR cache.
- **Optional scalar arguments through `$dispatch` (parked).** Specialization
  saved no allocation (small Int/Bool boxes are shared) and cost +1.4%
  instructions from cloning bodies. Revisit only with a small boxed adapter over
  a split body and a symbolized profile.
- **IR declaration type ids.** Only if profiling still shows hashing declaration
  types: carry type ids directly on `IrValue.type`, results, fields, and native
  signatures ([docs/design/INTEGER_IDENTITIES.md](docs/design/INTEGER_IDENTITIES.md),
  "Types" step 5).
- **Profile-guided JIT tier.** Only much later, after IR passes and baseline
  JIT register/opcode work.
