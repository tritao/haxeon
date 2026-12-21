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
- **Drop the shared Wasm host heap once web uses `wasm-gc`.** On the web,
  NativeKit's Emscripten host and Haxeon's `wasm32` guest share one linear
  memory via a fixed dlmalloc arena
  ([vendor/nativekit/docs/wasm-host-memory.md](vendor/nativekit/docs/wasm-host-memory.md)).
  With `wasm-gc`, guest objects live in the engine heap so the host can return
  to Emscripten's own allocator. First audit what still needs shared byte
  regions (pointer-passed buffers, audio worklet memory) and give those explicit
  shared buffers.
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
- **Language-service memory & latency benchmarking.** Measure LSP memory and
  latency with an editor and `haxeon check` open on `app`, and add
  language-service rebuild coverage to [scripts/perf-guard.py](scripts/perf-guard.py)
  (currently benchmarks compile-server edits only).

## Compiler

### Architecture & reachability

- **Reachability: remaining liveness-flip cases.** Per-function liveness
  (`IrLiveness`), inert flips (`IrWalkMemo.inertWhen`), `IrVerifyFunctions`, and
  presence-tracked walks are landed
  ([docs/design/REACHABILITY_WALK.md](docs/design/REACHABILITY_WALK.md#steps-after-the-prune-a-flip-costs-only-the-steps-it-gives-something-to)).
  Left: `inliner-components` (position-indexed; caller edges change on flips),
  method liveness flips (which change class entries/tables), and recording each
  helper with what it serves for redoing the early prune
  ([docs/design/WARM_REBUILD_REUSE.md](docs/design/WARM_REBUILD_REUSE.md)).
- **Architecture plan §13 steps 4 & 5.** Held on typer drain order (step 4) and
  live pruning (step 5); see
  [docs/reports/2026-11-architecture-review.md](docs/reports/2026-11-architecture-review.md).
- **Target-free IR small follow-ups (ADR 0003 M2).** Core is complete; left:
  inline-enum eligibility memo check still runs each warm build, and
  optional-field place resolution still runs before the storage stage because
  intervening passes read the slots/helpers.
- **Decompose remaining large compiler files.** Main candidates:
  [src/compiler/ir/gen/IrGenerator.hx](src/compiler/ir/gen/IrGenerator.hx)
  (~1,325 lines) and
  [src/compiler/types/typing/BodyTyper.hx](src/compiler/types/typing/BodyTyper.hx)
  (~5,778 lines).
- **Retire `nullSafety` manifest toggle / `warn` mode (post-ADR 0006).** Strict
  null safety and sound non-null IR Stages 2–3 are landed
  ([docs/adr/0041-sound-non-null-ir.md](docs/adr/0041-sound-non-null-ir.md)).
  Once stock-Haxe Stage 1 bootstrap is dropped
  ([docs/adr/0006-haxeon-only-compiler-source.md](docs/adr/0006-haxeon-only-compiler-source.md)),
  retire `"nullSafety"` / `warn` from manifests, keeping only legacy-compat
  `off` for Haxelib packages with boundary null checks (and keeping
  `IrNonNullFacts` for `Null<T>` flow narrowing).

### Warm-rebuild speed & memory

- **Whole-program cost on body edits (~148K insns/unit).** Index-table reuse,
  incremental `SourceAnchors` / snapshot caching, `IrVerifyFunctions`, and
  `IrStageChanges` / overlay propagation are landed. Left:
  - measure the landed stage-change-list / overlay changes on the 1,200-unit
    body edit;
  - `copyFrom` output copy (~0.7% per rewriting stage);
  - typing (~19M insns) and semantic assembly (~15M insns) on the 1,200-unit
    edit;
  - first warm build after a cold build still compares full outputs of stages
    that created entries/outputs and rebuilds `DeclarationFacts` read filters
    once.
- **Signature-edit per-function cost.** Most remaining cost is per changed
  function (plus dense index relinking when a function is added, which stays per
  [docs/design/WARM_REBUILD_REUSE.md](docs/design/WARM_REBUILD_REUSE.md)); per
  function, load/store forwarding's field dataflow is the inliner's largest part.
- **Live-mode server memory.** On the app template, the live server settles ~5%
  above [tests/perf/live-baseline.json](tests/perf/live-baseline.json) and still
  grows per edit (~67 IR functions/bodies retained per build via
  `IrStageEntry.output` / `InlineMemo` / `IrLineageCell.fn`, plus two unknown
  pointer-free blocks and copied retractable publication tables). Measure the
  baseline before/after `540848a15` before raising it; if revisiting publication
  sharing, share at publication granularity with zero lookup overhead.
- **Edit-replay server memory leftovers.** Source text retirement
  (`Compiler.retireSources`) flattened live data; left:
  - collector resident pages stay ~2.4 GB for 1.25 GB live (~2.5–3.0 GB with
    `--check-reuse`); measure RSS against the heap census;
  - retired source versions keep line tables & declarations (~8 KB/file; ~7 MB
    on self-compile reset);
  - a failed build retains stage-memo writes (~36 MB on self-compile) until the
    next build rolls back.
- **Per-function scratch leftovers.** Remaining per-function scratch allocations
  are mostly debug local records and phis past `IrBuilderScratch`'s pool of 128.
- **Pending measurements & baseline refreshes.**
  - Re-measure small-project VM build allocation with
    [scripts/perf-guard.py](scripts/perf-guard.py) and refresh the baseline
    after `SpecializationMembers` ([docs/design/DEMAND_TYPING.md](docs/design/DEMAND_TYPING.md)).
  - Measure generic typing allocation on the UI showcase.

### Generated code & VM optimizations

- **Benchmarking & census.** Add a generated-code benchmark suite in CI and run
  `IrOpportunityCensus` over real programs (compiler, apps) to rank candidate
  passes by measured impact.
- **JIT / VM and candidate HL fork opcodes (measure first).** Keep values in
  machine registers across operations; evaluate fused `OIsExactType` (replaces
  4-op exact-type guards) and fused bounds-checked `OGetArrayChecked` /
  `OSpanGet` (especially on ARM64).
- **HashLink JIT `alloc_block` quadratic memory (`nregs × nblocks`).**
  `alloc_block()` in `vendor/hashlink/src/jit_emit.c` zeroes a dense
  `sizeof(ereg) * ctx->fun->nregs` `written_vars` table for every basic block on
  `falloc`. Large struct-heavy functions (e.g. `FrameworkSmoke.checkFramework`
  before `e6815ff86`, at 355K JIT instructions) spiked module-load RSS to
  15.83 GB and 17.9 s. Replace the dense per-block `written_vars` array with a
  sparse map/list or bitset-indexed table so JIT memory scales with actual
  writes per block rather than `nregs × nblocks`.
- **Code size.** Shorter anonymous-structure names and a size-aware inlining
  budget.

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
