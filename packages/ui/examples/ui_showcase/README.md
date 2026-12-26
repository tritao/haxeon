# Haxeon UI Explorer

`ui_showcase` is the flagship interactive example for Haxeon UI, backed by
NativeKit for native platform and rendering services. A searchable component catalog leads into pages for Overview,
Controls, Text & Input, Layout, Scrolling & Data, Navigation & Overlays,
Gestures & Motion, and the Graphics pages, including a dedicated Decorations page. The app includes a global light/dark
switch and a collapsible inspector. Hover or click a preview widget to inspect
its resolved bounds, clipping, focus/hover/press state, semantic role/actions,
and nearby render tree; the inspector also includes a short API synopsis and
canonical Haxe usage example.

The Haxe widgets own composition, state, focus, event handling, and semantics.
Each frame follows the `UiContext.submit → native layout → render` path on both
desktop and WebAssembly. Text & Input includes multilingual editing and sends
selection, composition, and caret state to NativeKit's platform IME bridge.
Scrolling & Data demonstrates a model-backed `ListView` with 10,000 items and
reports the visible row range while materializing only the viewport window.

The Graphics Lab is a separate typed-graphics scene, drawn with the
lower-level graphics API rather than widgets: vector paths, Bézier curves,
stroke caps and joins, solid and linear gradient paints, image clipping and
opacity, multilingual shaping and caret hit testing, retained display lists,
path-cache diagnostics, and a depth-tested offscreen cube. It is the
deterministic graphics workload behind the visual regressions and benchmarks.
A run shows either the explorer or the lab, chosen at start (`--smoke-test` or
`--static-frame` on desktop, the URL's graphics mode on the web), and never
switches between them.

Build and run the desktop explorer with:

```sh
tools/showcase.sh
```

The example's `haxeon.toml` describes the same desktop program as a package of
its own, with the web host's diagnostic interface (`bindings/nativekit-ui-showcase.hxi`),
so `haxeon build` and `haxeon run` here, the editor and `haxeon lint` build and
type it as the script does. It is a friend of `haxeon-ui`, whose internals it
reads. The Graphics Lab's cube is a `MeshSurface` the showcase describes
(`ShowcaseCube.hx`); it needs no native code of its own.

CI runs the scenarios below through `haxeon run --project
packages/ui/examples/ui_showcase -- ...`: `--ui-smoke-test`,
`--ui-window-chrome-test`, `--static-frame --stats`, and, with every retained
frame verified, `--ui-scroll-measure` and `--ui-soak=1000`
(.github/workflows/nativekit-packages.yml).

The two smoke modes exercise the UI Explorer and the focused Graphics Lab,
respectively. `--static-frame` renders one canonical Graphics Lab frame, and
`--stats` prints its retained-list and path-cache counters:

```sh
tools/showcase.sh --ui-smoke-test
tools/showcase.sh --smoke-test
tools/showcase.sh --static-frame --stats
tools/showcase.sh --ui-visual-case=33 --stats
```

The native `--ui-visual-case=N` mode renders one deterministic Explorer page
and exits, which is useful for headless captures and focused resize/regression
checks. Case 33 is the Decorations page.

`--ui-soak=FRAMES` (with `--ui-soak-seed=N`, default 1) drives the explorer with
a seeded random walk of real input, one action a frame: clicks, drags, wheel
scrolls, keys and typed text anywhere in the window, page changes and theme
switches. At two checkpoints, after a warm-up and at the end, it settles on the
overview and reads what the renderer holds (live GPU resources, render targets,
images, custom paint and raster cache entries), and exits 24 when that kept
growing. Run it with `HAXEON_UI_VERIFY_LAYOUT=1 HAXEON_UI_VERIFY_RENDER=1
HAXEON_UI_VERIFY_RETENTION=1` to check every retained frame against a full one
on the way, and with `HAXEON_UI_SOAK_CENSUS=1` to print the runtime's heap
census and the renderer's counts at each checkpoint:

```sh
tools/showcase.sh --ui-soak=1000
```

`--ui-styled-measure` is the render-cost scene of styled text (ADR 0048): the
Styled Text page with a paragraph of 400 words in mixed runs (weights, slants,
sizes, code marks and links) whose styles shift by a word each frame, so every
frame shapes, lays it out and paints it again. Read it with the cost probes:

```sh
HAXEON_UI_LAYOUT_COST=1 HAXEON_UI_RENDER_COST=1 tools/showcase.sh --ui-styled-measure 2>&1 \
  | tools/cost-summary.py
```

`--page=<id>` starts on a catalog page (`controls`, `text`, `layout`, … as in
`ExplorerCatalog.hx`), and `--theme=light` or `--theme=dark` in that theme. The
web build takes both from its URL, as `index.html?page=controls&theme=dark`,
and follows the browser's preference without a theme.

The WebGL host starts in the UI Explorer. The visual suite captures both the
Graphics Lab and deterministic UI Explorer states: overview, dark/light and
focused controls, text editing, layout, a scrolled virtual list,
dialog/popup/menu overlays, a pointer-selected inspector widget, Gestures &
Motion, light-theme virtual-list and menu states, and selected TextArea text
with its glyphs visible above the selection, including a 110% fractional-scale
text frame. Graphics cases continue to cover canonical, compact, and wide
layouts, caret hit testing, light theme state, and a fixed animation frame:

```sh
tools/test-web-visual.sh
tools/test-web-visual.sh --ui-only
tools/test-web-visual.sh --ui-only --case ui-controls
tools/test-web-visual.sh --update  # intentionally refresh baselines
```

`--ui-only` is a faster component-focused loop. The explorer also exposes
`uiVisual=23` as a deterministic active-composition state and `uiVisual=33` as
the Decorations page for targeted browser capture. UI baselines live beside the
Graphics Lab references in `tests/golden/`; mismatches produce
`*-actual.png` and `*-diff.png` artifacts under `build-web/visual-diffs/`.

The browser bundle packages explicit IBM Plex Latin, Arabic, Hebrew, and
Japanese fonts plus Noto Emoji from the Skribidi test assets. Caret cases assert
code-point offset, affinity, and direction for Latin, Arabic, Hebrew, CJK, and
emoji runs, independent of fonts installed on the CI host.

The Web host uses a versioned linear-memory contract between C++, Haxeon, and
the browser:

- **`wasm32` (contract version 1, partitioned):** fixed linear memory split into
  `[0, 128 MiB)` for NativeKit's bounded dlmalloc host allocator and
  `[128, 256 MiB)` for the Haxeon `wasm32` managed guest heap.
- **`wasm-gc` (contract version 2, host-managed):** guest objects live in the
  browser engine's GC heap, so the host drops `NativeKit::wasm_host_allocator`
  and uses Emscripten's own native allocator with dynamic memory growth
  (`-sALLOW_MEMORY_GROWTH=1`, starting at 16 MiB). FFI scratch buffers and
  explicit native buffers (UI scene store, `NativeArena`) are allocated from
  Emscripten's allocator.

The browser compares the host `haxeon_memory_contract_*` exports with the guest
Wasm `haxeon.memory.contract` section before instantiating the guest, rejecting
any mismatch (such as loading a v1 `wasm32` guest against a v2 host).

On the web the same showcase project builds with its `web/` runner: the page
(`web/index.html`), the program's exports (`web/exports.txt`) and the native
host's CMake project (`web/CMakeLists.txt`), which subsets the fonts into the
host's `fonts/`. Its own C, the diagnostics the page reads, is the app's native
package (`native/`). `scripts/haxeon build --project packages/ui/examples/ui_showcase --target
wasm32` (or `wasm-gc`) builds the page, program, host and fonts into
`build/web/TARGET/`; `tools/build-web.sh` does that with
`NKUI_HAXEON_TARGET` and `NKUI_HAXEON_BUILD_MODE`. The program builds in
development mode, which keeps the metadata live editing patches through;
`--build-mode=release` builds it as published (the site's showcase is built so).
`--wasm-memory-stats` (wasm32) builds the program with its allocator's
statistics, and `--wasm-gc-allocation-count` (wasm-gc) with a count of its
allocations, for the benchmarks to read.
