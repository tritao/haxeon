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
  syntax settles, consider extracting [src/compiler/syntax/](src/compiler/syntax/)
  + [src/compiler/formatter/](src/compiler/formatter/) as `haxeon-syntax` (Lexer,
  Parser, AST, Formatter for third-party tools) and [src/project/](src/project/)
  as `haxeon-project` (`haxeon.toml` / `haxeon.lock` parsing and workspace
  resolution), keeping the rest of `src/` internal.
- **Remove the stock-Haxe forks.** Haxeon alone builds `src/` and `lib/portable/`
  ([ADR 0006](docs/adr/0006-haxeon-only-compiler-source.md)), so their `#if haxeon`
  branches are dead code, except in what the VS Code debug adapter compiles
  (listed in [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md#what-src-may-use)).
- **Rename internal `@:hlNative` metadata.** Alias `@:hlNative("haxeon_runtime", ...)` in
  `stdlib/` to a target-neutral name such as `@:runtimeNative` (keeping
  `@:hlNative` as a `--compat=haxe` alias).
- **Project tools (waiting on user go-ahead).** Packages providing per-project
  pinned commands (`.NET` local tools model: `[commands]`, `[tools]`, lockfile
  pinning, content-addressed restore built on `ToolArtifacts`, `haxeon tool run`).
  Design and open questions: [docs/design/PROJECT_TOOLS.md](docs/design/PROJECT_TOOLS.md).

## Compiler

### Architecture & reachability

- **Reachability: remaining liveness-flip & pruning follow-ups.** ADR 0003 §13
  steps 4 (single-pass frontend via `seedRuntimeModules`,
  [docs/design/FRONTEND_RESTART.md](docs/design/FRONTEND_RESTART.md)) and 5
  (live-build pruning with declared host roots,
  [docs/design/LIVE_PRUNING.md](docs/design/LIVE_PRUNING.md) slices 1/3/4, and
  per-method pruning `keepCreatedClassMethods = false`) are landed, along with
  per-function liveness (`IrLiveness`), inert flips (`IrWalkMemo.inertWhen`),
  `IrVerifyFunctions`, presence-tracked walks, key-indexed incremental
  `inliner-components` (inert leaf flips + singleton-preserving caller edge
  flips), and inert dead-to-live method flips in `inline-enum-eligibility`
  ([docs/design/REACHABILITY_WALK.md](docs/design/REACHABILITY_WALK.md#steps-after-the-prune-a-flip-costs-only-the-steps-it-gives-something-to)),
  retiring the plain backend's duplicate reachability walk (`HlPlainBuild.trim` +
  `IrReachability.trimTablesFromProgram`, `LIVE_PRUNING.md` slice 2), demand-driven
  `$value-dynamic-equal` / table-driven Wasm GC `__std_string`,
  `__haxeon_value_type_name`, and dynamic array helpers (`WasmGcDynamicArrays`,
  shared `anyref` reference-array storage + O(1) dense class-id subtree checks,
  `WasmLocalCoalescing` block-local coalescing above `MAX_LOCALS`), and
  demand-driven `IrObjectReflection` (scoped to `createdClasses ∪ interfaceBoxes`
  with inherited-guard chaining across uncreated bases, while `IrValueInterfaceBoxes`
  stays demand-driven right after `entry-prune` to consume pruned method tables and
  feed `assembly.interfaceBoxes`), bidirectional method-liveness flips (both
  dead→live and live→dead) across all 9 post-prune `IrWalkMemo` steps and
  `classIds`/`reflectableObjects` caches (`IrMethodDependency`,
  `IrWalkTables.sameObjectListBesideMethods`), and on-demand IR generation from
  the reachability walk (`IrDemandWalk`, `LIVE_PRUNING.md` slice 5, skipping IR
  body lowering for unreached functions in both one-shot and session/live builds
  with persisted `SessionScope.demandEdges` and O(changed) `DemandIrSnapshot`
  warm-edit reuse). All planned reachability and live-pruning slices are landed.
- **Decompose remaining large compiler files.** *Done:*
  [src/compiler/ir/gen/IrGenerator.hx](src/compiler/ir/gen/IrGenerator.hx)
  (1,370 → 661 lines, extracted `IrTypeLowering.hx` and removed forwarding
  boilerplate) and
  [src/compiler/types/typing/BodyTyper.hx](src/compiler/types/typing/BodyTyper.hx)
  (5,777 → 2,745 lines, extracted `BodySwitchPatterns.hx`, `BodyMemberTyper.hx`,
  `BodyCallTyper.hx`). *Remaining large candidates:*
  [src/compiler/types/typing/ProgramTyper.hx](src/compiler/types/typing/ProgramTyper.hx)
  (~4,681 lines),
  [src/compiler/types/typing/ExpressionTyper.hx](src/compiler/types/typing/ExpressionTyper.hx)
  (~4,680 lines), and
  [src/compiler/ir/gen/IrBodyLowering.hx](src/compiler/ir/gen/IrBodyLowering.hx)
  (~4,380 lines).
- **Retire remaining `nullSafety` manifest toggle (post-ADR 0006).** Strict
  null safety, sound non-null IR Stages 2–3
  ([docs/adr/0041-sound-non-null-ir.md](docs/adr/0041-sound-non-null-ir.md)),
  and retirement of `Loose` and `warn` (`W1003`) modes are landed; manifests
  currently accept `"strict"` (default), `"strict-threaded"`, and legacy
  `"off"` (with boundary null checks). Audited: existing workspaces (including
  Materia's `materia.workspace.toml`) still declare `nullSafety = "strict"` and
  `null-safety-downgrade = true`, `test-null-safety-setting.hx` and
  `NullSafetySettingMain` cover all three modes, and remaining `@:nullSafety(Off)`
  annotations are down to 0 in `src/`, 0 in `packages/ui/` (and all other
  `packages/*/`), and 4 in `stdlib/compat/`. Full manifest-key retirement remains
  gated on workspace cleanup (keeping legacy-compat `off` for Haxelib packages and
  `IrNonNullFacts` for `Null<T>` flow narrowing).

### Incremental compiler

The design and the order are in
[docs/design/COMPILER_FOUNDATIONS.md](docs/design/COMPILER_FOUNDATIONS.md). Next
steps, in order:

- [x] **List what a member edit makes again, and why (gap 2).** Audited in Phase
  3B on the incremental server (`perf-guard.py --only=incremental`,
  `edit cost body edit` vs `edit cost method edit` adding private static
  `IrInliner.guardEdit` to a 14-class file):
  - *Settled 1-file body edit (`body edit 6`, `77.02 MB -> 64.07 MB`):* remaining
    allocation is `ir-assembly` (`24.36 MB`), `typing-lowering` (`24.93 MB`:
    `publication-prune-modules` `5.81 MB`, `typer-generated` `4.52 MB`,
    `typer-metadata` `2.33 MB`, `publication-functions` `2.21 MB`,
    `publication-index-rebuild` `2.15 MB`, `semantic-analysis` `1.65 MB`,
    `publication-objects` `1.44 MB`, `typer-setup` `1.17 MB`), `backend-assembly`
    (`5.52 MB`), `sections` (`4.02 MB`), `semantic` (`1.61 MB`), and
    `source-snapshots` (`1.03 MB`).
  - *1-file private member addition (`method edit`, `285.05 MB`, 61 functions
    retyped due to line shifts in `IrInliner.hx` vs `97.60 MB` for 60-function
    `call edit`):* the `~187 MB` gap over `call edit` comes from `ir-assembly`
    (`105.42 MB` vs `26.76 MB`: structural length change triggers `dispatch-walk`,
    `entry-prune-walk`, `enum-dynamic-dispatch`, `override-bridges`), `sections`
    (`39.42 MB` vs `8.72 MB`: function-count change breaks `HlSectionWriter.continues`
    re-linking), `semantic-analysis` (`26.89 MB` vs `1.85 MB`: `canReuseSemantic`
    misses on declaration-fact bump and re-runs `SemanticProgram.analyze`),
    `program-typing` (`46.79 MB` vs `21.97 MB`: `typer-class-bodies` `13.76 MB`,
    `typer-generated` `13.54 MB`, `typer-setup` `7.80 MB` without
    `registrationSummary`), `semantic` (`15.95 MB` vs `5.03 MB`, cut from
    `18.91 MB` via `canSpliceSnap`), and `publication-objects` (`5.49 MB` vs
    `1.49 MB`).
- [x] **Pass the change through the pipeline (gap 1).** Completed in Phase 3B:
  grew `ProgramChange` directly out of `IrStageChanges` (`previousPositions`,
  `tablesUnchanged`, `producedStructural`, `diffOutputs`) and passed it
  continuously from `IrStageMemos.startBuild` through `IrPipeline.assembly`
  (`entry-prune`, `enum-dynamic-dispatch`, `enum-tag-lowering`, `runtime-surface`),
  `IrPipeline.target` (`value-array-rewrite`, `inliner`, `post-inline-prune`),
  and into the HashLink backend (`HlPlainBuild`, `IrSharedRuntimeCalls`
  `.keepingLatest()` cache, `HlModuleAssembler`, `HlLower`, `HlSectionWriter`
  dense encoder scratch & `hasDebug`), with zero-allocation single-insertion /
  single-removal structural splicing in `IrFunctionStages.runMemoized` and
  incremental per-function value-array rewriting in `IrValueArrayProgramRewrite`.
  - *Measured Phase 3B impact:* settled body edit (`body edit 6`) allocated
    `77.02 MB -> 64.07 MB` (`-16.8%`; AOT body edit 3 `0.14 s` / `0` GCs),
    stage copies `2,078 -> 0` (`-100%`, eliminating all value-array sub-part
    copies), comparisons `9,616 -> 7,368` (`-23.4%`), rewrites `23 -> 21`
    (`WHOLE_IN_A_BODY_EDIT = []`, zero change losses), `ir-assembly`
    `31.18 -> 24.36 MB`, `backend-assembly` `8.98 -> 5.52 MB` (`backend-functions`
    `3.27 -> 0.78 MB`), `sections` `4.95 -> 4.02 MB`, `body_edit_allocated_bytes`
    `113.72 -> 102.69 MB` (`-16.94%` vs baseline), `late_body_edit_allocated_bytes`
    `78.68 -> 65.81 MB` (`-18.78%` vs baseline); `method edit` stage copies
    `487,265 -> 0` (`-100%`), comparisons `431,587 -> 340,933` (`-21.0%`),
    zero change losses; `signature edit` allocated `1,867.52 -> 1,777.27 MB`
    (`-90.26 MB`, AOT wall `2.86 -> 2.67 s`), comparisons `673,892 -> 518,970`
    (`-23.0%`), copies `302,807 -> 205,430` (`-32.2%`), zero change losses.
  - Added two-size O(changed) scaling test `twoSizeScaling` in
    `tests/compiler/WarmRebuildReuseMain.hx` (6 vs 48 extra reachable modules,
    +252 user functions) proving byte-identical output, zero `ProgramChange`
    losses, zero body-edit copies, identical stage rewrites, and non-scaling
    comparisons on both settled body edits and private member additions.
- [x] **Facts per member, field place and method entry past the front end (gap 2).**
  Completed through Phases 3B, 3C, and 3E:
  - *Phase 3B:* cached `DemandDeclarations` and `hasNativeAnnotations` on
    `SemanticProgram` (`typer-setup` `2.40 -> 1.17 MB`), reused `lifetimeGroups`
    and `enums` in `SemanticProgram.replaceBodies`, added lazily cached
    `ProgramUnitsMark.waitingUnitNames()` / `memberNoteSummary()` /
    `dropUnaskedVerified`, incremental `OpenedStructuresCache` in `SessionScope`,
    pre-indexed `PublishedObjects` + `sameClosurePlan` fast check (raising
    `heldPublishedObjects` multi-class limit `8 -> 32`), copy-on-write
    `generatedByModule` inner maps, and single-module `canSpliceSnap` in
    `SemanticAssembly` (`method edit` `semantic` `18.91 -> 15.95 MB`,
    `contribution-reuse` `2.47 -> 0.74 ms`).
  - *Phase 3C (private-member edit fast path):*
    - Incremental `SemanticProgram.patchClasses` & `DeclarationIndex.patchClasses`
      with `CanonicalDigest.sameClassHeaders`, monotonic `DeclarationIndex.revision`,
      and transactional `SessionState.registerDeclarationRollback` / `undoUntaken()`
      rollback on failed builds; `FrontendTypingPhase` keeps `setupAgain = false`,
      `nativeOrder`, and `registrationSummary` across member-only class patches.
    - Narrowed `DeclarationFacts.ownerDecisionsVersion` (tagging `OWNER_BODY` on
      generic classes' `Members` and instance-method `Signature` facts in
      `DeclarationPrints`) so non-generic class member edits preserve
      `ProgramTypeUses.resolved` across all generic owner specializations; enabled
      incremental `registrationSummary` reuse on `partialKept`, copy-on-write
      `typedNatives`, skipped kept `enumAbstractsInOrder`/`AbstractUnits.validate`,
      avoided cloning carried non-`$keypath:` `TypedClass` in `ProgramTyperReuse`,
      and enabled `canSpliceSnap` for `settledWarm`/`staticExtensions` in
      `SemanticAssembly`.
    - Structural single-insert/remove fast paths with `+16` headroom arrays across
      `IrValueDynamicDispatch`, `IrOverrideBridges`, `IrEnumDynamicDispatch`,
      `IrEntryPrune`, `IrPipeline` (`dispatch-walk`, `enum-dynamic-dispatch-input`,
      `generic-owner-erasure`), `IrTypeAwareWalk`, `IrLiveness`, and `IrWalkMemo`;
      `IrTypeDescriptors` preserves `__type_is_instance` across member-only
      patches and patches only changed 128-descriptor initializer chunks in
      `initializersOf`.
    - Isolated each `__init$type-descriptors*` chunk into its own section in
      `HlSectionWriter.homeOf`, decoupled `hasDebug` and `constantOfGlobal`/
      `valueOfGlobal` reuse from exact function-count equality, reused encoder
      scratch serially for small pending sets, and extended `HlLower`'s
      `usedFastLower` fast path across structural function-count changes
      (`test-store-restart.sh` stays at 0 decoded stored bodies).
    - *Measured Phase 3C impact (on frozen `feef0ef61` input, `perf-guard --only=incremental --no-cache` + diagnostic breakdown):*
      `edit cost method edit` allocated `337,979,608 -> 183,754,152` bytes
      (`322.32 -> 175.24 MB`, `-45.6%`, wall `0.53 -> 0.35 s`, `0` GCs);
      diagnostic `method edit` total `315.32 -> 171.17 MB` (`-45.7%`):
      `semantic-analysis` `25.64 -> 3.08 MB` (`-88.0%`), `program-typing`
      `44.50 -> 25.78 MB` (`-42.1%`: `typer-setup` `7.44 -> 1.27 MB`,
      `typer-class-bodies` `13.12 -> 0.00 MB`, `typer-generated`
      `12.93 -> 4.47 MB`), `publication-objects` `5.23 -> 1.42 MB` (`-72.8%`),
      `ir-assembly` `132.57 -> 58.84 MB` (`-55.6%`), `sections`
      `37.60 -> 11.54 MB` (`-69.3%`, only `2 of 895` sections encoded);
      `method edit undo` `353.40 -> 213.92 MB` (`ir-assembly` `112.20 -> 43.26 MB`);
      `signature_edit_allocated_bytes` also improved `1,818.30 -> 1,737.17 MB`
      (`-81.13 MB`, `-4.5%`) and `body_edit_allocated_bytes`
      `115.06 -> 111.86 MB` (`-3.20 MB`).
    - Extended `twoSizeScaling` and added `privateMemberEditReuseAndRollback` in
      `tests/compiler/WarmRebuildReuseMain.hx` verifying `--check-reuse`,
      byte-identical cold output, non-scaling rewrites/copies/encoded sections on
      uncalled/called private member additions & removals, and transactional
      rollback after declaration and typing errors.
  - *Phase 3E (member-removal preservation & per-member field/generic-class fast paths):*
    - Preserved `DemandedBodies` (`EdgeGivers.withDemandedChanges` + `typeExtensions`
      seeding) across non-package root additions and non-giver member removals,
      and preserved `ProgramUnits` (`ProgramUnits.lostOrRemoved` + immutable
      `EdgeGivers.pruned` + `ProgramUnitsMark.wordsOf` bit clearing) across
      non-giver method/constructor/initializer/owner-member removals without
      mutating committed records (preserving transactional rollback).
    - Narrowed `DeclarationFacts.ownerDecisionsVersion` (`affectsOwnerDecisions`)
      and `DeclarationPrints.OWNER_BODY` to `GenericOwnerMembers` methods and
      inferred non-static generic field initializers so non-generic field/initializer
      edits and non-`T` generic-class private member edits keep
      `ProgramTypeUses.resolved` intact across the program; narrowed
      `ProgramFacts.holdsFor` field comparison to `inObservableHierarchy` classes,
      enabled per-method specialization reuse in `ProgramTyper.completeOwner`
      even when owner shape refreshes, and gated `FrontendLoweringPhase`
      semantic re-indexing on `build.reindexedModules`.
    - Kept `IrFunctionStages.runMemoized` on the O(changed) fast path when
      `IrStageFacts.markReaders` marks a bounded set of fact readers (eliminating
      whole-program copies when a single `IrObject` changes) and extended
      structural alignment to scattered multi-function insertions/removals
      (`lenDiff <= maxStructDirty`).
    - *Measured Phase 3E impact (frozen input, diagnostic edit-cost profiler + `perf-guard --only=incremental --no-cache`):*
      `method edit undo` total allocated `227.51 -> 157.33 MB` (`-70.18 MB`,
      `-30.8%`, wall `0.67 -> 0.42 s`: `semantic` `125.22 -> 21.09 ms` /
      `52.45 -> 20.27 MB`, `ir-generation` `111.92 -> 35.83 ms`);
      `static field init edit` `143.21 -> 130.79 MB` (`generated` `37.91 -> 10.80 ms`);
      `instance field add`/`undo` `typing/lowering` `197.0 -> 117.8 ms` /
      `188.3 -> 113.6 ms` (`452.87 -> 403.22 MB` on undo);
      generic class (`WrittenQueryKind<V>`) private method `add`/`undo` stage
      copies `366,265 -> 2,057` (`-99.4%`), `undo` total `653.73 -> 560.42 MB`
      (`-93.31 MB`, `-14.3%`, wall `1.62 -> 1.19 s`, `semantic` `52.47 -> 20.04 MB`,
      `typing-lowering` `109.09 -> 46.80 MB`), generic private field `add`/`undo`
      stage copies `99,551 -> 2,057` (`-97.9%`), `undo` `413.44 -> 350.99 MB`
      (`-62.45 MB`, `-15.1%`, wall `1.40 -> 0.87 s`);
      `perf-guard --only=incremental`: `signature_edit_allocated_bytes`
      `1,656.24 -> 1,651.27 MB`, `body_edit_allocated_bytes` `110.39 -> 110.36 MB`,
      `server_live_bytes` `1,001.9 -> 1,002.0 MB` (zero regression).
    - Extended `twoSizeScaling` and `privateMemberEditReuseAndRollback` and added
      `privateFieldEditReuseAndRollback` and `genericClassPrivateMemberReuse` in
      `tests/compiler/WarmRebuildReuseMain.hx` (plus updated
      `ReachabilityWarmEditMain.unitsMarkHolds`).
- [x] **Memory by kind (gap 3).** Completed through Phase 3D:
  - *Phases 1–3A:* packed input/shared/inlined IR (`IrPackedBody` columns +
    string pools via native zigzag byte-plane LZ4), `AstBody`/`AstSpanSlab`,
    live `HlFunction` bodies and RLE `debugLocations`, immediate failed-build
    memo rollback (`QueryDatabase.rollBack` + `IrStageMemos.onRollback`),
    between-build `IrStageQueries.pruneDroppedSlots`, archived snapshot trimming
    and shared immutable tables in `HlModuleAssembler`/`CompilerPublication`
    (plain server live `1,250.0 -> 1,103.1 MiB`, live UI `312.9 -> 292.1 MiB`).
  - *Phase 3D (per-kind memory classes, server reporting, and `< 1 GiB` warm
    server):*
    - Added `QueryMemoryClass` (`Decides`, `Output`, `Recomputable`, `History`,
      `Scratch`) and declared explicit classes across all `202` registered query
      kinds (`undeclared = 0`), plus `SessionMemoryReport` (`HAXEON_MEMORY_REPORT=1`
      at `request-done`) classifying every database kind and non-database session
      store and reporting bytes/function (`total=273.3 MB`, `functions=33,145`,
      `bytes/fn=8,647`, `decides=128.8 MB / 90 kinds`, `recomputable=95.1 MB /
      96 kinds`, `output=49.4 MB / 16 kinds`, `history=0.0 MB`, `scratch=0 B`).
    - Added `QueryDatabase.releaseScratch()` + `IrStageMemos.releaseScratch()`
      in `CompilerSession.betweenBuilds()`, backed by hybrid sparse-then-dense
      scratch caches (`QueryKindBase.recordedBy`, `RecordedQueryKind.effective`/
      `effectiveIn`, `IrWalkMemo.presenceMarks`, `QuerySummary.inOld` fast path)
      and lazy `IrStageMemos.packQueued`, keeping `0 B` scratch retained between
      requests with zero dense-array reallocation on sparse warm body edits.
    - Shrank top measured warm retainers: replaced sparse global-id arrays in
      `HlLoweringAnswers` with `IntMap`, dropped retained `HlSectionReads` from
      `HlSectionEntry` (keeping digests only via `WideDigest.copyInto`), packed
      `IrPositionTable` from `8` to `4` ints (`wideChunks` overflow), made
      `DeclarationIndex.symbols` lazy (using `loadedEntries()` so lazy store
      restarts stay lazy), dropped `lastTypedProgram` on unindexed builds,
      switched between-build body packing (`IrPackedBody`, `HlFunction`,
      `AstBody`/`AstSpanSlab`) to `Lz4.COMPACT` (level 6), made
      `ComputedQueryKind.readsAt` lazy with `1.25x` growth and exact
      opcode-filtered slot reservation in `IrFunctionStages`, split
      `DeclarationFacts.memberSymbolRows`/`memberRows`, dropped retained
      `HlLoweredFunction.uses`, and packed `HlFunction.debugAssignments` into
      flat `packedDebugAssignments` int triples.
    - *Measured Phase 3D impact (`perf-guard --no-cache`, on frozen input):*
      plain warm server `server_live_bytes` dropped `1,156,684,186 -> 1,050,568,294`
      bytes (`1,103.1 -> 1,001.9 MiB`, **`-101.2 MiB`**, `-18.80%` vs baseline,
      **below 1 GiB**; `late_server_live_bytes` `1,164,233,933 -> 1,057,174,323`
      bytes / `1,110.3 -> 1,008.2 MiB`, `-19.79%` vs baseline; `server_live_growth_bytes = 0`;
      `cold_allocated_bytes` `5,740.9 -> 5,638.8 MB`; `body_edit_allocated_bytes`
      `112.5 -> 110.4 MB`; `late_body_edit_allocated_bytes` `80.0 MB` (`-1.23%`
      vs baseline); AOT no-op peak RSS `1,330 -> 1,226 MB` (`-104 MB`), AOT body
      edit 3 peak RSS `1,389 -> 1,280 MB` (`-109 MB`, `0.18 s`, `0` GCs), AOT
      signature edit peak RSS `2,290 -> 2,255 MB` (`3.17 s`)); live UI server
      `aot_ui_server_live_bytes` dropped `306,289,050 -> 280,494,080` bytes
      (`292.1 -> 267.5 MiB`, **`-24.6 MiB`**, `-19.09%` vs baseline; peak RSS
      `684 -> 642 MB`, resident `480 -> 460 MB`), and `aot_small_server_live_bytes`
      dropped `13.3 -> 12.5 MiB` (`-8.09%` vs baseline).
    - Added `memoryByKindAndScratchRelease` and
      `packedIrPositionsAndDebugAssignments` tests in
      `tests/compiler/WarmRebuildReuseMain.hx` verifying `0` undeclared kinds,
      `0 B` scratch after cold and warm edits, and compact/wide `IrPosition` and
      packed `HlDebugAssignment` round-trips.
  - *Optional follow-ups:* share live publications as differences across builds
    and further compact remaining `HashMap` / `SemanticProgram` tables.
- [x] **Move the remaining reuse mechanisms (gap 4)** to one of the three ways, or
  name them exceptions. Completed in the Gap 4 reuse audit
  ([COMPILER_FOUNDATIONS.md](docs/design/COMPILER_FOUNDATIONS.md#reuse-audit-and-named-exceptions)):
  - *Moved onto `QueryDatabase` (way 3 `WrittenQueryKind` / `IrWarmCache`, transactional rollback + `QueryMemoryClass.Recomputable` accounting):*
    `IrStageMemos.dispatchWalkCache` (`ir-warm dispatch-walk`), `IrStageMemos.classIdsCache` (`ir-warm class-ids`),
    `IrStageMemos.valueDeclarationsCache` (`ir-warm value-declarations`), `HlFunctionQueries.sharedCallsCache`
    (`hl-warm shared-calls`), and `HlFunctionQueries.nonNullFields` (`hl-warm non-null-fields`); added
    `SessionScope.changeOpenedStructuresInPlace()` rollback guard for in-place `OpenedStructuresCache` updates and
    `HlFunctionQueries.clearWarmCaches()` on `SessionScope.release()`.
  - *Documented named exceptions* (with owner, invalidation rule, and complete `SessionMemoryReport` coverage including newly
    reported `state.editorModels`, `state.irAuxiliaryTables`, `state.backend.wasm`, and live `HlModuleAssembler` slots):
    live running-module state (`HlModuleAssembler`, `HlFunctionCache`, `WasmBackendSession.patchState`, `CompilerPublication`),
    no-edit build shortcut (`Compiler.cachedCompileResult`), HashLink section/lowering wire state (`HlSectionCache`,
    `HlValidationMarks`, `HlSectionEncoderScratch`, `HlLoweredTables`, `HlSnapshotAnchorCache`), on-disk/per-build unit
    caches (`CompilationUnitCache`, `WasmUnitCache`, `CUnitCache`), frontend candidate state & derived table accelerators
    (`SessionState.modules`/`semanticProgram`/`lastTypedProgram`/`lastBuild`, `TypingWarnings`, `ProgramTyperReuse`,
    `AssemblyOrder`, `ProgramObjectOrder`, `IrTypeDescriptorsKept`/`IrDeclarationTablesKept`/`IrIndexTablesKept`/
    `StaticInitializationKept` class-order cache), interactive editor & driver caches (`EditorModels`, `AnalysisTransaction`
    fast path, `CompilerSession` I/O caches), pre-typing conservative helper-retention filter (`ModuleFunctionEdges.stillCalled`,
    cached inside way-3 `SessionScope.retention`), and `@:processWide` interning tables.
  - *Bonus hygiene:* removed all 7 remaining `@:privateAccess` code sites in `src/` (`StoredModuleCodec.hx`,
    `IrInterfaceDispatch.hx`, `IrValuePhiScalarization.hx`, `CompilerMemoryCensus.hx`, `CompilerMemoryLog.hx`) using
    stock-Haxe-compatible `@:allow(...)` annotations.

Known costs and leftovers:

- **Body edit:** typing (~19M insns) and semantic assembly (~15M insns) at 1,200
  units; *(Done in Phase 3A & 3B: first warm body edit matches settled edits at
  zero whole-program stages / zero change losses; Phase 3B cut settled body-edit
  IR copies `2,078 -> 0` (`-100%`), comparisons `9,616 -> 7,368`, and settled
  allocation `77.02 -> 64.07 MB` via end-to-end `ProgramChange` into the
  HashLink backend and front-end setup/prune/publication cuts.)*
- **Signature edit:** mostly per changed function. *(Done: live moved-slot caller
  scans read cached `HlFunction.referencedSlots()`, cutting live UI
  `incremental-backend` from 18 ms to 14 ms; `IrLoadStoreForwarding.incomingFields`
  now uses a sparse `BodyFieldStates` active-key set and an RPO dirty-block
  worklist, cutting AOT signature-edit wall from `2.86 s -> 2.69 s`.)*
- **Live server:** `IrStageEntry.output`, `InlineMemo` and copied publication tables
  hold functions of earlier builds *(Partially trimmed in Phase 3A: pruned dropped
  `IrStageQueries` slots between builds, cleared archived snapshot bytecode/table
  caches in `CompilerPublication.acknowledge`, and shared immutable native/rename
  tables in `HlModuleAssembler.copy()`)*. If publications are shared further,
  share whole ones, with no cost per lookup.
- **Edit replay server:** profiled with `HAXEON_PEAK_CENSUS=request-done` on
  `test-edit-replay.py 2` — at `request-done` (which runs before
  `ProcessMemory.betweenRequests()` compaction/trim), `--check-reuse` edit 1/2
  shows `2,270.5 MB` RSS (`2,032.8 MB` GC resident for `1,131.7 MB` live +
  `237.6 MB` outside GC pages + `64.0 MB` untrimmed empty-page pool), driven by
  `~450 MB` of fragmentation in variable-size `class 20/21/22` noptr/dynamic
  pages after `--check-reuse` allocates ~5 GB per edit; `betweenRequests()`
  immediately compacts `-265.9 MB` (`2,032.8 -> 1,766.9 MB` resident, RSS
  `2,270.5 -> 2,003.0 MB`), and normal non-`--check-reuse` warm servers settle at
  `1.14×` (`~1,250 MB` resident / `1,091 MB` live). Retired source versions keep
  line tables and declarations (~8 KB a file). *(Done in Phase 3A: failed/discarded
  builds now immediately drop uncommitted `ComputedQueryKind` stage memos,
  packing queues, run buffers, and pass fact sources in `SessionState.undoUntaken()`.)*
- **Per-function scratch:** mostly debug local records, and phis past
  `IrBuilderScratch`'s pool of 128.
- **To measure:** small-project VM allocation after `SpecializationMembers`
  ([docs/design/DEMAND_TYPING.md](docs/design/DEMAND_TYPING.md)), and generic
  typing's allocation on the UI showcase.

### Generated code & VM optimizations

- **Benchmarking & census.** *Done (census & top-2 wins landed):* deterministic
  generated-code benchmarks and HL / Wasm-GC codegen census guards (`numeric`,
  `trees`, `dispatch`, `closures`, `collections`) are landed in
  [scripts/perf-guard.py](scripts/perf-guard.py) (`--only=codegen`,
  [tests/perf/codegen-baseline.json](tests/perf/codegen-baseline.json)) and
  enforced in `.github/workflows/compiler-guards.yml` via `--machine-independent`
  (gating bytecode bytes, opcodes, registers, Wasm-GC bytes/locals, dynamic/boxing
  and closure opcode counts, and exact runtime allocations while tracking local
  runtimes). Earlier wins (`__int64_to_string`, known-closure splicing, exact
  `I32` identities, `ConstInt` GVN unification, release HL copy-coalescing /
  dead-load & self-move cleanup / boolean-branch fusion) cut total codegen HL
  bytes `74,812 -> 56,943` (`-23.9%`), HL opcodes `5,765 -> 4,075` (`-29.3%`),
  `closures` allocations `6,412 -> 3,612` (`-43.7%`), and `closures` Wasm-GC
  bytes `7,637 -> 7,065` (`-7.5%`).
  - *Real-program census & top-2 landed wins:* moved `IrOpportunityCensus.report`
    to a read-only `opportunity-census` stage right after `IrPostInlineCleanup`
    in `IrPipeline.target` so `--ir-census` measures final post-optimization IR,
    and ran it across release self-compile (`compiler.driver.CompilerMain`),
    `packages/ui/examples/ui_showcase` (HL & Wasm-GC), and `--only=codegen`.
    Disassembling the top ranked sites exposed two dominant real-program costs:
    (1) value-object `FieldGet` reloads excluded by `IrGvn` plus redundant
    `NullCheck`s on HL `HPACKED` inline value fields (`99,058` IR `repeatedLoads`
    and `85,550` HL `NullCheck`s in `ui_showcase`), and (2) un-fused 14-op
    `__string_equal` sequences checking `ConstString` operands for null and
    loading constant `byte_length` fields (`~15k` sites / `~10%` of self-compile
    HL instructions). Landing sound value-object `FieldGet` CSE in `IrGvn`
    (preserving value-copy `FieldSet` barriers), HL `HPACKED` inline value-field
    non-null propagation (`IrNonNullFacts`, `HlLower`), and `__string_equal`
    constant-literal specialization (`""` zero-call fast path + compile-time
    UTF-8 byte length), non-null operand elision, and `Branch` fusion
    (`IrNonNullFacts`, `HlLower`) achieved:
    - `ui_showcase` (HL): IR `repeatedLoads` `99,058 -> 56` (`-99.9%`), emitted
      `FieldGet` `228,566 -> 127,553` (`-44.2%`), `NullCheck` `85,550 -> 5,019`
      (`-94.1%`), HL instructions `1,021,652 -> 838,439` (`-17.9%`), fn bytes
      `4,741,328 -> 3,927,634` (`-17.2%`), registers `214,377 -> 202,683`
      (`-5.5%`), artifact `.hl` `4,458,755 -> 4,212,215` (`-5.5%`).
    - `ui_showcase` (Wasm-GC): IR `repeatedLoads` `26,706 -> 30` (`-99.9%`),
      Wasm-GC instructions `2,431,082 -> 2,403,658` (`-1.1%`), artifact `.wasm`
      `6,991,202 -> 6,939,435` (`-51.8 KB`).
    - Self-compile (HL): instructions `2,354,013 -> 2,294,766` (`-2.5%`), fn
      bytes `9,201,480 -> 9,002,170` (`-199.3 KB`), registers `471,478 ->
      468,678` (`-2,800`), `LoadBool` `92,045 -> 64,177` (`-30.3%`), `JumpNull`
      `55,100 -> 37,123` (`-32.6%`), `UnsafeCast` `134,432 -> 121,166` (`-9.9%`),
      `FieldGet` `230,403 -> 217,570` (`-5.6%`).
    - `perf-guard --only=codegen`: total HL bytes `56,892 -> 56,746` (`-146 B`),
      HL opcodes `4,074 -> 4,043` (`-31`), improving all 5 workloads.
  - *Wave-2 real-program census wins (BCE, post-cleanup jump threading,
    conversion cleanup/hoisting & 32-bit `ConstInt64` HL fast path):* expanded
    sound `IrBoundsCheckElimination` (dominator-tree cross-block redundant
    access elimination with path-wise `unchangedBetween` verification, `BitAnd`
    power-of-two mask & linear-probing `Phi` proofs, multi-back-edge &
    overflow-safe `step > 1` with explicit margin, loop-backed lower bounds for
    guarded secondary arrays, verified non-shrinking runtime helpers, plus
    second-chance BCE after `IrLicm`/`IrGvn` in `IrPostInlineCleanup`), added
    read-only `IrJumpThreading.hasCandidate` + post-cleanup jump threading in
    `IrPostInlineCleanup`, and cut `loopConversions` via `IrGvn` identity /
    round-trip conversion folding (preserving HL/C `isArrayRecast`),
    `IrDeadPureValues` pure-conversion sweeping, budgeted `IrLicm` hoisting of
    loop-invariant reference `ToDyn` (preserving `FLOAT_LIVE_BUDGET = 8`),
    `IrSccp` `IntToInt64`/`Int64ToInt`/`FloatToFloat` constant folding, and
    1-op `HlLower` `ConstInt64` lowering for 32-bit-range values:
    - `ui_showcase` (HL): IR `jumpsToEmptyJumps` `579 -> 63` (`-89.1%`),
      `loopConversions` `505 -> 497` (`-1.6%`), `IR_BCE` eliminated checks
      `357 -> 463` (`+29.7%`), emitted `JumpUnsignedLess` `301 -> 203`
      (`-32.6%`), `Call2` `-98`, `ArraySize` `-98`, `ToInt` `79 -> 52`
      (`-34.2%`), HL instructions `838,439 -> 838,002` (`-437`), fn bytes
      `3,927,634 -> 3,926,192` (`-1,442 B`), registers `202,683 -> 202,664`
      (`-19`), artifact `.hl` `4,209,739 -> 4,209,126` (`-613 B`).
    - `ui_showcase` (Wasm-GC): IR `jumpsToEmptyJumps` `598 -> 51` (`-91.5%`),
      `loopConversions` `504 -> 491` (`-2.6%`), `IR_BCE` eliminated checks
      `765 -> 957` (`+25.1%`), Wasm-GC instructions `2,403,515 -> 2,403,447`
      (`-68`), locals `154,114 -> 154,094` (`-20`), artifact `.wasm`
      `6,938,518 -> 6,938,357` (`-161 B`).
    - Self-compile (HL): IR `jumpsToEmptyJumps` `2,355 -> 97` (`-95.9%`, only
      try-handler targets remain), `loopConversions` `8,964 -> 8,577`
      (`-4.3%`), `IR_BCE` eliminated checks `2,224 -> 2,820` (`+26.8%`);
      apples-to-apples across unchanged functions: instructions
      `2,232,042 -> 2,229,897` (`-2,145`), fn bytes `8,768,038 -> 8,761,650`
      (`-6,388 B`), `JumpUnsignedLess` `4,777 -> 4,345` (`-9.0%`), `Call2`
      `-432`, `ArraySize` `-434`, `ToInt` `3,557 -> 2,908` (`-18.2%`),
      `UnsafeCast` `-247`, `SafeCast` `-20`.
    - `perf-guard --only=codegen`: `collections` HL opcodes `1,981 -> 1,941`
      (`-40`), `collections` calls `150 -> 140` (`-10`), total HL bytes
      `56,746 -> 56,665` (`-81 B`), total HL opcodes `4,043 -> 4,003` (`-40`),
      total Wasm-GC bytes `54,507 -> 54,505` (`-2 B`); `numeric` HL registers
      `181` and Wasm-GC max locals `14` unchanged.
  - *Wave-3 real-program census wins (nested-value SRoA, `Abstract` escape SRoA,
    GVN-before-LICM + post-LICM GVN, and structural `IrInlineBudget`):*
    enabled phi-generating scalar replacement for heap-allocated nested value
    objects (`IrScalarReplacement.replaceCandidates` matching
    `IrNestedScalarReplacement.constructInPlace`, eliminating `LayoutStyle` /
    `NodeStyle` local `ValueInit` allocations), added `Abstract(_)` field
    support to `IrEscapeSroa.supportedFieldType` (eliminating non-escaping and
    fresh-argument-cloned `std.text.StringBuilder` allocations across HL and
    Wasm-GC), reordered `IrPostInlineCleanup` to run `IrGvn` before `IrLicm`
    plus post-LICM `IrGvn` (collapsing duplicate loop length loads before LICM
    counts `liveInts` and merging co-located hoisted expressions in preheaders),
    and refined `IrInlineBudget` (`replacesCall` ignoring zero-cost `ConstVoid`
    and admitting 1-call constant-argument tail wrappers like `HashMap.set`,
    tiny `inline`-hinted leaf accessors past `MaxInlines` while still charging
    `growth` and respecting `MaxInstructions`, and a lazy `loopGrowth` reserve
    with `onExpand()` invalidation so cold/hinted preambles do not starve hot
    loop calls):
    - `ui_showcase` (HL): IR `localAllocations` `483 -> 46` (`-90.5%`,
      weighted `574 -> 137`), `allocations` `6,708 -> 6,274` (`-434`),
      `smallDirectCalls` `3,840 -> 3,578` (`-6.8%`, weighted `16,125 -> 10,235`,
      `-36.5%`), `loopInvariantComputations` `100 -> 83` (`-17.0%`),
      `repeatedLoads` `56 -> 2` (`-96.4%`), `IR_ESCAPE_SROA` `92 -> 127`
      (`+38.0%`), emitted HL `New` `5,721 -> 5,285` (`-436`), `FieldGet`
      `123,818 -> 93,722` (`-24.3%`), HL instructions `830,091 -> 769,975`
      (`-60,116`, `-7.24%`), fn bytes `3,887,566 -> 3,576,948` (`-303.3 KB`,
      `-7.99%`), functions `7,386 -> 7,309` (`-77`), artifact `.hl`
      `4,183,408 -> 4,004,042` (`-175.2 KB`, `-4.29%`).
    - `ui_showcase` (Wasm-GC): IR `localAllocations` `492 -> 43` (`-91.3%`,
      weighted `513 -> 64`), `allocations` `16,776 -> 12,351` (`-4,425`,
      `-26.4%`), `smallDirectCalls` `4,060 -> 3,132` (`-22.9%`, weighted
      `30,926 -> 5,995`, `-80.6%`), `repeatedLoads` `30 -> 5` (`-83.3%`),
      functions `10,167 -> 10,007` (`-160`), Wasm-GC locals `151,377 -> 151,306`
      (`-71`), artifact `.wasm` `6,865,409 -> 6,870,776` (`+0.08%`).
    - Self-compile (HL): IR `smallDirectCalls` `16,102 -> 14,796` (`-8.1%`,
      weighted `351,990 -> 167,277`, `-52.5%`), `localAllocations` `1,140 ->
      1,021` (`-10.4%`, 100% of local `StringBuilder` allocations eliminated),
      `IR_ESCAPE_SROA` objects `999 -> 1,166` (`+16.7%`),
      `loopInvariantComputations` `622 -> 600` (`-3.5%`), `IR_BCE` `2,826 ->
      2,840` (`+14`), `IR_GVN` `13,615 -> 13,734` (`+119`), functions
      `35,036 -> 34,990` (`-46`), HL `New` `29,261 -> 29,204` (`-57`), artifact
      `.hl` `11,678,095 -> 11,686,524` (`+0.07%`).
  - *Ranked remaining post-optimization census opportunities* (static `8^depth`
    weighted on self-compile HL / `ui_showcase` HL after `IrPostInlineCleanup`):
    (1) `arrayReads`/`arrayWrites` in loops with opaque user calls or parallel
    unrelated arrays (`41,907`/`27,481` in self-compile), (2) `smallDirectCalls`
    (`14,796` / `3,578`, dominated by non-returning `Throw` helpers, `__init*`
    callers, dispatch/wrap entries, and callers over `MaxInstructions = 3000`),
    (3) loop-varying `loopConversions` (`8,771` / `501`, mostly dynamic/array
    casts across generic containers), (4) surviving `loopInvariantComputations`
    (`600` / `83`, ~85% intentionally unfused `Branch` comparisons kept fused
    for HL JIT), and (5) `loopObjectOrClosureAllocations` (`2,900` / `220`,
    escaping collections/records/interface-boxes) & `localAllocations` (`1,021`
    / `46`, mostly dynamic-length sort scratch arrays and try-cell objects).
- **JIT / VM and candidate HL fork opcodes (measure first).** *Evaluated &
  landed zero-ABI-break wins; candidate fork opcodes declined with data:*
  - *Measured candidate frequencies* across release self-compile (`2,045,787` HL
    ops), release `ui_showcase` (`721,962` HL ops), and `perf-guard --only=codegen`
    (`4,003` HL ops):
    - `OIsExactType` (declined): `ExactTypeTest` (`OType` + `OGetType` +
      `OJEq`/`OJNotEq`) occurs only `15` times in self-compile (`0.0007%` of
      ops), `1` time in `ui_showcase` (`0.0001%`), and `0` times in `codegen`
      (`OStructGet`/`OStructSet` and `IrClassTypeTests` already absorbed
      structure/class guards; `__std_is_exact_type` is `252` / `962` / `0`).
    - `OGetArrayChecked` / `OSpanGet` (declined as new bytecode opcodes):
      `OGetArray` (`42,133` / `2,052` / `99`) and `OSetArray` (`21,095` /
      `1,026` / `19`) are already single bounds-checked opcodes fused on x86-64
      JIT (`OJitArrayGet` / `OJitArrayCheck`); `SpanGet` (`12,663` in
      self-compile, `0` in `ui_showcase`, `0` in `codegen`) is already
      intrinsified on x86-64 JIT via `INTR_SPAN_GET*` (`OJitSpanGet*`, with its
      preceding `OUnsafeCast` coalesced to 0 machine instructions), so a new
      bytecode opcode would save 0 runtime instructions on x86-64 and ~0.5%
      bytecode only on self-compile while breaking `bootstrap/compiler.hl` ABI.
  - *Landed zero-ABI-break wins:*
    (1) Replaced checked raw `Array<Int>`/`Array<Float>` writes in
    `HlLower.lowerRawArrayWrite` (the legacy 8–9 op bytecode bounds check calling
    `std.array_out_of_bounds`: `4,540` sites in self-compile, `203` in
    `ui_showcase`, `34` in `codegen`) with existing `OSetArray` (keeping
    unchecked `RefData`+`SetMem` for BCE/in-block proven writes and dropping the
    unused `std.array_out_of_bounds` native import), and (2) folded the two
    address `OFFSET`s (`+HL_WSIZE` and `+index*scale`) in `jit_emit.c`
    `OGetArray`/`OSetArray` into a single `LEA`.
    - Self-compile (release HL): `.hl` `11,728,531 -> 11,692,397 B` (`-35.3 KB`),
      HL opcodes `2,045,787 -> 2,018,400` (`-27,387`, `-1.34%`), HL registers
      `472,444 -> 470,831` (`-1,613`), JIT IR instructions `4,380,061 ->
      4,338,600` (`-41,461`), JIT `code_bytes` `31,726,592 -> 31,682,608 B`
      (`-43.0 KB`, even with per-line OOB stubs).
    - `ui_showcase` (release HL): `.hl` `3,988,568 -> 3,984,680 B` (`-3.8 KB`),
      HL opcodes `721,962 -> 720,744` (`-1,218`), HL registers
      `200,118 -> 200,027` (`-91`).
    - `perf-guard --only=codegen`: total HL bytes `56,664 -> 55,839 B` (`-825 B`,
      `-1.46%`), total HL opcodes `4,003 -> 3,765` (`-238`, `-5.95%`),
      `collections` opcodes `1,941 -> 1,773` (`-8.66%`), `collections` calls
      `140 -> 116` (`-17.14%`), `collections` max fn bytes `1,114 -> 1,003`
      (`-9.96%`).
  - *Remaining:* keep values in machine registers across operations, and inline
    `OJitArrayGet`/`OJitArrayCheck`/`OJitSpanGet*` in `jit_aarch64.c` (no new
    bytecode opcodes needed).
- **Code size.** UI builders (`build`/`plan` methods) are large by their own
  source, not by inlining: splitting or outlining them is what remains.

### Known differences from Haxe still open

See also [docs/reference/LANGUAGE_SUPPORT.md](docs/reference/LANGUAGE_SUPPORT.md#not-yet-supported).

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
