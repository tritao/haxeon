# Haxeon follow-ups

Concrete gaps found while compiling Materia and while matching stock Haxe.
Longer-term direction is in `ROADMAP.md`.

- **Spike: bundle a C compiler with Haxeon** (after the app template). Apps
  that use native packages build C and C++ with the user's toolchain
  (`docs/design/WEBSITE.md`, native code), which on Windows means Visual
  Studio Build Tools. Build NativeKit and an ahead-of-time app with a pinned
  `zig cc` on Linux and Windows: correctness, the size it adds, and whether
  its GNU ABI mixes with the MSVC-built VM and runtime. macOS keeps the Xcode
  tools (Apple's SDK is not redistributable) and Android the NDK either way.

- **No HTTP server.** NativeKit has the `nk_http` client and `nk_transport`
  listeners, but nothing serves HTTP. Beartooth needs one for the game
  server's asset endpoint and for its asset service (Beartooth
  `plans/NET.md` ND-D14, `plans/ASSETS.md` AS-D9):
  - HTTP/1.1 with keep-alive, request and header size limits, streamed
    request bodies (uploads are verified while they arrive) and file
    responses with `Range`;
  - Server-Sent Events, or a long-poll, for watching channel heads;
  - polled from the host event loop like `haxeon.rpc`, with bounded queues;
  - no TLS: a reverse proxy terminates it.

  The server itself belongs in NativeKit as `nk_http_server`: llhttp for
  parsing on a private libuv I/O loop, with file responses served on the I/O
  thread (NativeKit ADR 0020, proposed pending a spike). Haxeon binds it
  through HXI and polls its events. HashLink's `uv.hdll` then has to share
  NativeKit's libuv or be disabled, so the process links one copy.
- **No BLAKE3.** Beartooth addresses stored bytes by BLAKE3-256
  (`plans/ASSETS.md` AS-D3). Bind the official C implementation, with its
  SIMD paths, through HXI: one-shot and streaming hashing, checked against
  the official test vectors.
- **Simplify NativeKit shader reflection.** Upstream `bare_json`, declared
  uniform layout, and live shader replacement are tracked in
  [docs/design/APP_PLATFORM_CLEANUP.md](docs/design/APP_PLATFORM_CLEANUP.md)
  step 7. Writing shaders in Haxeon itself is deferred to
  [docs/design/SHADERS.md](docs/design/SHADERS.md).

## Compiler follow-ups

Open items from the architecture plan's typer and service steps
(`docs/reports/2026-11-architecture-review.md`, phases 2 and 3).

- **Reachability: the rest of a liveness flip.** Each function's liveness after the dispatch walk and the prune's walk is a value
  of the session's database (`IrLiveness`), the prune and the dispatch walk's readers keep what they made while no function's
  liveness changed, and the steps after the prune that read every function hold when a function that gives them nothing (an inert
  summary, `IrWalkMemo.inertWhen`) is made live or dead
  ([docs/design/REACHABILITY_WALK.md](docs/design/REACHABILITY_WALK.md#steps-after-the-prune-a-flip-costs-only-the-steps-it-gives-something-to)).
  The frontend verifier's prepared program holds across such a flip too: it forgets the functions that left and prepares only
  those that joined (`IrVerifyFunctions`). Walks that look up functions by name (`scalar-closure-choice`, `enum-dispatch-dropped`)
  record the names they checked (`IrWalkMemo.presence`) so they also hold across unrelated inert flips. Left: `inliner-components`
  (whose result is position-indexed and whose caller's call edges change on any reachability flip anyway), and a method made live or
  dead, which changes its class's entry and so the tables every step reads. Nimony's
  DCE writes one live set per module (`doc/internals/ic.md` there). The redo of the early prune still needs each helper recorded
  with what it serves (`docs/design/WARM_REBUILD_REUSE.md`).
- **A persistent standard-library cache (low value for now).** Nimony builds
  its standard library once per compiler build and options key and shares it
  between builds. Haxeon loads only the standard-library modules a program
  reaches, so a small program's compile is already short: a program using
  `Map`, `StringBuf`, `haxe.Json`, `StringTools`, `Reflect` and `Date`
  compiles in about 0.1 s in the worker, against about 1 s for the whole
  `haxeon build`. Measure the standard library's share of a large program
  (the self-compile, the app) before planning it. The cacheable layer would be
  the typed or early IR of standard-library functions (passes, pruning and
  specializations depend on the program), once the typer runs on the query
  engine and memos own their outputs (ADR 0003 decisions 11 and 14).

- **Follow-ups from completed 2026-12-13 milestones:**
  - *Generic code typed once (plan step 2.7, done):* measure typing allocation on the UI showcase.
  - *Share compile-server session with LSP (every typed feature done
    2026-12-16):* the language server's background, pulled and workspace
    diagnostics (`CompilerServerProtocol.Analyze`) and every request that reads
    the typed program (`Query`: one file's typing, and references,
    implementations, rename, workspace symbols, call and type hierarchies, type
    definitions) run in the warm session `haxeon check` keeps
    (`editor.lsp.CheckSessions`), found through `<build>/.haxeon/check-session.json`
    (never started by the editor), with unsaved buffers as overlays the session
    drops after each request (`CompilerSession.withOverlays`) and semantic models
    made on demand for the modules a query reads
    (`compiler.semantic.EditorModels`); a package that requires its
    documentation gets its E1032 from the session too (ADR 0003 decision 9, fifth
    step). The queries of the program index every body of the
    program's own modules in the session's models; after an overlaid request a
    model is kept while its module's text, typing and every name it read are
    unchanged, so only the modules a buffer changed or moved a read of are
    indexed again (and only the overlaid ones lexed again). The editor's own
    compiler is given the workspace only when it answers a request no session
    serves (`editor.lsp.EditorSources`, `LspProtocol.localService`), and the
    syntax-only features read the document's text alone
    (`compiler.service.SyntaxFeatures`), so while a session serves it loads and
    analyses nothing. The `LanguageService` itself, with its compiler and any
    build or base cache it loads, is made on that first answer too
    (`LspProtocol.makeService`). Measure memory and latency with an editor and a
    check open on `app`.

### Structure after the memory work

Design debt and levers left once the peak work lands:

- **Ownership by lifetime instead of one-shot switches (done).** What only a
  next build reads is in `SessionScope` (stage memos, HashLink function
  queries, published objects, owner specializations, the pipeline snapshot and
  its stored form, the stored HLC/Wasm units, the pipeline inputs, type uses, registration, parallel-safety, retention, assembly
  snapshot, and program-units caches). A build reaches it only as
  `CompilationContext.session`, null without a session, so a one-shot build
  never writes it and the release hooks for it are gone;
  `context.options.keepSession` is read once, where the context is made. The
  scope also holds the HashLink backend's kept function indices, the unit IR
  facts the prune and retention read, the stored purity nodes
  (`ProgramPurity.update` takes them, null without a session) and the
  reachability walks. Each module's session-only part (declaration type
  digests, inferred signatures, body references, structures, canonical scope,
  static extension key, dependency resolution reads, and lazily allocated
  unindexed bodies) lives in `ModuleSessionRecord` on the module, written only
  through `SessionScope.moduleRecord`, so it is copied and rolled back with the
  module and a one-shot module has none. `releaseFrontendRecords` drops only
  the build-scoped data every build makes as it goes (declaration facts,
  purity, dependencies, key path uses, loaded text, canonical constructors and
  generated-function lists). The inliner memoizes and publishes its forms only
  when it has the session's stage memos (`IrInliner.run`), so no IR stage reads
  the switch; what it published is a written value of the session's database
  (`IrInlineQueries.runs`), undone with a build that is not taken.
- **The rest of the side caches as written values (ADR 0003 decisions 11 and
  14).** The inliner's published run and `SessionScope`'s plain values
  (pipeline snapshot, pipeline inputs, type uses, registration, parallel
  safety, retention, reachability, the HashLink function indices, the
  assembly snapshot, program units) are values of `WrittenQueryKind`s on the
  session's database, written in the build's transaction, so a build not taken
  leaves the last one's without a copy per state: every copy of a state shares
  the one `SessionScope`, and a build that fails or is dropped (a validation,
  a REPL expression) undoes its writes as it ends (`SessionState.undoUntaken`).
  The IR stages' warm caches that kept a last input under a
  `QueryDatabase.rollbacks` guard (each stage run's state, the liveness each
  walk published, and the whole-program steps' caches on `IrStageMemos`) are
  written values that name memos (`WrittenQueryKind`, `namesMemos`): undoing a
  write leaves none, a rollback that drops memos empties them, and a build that
  changes one in place says so (`changeInPlace`), so a build not taken leaves
  the last taken build's or none. The inliner's layout keeps the drop counts
  of the forms' and callees' kinds (`ComputedQueryKind.rollbackDrops`). The
  program purity is a written value changed in place
  (`SessionState.updatingPurity`): a `--check-reuse` build after a REPL
  expression infers it anew (`WarmRebuildReuseMain`). The HashLink lowering's
  fact marks keep the last run's inputs as a written value that names memos
  (`HlFunctionQueries.lastLowering`), and what the builds saw of the lowering
  facts is one too (`SessionScope.loweringChanges`), so the database's count of
  rollbacks is gone.
- **Frontend dependency tracking on the query database (ADR 0003 decisions 1,
  11 and 14).** Landed: the unit check's position (`DeclarationFacts.UnitCheck`:
  its point in the facts' change log, its modules, the units it found changed)
  is a written value (`SessionScope.unitCheck`), undone with the records it
  vouches for instead of copied with every candidate state; a recorded kind
  keeps its results' store bookkeeping (`RecordedQueryKind.writtenAt`,
  `storedSince`), marked on write and on undo, so a segment written after a
  rollback holds the records the state returned to; a rollback that undoes a
  result starts its revision before undoing. Who read what (the per-module
  `ReadFilter` and the exact unit-to-unit edges) is an index the recorded kind
  keeps with its results (`RecordedQueryKind.readersOf`), added to by `write`
  and a load and never forgotten, so an undo leaves it right. The facts' change
  log is on revisions (`DeclarationFacts.changePoint`, `changesSince`): a point
  is the revision under way, and a change logged after it in that revision
  starts a revision first, so "changed in this build" compares with
  `buildRevision`; the unit check and `ProgramPurity` take their points so. `ProgramPurity` keeps
  its own `ReadFilter`: its nodes are not results of a database kind. The
  modules' prints are a persisted written kind beside the facts
  (`DeclarationFacts.prints`, QUERY_ENGINE.md step 3d): set in the build's
  transaction, undone with a build not taken (a module whose prints a rollback
  restored is printed again, `ModulePrintTables.stale`), stored by module
  (`WrittenQueryKind.persistAs`, store format 61); naming a type reads its
  kind (`FactAspect.TypeKind`), which replaced the partial-read rule. Canonical
  forms (`CanonicalModule`, `SessionState.canonicalModules`) and derived module
  prints (`ModulePrintTables.derived`) are now `ComputedQueryKind`s on
  `QueryDatabase` (M4c done; `ModuleState`'s 12 mutable `canonical*` fields and
  `ModulePrintTables.applied` are removed).
- **Target-free IR and structured helper identities (ADR 0003 M2, core complete).**
  `IrGenerator` is target-free (`IrTargetLowering` + `IrVerifier.verifyTargetFree`),
  all representation passes are query-engine summaries + local rewrites, Wasm
  module builders consume lowered target IR (`WasmLinearTargetIr` / `WasmGcTargetIr`,
  including early `IrEntryPrune`), helper families declare structured `IrFunctionKind`
  (including `ScalarArguments(original, declaration)`, `OptionalScalar(original, declaration)`,
  and `FreshArguments(original)` so typed dispatch tables and the inliner read declarations
  instead of parsing entry names) / `IrObject` roles (`boxedValue`, `inlineEnum`,
  `optionalComponents`, `nullableResult`) / `IrEnum.declaration`, and `IrSymbol` precomputes
  `IrIntrinsic`, `IrCallRequest` (including optional-field place methods, enum tag adapters,
  inline enum boundaries, Dynamic enum dispatchers), and `FLAG_*` bits once on interning.
  Remaining small follow-ups:
  - `IrTargetLowering` (~0.4% instructions on the HL self-compile) already fuses into
    the cold-run per-function window (`IrStageList.runColdFused`) with `optional-field-places`
    and `constant-branches`, so keeping it separate preserves `IrVerifier.verifyTargetFree`
    without extra pass overhead.
  - Inline-enum eligibility memo check still runs each warm build (escape-adapter
    derivation and word-native scanning are now cached on `IrInlineEnumSetup`).
  - Optional-field place resolution still runs before the storage stage because passes
    between them read the slots/helpers.
- **Finish integer identities** (ADR 0003 M3,
  [INTEGER_IDENTITIES.md](docs/design/INTEGER_IDENTITIES.md)): hot IR passes,
  `IrSymbol` unification (`SymbolTable`), `IrBuilder` symbol caching, binding
  ids (declaration numbers, `TypedLocal`), walk/prune results and entry-prune
  initializer trims (`SymbolMap<Bool>`), `IrObjectTable` / `IrFunctionIndex` /
  `SymbolMap` migration across 52 IR files (`Map<String, IrObject|IrFunction>`
  cut from 154 to 11, zero `Map<String, IrFunction>` left) and all 14 backend
  files (`Map<String, IrObject|IrFunction|IrEnum>` 30 → 0), `IrTypeIds.symbolId` (covering `Obj`,
  `Enum`, `EnumTag`, `Virtual`, `Abstract`, and `Structure`) with `SymbolId`
  lookups in `IrVerifier` and `IrProgramIndex.isObjectSubtypeById`,
  `DeclarationFacts` owner-`SymbolId` member lookups, and hot typer
  `DeclarationTable` / `MemberAccess` callers (`ExpressionTyper`,
  `StatementTyper`, `ConversionResolver`, `StaticExtensions`, `NullSafety`,
  `TypingContext.lexicalOwnerSymbol`), and carrying `SymbolId` directly on the
  6 named `IrType` constructors (`Enum`, `EnumTag`, `Obj`, `Abstract`,
  `Virtual`, `Structure`, with `IrTypeMap` integer hashing, `IrTypeIdentity`
  integer equality, and text-only wire codecs) are done.
- **Cached compilation units** (ADR 0005, Steps 1–5 landed): class-body typing,
  memoized IR passes, HL lowering/relocation, and `DigestStore` are parallelized;
  `.hxcu` `CompilationUnitArtifact`, deterministic `CompilationUnitCodec`,
  content-addressed `CompilationUnitCache` (with bounded `prune` eviction and
  `HAXEON_UNIT_CACHE_READONLY` read-through layers), `stdlib` unit capture/reuse,
  multi-package `--package-root`/`--dependency-root` discovery, `--compile-unit`
  standalone unit compilation, `ArtifactKind.CompilationUnit` per-unit DAG
  actions in `BuildPlanner`/`PlanLowerer`/`WorkspaceBuild` (with parallel
  execution and workspace deduplication), `HAXEON_UNIT_CACHE` + `actions/cache@v4`
  in CI, zero-bundle multi-segment independent `.hxcu` merging
  (`QueryDatabase.load` + `IrFunctionTable` per-segment base offsets +
  `CompilationUnitLoader.loadMultiUnitSeed`), and round-trip/reuse/DAG tests
  are all landed.
- **Language-service latency.** The perf guard benchmarks compile-server
  edits (`scripts/perf-guard.py`, incremental part); language-service
  rebuilds (latency, memory) are not benchmarked.
- **Null safety: maximum by default across Haxeon.** (Core rollout complete.)
  1. `"strict-threaded"` in `haxeon.toml`, `?.` safe navigation, `@:escaping`
     closure checking, constructorless-class `warn` reporting, constructorless
     `struct` init handling, per-package `CompilerInputs.ownPaths` scoping,
     strict null safety on all `packages/*`, `stdlib/std/*` (205 host /
     160 wasm32 modules clean; `haxeon doc --standard-library` checks `std`
     strictly on both host and wasm32 in `test-package-modules.sh`), and 100%
     of `src/` (`compiler/*`, `build/*`, `cli/*`, `editor/*`, `profiler/*`,
     `project/*`, and top-level mains; only `IrBodyColumns` excluded),
     module-level function checking, and flipping
     `PackageManifest`'s default `nullSafety` from `Off` to `Strict` (keeping
     `off` / `warn` as explicit opt-outs and legacy Haxelib/program manifests
     `Off`) are all landed.
  2. `IrNonNullFields` and `IrNonNullFacts` prove non-null instance fields,
     static fields (`GlobalGet`/`GlobalSet`), direct-call arguments, concrete
     method arguments (handling virtual overrides, dynamic receivers, and
     by-name reflection), direct-call returns (feeding back into fields and
     arguments), guaranteed-non-null `haxeon_runtime` natives
     (`IrSymbol.FLAG_NON_NULL_RETURN`), `CallClosure` receivers, `$reference:same`
     / `__string_equal` / negated null tests, multi-block constructor
     must-analysis (`constructorInitOf`), non-escaping self-field reads, and
     non-`Catch` flow inside `try`-bearing functions (cutting self-compile HL
     `NullCheck`s from 71,711 to 50,704, -29.3%; `HAXEON_IR_NONNULL_STATS=1`
     reports 5,521/11,169 ref fields, 1,550/1,633 ref globals, 5,928 returns,
     4,324 args).
  3. **Sound non-null IR (ADR 0041, long-term clean direction).** Carry
     non-nullability from the frontend into IR declarations/types instead of
     erasing `T` vs `Null<T>` and rediscovering it via whole-program heuristics.
     Enforce soundness once at untrusted boundaries:
     - Done: Stage 2 boundaries (`Array.resize` / `new Array(length)` per ADR 0030,
       out-of-bounds index writes per ADR 0031, `Type.createEmptyInstance` on
       strict classes, `IrObjectField.nonNull` + `Reflect.setField`/`deleteField`
       guards, `Dynamic`/`SafeCast` -> non-nullable reference checks, and
       legacy-to-strict call/field-write boundary checks), Stage 3 (`IrObjectField.nonNull`,
       `IrStaticField.nonNull`, and `IrBody.nonNullMask` for strict returns/args
       in `IrNonNullFields`, `IrVerifier` declaration assertions, and
       `$optional-reflect-native:` wrapper handling so heuristic `fieldInits`
       stacks with declared non-nullability: `fields=7,549/13,260`,
       `globals=1,637/1,691`, `returns=6,514`, `args=6,137`, `-207.2 KB` on the
       self-hosted `.hl`), plus `Array<T>` element non-nullability
       (`IrBody.NON_NULL_ELEMENT` on strict `ArrayGet` rows → `IrNonNullFacts`,
       cutting self-compile HL `NullCheck`s from `43,108` to `36,094`, -16.3%,
       -13,770 HL instructions, -34.5 KB).
     - Left: Stage 4 (post-ADR 0006) toggle retirement below. Keep
       `IrNonNullFacts` for `Null<T>` flow narrowing.
  4. **Retire the `nullSafety` toggle (Dart 3 / Kotlin / Swift model).** `Loose`
     mode (along with `FlowFacts.callCleared` / `resolveAcrossCalls`) is now
     retired (legacy `@:nullSafety` / `@:nullSafety(Loose)` / `--macro nullSafety`
     upgrades to `Strict`), strict null safety is now the universal compiler
     default (`NullSafety.hx` / `CompileOptions.hx`), all 1,353 `@:nullSafety(Strict)`
     annotations are removed from `src/` and `lib/portable/`, and redundant
     `"nullSafety": "strict"` entries are removed from `packages/*` and
     `templates/*`. Left (post-ADR 0006, once stock-Haxe Stage 1 bootstrap is
     dropped): retire `"nullSafety"` / `warn` from manifests, keeping only the
     single legacy-compat `off` mode for Haxelib packages with boundary null
     checks.
- **Decompose remaining large compiler files.** `IrGenerator.hx` (~1,275 lines)
  and `BodyTyper.hx` (~4,300 lines) are the main remaining decomposition candidates
  (directory layout cleanup is done: zero file-less roots remain in `src/`).
- **Plain `Compiler` builds non-live by default (done).** `Compiler.livePatching`
  now defaults to `false` (matching `CompilerRequest.live`); resuming from
  `identityState` enables it automatically, and live-patching callers opt in
  explicitly.

### Generated code optimizations

Semantic and whole-program optimizations go in the IR (every backend gains, the
IR has Haxe's types, nullability, purity and the class hierarchy, and the cost
is paid at compile time, not at every start); machine-level ones in the fork's
JIT. Heavier passes run in release builds only, written on IR bodies.

- **First: measure.** A generated-code benchmark set in CI, and
  `IrOpportunityCensus` over real programs (the compiler, the apps), to rank
  the passes below by counts rather than by guess.
- **IR, landed:** devirtualization through the class hierarchy and closed-world
  monomorphic interfaces (`IrDevirtualization`, with warm-rebuild dependency
  facts), GVN (`IrGvn`) + LICM (`IrLicm`) + bounds-check elimination
  (`IrBoundsCheckElimination`), interprocedural escape summaries + read-slot
  cloning (`IrArgEscapeSummary`, `IrFreshArgumentClones`, `IrEscapeSroa`), and
  sparse conditional constant propagation (`IrSccp`).
- **JIT and VM:** keeping values in machine registers across operations; fused
  or unchecked opcodes that let IR proofs pay (bounds checks on plain
  `Int`/`Float` arrays, fused on ARM64); a profile-guided tier only much later.

### Known differences from Haxe still open

The Haxe code Haxeon rejects or runs differently is listed in
[LANGUAGE_SUPPORT.md](docs/reference/LANGUAGE_SUPPORT.md#not-yet-supported).

- **Enum constructors resolved through a generic's expected type (documented & pinned).**
  Documented in [LANGUAGE_SUPPORT.md](docs/reference/LANGUAGE_SUPPORT.md) as a deliberate
  Haxeon improvement and pinned by `tests/programs/enum-expected-generic.hx`.
- **Import order still decides a bare value name.** With no expected type,
  `var x = Set;` is whichever import comes last gives (`Op.Set` or
  `Ins.Set`), in Haxeon as in Haxe, so sorting imports can change behaviour.
  Types already have an order-independent rule (the most specific import
  wins, a tie is `E1029`); extend it to imported enum constructors and enum
  abstract values: two imports at the same rank giving one bare name, with
  no expected type to choose, is `E1029` at the use. Rejects code stock Haxe
  accepts, so it needs a decision; check the frozen perf inputs against it.
- **`haxe.io.Bytes.ofData` and `fastGet`.** Both take Haxe's `BytesData`,
  which Haxeon has no type for (`getData` returns the raw `hl.Bytes`). On
  HashLink it is an object holding the pointer and the length; here it would
  also have to keep the Bytes that owns the memory alive. Needs a decision on
  the type and on `getData`'s result.
- **Type names Haxe keeps and Haxeon's types drop.** A missing-member error
  spells a function type without its argument names (`Int -> Int`; Haxe:
  `(a : Int) -> Int` when the type has them) and a typedef'd structure by its
  fields instead of its name (`Point`): `TFunction` carries no argument names
  and a typedef resolves to its structure. Needs a decision on carrying
  display names in `CompilerType`.
- **Maps.** Enum keys iterate in insertion order where Haxe on HashLink
  prints them in declaration order.
- **A failed bounds check reports the wrong line on HashLink (VM limitation):** an uncaught
  out-of-range read is reported at the function's `return`, where the C
  backend reports the access. Root cause is in the HashLink submodule
  (`vendor/hashlink/src/jit_x86_64.c:1119`, `OJitArrayGet`): every array bounds
  check in a function jumps to a single shared cold out-of-bounds stub emitted
  past the last bytecode op's PC, so `hl_module_resolve_pos` maps the stub PC
  to the function's final op. Fixing it requires per-op OOB stubs or a PC-to-line
  override in `vendor/hashlink`.
- **Anonymous structure field order** differs between a stock-built and a
  Haxeon-built program (watch-event JSON: alphabetical against declaration
  order). Haxe leaves it unspecified; decide what Haxeon guarantees and match
  stock HashLink where users see it (`haxe.Json`).
- **A class, interface or `Dynamic` value where a structure is expected.**
  `var o:{} = new Thing();`, `var p:{x:Int} = thing;` and
  `var m:{function f():Int;} = thing;` are `E1002`; Haxe accepts all three,
  and a write through `p` reaches the object. A structure is lowered as a
  class of its own, so a rule in `TypeRelations.isAssignable` alone would read
  another class's field slots (on Wasm GC the cast traps), and copying into a
  record (tried in `c618c16d8`, reverted) breaks identity and loses writes.
  It is slice 4 of [STRUCTURE_VALUES.md](docs/design/STRUCTURE_VALUES.md),
  now unblocked (slices 2a `IrType.Structure` and 2b `StructGet`/`StructSet`
  guards are landed). Haxe's rules there, checked with `--interp`: a method fits
  `{function f():Int;}` but not `{f:()->Int}`; `final y` fits
  `{final y:Int;}` but not `{y:Int}`; a `(get,never)` property fits only a
  structure field with the same access; a var fits `{var x(default,null):Int;}`;
  private and missing fields, enums and abstracts are rejected; `Dynamic` to a
  structure is an alias, not a copy.
- **A function returning a value where `Int->Void` is expected.** Haxe
  accepts it and drops the result; Haxeon rejects it. Decide whether that
  stays with `Void` as the unit type ([ERROR_MODEL.md](docs/design/ERROR_MODEL.md))
  or follows Haxe.

## Generated code, HashLink and Wasm (haxeon-e4's lane)

Planned in this order unless noted. Timings so far were taken on a loaded
machine; re-measure on a quiet one before acting on a ratio.

- **Drop the shared host heap once the web uses wasm-gc.** On the web,
  NativeKit's Emscripten host and Haxeon's `wasm32` guest share one linear
  memory, so the host's `malloc` is replaced by dlmalloc confined to a fixed
  arena below the guest heap (`vendor/nativekit/docs/wasm-host-memory.md`,
  `NativeKit::wasm_host_allocator`, `NK_WASM_HOST_HEAP_LIMIT`). With
  `wasm-gc` the guest's objects live in the engine's heap, so the host can
  have linear memory to itself with Emscripten's own allocator, and the arena,
  its limit and the adapter can go. Before that, check what still needs a
  byte region both sides address (buffers passed by pointer, audio worklet
  memory) and give those explicit shared buffers.
- **HashLink string maps stop a key at NUL.** `hl_hash_gen` and the key
  comparison in `vendor/hashlink/src/std/obj.c` read a NUL-terminated string,
  so `"a\0x"` and `"a\0y"` are one key in stock Haxe's `StringMap`. Haxeon
  rejects NUL in a String, so only code built by stock Haxe (the compiler,
  tools) can hit it: never put NUL in a map key there.
- **Reads by name through `Dynamic` and erased generic owners** in
  `benchmarks/structure-access`: `IrSccp` `CONST_STRING` / `__string_equal`
  folding + 1-input `Phi` simplification, `StringMethods.hasField`, `HlLower`
  constant-name `__reflect_field` → typed fused `ODynGet` (`I32`/`F64`/`Bool`),
  and inline `ArrayHeader.elementType == Dyn` `OGetArray` for `__array_get_any`
  cut `dynamic` from `74.54 ns` to `14.61 ns` (vs `27.78 ns` stock — 1.90×
  faster than stock, 5.10× faster than before) and `erased owner` from
  `13.26 ns` to `9.29 ns` (vs `6.65 ns` stock); plain class and structure reads
  remain `1.41 / 0.79 ns` vs `1.29 / 6.63 ns` stock.
- **`IrClassTypeTests.CLASS_ID` / `__object_class_id` stays a call**, separate
  from the unguarded `IrOpcode.ClassId`: it takes any `Dyn` value and returns
  `-1` for null, primitives and closures.
- **Candidate HL fork opcodes (measure first):** fused `OIsExactType` (replaces
  4-op `OJNull` + `OGetType` + `OType` + `OJEq` on every exact-type guard), and
  fused bounds-checked array/span reads (`OGetArrayChecked` / `OSpanGet`).
- **Code size, smaller items:** shorter anonymous-structure names and a
  size-aware inlining budget.
- **The HashLink fork carries fixes upstream lacks:** a block that jumps to
  its own start is a loop (`696b2c1`), catch slots (`56f9452`), referenced
  registers in one stack home (`e289d5c`; upstream loses a callee's write
  through a reference in a try) and trap-region validation (`621c7ed`).
  Offer them upstream as patches, so merges stay easy. Waiting on the user's
  go-ahead, since it is outward-facing.

Held until other lanes finish: architecture plan §13 steps 4 (needs the
typer's drain order) and 5 (live pruning).

### Compiler speed

- **Optional scalar arguments through `$dispatch` (parked).** Calling a statically
  known target's flag-plus-value specialization removes most Bool box requests
  (1,265K to 329K on the self-compile) but saves no allocation, since small Ints
  and Bools already use the VM's shared boxes, and it cost +1.4% instructions:
  each specialization copies the whole method body while the boxed original stays
  for the vtable. The census put these boxes at about 0.33% of JIT time. If taken
  up again: make the boxed original a small adapter over the split body instead of
  cloning large bodies, and find the downstream cost with a symbolized profile first.

- **Live-mode server memory.** On the app template, the live server settles
  about 5% above `tests/perf/live-baseline.json` and still grows per edit. A
  heap diff between builds 4 and 12 shows about 67 IR functions with their
  bodies kept per build (held from the stage memos or the inline cache:
  `IrStageEntry.output`, `InlineMemo`, `IrLineageCell.fn`) and two large
  pointer-free blocks of unknown owner; the three retractable publications copy
  the type registry, object and inline caches and the assembler state instead
  of sharing them. The baseline predates recorded reads (`540848a15`): measure
  it before and after that commit before raising it. Sharing the publications'
  unchanged tables copy-on-write (forked maps and symbol pools, reused writer
  segments) was tried and set aside: it cut the self-compile server's live data
  by only about 4 MB and cost body edits about 7% of their instructions, since
  every lookup went through the fork. Paused behind signature-edit latency; if
  taken up again, share at publication granularity with no cost on the build's
  own lookups.
- **Edit-replay server memory, what is left.** The rise per edit was the
  process-wide table of source files, not the session or `IrSymbol`: spans name
  a file by a process-wide id (`SourceSpan`), so the table kept the text and
  bytes of every version of every edited file, and a session that started over
  kept the whole previous program's. A taken build now releases the text of the
  module sources no state it can return to holds, and a reset its compiler's
  (`Compiler.retireSources`); the slot, path, lines and declarations stay for
  the spans that still name them. On an 8-edit replay of the self-compile
  (census after each build, one IR thread) live data after edits 1 to 8 went
  from 1255 to 1333 MB to flat (1248 to 1244 MB); with `--check-reuse` resident
  memory after edit 7 went from 3.8 to 2.6 GB. Left over:
  - Resident memory is mostly pages the collector keeps mapped: about 2.4 GB
    for 1.25 GB live, and with `--check-reuse`, whose builds peak at 4.4 GB,
    2.5 to 3.0 GB. Measure resident memory against the census, not alone.
  - A retired version keeps its line table and declarations, about 8 KB a
    file: a session that starts over leaves about 7 MB for the self-compile.
  - A failed build leaves what it wrote to the stage memos (36 MB on the
    self-compile) until the next build rolls the database back.
- **Signature edits.** perf-guard's signature edit retypes about 1,350
  functions, the callers of the edited constructor, which all change; the
  inliner now redoes only those (958 functions). Most of what is left is per
  changed function: typing, IR generation, the assembly stages, lowering. The
  collections are a small part (about 4% of its instructions). The edit adds
  a function (the constructor's nullable-scalar adapter), so the dense
  function, string and type indices after it move and about 2,800 functions
  are relinked and encoded again, against fresh tables (see "A new constant,
  global or function relinks the functions after it" in WARM_REBUILD_REUSE.md,
  which says why this stays). Per function, load/store forwarding's field
  dataflow is the inliner's largest part.
- **What a body edit still does over the whole program.** perf-guard's
  generated body edit costs about 148K instructions per unit
  (`generated_body_edit_per_unit_instructions`). The module validator
  hashed every source snapshot each build: its marks were an identity table
  over `Bytes`, which never found a key (see "Identity tables over `Bytes`"
  below). The snapshots also walked every debug location of every function.
  Fixing both took the slope from 298K to 205K a unit. A profile of the
  edit at 1,200 against 300 units (perf record on the compile thread,
  median builds) put the rest, about 181M instructions, here:
  - **Program index tables, about 18%: done.** A body edit made the
    object tables five times (by name; by id, subclasses and implementors
    besides) and the enum table once, each a fresh index over a new array.
    The objects were not made again: every stage is handed last build's
    object for every declaration nothing changed. The 34 stdlib objects
    (iterators, `Input`/`Output`, `TypeDescriptor`, `RuntimeError`, ...)
    that differ between two stages of one build are changed on purpose,
    most by the entry prune, which drops their unreached methods. The
    index's class and enum tables are now made
    from a copy of their elements and the session keeps those its last
    build used (`IrIndexTablesKept`), so an index over the same elements
    takes them; `keepFacts` hands them on to a stage's new program. The
    slope went from 205K to 167K a unit (the 1,200-unit body edit 296M to
    250M, the 300-unit one 111M to 100M). The heap census puts the kept
    tables at about 2 MB on the 1,200-unit program; the session's live
    data after the edits moved within its run-to-run noise.
  - **Placing the build's anchors afresh, about 5%: done.** A build's
    `SourceAnchors` now starts from the last successful build's
    (`HashLinkBackendSession.placedSources`). It shares the tables'
    chunks copy-on-write and places again only the anchors of changed
    files and those the history placed. With the verifier below, the
    slope went from 168,834 to 154,229 instructions a unit, the 1,200-unit
    body edit from 253.0M to 235.8M and the 300-unit one from 101.1M to
    97.0M. The frozen self-compile's body edit (release mode, no source
    snapshots) moved within noise (299.4M, 300.8M). `attachSourceSnapshots`
    now also keeps incremental `HlFunction.snapshotAnchors()` reference
    counts (`HashLinkBackendSession.snapshotCache`) across non-manifest warm
    builds instead of walking every function's anchors.
  - **The stage driver and the stages' `prepare`/`finish`.** Measured on
    the 1,200-unit body edit (instrumented driver): every per-function
    stage takes the fast path with one changed function, and each run
    still costs 0.1 to 3 ms. The verifier was the largest. It now gets
    the changed positions (`IrStageRun`) and updates its kept program from
    those alone (`IrVerifyFunctions.planChanged`).
  - **Change lists across the stage lists: done.** The driver compared
    every input position with the last run's whenever the stage before
    gave no change list, about 16 times a body edit. The list now names
    the run that produced the functions (`IrStageChanges.producer`, a run
    number every run records as received, fast or not), so the first warm
    build after a cold one is told too. The start of the assembly is a
    producer (`IrStageMemos.startBuild`), so is every pass whose `finish`
    keeps the places of its functions (`IrFunctionPass.keepsPlaces`, wider
    than `appendsOnly`, which also promises the tables), and the changes
    cross the stages that declare they keep those places
    (`IrStageHooks.placesKept`: encode-bodies, the walks, class ids, the
    object reflection, `reflection-casts` before `generatedStart`, ...)
    and a per-function stage's `done`. `--check-reuse` compares the places
    after each. The scalar choices (`IrScalarArguments`,
    `IrScalarClosures`, `IrOptionalScalarFlow`, `IrNullableScalarFlow`)
    settle their walk from the changed positions (`IrWalkMemo.settle`
    given the `IrStageRun`), a `finish` that keeps the places is not
    compared before its appended suffix, and the optional scalar flow's
    `finish` walks its candidates, not every function. The slope went
    from 154,962 to about 148K instructions a unit (147,752 and 147,951
    in two runs), the 1,200-unit body edit from 236.2M to 227.8M, the
    300-unit one from 96.7M to 94.7M and the frozen self-compile's from
    299.0M to 291M-294M. Left, about 3% of the 1,200-unit edit (perf on
    the compile thread):
    - the scans after the stages that give no change list (done):
      `IrEnumDynamicDispatch.finish`, `IrTagEscapesPass`, `IrEntryPrune`,
      `IrInliner`, `IrEnumTagLoweringPass.finish` (adapters, dropped tag
      equalities), the typed and interface dispatch entries, the inline enum
      lowering, the runtime surface and the value array rewrite now consume
      and emit `IrStageChanges` on warm runs (via
      `IrFunctionPass.finishRun`/`finishChanged` and
      `IrStage.withChanges`/`IrAssemblyStage.withChanges`). The dispatch
      entries are set among the functions: their stages pass the changes
      through and add each place either build set differently
      (`IrStageChanges.overlaid`, last build's places in
      `IrStageMemos.stageOverlays`). A stage that made its entries or its
      output this build does not vouch for them (the stage list may settle
      them after it), so the first warm build after a cold one still
      compares those functions in full. Not measured yet on the 1,200-unit
      edit;
    - the output copy (`copyFrom`, one pass over the list, 0.7%) of each
      stage that rewrote the changed function;
    - per-pass whole-program steps, 0.1 to 0.5% each:
      `IrEnumDynamicDispatch` (`prepare` and `finish`), `IrOverrideBridges`,
      `IrEnumTagLowering.prepare`, `IrStaticNullChecks.prepare`,
      `IrOptionalScalarFlow.prepare`, `IrTagEscapesPass`,
      `IrPreInlineFinalize`, and `IrDevirtualization` (lazy `implementorsOf`)
      now use `prepareRun`/`finishRun` changed positions on warm edits.
      `IrScalarArguments` and `IrNullableScalarFlow` now say what their
      `finish` appends (`IrFunctionPass.finishAppends`/`finishAppended`)
      and the driver appends it to the output the run wrote (its
      `copyFrom` buffer), or to a `copyFrom` of its input when it wrote
      none, so neither copies the list any more. On a warm build with the
      same choice, objects, candidate versions and requests, the scalar
      ABI's clones are last build's list (`scalarArgumentsFinishCache`,
      like `nullableScalarFlowFinishCache`) with their derived memos held,
      not published one by one. The walk tables' `holds` was left as it
      is: it is O(1) when the stages share the snapshot (`IrWalkTables.of`)
      and otherwise compares by identity entry by entry. An O(1) path
      across snapshots would share one that `holds` finds equal but
      `digest` can still tell apart.
  - **Typing and semantic assembly**, about 19M and 15M of the difference.
  - The first edit after a cold build also rebuilds `DeclarationFacts`'s
    read filters once. That build is not in the median.
- **Identity tables over `Bytes` never find a key on HashLink (done, `3d46b1be8`).**
  `__identity_hash` in `native/runtime/collector.c` now unwraps non-object
  HashLink boxes (`HBYTES`, `HTYPE`, `HABSTRACT`, `HREF`) and hashes the
  pointer they hold, verified by `tests/programs/object-map-identity-table.hx`.
- **The body edit outside IR assembly:** IR generation, the ABI description,
  generated helpers and the encode. Purity inference is per function already:
  each node keeps the facts its walk read, so a body edit walks the edited
  function alone and settles the fixpoint only where its dependencies moved
  (`PurityWarmEditMain` counts it). Its store now takes only the modules
  whose nodes changed, not every module's nodes rebuilt and sorted each build
  (body edit -3.5% of its instructions, generated body edit per unit -6%).
- **The small project's VM build allocates about 5% more** than its baseline
  (`vm_build_allocated_bytes` 75.6 MB; the check is within its tolerance).
  Investigated: the null-safety checker's share is fixed (it re-derived each
  type's module path and split every rule's path for every body it typed,
  1.5 MB of the build and 1.3 MB of the check; now once per type). What is
  left is structural: `Map` lowers to `std.collections.HashMap` since the
  native map ABI was retired (992f7ba1d, 58cbc9d5a), and the small project's
  four map instantiations compile all 25 methods each (about 100 functions;
  typed functions 376 -> 490), as builtin methods are typed by name, not on
  demand. That is +2.5 MB in `typer-generated`, +3.1 MB in `ir-assembly`,
  +1.5 MB in `typing-publication`, +0.9 MB in sections; the UTF-8 strings
  (f87a69905, -5.1 MB) hid most of it until the baseline was refreshed.
  Specializations of generic classes without a base, interface or subclass
  now type only the members their program reaches (`SpecializationMembers`,
  `DEMAND_TYPING.md`): the small project's one-shot build allocates 2.2 MB
  less (127.3 -> 125.2 MB through the driver) and writes 2 KB less bytecode;
  a three-map probe types 252 functions instead of 276. Left: re-measure with
  perf-guard and refresh the baseline. Live builds still type every member
  (their layouts come from declarations), and a program reading fields by a
  computed name keeps every member (the compiler itself).

Historical reference — the 2026-11-18 single-thread self-compile profile
(29 s; now ~9.0 s on multi-core after parallel typing/IR/HL lowering and
`SymbolId`/`IrSymbol` work) was flat: compiler code 48%, string-keyed maps
18.5%, allocation and GC 17.6%, string operations 7%, int-keyed maps 5%,
dynamic casts 3.6%. No caller of hashing or allocation was above 0.5%, so the
allocation work planned in `BindingWalker` and `CallResolver` was dropped
(about 0.3%). By phase: IR passes 39% (inliner 12%), typing 17%, HashLink
lowering 17%, IR generation and SSA 11%, parsing 5.5%.

- **Maps in Haxe (`std.collections.HashMap`, done except `ObjectMap`).**
  `String`, `Int`, and nullary-enum `Map`s lower to `@:generic` `HashMap` and
  the old runtime `__map_*` ABI is gone (leaving only `__walk_*`). `ObjectMap`
  stays on `hl_obj_map` (HL) and a linear scan (Wasm) until there is an
  identity-hash intrinsic.
- **Fewer lookups.** String-map time is spread over about 80 classes; the
  lasting fix is identities as integers instead of names (ADR 0003 M3),
  staged in `docs/design/INTEGER_IDENTITIES.md`.
  Strings now cache their map hash (fork 36197c5), which cut 4%; it is a
  complement, not the fix.
- **IR type ids.** Types get ids, not interned values (payload enum values
  have no identity in Haxeon). Done: one process-wide `IrTypeIds`, lowering
  and reachability edges by the body's ids, server caches
  (`HlSymbolTable`, `HlRequestKeys`) and kept walk records by id, and step
  5's analysis side: provider subjects as types, the type-aware walk's
  provider table, created set and roots by id, escape-reach roots by id,
  `RuntimeAbi` global types kept by id. Left, only if a profile still shows
  hashing declaration types: the declarations themselves by id
  (`IrValue.type`, results, fields, native signatures;
  `docs/design/INTEGER_IDENTITIES.md`, "Types", step 5).
- **Per-function scratch.** Register allocation, SSA liveness, the lowering
  tables, IR building (`IrBuilderScratch`) and the inliner's splices
  (`IrBodyCallExpansion`) keep their storage across functions. What a function
  still allocates is mostly its output; left: a record per debug local and
  phis past the builder's pool of 128.
- **Cached compilation units** are ADR 0005 (parallel typing, IR passes, and
  HL lowering/relocation are landed).

Waiting on the user:

- **Project tools:** packages that provide commands, pinned per project, like
  .NET local tools. Design note: `docs/design/PROJECT_TOOLS.md` (`[commands]`
  in the providing package, `[tools]` in the project, each tool resolved as
  its own graph and locked, restore into a content-addressed cache built on
  `ToolArtifacts`, `haxeon tool run`, no shorthand, no sandbox in v1). Needs
  the user's go-ahead and answers to its open questions before step 1.
