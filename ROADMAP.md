# Roadmap

Haxeon is a Haxe-compatible compiler and runtime. It targets HashLink (desktop and Android, with live patching) and
WebAssembly (`wasm32`, `wasm-gc`) from one IR, and compiles ahead of time through C. It builds itself from the checked-in
`bootstrap/compiler.hl`; the official Haxe compiler is only what the differential tests and benchmarks compare with.

This file tracks the compiler, runtime and editor gates toward converting the Pragtical editor. Language features are
planned in [docs/design/LANGUAGE_ROADMAP.md](docs/design/LANGUAGE_ROADMAP.md). What the language supports, and the ordinary Haxe it
does not yet compile, is in [docs/reference/LANGUAGE_SUPPORT.md](docs/reference/LANGUAGE_SUPPORT.md).
The original planning snapshot is from 2026-11-18; dated measurements describe that snapshot.

## Architecture

```text
source -> tokens -> AST -> typed AST -> SSA IR -> backend (HLB/HLP, Wasm32, Wasm GC)
```

- The frontend owns Haxe semantics, source spans, symbols, and diagnostics.
- SSA is internal to the compiler. HashLink does not need to know about SSA, phi nodes, or source locals.
- Each backend owns its encoding, stable append-only symbol tables, and ABI validation. It never infers semantics from
  debug names.
- The forked HashLink owns live-module dispatch, patch staging, JIT lifetime, and the non-moving runtime type arena
  needed for safe reloads.
- The editor talks to a persistent compiler service, never to individual compiler passes or the official Haxe executable.
- Every feature goes typed AST -> SSA IR -> backend lowering; no feature-specific shortcuts to native code. Unsupported
  syntax and types are rejected with source diagnostics.

## Gates before the Pragtical conversion

### A. Language and backends

Done: classes, interfaces (including generic ones and constrained type parameters), inheritance with stable override
slots, statics with a stable `__init`, closures with shared capture cells, arrays, maps, `Null<T>` with narrowing, enums
with payloads, enum abstracts, abstracts with operators, properties, typedefs (generic and cross-module), imports
(wildcard and `as` namespaces), pattern matching (nested, alternatives with guards, arrays, captures), exceptions with
typed catch filters, dynamic objects and reflection, structs with `Equatable`/`Hashable`, key paths, and scoped cleanup.
See [WebAssembly](docs/reference/WASM_BACKEND.md) for supported features and target limits.

- [x] `using` static extensions, indexing arrays through `Dynamic`, structure and extractor patterns, rest parameters,
  and pattern captures that shadow functions or variables.
- [x] Code after a `try` whose branches all return warns (`W1007`); `W1001` can be silenced per package or declaration.
- [x] The standard library is Haxeon's own `std.*`, with file handles in `std.fs`. Haxe's `Std`, `Sys`, `Lambda`, `haxe.*`
  and `sys.*` are not provided, so code that uses them is ported
  ([LANGUAGE_SUPPORT.md](docs/reference/LANGUAGE_SUPPORT.md#compatibility-at-a-glance)).
- [x] Standard maps have typed storage, nullable scalar storage is unboxed across `Array<Null<S>>` and `Map<K, Null<S>>`
  boundaries (`a2cf49989`), and `Null<T>` travels inline through the callable ABI including closures, generics, and escaped
  key paths (`faeac7860`; [LANGUAGE_ROADMAP.md](docs/design/LANGUAGE_ROADMAP.md#order), items 7 and 8).
- [x] Width subtyping for anonymous structures: a wider structure, class or interface value is viewed as the narrower one
  without copying, and an object literal's structure stays open while its unit is typed
  ([STRUCTURE_VALUES.md](docs/design/STRUCTURE_VALUES.md), slices 4, 4a, 5 to 8;
  [ADR 0040](docs/adr/0040-closed-structures-are-their-record.md) for the representation). Accessor (`get`, `set`) fields
  in structures are still open.

### B. Incremental compiler service

Done: persistent module state and dependency graph, separate signature and body fingerprints with selective
regeneration, stable function IDs with tombstones and compaction, typed dependency invalidation, and package-qualified
identities for every nominal type.

- [~] Unsaved edits validate transactionally against a forked snapshot without touching the live source, with cooperative
  cancellation at phase boundaries; shared snapshots and one-pass commit/rollback remain.
- [x] The compiler processes batches of modules and types class bodies in parallel; byte-identical assembly across worker
  counts (`1`, `2`, `4`, `auto`) is verified for both the Pragtical and `ui_showcase` workloads across HL and HL/C
  ([2027-01-pragtical-budgets.md](docs/reports/2027-01-pragtical-budgets.md)).
- [x] Memory and latency budgets measured on a realistic Pragtical project
  ([2027-01-pragtical-budgets.md](docs/reports/2027-01-pragtical-budgets.md), `scripts/measure-pragtical-budgets.py`).

### C. Runtime and hot reload

Done: HLP framing and validation, atomic compatible function patching (including functions with traps and handlers),
revision checks and stale-patch rejection, JIT allocation reclamation, in-memory module loading and patching, the
non-moving type arena, typed lifecycle calls through `PluginSlot`, and a multi-module plugin that patches bodies in
place and can reload on incompatible edits (`tests/tooling/PluginMain.hx`).

- [~] Compatible field edits can patch existing instances within the layout reserve. Base-class changes, fixed
  layouts and exhausted reserve can require [reload](docs/reference/LIVE_PATCHING.md#object-layout-changes).
- [~] Native call and patch failures return typed status codes and keep the last good domain; crash-safe diagnostics
  and automatic recovery for every native fault remain.

### D. Language service

Done: diagnostics, document symbols, completion, hover, definition, references and rename from one compiler snapshot,
served over LSP (`haxeon lsp`) and the JSON-lines protocol.

- [x] Type-aware navigation, hierarchy-aware `references`/`rename`/`implementations`, `using` static extensions,
  property accessors, anonymous struct fields, `typeDefinition`, and cross-module alias resolution run from compiler
  typed AST and semantic symbols (`9eb049740`, `tests/tooling/LspNavigationMain.hx`).
- [~] The parser repairs incomplete code (`tests/compiler/ParserRecoveryMain.hx`), and the service falls back to
  last-good snapshots where that is not enough. A type error
  drops only its function body, and the rest of the module keeps its typed information (`7baff2763`). The failed body
  is typed again for the editor, statement by statement, keeping what types on its own (`c05ffaa5a`); what depends on
  the failed expression itself has no type.

### E. Self-hosting and release

Done: the compiler's own sources compile with Haxeon, starting from the checked-in bootstrap compiler, with no official Haxe;
CI checks that the sources build themselves to a fixed point (`scripts/check-self-hosting.hx`). `bootstrap/compiler.hl`
is checked in and refreshed by `bootstrap-compiler.sh`; `bootstrap-compiler.sh --self` says whether it is still that fixed
point, which no CI step requires.

- [x] The differential suite compares official Haxe and Haxeon on 273 paired programs (`tests/differential`), including
  collections and diagnostics (`ef89bb333`, `e40bf9fef`), and `AbiMatrixMain` covers 54 source ABI decision fixtures and
  18 `PatchPlanner.requiresFreshLayout` fixtures.
- [x] CI runs torture gates for the language server, the debug adapter (Linux x86-64 and arm64, Windows) and the profiler
  (Linux, Windows, macOS).
- [~] Release archives for Linux x86-64, Linux arm64, Windows x86-64 and macOS arm64, each with the compiler built ahead of
  time ([RELEASES.md](docs/reference/RELEASES.md), `.github/workflows/release.yml`): dry-run `#53225828693` passed 8/8
  across all four platforms and host artifacts; no release is published yet.
- [x] Haxe stack traces in programs compiled ahead of time on macOS
  ([AOT_BACKEND.md](docs/design/AOT_BACKEND.md)): all 11 stack-trace AOT parity programs pass on `macos-15` in both
  development and release modes (`#53245393176`), `tests/aot/skips.tsv` macOS entries retired, and `macos-arm64` graduated
  to Supported in [RELEASES.md](docs/reference/RELEASES.md).
- [ ] Signed release archives.

### F. UI library

`packages/ui` (`haxeon.ui`) is the retained UI framework above NativeKit and the largest Haxeon program in this
repository. It is built and tested by the `nativekit-packages` workflow.

- [x] One component model: library widgets use the scoped `Component` / `Stateful<S>` model (ADR 0044); the old
  self-updating, retained-edit, and `context.state` mechanisms are gone.
- [x] One frame render path in the native renderer: `vendor/nativekit/modules/canvas/src/api.cpp` has been split into
  `api.cpp`, `api_resources.cpp`, `api_text.cpp`, `api_frame_prepare.cpp`, `api_render.cpp`, and
  `api_display_list_frame.cpp`, and both `api_display_list_frame.cpp` and `packages/ui/native/src/api_layout_frame.cpp`
  go through `FrameScope`, sharing `prepare_plan_resources`, `finalize_frame_plan`, `acquire_render_surface`, and
  `execute_render_plan` (`f541e10f2`).
- [~] `UiContext` and `BuildContext` split by responsibility, and `core` free of dependencies on `debug`, `widgets`,
  `component` and `editing`: `core` is now free of upward dependencies (enforced by `[[boundaries]]` `core-layering` in
  `packages/ui/haxeon.toml` and `CoreLayeringTests`), and `CustomPaintCache` and `TreeDiff` have been extracted;
  `UiContext` and `BuildContext` still await further splitting.
- [~] One test harness style, with the framework smoke test split by feature: `packages/ui/tests/src/` uses `@:test`
  uniformly (enforced by `ProjectLayoutTests`), while `FrameworkSmoke.hx` remains unsplit.
- [~] Less garbage per frame. The showcase's 4,000-frame soak (`--ui-soak=4000`, seed 1, measured across frames
  1,600–3,999) originally allocated about 209 KB in 3,350 blocks a frame; it is a worst case, a random walk of one
  input action a frame, so nearly every frame rebuilds part of the tree. After the inspector close button, packed FFI
  buffers, and the retained-node/core, style/accessibility/canvas, and Wave 3 render-node reuse passes below, the
  4,000-frame soak is down to **36 KB in 500 blocks a frame** (down from 55 KB in 629 blocks at `08e0a4a83`, 71 KB in
  657–662 blocks at `de2e1a543`, 90 KB in 746 blocks at `05b779044`, and 209 KB in 3,350 blocks originally; 1,000-frame
  soak down from 56–58 KB / 610–636 blocks to **41 KB / 517 blocks**), with zero leaked `RenderNode`/`LayoutBox`
  instances at release:
  - The showcase's inspector could not be closed: once the soak's walk clicked Inspect, `UiExplorer` rebuilt the
    inspector's records and re-ran `auditAccessibility()` over the whole tree on nearly every frame until the next
    checkpoint, about 17% of its bytes (`ComputedStyle.entries`, `AccessibilityAudit.inspectNode`, `UiInspector`). The
    drawer now has a close button and Inspect closes an open drawer, and `UiInspector.append` reads effects/masks
    read-only without allocating empty effect/isolation arrays (~1.7% of remaining sampled bytes).
  - Arrays for native code built once and updated: `LayoutTransaction` writes directly into native `LayoutSceneStore`
    memory, and HXI now generates reusable contiguous struct buffers (`TBuffer`, including root-bearing records with
    `resize`/`truncate`/`clear` root cleanup) plus zero-copy `_packed` / `_packed_checked` wrappers for `@in_array`
    struct parameters and `set_*_packed` fields. `AccessibilityBridge` (`AccessibilityNodeBuffer` +
    `set_nodes_packed`), `PathBuilder` (`nkcanvas_path_elementBuffer` + `nkcanvas_path_create_packed`), and `UiContext`
    (`WindowDecorationRegionBuffer` + `nk_window_set_decoration_regions_packed_checked`) submit packed struct buffers
    directly without per-call `arrayOf` marshalling copies.
  - Core node, scope, key, and layout allocation cuts (continuing
    [RETAINED_SUBTREES.md](packages/ui/docs/RETAINED_SUBTREES.md)): `RenderNode` and `ScopeRootNode` are compacted from
    ~1,055 B (large-object class) to ~384 B via shared 2-way interned `NodeStyleBox` holders (89.7% intern hit rate) and
    lazy text/cold field bags (`RenderNode` + `ScopeRootNode` dropped from 46.2 MiB to 16.8 MiB across 2,399 frames);
    `BuildContext.mountComponent` remounts changed `ComponentScope`s in place (reusing dependency edges, owned-state
    arrays, and lazily-allocated `ScopeRootBoundary`s — cutting `ComponentScope`, `ScopeRootBoundary`, and 44% of
    `ReactiveEdge` allocations); `Key.hx` hashes UTF-8 bytes directly without `CodePointIterator` (eliminating ~49k
    allocations) and avoids `KeyTable` shrink/grow thrashing; `LayoutSolver` pools up to 512 `LayoutBox`es and 256
    `TextSize`s; and `RootModifier` allocates listener/overlay arrays lazily.
  - Style cascade, accessibility snapshot, and custom-paint canvas allocation cuts (Wave 2, cutting the 4,000-frame
    window from 166 MiB / 1.56M blocks to **129 MiB / 1.50M blocks**): `StyleResolver` reuses a single scratch
    `StyleBuilder`, `codes` buffer, and matched-rule array across cache misses (eliminating 6.4 MiB of `StyleBuilder`
    and 1.2 MiB of `StyleBuilder.mark` allocations), compacts `ComputedStyle` from ~940 B to ~64 B by sharing
    2-way interned `NodeStyleBox` (unified with `BuildContext.internNodeStyle` and passed directly via
    `createResolvedNodeFromBox`), `PaintStyleBox`, `codes`, and rule arrays plus lazy `ComputedStyleExtras` (cutting
    `ComputedStyle` from 6.2 MiB to 0.4 MiB), interns `LocalStyleBox` and pools evicted `StyleResolverCacheEntry`s
    (3.4 MiB to 0.1 MiB), and adds in-place `LayoutStyle.assignFrom` (eliminating `LayoutStyle.overriddenBy` return
    copies); `AccessibilitySnapshotNode` is compacted from ~320 B to ~88 B via interned `SemanticsBox` class pointers
    and 40 B `AccessibilitySnapshotClip` / `AccessibilityLiveReading` cold holders while assigning sibling keys in place
    on uncommitted scratch records (cutting accessibility snapshots from 9.8 MiB to 2.7 MiB with 100% immutable
    committed snapshots); and `CustomPaintCache` shares one scratch canvas for non-retaining and composite painters
    while pooling retained `Canvas` instances via `Canvas.hasRetainedState()` (eliminating 5.5 MiB of
    `CanvasCommandBuffer.new` and halving `Canvas.fillRect` hash-map allocations).
  - `RenderNode` lifecycle reuse and remaining top-allocator cuts (Wave 3, cutting the 4,000-frame window from
    129 MiB / 1.50M blocks to **84 MiB / 1.19M blocks**, **36 KB / 500 blocks per frame**): `BuildContext` and
    `UiContext` quarantine provably superseded `RenderNode`s for one frame after `session.publish` commits (excluding
    all live tree nodes, hidden `keepAlive` `ComponentScope` subtrees, bound/forwarded/custom-paint/pinned nodes, and
    `LiveTextNode`s), then wipe every field and recycle plain `RenderNode`s, `RenderNodeTextData`, `RenderNodeExtras`,
    `children` arrays, `handlers` arrays, and `HandlerEntry` objects before the next frame builds, while each
    `ComponentScope` keeps at most one wiped `spareRoot` `ScopeRootNode` for its own `(owner, id)` (preserving
    `currentRoot` and identity contracts across frames) and `releaseRetained()`/`dispose()` drain every pool to zero
    (`RenderNode` dropped from 13.5 MiB to 1.4 MiB, `ScopeRootNode` from 3.3 MiB to 1.5 MiB, `RenderNodeTextData` from
    2.5 MiB to <0.1 MiB, `RenderNodeExtras` from 0.9 MiB to <0.1 MiB); `Text` boxes optional local `LayoutStyle` behind
    a nullable `TextLayoutBox` holder (`$value-interface-box:Text` dropped from 11.6 MiB to 4.7 MiB); `Button`,
    `IconButton`, `Icon`, and `MiddleEllipsisText` avoid capturing full widget structs in activation/slot/style-parent
    closures and build truncated text directly via `Text.makeNodeDirect` (eliminating 2.6 MiB of `Button` lambda envs,
    1.55 MiB of `Button.buildLabel`, and 1.34 MiB of `MiddleEllipsisText` temporary `Text` boxes); `AccessibilityAudit`
    uses a reusable `IdSet` and gates `node.resolved` on `focusable && isDrawn()`, `CustomPaintCache` skips
    `node.resolved` on hidden nodes, and `UiExplorer` gates `chooseInspectedNode` on `isDrawn()`, restricts inspector
    style details to the Layout & Style tab and ancestry/child snapshots to the Tree tab, and wraps sidebar nav buttons
    in a thin `CatalogNavItem` component. Remaining top sites in the 4,000-frame census (84 MiB / 1.19M blocks) are now
    flat, each under 3.7%: `LayoutSolver.itemAt` (3.7%), `nkui_layout_session_measure_text_packed` (2.3%),
    `AccessibilityProjection.recordAt` (2.3%), `BuildContext.buildComponentScope` (2.3%), and
    `StyleResolver.internNodeBox` (2.2%).

  Each is measured with the soak's allocation census (`--ui-soak-alloc-census`, `haxeon heap allocations`), with the
  retention checks (`HAXEON_UI_VERIFY_RETENTION=1`) green and no rise in live data at the soak's checkpoints.

The evidence and the order are in [docs/reports/2026-11-architecture-review.md](docs/reports/2026-11-architecture-review.md), phase 4.

## Next

1. Close the remaining gaps in section A that Pragtical needs.
2. Measure memory and latency on a realistic Pragtical project across worker counts.
3. Turn the Pragtical fixture (`tests/fixtures/pragtical`) into a real Pragtical utility plugin running in a reload
   domain.
4. Structural reload domains with state migration, then larger editor subsystems, then the editor core.

## Definition of Pragtical-ready

A representative plugin can be edited and saved while the editor keeps running; compatible function edits patch in
place; incompatible layout edits reload only that plugin's domain; diagnostics and completion come from the same compiler
snapshot; a clean build works from the checked-in bootstrap compiler; and the differential suite covers every language
feature the migrated code uses.

## How to spend complexity

- Keep the editor process authoritative: a bad edit leaves the previous plugin generation running and its diagnostics
  visible. Structural changes report a domain boundary before any native staging.
- Migrate plugins first, then shared services, then the editor core, keeping an official-Haxe differential build until
  each feature is covered.
- Measure before optimizing. SSA quality, JIT tuning and parallelism follow correctness, reload safety and editor UX.
