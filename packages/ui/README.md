# Haxeon UI

NativeKit UI is the retained UI layer above NativeKit core and GPU. NativeKit
core owns windows, surfaces, input, IME, and shared graphics-image handles.
`NativeKit::gpu` owns the public `nkgpu_*` rendering contract and its Sokol
implementation. `NativeKit::ui` owns layout, text preparation, retained display
lists, `RenderPlan`, and `UiRenderer`, which submits UI work through
`nkgpu_*`. The Haxe framework owns `View`, `RenderNode`, state, focus, events,
gestures, semantics, animation, and widgets.

## Package integration

The package name is `haxeon-ui`. Managed bindings live in `haxeon.ui.*`, with
widgets and application hosting in its subpackages. It depends on
`haxeon-platform` and `haxeon-gpu`; C symbols, libraries, and CMake targets
retain their NativeKit names. Raw generated FFI modules retain their existing
names and are implementation details.

Initialize the native dependencies from the Haxeon root:

```sh
git submodule update --init --recursive vendor/nativekit
```

The text model comes from `../editor` (`haxeon.editor`). Direct compiler
tools accept `HAXEON_EDITOR_DIR` to select another editor package checkout.
UI has no dependency on a Materia or SceneKit checkout.

Compiler and native artifacts should live under Haxeon’s `out/` tree or an
explicit build directory, rather than inside the package’s source folders.

For an app that already owns a window and surface, attach a `UiOverlay` with
`UiOverlay.attach(window, surface, events, logicalWidth)`. Add the step from
`frameStep(view, frame, tick)` to the app's frame submission after its GPU work.
Call `invalidate()` when app state read by the view changes. The overlay owns its
UI resources, including any font collection supplied to `attach`.

For a whole application on a surface its embedder owns and drives, such as an
Android activity's, use `EmbeddedUiHost.attach(create, surface, events, fonts,
width, height, scale, touchPrimary)`. The embedder polls `host.events`, which
bring the surface's readiness, size and input, and calls `frame(timeSeconds)`; it
hands Back and the safe area to `back()` and `setSafeArea(...)`, and disposes the
host before its fonts. With `events` null the host makes the pump for the
NativeKit the embedder initialized and disposes it with itself; a pump the
embedder gives stays the embedder's.

## Search pickers and tooltips

`widgets.commands.SearchPicker` owns input focus, a virtualized result viewport,
keyboard routing, selection reveal and popup sizing. Retain its instance across
builds and supply a `SearchPickerModel` plus a row builder. The model owns queries,
results, selection and activation; the builder receives selection, hover and
tooltip-dismissal revision values. `CommandPalette` uses this same surface with
a command-registry adapter. `ShortcutKeycaps` renders shortcut alternatives and
chords independently of command or file models.

`widgets.overlays.Tooltip` accepts either explicit x/y offsets or a preferred
`placement` side. Side positioning supports `delaySeconds`, optional bounding
rectangles and a `TooltipHoverGroup` for switching between neighboring anchors
without restarting the initial delay. Wrap the window content in
`TooltipOverlayHost` to lift tooltip surfaces above clipped containers.

Run the picker interaction tests with the package's tests project:

```sh
scripts/haxeon test --project packages/ui -- --filter SearchPicker
```

Virtualized trees, lists and grids describe their visible window from the
offset and follow it (`ScrollController.follow`), so offset changes run their
body again and the window is rebuilt.
Ordinary scroll views move their retained content in place. Viewport resizing and
offset clamping settle virtual content before painting. The regression tests in
`tests/src/VirtualScrollTests.hx` cover cached views, wheel and animated scrolling,
horizontal grid windows, resizing and shrinking data without a selection click.

## Component Lab

The Haxe package `haxeon.ui.lab` provides a reusable isolated-component
browser. `ComponentStory` describes one stable view case,
`ComponentStoryRegistry` collects application and library stories, and
`ComponentLab` renders the catalog surface using ordinary UIKit
views. The same story IDs can be selected by interactive desktop hosts or
deterministic screenshot runners, keeping component development and visual
regression coverage on one definition.

Layout is solved in Haxe by `haxeon.ui.layout.LayoutSolver` (ADR 0009), and each submit hands
NativeKit the bounds of every node and where its text goes. NativeKit builds the scene from them:
transforms, clips, content bounds, text shaped at the width it was given, and the paint
primitives in paint order. The solver also answers hit tests (`LayoutSession.hitTest`) from the
geometry it resolved. Skribidi and NanoVG remain private implementation dependencies. Haxe
paint callbacks record one retained display list per custom node; the layout compiler inserts those
commands at the node's marker so custom drawing shares the same transforms, clipping, and sibling
order as boxes, text, and images. `ScrollController` owns scroll offsets and input; layout only
clips.

The C layout bridge is a scene store the session owns: a header, fixed
`nkui_layout_scene_node` records, a word array for a patch's removed IDs and
child lists, the records' UTF-8 text, and the run tables of text with runs
(`RenderNode.textRuns`: its shaping styles, shaping runs and paint runs). Haxe
reserves room with
`nkui_layout_session_reserve_scene`, writes the records in place through the
store's span, and commits them with `nkui_layout_session_commit`; nothing is
encoded or copied between them. Capacity grows with the tree up to a 64 MiB
bound. The session validates the header, counts, text ranges, IDs, and geometry
before replacing its tree. Each record is a scene record:
how the node paints and where the solver placed it; no layout input reaches
NativeKit. Text is measured for layout with `nkui_layout_session_measure_text`,
on the session's fonts and from its shaping runs; paint runs never reach
measurement.

Custom nodes can provide intrinsic dimensions and an optional baseline through
their `LayoutContent`, or the session's measure callback. The solver keeps each
node's last measurements while the same content at the same version measures it
with the same constraints; changing the version invalidates only that node's
measurements. Haxe callers can use `RenderNode.custom` with
`LayoutMeasuredContent` for canvas, native-view, and editor surfaces, or
`LayoutImageContent` for immutable image dimensions. For content that also
paints, `LayoutRenderableContent` pairs a provider with a retained Canvas
display list and repaints only when its version or resolved geometry changes.
The painter receives local-node geometry while the helper applies the resolved
clip and transform. `measureStats()` exposes cumulative cache hit/miss counts
for profiling.

The Haxe style resolver caches pure computed-style resolutions and returns
detached forks to callers, so mutating a resolved style cannot modify the
shared cache entry. `ComputedStyle.toLayoutStyle()` preserves the complete
FIT/GROW axis policy, including `min`, `max`, and `growWeight`.

GROW axes also accept a positive `growWeight`. Equal weights preserve the
normal equal-share behavior; for example, `LayoutAxis.grow(0.0, 0.0, 4.0)`
receives four times the unconstrained space of a sibling with weight `1.0`.
Space a weighted child cannot take past its maximum goes to the other growing children.
A growing child starts from its content's size; give `LayoutAxis.grow` a
`basis` to start from that length instead, as CSS `flex-basis` does, so
`LayoutAxis.grow(0.0, 0.0, 1.0, 0.0)` siblings share a row equally whatever
their content, down to their content's minimum.
Main-axis free space is controlled with `LayoutStyle.childDistribution`, which
supports start, center, end, space-between, space-around, and space-evenly.
`childAlignX` and `childAlignY` now describe cross-axis alignment; distribution
owns the axis selected by `direction`.
`childAlignX` uses `LayoutAlignmentX` and `childAlignY` uses `LayoutAlignmentY`;
`LayoutAlignmentY.Baseline` is available for `childAlignY` in horizontal rows;
the solver aligns text baselines and bottom-aligns children without baseline
metrics.
Set `LayoutStyle.wrapMode` to `LayoutWrapMode.Wrap` to flow children onto
additional rows or columns. `rowGap` and `columnGap` keep the two axes
unambiguous; wrapping distributes main-axis free space independently per line.
`LayoutStyle.lineDistribution` shares the room across the flow among the lines,
with the same policies as `childDistribution`; within its line a child aligns as
`childAlignX`, `childAlignY` or its own `alignSelfY` say.
Set `LayoutStyle.alignSelfY` to override the parent cross-axis alignment for an
individual child; `LayoutSelfAlignment.Baseline` is meaningful in horizontal
rows.
Set `LayoutStyle.grid` to a `GridTemplate` to lay children out in a grid
(ADR 0049): fixed, fit and fraction tracks, or columns that repeat to fill the
width. A child's `gridItem` places it and spans tracks, and `alignSelfX` with
`alignSelfY` align it in its cell.

Skribidi provides shaping, bidirectional text, line breaks, and glyph atlases;
the solver places each text block, and NativeKit shapes it at that width.
`LayoutRenderCompiler` turns the resolved snapshot and attached custom paints
into one ordered render plan. `UiRenderer` owns UI-specific drawing vocabulary
such as paths, glyphs, images, and image composition, while NativeKit GPU owns
passes, resources, GPU state, and backend submission.

Configure `native/` directly; its standalone build adds Haxeon’s pinned
`vendor/nativekit` checkout and enables the GPU dependency. `NATIVEKIT_DIR` or
`NKUI_NATIVEKIT_DIR` can select another native checkout. The public CMake targets are `NativeKit::nativekit`, `NativeKit::gpu`, and
`NativeKit::ui`. Sokol headers, configuration, runtime ownership, and resource
handles stay inside `modules/gpu`. The canonical UI shaders are split by family
under `shaders/`; their GLSL, HLSL5, and MSL source variants are checked in as
`native/src/render/ui_shader_sources.h`, so ordinary builds do not require
`sokol-shdc`. The generator is the standalone [Sokol shader compiler](https://github.com/floooh/sokol-tools/blob/master/docs/sokol-shdc.md).

After editing a shader, regenerate the header with
`SOKOL_SHDC=/path/to/sokol-shdc tools/generate-shaders.sh`. Run
`SOKOL_SHDC=/path/to/sokol-shdc tools/check-shaders.sh` to verify the
generated header is current.

```sh
cmake -S native -B build-ui -GNinja
cmake --build build-ui
ctest --test-dir build-ui --output-on-failure
```

The `nativekit_ui_layout_invariants` test runs 2,000 deterministic randomized
trees by default. Increase coverage for sanitizer jobs with, for example,
`NKUI_LAYOUT_FUZZ_CASES=100000 build-ui/nativekit_ui_layout_invariants_test`.

The Haxe framework showcase (for both desktop and web) lives under `examples/ui_showcase`.
The framework's tests are the tests
project in `tests` (`@:test` functions in `tests/src`, helpers in
`tests/support`), run with `scripts/haxeon test --project packages/ui`; on Linux
without a display, run it under `xvfb-run -a`. Generated bindings are regenerated with
`tools/update-haxeon-hxi.sh` and verified with its `--check` option.

`FontCollection.addDefaultFonts()` enables script and missing-character
lookup on desktop. On Linux, Fontconfig is queried for the actual missing Unicode scalar,
with a monospace preference for terminal text. Loaded glyph coverage is checked
before accepting a fallback. Common-script symbols can use that font even when
the surrounding run resolves to Latin or another script. Each collection caches
successful lookups, misses, and loaded font handles. macOS queries Core Text for
the missing character; Windows verifies coverage in its registry candidates.
A system face loaded this way brings its family's bold, italic and bold italic
faces, so `FontWeight.Bold` and `FontStyle.Italic` select real faces.
Web builds include IBM Plex Sans in the native UI Wasm module. Applications
can load additional fonts as assets; the faces of one family (Regular, Bold,
Italic) are matched by the weight and slant each file declares. The native
`nativekit_ui_system_fonts` test checks the callback and platform discovery.

Code editors opt into `TextField.codeWordBoundaries` (also available on
`TextEditorLayout`). The default remains natural-language segmentation.
The native layout owns the shared policy used by double-click selection, word
selection dragging, word navigation, and word deletion. Code mode groups Unicode
letters, marks, numbers, and connector punctuation into identifiers; punctuation
and whitespace form separate runs, while emoji graphemes stay indivisible.
CamelCase and snake_case remain whole identifiers. Standard forward word movement
includes trailing whitespace; macOS forward movement stops at the run end.
Changing this policy does not reshape text or invalidate glyph geometry.

A retained `TextLayout` is painted with `setPaintRuns`: sorted, disjoint
`TextPaintRun` values, each a code point range painted with a `TextPaint`: an
optional glyph color, `TextDecorationLine.Underline` or `Strikethrough` lines
(in their own color if given), and an optional mark behind the glyphs. Paints
are immutable and shared, so a highlighter makes one for each token kind. Each shaped cluster takes the
run at its first code point. Lines sit where the glyphs' faces put underlines
and strikeouts, and marks span their line's height; in bidi text both follow
each visual piece. Paint runs never reshape the text: colors recolor prepared
glyphs and reuse atlas entries, while marks and lines are prepared with them.
An empty array clears them. Replacing text or updating the layout clears runs,
while `setColor` changes the fallback color and keeps them.

Single-row terminal layouts can use `TextLayout.setGridPositions` to supply a
physical x coordinate for every codepoint boundary. Repeated positions represent
combining clusters; a wide character spans multiple cells. The native renderer
projects each shaped cluster into that span, fitting wider fallback glyphs
horizontally while preserving their vertical metrics. The row keeps its shared
atlas, source text, color ranges and glyph batches. Carets and hit testing use
the projected positions. Grid changes invalidate published geometry without
reshaping or rerasterizing glyphs. An empty array restores natural spacing;
text updates clear the grid. Ordinary text layouts keep their natural spacing.

The virtualization paths can be measured independently with:

```sh
NATIVEKIT_BUILD_DIR=/path/to/build-ui \
tools/run-ui-program.sh nativekit_ui_virtual_list_bench
```

This runs 10,000- and 100,000-item fixed, model-backed, and tree collections,
reports the built row/node window, model extent/child calls, and submit time,
and fails if the logical item count increases the materialized viewport beyond
its overscan bound or a kept frame is not reused. Its ctest,
`nativekit_ui_virtual_list_bench`, runs with the other UI programs.

`VirtualViewport` contains the fixed-extent range math used by `VirtualList`;
`VirtualGrid` composes it on both axes, so table and grid widgets can reuse the
same windowing primitive without duplicating scroll-boundary behavior.
`TableView` adds fixed-width `TableColumn` metadata, sticky headers, row
selection, and accessible grid/row/cell semantics on top of that body.

Model-backed `ListView` and `TreeView` use an estimated extent for items that
have not entered the materialization window. Models must provide a positive
`estimatedExtent()` and report `extentIsUniform()` when that estimate is exact
for every item; uniform models skip extent callbacks entirely. Model revisions
must still change whenever keys, structure, content, or extents change.

This lazy path is safe for fixed-height models and for variable-height models
whose estimates are acceptable during convergence. An optional exact
`totalExtent()` lets ListView expose an exact `maxScrollY` without visiting
every row, while sparse prefixes remain estimated until rows are measured.
Both controls preserve the visible row anchor when measured rows correct a
prefix before the viewport. TreeView receives root keys and default-expansion
state through one bulk range call while still indexing collapsed branches
lazily.

## Virtualization and resolved-scene status

The remaining virtualization follow-ups from the initial implementation are
now covered:

1. Variable-height ListView and TreeView measurements preserve the visible
   row and its intra-row pixel offset when measured prefixes change.
2. ListView models may provide an exact `totalExtent()` summary, allowing
   `maxScrollY` to converge without visiting every row; sparse prefixes still
   use the logarithmic estimate index.
3. TreeView models provide `rootRange(start, count)` metadata, including
   default expansion state, so root metadata crosses the model boundary in a
   bulk operation.
4. Accessibility projection and window-decoration regions now share the
   `ResolvedLayoutItem.clippedViewportBounds()` geometry helper. Native
   rendering and raster caching read the paint fields Haxe publishes in each record.

The branch has been replayed on current `main`; rerun the native UI suite,
Haxe framework smoke, virtualization/hit-test benchmarks, and visual
regressions before publication.

`ListView` and `VirtualGrid` remain separate public controls: ListView owns
one-dimensional model-backed collections, while VirtualGrid owns two-axis
table/grid windows. They should continue sharing internal virtualization
primitives rather than becoming one combined widget. `VirtualList` can remain
as a small fixed-row primitive while callers migrate to a uniform ListView
model where model semantics are needed.

An application's root is a component (a struct `Component`) over observed state,
submitted with `UiContext.submit` every frame. When it equals the root submitted
before and nothing it read has changed, the submitted tree and layout are reused
whole; a change rebuilds only the components that read it. Reuse is invalidated
by state, interaction, stylesheet/theme, animation, and gesture revisions;
`frame.deltaSeconds` is still advanced by the animation and gesture systems, but
ordinary frame-time jitter does not invalidate an otherwise unchanged frame.
What a root shows of its own frames (metrics, a snapshot of the tree) is
sampled into observed state after a frame, never read while building: a build
that reads anything else keeps showing what it read when it last ran.
A plain root (not a component) is built whole on every submit: reuse needs a
component's tracked reads and inputs to tell that nothing changed.

## Commands, shortcuts, and edit history

`UiContext.commands` is the application command surface for menus, toolbars,
command palettes, and keyboard shortcuts. Commands are grouped into scopes;
the most recently activated scope wins, so a viewport or modal editor can
override a global action without replacing it:

```haxe
var history = new EditHistory();
context.commands.installHistoryCommands(history);
context.commands.register(new Command("scene.delete", "Delete",
    function() deleteSelection(),
    new Shortcut(UiKey.Delete)));

context.commands.pushScope("viewport");
// ... build the viewport/editor UI ...
context.commands.popScope("viewport");
```

`Command` exposes enabled and checked predicates for command-bound controls.
When application state changes outside a command action, call
`context.commands.refresh()` so cached UI submissions are invalidated.
`EventDispatcher` routes unhandled key-down chords to the active command
registry, while focused widgets can consume a key event first.

Action controls register `RenderNode.onActivate` for primary pointer clicks and
semantic keyboard/accessibility activation. Raw `Click` events retain their
mouse button, so secondary/context-menu and middle-button behavior stays
available without invoking the primary action. Pressed feedback is primary-only,
and click synthesis requires matching press/release buttons on the same target.
The activation test (`scripts/haxeon test --project packages/ui -- --filter activation`)
verifies these rules across shared controls.

Contextual commands use `CommandContext` to receive the active
`EditorDocument`, selected object IDs, viewport ID, typed parameter accessors,
and invocation source. Set it once per active editor context with
`context.setCommandContext(...)`; widgets can read the same value through
`BuildContext.commandContext`.

`EditHistory` supports direct edits, compound transactions, undo/redo, and
continuous-edit coalescing. Give adjacent edits the same coalescing key and
merge their final state in the operation's merge callback to keep a drag or
slider gesture as one undo step. `EditHistory` can then be bound to the
standard Ctrl+Z/Ctrl+Y commands above. For document-owned edits, use
`EditorDocument.apply(...)` or `EditorDocument.begin(...)`; its savepoint
state makes undoing back to the saved history state clear the document's dirty
flag.

`PropertyDescriptor` and `PropertyEditor` provide the first inspector layer for
bool, integer, float, text, and enum values. Descriptors own model read/write
hooks, range and option validation, units, defaults, and read-only policy.
Mixed values are preserved for multi-selection; edits apply to the active
`EditorDocument`, so reset, slider, and text commits participate in undo/redo.

`PropertyInspector` composes those editors into a scrollable, sectioned
inspector. Pass descriptors directly to group them by descriptor category, or
pass explicit `PropertyInspectorSection` values when the application needs a
stable editor-specific order and section labels. Both are descriptions, made
again each build: drafts, errors and edits in flight live with each editor's
mount, and whether a section is open with the inspector's. A section opens as
its `expanded` gives, and again when a later description gives a different
value; `onSectionExpanded` reports the user's toggles, so the application can
persist that preference with the workspace and give it back. An application
that keeps a `PropertyInspectorController` and gives it to each description
(`controller`) owns that state instead: open sections, each row's draft, error
and edit in flight, and the scroll position (`scroll`, which a parent that
scrolls the inspector uses) outlive the mount, so an editor that keeps one per
selected object shows an object selected again as it was left.

Application types can extend that inspector without changing NativeKit's core
property enum. Register a `PropertyEditorExtension` in a
`PropertyEditorRegistry`, then use `PropertyType.Custom("sim.vec3")` and
`PropertyValue.Custom("sim.vec3", value)` in a descriptor. The extension owns
payload equality, formatting, parsing, validation, and its inspector `View`;
its `apply` callback routes edits through the same document history as built-in
controls. This is the intended boundary for simulation/CAD values such as
vectors, transforms, entity references, assets, colors, and curves.

`DockWorkspaceModel` stores a versioned, view-independent layout tree of
panels, tab groups, and ratio-based splits. `DockWorkspace` renders that tree
through `SplitView` and `Tabs`, building only the active tab page. The model
supports activation, close/open, docking mutations, split-ratio updates,
snapshots, JSON persistence, and `dock.close`/`dock.reset` command
registration. `DockWorkspaceInteraction` adds pointer-driven tab dragging and
resolved-geometry drop-zone targeting while keeping storage application-owned
through `DockWorkspacePersistence`. Persist its `DockWorkspaceSnapshot`
alongside project or user preferences; panel content and document state remain
owned by the application.

## Frame building and sealed plans

One frame has three stages: layout and recording build a display list, the
compiler turns it into a `RenderPlan` plus the prepared resources it references,
and the renderer executes that plan. A compiled plan is already a value, but its
resource set borrows prepared paths, glyph batches, images, and graphics-image
handles from the frame that produced them.

`SealedRenderPlan::seal()` crosses that boundary. A sealed plan owns the plan and
every resource it references, so no layout frame, session, or display list has to
stay alive. A native `SurfaceProducer` can contribute an immutable snapshot for
that frame. A producer without a snapshot or retained image stays on the
synchronous path. Sealed plans use the same `execute_render_plan()` entry point
on the render executor.

Sealing takes an `OwnedFrameResources`: the type shares prepared data as immutable
objects, retains graphics images, and owns any producer snapshots independently
of the mutable producer.
Prepared text publishes those immutable objects itself through
`TextEngine::published_glyphs()`, which returns the same snapshot for the same
layout generation, geometry, scale, and mode, so sealing cost follows the number of
bindings rather than the size of the glyph buffers.

Desktop host diagnostic captures include monotonic callback, submission, and
presentation timestamps in `frame-timeline.jsonl`. The backend frame ID
correlates the timestamps. The presentation field can be empty when feedback
is pending or the backend does not provide it. The timestamps are on the
platform clock (`PlatformClock.now()`); `frame-metrics.json` records one reading
of it with the Unix time taken beside it (`clock.platformSeconds`,
`clock.unixSeconds`), so a tool can place a time another process took on it.

## Custom native window chrome

Desktop Haxe UI trees can provide their own borderless-window hit testing. Attach
the NativeKit window to the context once, then wrap any view in
`WindowChrome`:

```haxe
context.attachPlatformWindow(window.nativeHandle());

var titleBar = new WindowChrome(WindowDecorationRegionKind.Drag,
    new Row([
        new Keyed("close", new WindowChrome(WindowDecorationRegionKind.Client, closeButton))
    ]));
```

The fourth argument optionally overrides the cursor for that decoration region
with a standard `CursorShape`. When omitted, drag regions retain the normal
arrow cursor while hovering; resize regions use the corresponding resize
cursor. The platform owns any operation cursor after a drag or resize begins,
and supplies the same defaults for regions that are outside the Haxe hit-test
layer:

```haxe
var customZone = new WindowChrome(WindowDecorationRegionKind.Client,
    zoneContent, CursorShape.Hand);
```

This is useful for custom drag, resize, or client regions without creating a
window-global cursor override. Standard cursor images remain platform-owned;
custom cursor resources can still be applied through the normal window cursor
API when a whole-window cursor is needed.

After each layout submission, `UiContext` projects the visible, clipped node
bounds into `nk_window_set_decoration_regions`. Child declarations are emitted
after their parents, so a `Client` node can carve an interactive hole out of a
larger `Drag` or resize region. The projection is cleared when the window is
detached or the context is disposed. On platforms without
`NK_CAP_WINDOW_CUSTOM_DECORATIONS`, the annotations are harmless no-ops.

## Web / WASM

The browser backend uses Emscripten and WebGL2 through NativeKit core and GPU.
Set up Emscripten, then build and test with:

```sh
../nativekit/tools/setup-web.sh
./tools/build-web.sh
./tools/test-web.sh
python3 -m http.server --directory examples/ui_showcase/build/web/wasm32 8080
```

The Haxeon showcase (`examples/ui_showcase`) also builds for the web:
`build-web.sh` builds it with `haxeon build --target wasm32`. It fetches four
additional TTF assets for Arabic, Hebrew, Japanese and emoji from its host's
`fonts/`, which its web runner subsets to the characters of the showcase
sources; that needs the Python `fonttools` package.

NativeKit currently accepts TTF/OTF data directly. Configure the web server to
apply Brotli or gzip content encoding to these assets for transfer compression;
serving WOFF2 would require a WOFF2 decoder before calling `FontCollection.addData`.

Supported GNU and Clang native builds enable function/data sections and linker
section garbage collection by default. Set `NKUI_ENABLE_SECTION_GC=OFF` to
disable this size optimization for a toolchain that does not support it.
Emscripten Release builds compile NativeKit UI with `-Os`. Set
`NKUI_ENABLE_WEB_SIZE_OPTIMIZATION=OFF` to use the toolchain's default
Release optimization for the UI library.
Native shared builds also use HarfBuzz's `HB_MINI` profile by default, removing
legacy and AAT shaping from the private copy while retaining OpenType shaping.
Set `NKUI_ENABLE_HARFBUZZ_MINI=OFF` when those font formats are required.
Release builds compile the private HarfBuzz copy with `-Oz` on Emscripten and
`-Os` on other supported GNU and Clang targets. These flags leave the enabled
font formats unchanged. Set `NKUI_ENABLE_HARFBUZZ_SIZE_OPTIMIZATION=OFF` to
use the toolchain's normal release optimization settings.
NativeKit does not currently expose Skribidi language
attributes, so its embedded BudouX word-break models are excluded by default;
set `NKUI_ENABLE_BUDOUX=ON` when integrating language-specific attributes
through the private Skribidi path.

The browser owns the frame loop through `nk_surface_set_frame_callback()`;
Emscripten types do not appear in NativeKit's public headers.

### GPU stream pages

The native renderer retains reusable vertex and index buffer pages, moving to
another page before an append would overflow. A mesh larger than a normal page
gets a dedicated page, and recorded commands retain their original buffer
handles. Sokol manages each page's storage across frames in flight.

`UiStreamBufferConfig` controls page sizes and the stream memory budget in the
native renderer factory. Defaults are 4 MiB for solid/glyph vertices and indices,
1 MiB for composite/surface vertices, and 64 MiB total. These limits cover stream
buffers only; textures and render targets have separate ownership.

Budget exhaustion or failure to allocate another page returns
`NKUI_ERROR_RESOURCE_LIMIT`. The renderer discards the incomplete frame and
invalidates its unfinished cached passes. The shared Haxe host keeps running,
records `lastRenderResourceError`, and allows a subsequent frame to succeed.

## Property inspectors and external transactions

`PropertyInspector` consumes application-owned `PropertyDescriptor` values.
The default binding writes synchronously through `CommandContext.document` and
records UI undo history. `recordHistory = false` supports synchronous settings.
For an external transaction owner, set `PropertyDescriptorOptions.commit`.
It receives the context, candidate value and optional coalescing key after
validation and equality checks, and returns `Applied`, `Unchanged`, `Rejected`,
or `Pending(new PropertyPendingEdit())`. This path bypasses UI document history;
the external owner handles atomicity and undo.

Resolve a pending edit exactly once **on the UI thread**, after the owner commits
or rejects it. Resolve cancellation when disposing the owner. The inspector
blocks duplicate submissions for that row, retains drafts during pending work
and rejection, and clears scalar drafts on acceptance. Observers receive both
submission and eventual completion; queue acceptance is never reported as a
committed mutation. A row's error is part of its editor's mount state
(`PropertyEditorState.errorFor(id)`).

Register `NumericVectorPropertyEditor`, `ListPropertyEditor` and `RecordPropertyEditor` in the inspector's
`PropertyEditorRegistry`, using their `TYPE` constants with `PropertyType.Custom`
and `PropertyValue.Custom`. Payloads are `std.json.JsonValue` lists or objects. Vectors expose
numeric components; lists expose nested items, add, remove and move-up controls.
Set `PropertyDescriptorOptions.structure` to a recursive `PropertyStructure`
when item shapes are known. `Vector` renders compact component rows without
list actions; `List` supplies item labels and minimum/maximum length affordances.
`Record` carries `PropertyRecordField` values for named structures, optional
presence, and initial values. Missing fields are added explicitly;
optional fields expose Remove. The shared `StructuredPropertyEditor` owns staging
for lists, records and nested combinations. Required fields have no Remove action.
The host still validates the submitted value. Add duplicates the last item's
structure; typed empty lists start from their item metadata, while untyped
empty lists insert null. Initial values are editing placeholders, not validation
guarantees.
List and record changes are staged until Apply or Enter, allowing dependent items to change
in one atomic edit. Vector components submit directly. Descriptor validation owns dimensions,
item shapes and domain rules. Draft state follows the scoped widget lifecycle,
and resets when the committed value changes. Nested content beyond eight levels
uses a JSON text input. These controls have no application schema or history.

```sh
scripts/haxeon test --project packages/ui -- --filter PropertyTests
scripts/haxeon test --project packages/ui -- --filter SettingsTests
```

Computed custom decorations on Box nodes are normalized to Custom nodes before
layout comparison and submission. Widgets and wrappers can decorate a stock box
without manually changing its native render type. Text and image content should
use a decorated Box wrapper; their native visual types remain dedicated to their
content. Explicit Canvas paint handlers still require a Custom node.
