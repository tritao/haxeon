# Pragtical Memory, Latency, and Worker-Scaling Budgets

Status: measured (2027-01-02) for `ROADMAP.md §B` ("Memory and latency budgets measured on a realistic Pragtical project" and
"Verify deterministic assembly across worker counts for the Pragtical workload"). Reproducible via
[scripts/measure-pragtical-budgets.py](../../scripts/measure-pragtical-budgets.py).

## Measurement environment

| Field | Value |
| --- | --- |
| Commit | `7b13a4c0b6565d528a0470b7c8896dc6191e53c5` |
| Compile server | `out/sdk/bin/haxeon-aot serve` (AOT-compiled CLI + compiler, default parallel GC marking) |
| CPU | 13th Gen Intel Core i5-13600K (14 cores / 20 logical CPUs: 6 P-cores + 8 E-cores) |
| Memory | 31.1 GiB RAM (33,377,832,960 bytes) |
| OS | Linux 6.8.0-59-generic x86_64 (glibc 2.39) |
| Worker controls | `HAXEON_IR_THREADS` and `HAXEON_SECTION_THREADS` set to `1`, `2`, `4`, or unset (`auto` → `Parallel.defaultThreads()` = `8` on 20 logical CPUs; `--parse-threads` falls back to `HAXEON_IR_THREADS`) |
| Build mode | `--build-mode=development`, query store enabled (`--build-cache`), idle pause shortened via `HAXEON_COMPILER_PAUSE_SECONDS=1.5` |
| Repeats | HL: 2 warm-up + 7 timed unique leaf edits (`p50`/`p95`), plus 1 post-idle-pause leaf edit and 1 high-fanout core signature edit; HLC: 1 warm-up + 3 timed unique leaf edits + 1 signature edit. Live heap measured in a separate census session (`HAXEON_PEAK_CENSUS=request-done,pause-done`, `HL_GC_CENSUS_PAGES_ONLY=1`) so census collections never perturb timed walls. |

## Workloads

1. **`pragtical` (generated, deterministic, 201 modules / 20,019 LOC, strict null safety `--null-safety=strict:pragtical`)**:
   Modeled on Pragtical's real codebase structure:
   - `pragtical.core.*` (25 modules): `Position`/`TextRange`/`EditOp`, `TextBuffer`, `Document`, `Selection`, `UndoStack`,
     `SyntaxToken`, `SyntaxGrammar`, `Tokenizer`, `Highlighter`, `Command`/`CommandRegistry`, `Keymap`, `Config`, `Theme`,
     `Workspace`, `ProjectIndex`, `SearchEngine`, `DiagnosticsStore`, `CompletionStore`, `EventBus`, `StatusModel`,
     `PluginDescriptor`, `PluginContext`, `Plugin`, `EditorCore`.
   - `pragtical.syntax.*` (25 modules): 25 language grammars implementing `SyntaxGrammar`.
   - `pragtical.ui.*` (30 modules): `Rect`, `Color`, `DrawList`, `View`, `DocView`, `RootView`, plus 24 concrete editor views.
   - `pragtical.plugins.*` (120 modules): 30 plugins × 4 modules each (`State`, `Actions`, `Panel`, `Plugin`).
   - `pragtical.app.Main` (1 module): wires all 25 grammars, 30 views, and 30 plugins; runs a deterministic editing/render pass
     and prints checksum `283697` (verified on `out/sdk/bin/hl` across all worker counts).
   - **Leaf edit**: 1 numeric bias literal inside `pragtical.plugins.p15_tasks.TasksActions.analyzeDocument` (1 function retyped, 1 regenerated).
   - **Core signature edit**: add `?originTag:Int` to `pragtical.core.Document.applyEdit` (32 functions retyped across core + all 30 plugins, 33 regenerated).

2. **`ui-showcase` (real `packages/ui/examples/ui_showcase`, 484 modules / 105,671 LOC)**:
   The largest real GUI/editor-like Haxeon application in this repository: 59 app modules copied into an isolated temp directory
   plus 425 dependency modules across 7 first-party packages (`haxeon-ui`, `haxeon-canvas`, `haxeon-editor`, `haxeon-gpu`,
   `haxeon-platform`, `haxeon-platform-core`, `haxeon-plugin-core`) with checked-in NativeKit FFI `.hxi`/`.hxmap` projections and
   `--dependency-root=` markings matching `haxeon build`. Heavily exercises `@:struct` value types (`Color`, `Insets`, `Point`,
   `Size`, `Rect`, `UiFrameMetrics`, etc.).
   - **Leaf edit**: 1 string literal inside `pages.OverviewPage.frameNodesText` (1 function retyped, 1 regenerated).
   - **Core signature edit**: add `?budgetTag:Int` to `UiExplorer.keyed` (called ~500 times across showcase pages/components; 246 functions retyped, 73 regenerated).

## Worker-count scaling results

All sizes in MiB (`bytes / 1,048,576`); all times in milliseconds (wall clock).

### 1. `pragtical` — HL target (`--target=hl`, development)

| Workers | Threads | Cold (ms) | No-op (ms) | Leaf p50 (ms) | Leaf p95 (ms) | Post-idle leaf (ms) | Core sig (ms) | Cold alloc (MiB) | Leaf alloc (MiB) | Sig alloc (MiB) | Settled live (MiB) | Idle live (MiB) | Peak RSS (MiB) | Idle RSS (MiB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `1` | 1 | 394.3 | 1.8 | 14.4 | 18.7 | 13.1 | 86.7 | 187.4 | 4.3 | 58.2 | 31.1 | 29.9 | 218.9 | 104.0 |
| `2` | 2 | 294.3 | 1.7 | 14.5 | 20.8 | 15.2 | 84.7 | 202.6 | 4.3 | 56.4 | 30.7 | 30.0 | 227.8 | 104.3 |
| `4` | 4 | **249.2** | 1.8 | 15.6 | 21.0 | **11.0** | **69.8** | 205.6 | 4.3 | 58.0 | 30.7 | 30.1 | 229.7 | 104.4 |
| `auto` | 8 | 261.7 | **1.5** | **13.1** | 19.4 | 14.1 | 73.4 | 211.4 | 4.3 | 60.1 | 30.7 | 30.1 | 235.9 | 105.3 |

Additional invariants (`pragtical`, HL):
- Functions: `2,318` typed on cold; `0` on no-op; `1` retyped / `1` regenerated / `16` stage rewrites on leaf edit; `32` retyped / `33` regenerated / `1,041` stage rewrites on `Document.applyEdit` signature edit.
- Per-edit settled live growth: `0.0–0.1 MiB` (flat); post-signature `late_server_live_bytes`: `33.9–34.1 MiB`; idle file-backed RSS (`RssFile`): `34.4–35.0 MiB`.
- Post-idle leaf edit allocation: `5.0 MiB` (vs `4.3 MiB` warm — `+0.7 MiB` to decode from evicted query store, zero latency penalty).
- Cold phase scaling (`1t → 2t → 4t → 8t`): `frontend` `80.1 → 52.9 → 44.1 → 60.3 ms`, `typing/lowering` `160.9 → 114.8 → 85.0 → 72.1 ms` (2.23×), `ir-assembly` `76.3 → 64.0 → 59.2 → 51.9 ms` (1.47×), `incremental-backend` `37.1 → 28.8 → 26.9 → 34.1 ms`.

### 2. `pragtical` — AOT/C target (`--target=hlc`, development C codegen)

| Workers | Threads | Cold (ms) | Leaf p50 (ms) | Leaf p95 (ms) | Core sig (ms) | Cold alloc (MiB) | Leaf alloc (MiB) | Sig alloc (MiB) | Total C files | Leaf ΔC | Sig ΔC | Peak RSS (MiB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `1` | 1 | 481.9 | 31.5 | 33.4 | 149.1 | 273.3 | 24.9 | 111.1 | 208 | 2 | 36 | 307.2 |
| `2` | 2 | 349.7 | 30.3 | 32.5 | 114.5 | 283.7 | 25.8 | 116.5 | 208 | 2 | 36 | 315.2 |
| `4` | 4 | 287.1 | 39.0 | 40.1 | 99.5 | 287.9 | 27.5 | 120.0 | 208 | 2 | 36 | 313.3 |
| `auto` | 8 | **273.5** | **28.5** | 33.4 | **91.5** | 294.0 | 30.1 | 125.5 | 208 | 2 | 36 | 317.9 |

### 3. `ui-showcase` — HL target (`--target=hl`, development)

| Workers | Threads | Cold (ms) | No-op (ms) | Leaf p50 (ms) | Leaf p95 (ms) | Post-idle leaf (ms) | Core sig (ms) | Cold alloc (MiB) | Leaf alloc (MiB) | Sig alloc (MiB) | Settled live (MiB) | Idle live (MiB) | Peak RSS (MiB) | Idle RSS (MiB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `1` | 1 | 7,570.4 | 5.5 | 2,503.1 | 2,570.3 | 2,718.3 | 3,788.7 | 3,868.3 | 1,180.9 | 2,064.8 | 207.9 | 196.4 | 1,120.8 | 308.8 |
| `2` | 2 | 5,794.4 | **3.8** | **2,487.3** | 2,594.4 | 2,819.5 | 3,685.0 | 4,036.8 | 1,181.0 | 2,102.7 | 206.2 | 197.2 | 1,112.6 | 306.6 |
| `4` | 4 | 5,006.8 | 5.4 | 2,620.7 | 2,679.1 | 2,744.8 | **3,673.0** | 4,222.6 | 1,181.0 | 2,109.3 | 206.3 | 197.4 | 1,140.7 | 314.5 |
| `auto` | 8 | **4,575.5** | 5.6 | 2,637.9 | 2,670.9 | 2,826.2 | 3,837.9 | 4,472.7 | 1,181.0 | 2,121.7 | 206.5 | 197.5 | 1,198.5 | 310.2 |

Additional invariants (`ui-showcase`, HL):
- Functions: `10,332` typed on cold; `0` on no-op; `1` retyped / `1` regenerated / `729` stage rewrites on leaf edit; `246` retyped / `73` regenerated / `2,102` stage rewrites on `UiExplorer.keyed` signature edit.
- Per-edit settled live growth: `0.0–0.1 MiB` (flat); post-signature `late_server_live_bytes`: `233.1–234.5 MiB`; idle file-backed RSS (`RssFile`): `36.6–37.3 MiB`.
- Idle pause reduces resident memory by **~73%** (`1,112–1,199 MiB` peak RSS → `307–315 MiB` idle RSS).
- Cold phase scaling (`1t → 2t → 4t → 8t`): `frontend` `485.7 → 318.0 → 252.0 → 208.7 ms` (**2.33×**), `typing/lowering` `1,235.2 → 912.9 → 734.8 → 643.8 ms` (**1.92×**), `ir-assembly` `5,003.6 → 3,954.5 → 3,542.0 → 3,303.4 ms` (**1.51×**), `incremental-backend` `443.3 → 327.5 → 260.1 → 225.4 ms` (**1.97×**).

### 4. `ui-showcase` — AOT/C target (`--target=hlc`, development C codegen)

| Workers | Threads | Cold (ms) | Leaf p50 (ms) | Leaf p95 (ms) | Core sig (ms) | Cold alloc (MiB) | Leaf alloc (MiB) | Sig alloc (MiB) | Total C files | Leaf ΔC | Sig ΔC | Peak RSS (MiB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `1` | 1 | 8,253.3 | **2,874.7** | **2,912.0** | 6,706.5 | 4,705.1 | 1,378.5 | 2,504.8 | 513 | 3 | 40 | 1,496.2 |
| `2` | 2 | 6,325.9 | 3,190.4 | 3,204.3 | 4,993.5 | 4,777.9 | 1,381.7 | 2,526.6 | 513 | 3 | 40 | 1,463.0 |
| `4` | 4 | 5,991.3 | 3,231.1 | 3,464.0 | 4,814.4 | 4,958.5 | 1,384.5 | 2,554.7 | 513 | 3 | 40 | 1,478.5 |
| `auto` | 8 | **5,928.0** | 3,170.0 | 3,172.9 | **4,709.3** | 5,192.6 | 1,388.3 | 2,585.7 | 513 | 3 | 40 | 1,486.3 |

## Determinism verification across worker counts

Every output artifact across `workers ∈ {1, 2, 4, auto (8)}` was **100% byte-for-byte identical**:

| Workload | Target | Artifact / stage | Result | SHA-256 (identical for 1, 2, 4, auto) |
| --- | --- | --- | --- | --- |
| `pragtical` | `hl` | Cold `.hl` | **PASS** | `922762d21f555b9613a00d384fb74cee80d4246c36a0371c61ffc3b63730fa7e` |
| `pragtical` | `hl` | Post-leaf-edit `.hl` | **PASS** | `397ee3db3a80c031eef26ed03fcb65278e2f71731e4eb47e3c0696b3e938c229` |
| `pragtical` | `hl` | Post-signature-edit `.hl` | **PASS** | `14781d42f26b2e4750b992e163e1fe72187e82841eb644f36ba5b8a285bb1508` |
| `pragtical` | `hl` | Runtime VM execution | **PASS** | stdout checksum `283697` on all 4 worker counts |
| `pragtical` | `hlc` | Cold C tree (208 files) | **PASS** | `2eba1395eafce56dd4c1661d4a9d43c3502b9346966861a0b336f01b2e393a38` |
| `pragtical` | `hlc` | Post-signature C tree | **PASS** | `3bbb9868992013f53f1422f3db50fbe987f10bed46b8397e07b0acf7c582e30b` |
| `ui-showcase` | `hl` | Cold `.hl` | **PASS** | `a568a0e6099be204050c2c72318bc7153d9088e1adfa397af62fe570b7f04897` |
| `ui-showcase` | `hl` | Post-leaf-edit `.hl` | **PASS** | `f35ad7f5d9a362710da046a87b8542203fffe33578cde7c85479783bfbacef7c` |
| `ui-showcase` | `hl` | Post-signature-edit `.hl` | **PASS** | `ce666d3d50098655cf9641c3f7f6fb3aad93606955b7d047328a42461f0f6e34` |
| `ui-showcase` | `hlc` | Cold C tree (513 files) | **PASS** | `09e9195d910e6f6a074b0f4fa946598764af797add31dc10641698e358cec650` |
| `ui-showcase` | `hlc` | Post-signature C tree | **PASS** | `06f8fc67c486f49b8a3c1197bd2ff22d4ae8952fcda7206b8a6cc6fc95c5c347` |

## Scaling bottlenecks discovered

1. **Critical: Value-struct IR passes break incremental leaf-edit latency on `ui-showcase` (~2.5 s / 1.18 GiB vs 13–15 ms / 4.3 MiB on `pragtical`)**.
   On `ui-showcase`, editing a single string literal in `pages.OverviewPage.frameNodesText` retypes only **1 function** and
   regenerates only **1 function**, with `frontend` (1.8–2.9 ms), `typing/lowering` (21 ms), `incremental-backend` (3.5 ms), and
   `output-backend` (3.6 ms) totaling **~30 ms**. Yet `ir-assembly` consumes **2,421–2,531 ms** (97% of build wall time),
   allocates **1,181 MiB** (12.9M objects, 12 GC cycles), triggers **729 stage rewrites**, and **does not scale with workers**
   (`2,503 ms` at 1t → `2,638 ms` at 8t).

   A `--verbosity=diagnostic` pass profile of that 1-function leaf edit isolates the exact passes:

   | IR pass | Time (ms) | Allocated (MiB) | Objects (k) | Share of leaf edit |
   | --- | ---: | ---: | ---: | ---: |
   | `scalar-arguments` (`IrScalarArguments`) | 1,699 | 812.4 | 10,072 | **68%** |
   | `value-scalar-replacement` (`IrValueScalarReplacement`) | 440 | 149.1 | 1,679 | **18%** |
   | `value-constructor-joins` (`IrValueConstructorJoins`) | 125 | 104.4 | 269 | **5%** |
   | `inliner` (`IrInliner`) | 94 | 46.9 | 138 | **4%** |
   | All other ~35 IR passes combined | ~40 | ~25 | ~430 | **~2%** |

   `stage visits` confirms whole-program visits over 12,673–15,337 functions (`value-scalar-replacement=15337+15337`,
   `scalar-arguments=12673+12673`, `value-constructor-joins=12673+12673`) on every edit when `@:struct` value types are heavily
   used. Because Pragtical's UI will sit on `haxeon-ui` (and its value structs), incrementalizing/narrowing `IrScalarArguments`,
   `IrValueScalarReplacement`, and `IrValueConstructorJoins` is the **#1 latency priority** before full Pragtical UI conversion.

2. **`ir-assembly` limits cold and signature-edit thread scaling past 4 workers**.
   On `ui-showcase` cold HL builds, `frontend` (2.33×), `typing/lowering` (1.92×), and `incremental-backend` (1.97×) scale cleanly
   to 8 threads, whereas `ir-assembly` reaches only **1.51×** (5,004 → 3,303 ms) and stays **flat (~1.0×)** on the 246-function
   `UiExplorer.keyed` signature edit (`3,440 → 3,340 → 3,434 ms`). On `pragtical` (201 modules), `4` threads is actually faster
   than `8` (`auto`) for HL cold (`249.2 ms` vs `261.7 ms`) and HL signature edit (`69.8 ms` vs `73.4 ms`) because 8 workers add
   ~12–16 ms of frontend/backend thread coordination and +12.8% cold allocation (`187.4 → 211.4 MiB`).

3. **AOT/C (`--target=hlc`) leaf edits re-emit full-program C before file-diffing**.
   HLC correctly limits disk writes to **2 of 208 C files** on `pragtical` and **3 of 513 C files** on `ui-showcase` (keeping
   downstream Ninja incremental C builds minimal), but the compiler's own C emitter allocates `24.9–30.1 MiB` on a `pragtical`
   leaf edit (vs `4.3 MiB` on HL, 5.8×) and adds `+370–550 ms` on `ui-showcase` leaf edits (`2,875–3,231 ms` vs `2,487–2,638 ms`
   on HL).

4. **Idle memory behavior is already strong and worker-count invariant**.
   Settled live heap (`30.7–31.1 MiB` on `pragtical`; `206.2–207.9 MiB` on `ui-showcase`), idle live heap (`29.9–30.1 MiB`;
   `196.4–197.5 MiB`), and idle RSS (`104–105 MiB`; `307–315 MiB`) vary by <1.5% across `1`, `2`, `4`, and `8` workers, with
   zero per-edit live heap leak (`0.0–0.1 MiB` growth) and a ~73% RSS drop after idle pause on `ui-showcase`.

## Recommended v1.0 / Pragtical budgets (HL development compile server)

Budgets assume `haxeon-aot serve` with default (`auto`) or `4` workers on a modern desktop CPU (x86-64 / ARM64, ≥8 cores):

| Metric | Pure editor / plugin scale (~200 modules / ~25k LOC) | Measured (`pragtical`, `4t` / `auto`) | Full GUI editor scale (~500 modules / ~100k LOC + `haxeon-ui`) | Measured (`ui-showcase`, `4t` / `auto`) | Status |
| --- | ---: | ---: | ---: | ---: | --- |
| Cold compile (HL dev) | **≤ 750 ms** | 249 / 262 ms | **≤ 5,000 ms** | 5,007 / 4,576 ms | Met (`auto`) |
| Warm no-op rebuild | **≤ 10 ms** | 1.8 / 1.5 ms | **≤ 15 ms** | 5.4 / 5.6 ms | Met |
| Leaf 1-plugin body edit (p50) | **≤ 50 ms** | 15.6 / 13.1 ms | **≤ 100 ms** | 2,621 / 2,638 ms | **Blocked on Bottleneck #1** |
| Leaf 1-plugin body edit (p95) | **≤ 100 ms** | 21.0 / 19.4 ms | **≤ 180 ms** | 2,679 / 2,671 ms | **Blocked on Bottleneck #1** |
| Post-idle-pause leaf edit | **≤ 100 ms** | 11.0 / 14.1 ms | **≤ 250 ms** | 2,745 / 2,826 ms | **Blocked on Bottleneck #1** |
| Core API signature edit | **≤ 250 ms** | 69.8 / 73.4 ms | **≤ 1,500 ms** | 3,673 / 3,838 ms | **Blocked on Bottleneck #1** |
| Settled server live heap | **≤ 80 MiB** | 30.7 / 30.7 MiB | **≤ 250 MiB** | 206.3 / 206.5 MiB | Met |
| Per-edit live heap growth | **≤ 1 MiB** | 0.0 / 0.0 MiB | **≤ 1 MiB** | 0.0 / 0.1 MiB | Met |
| Idle live heap (post-pause) | **≤ 75 MiB** | 30.1 / 30.1 MiB | **≤ 220 MiB** | 197.4 / 197.5 MiB | Met |
| Idle RSS (post-pause) | **≤ 160 MiB** | 104.4 / 105.3 MiB | **≤ 380 MiB** | 314.5 / 310.2 MiB | Met |
| Cross-worker determinism (`1`/`2`/`4`/`auto`) | **100% byte-identical** | PASS (HL + HLC) | **100% byte-identical** | PASS (HL + HLC) | Met |

### Summary takeaway

- **Memory budgets and cross-worker determinism are already green** at both 200-module (~105 MiB idle RSS) and 500-module / 105k LOC GUI-editor scale (~310 MiB idle RSS, zero leak, byte-identical `.hl` and `.c` outputs across `1`, `2`, `4`, and `8` threads).
- **Plugin-edit latency is already ~13–15 ms p50** on class-based editor code (`pragtical`).
- **One clear engineering action unlocks the full GUI-editor latency budget**: make `IrScalarArguments`, `IrValueScalarReplacement`, and `IrValueConstructorJoins` truly incremental on single-function edits when `@:struct` value types are present, removing the ~2.4 s / 1.18 GiB floor currently hit on `ui-showcase`.
