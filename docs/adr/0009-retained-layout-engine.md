# 9. Layout in Haxeon, retained and incremental, with no layout feedback

Date: 2026-11-28

## Status

Accepted. Decisions 1 to 3 and 5 to 8 have landed: `haxeon.ui.layout.LayoutSolver` lays each submitted tree out once a
frame, again only where it changed, and answers hit tests; NativeKit builds the scene from its geometry, Clay is gone,
and nothing asks for layout feedback. Decision 4 (layout-time builders) is deferred: measured after retention, the
build passes it would remove cost about 3% of submit time; the migration below has the numbers. It supersedes the layout
half of [ADR 0002](0002-reactive-ui-model.md): decision 6 (floating nodes placed after the flow, two-phase layout) and the
clause that kept Clay "an immediate full solver" until "measurements later show layout as the main remaining cost".
Anchored placement (`LayoutAnchor`, landed with ADR 0002's decision 6) is kept and now runs in the solver.

## Context

A frame laid the whole tree out with Clay, natively, then ran geometry callbacks (`RenderNode.onResolved`). Some of them
compute something that depends on the geometry, edit the tree (`BuildContext.willEditRetained`), and ask for another pass
(`requestLayoutFeedback`), which laid the whole tree out again, up to eight times (`UiContext`).

Measured on the native explorer smoke (2026-11-28, `HAXEON_UI_RENDER_COST=1`, `HAXEON_UI_LAYOUT_COST=1`; ADR 0002 records
the numbers): 28 of 46 frames took two or three solves. 20 of those came from the scrollbar's geometry, 8 from virtual
lists rebuilding their window. A Clay solve of these 200-node trees took about 3.3 ms, and Clay keeps no state between
solves, so every solve costs the whole tree, whatever changed. Around it, a mirrored native tree was patched by encoded
records and decoded back every pass: about 1.3 ms more per solve (snapshot, parse, prepare, encode, decode).

The feedback comes from geometry-dependent content computed in the wrong place:

| Content | Today | Where it belongs |
| --- | --- | --- |
| Scrollbar thumb, its visibility and its accessible range | nodes edited after layout from the viewport and content extents | paint and hit geometry derived at paint time, as Flutter's scrollbar painter does |
| Scroll clamping and reveal requests (`ScrollView`, `Tabs`, `SelectionPopup`) | a pass after layout clamps the offset or scrolls a target into view | the scroll metrics reported during layout, the controller resolving them before the content is placed |
| Virtual list window | rebuilt after layout from the viewport and offset | children built during layout, from the constraints, as Flutter's slivers and Compose's lazy layouts do |
| Middle ellipsis | text replaced after layout from the width | a truncation mode of the text layout |
| A popup limited to the room beside its anchor | sized at build from last frame's geometry | a size limit of the anchor, applied when it is placed |
| Geometry callbacks that write state (`ComboBox`, `Select`, `Menu`, `TextField`, `SearchPicker`, `SidebarHost`, `TreeView`) | a signal written after layout asks for another build | each case read at event time, made an anchor or a builder, or allowed to take effect next frame |

Making the scrollbar paint alone is not enough: a track that hit-tests where there is nothing to scroll steals clicks
from the content under it, and whether there is anything to scroll is a layout output. So paint-time content needs hit
regions and semantics that follow paint geometry.

Where the engine lives decided most of this. Every input to layout, and every consumer of its feedback, is in Haxe: the
tree and what changed in it (signals, recorded reads, per-node revisions, `TreeDiff`), the builders a virtual list would
run during layout, the painters whose hit regions and semantics a scrollbar needs. A native engine would mirror the tree
and rediscover each change from a record diff, and build during layout by calling back into the VM mid-solve. Native
keeps what is native by nature: text shaping and measurement, rasterization, the compositor and the GPU.

A prototype settled whether Haxeon is fast enough. A full solve of the explorer's trees in Haxeon took about 0.14 ms on
the JIT and allocated nothing, against Clay's 3.3 ms, with sizes differing from Clay's on under 1% of nodes.

## Decision

1. **Layout is solved in Haxeon**, by `haxeon.ui.layout.LayoutSolver`: fit sizes go up, sizes come down (percent, then
   grow by weight up to maximums, or shrink largest first down to minimums), widths before heights so text wraps at its
   width, then positions from distribution and alignment, wrapped lines, baselines, and absolute and anchored nodes. The
   rules are ours, not Clay's, and documented on the solver; Clay is not a compatibility target. A percent-sized child
   brings its content to a parent that fits it, then takes its share of the size that gives, as a percentage of an
   auto-sized box does in CSS; it adds no minimum. Outputs are 32-bit floats, the precision of the scene record, so hit
   testing and painting agree on every edge.
2. **Native builds the scene from the solver's geometry.** Each node record is a scene record: how the node paints and
   stacks, and where the solver placed it (bounds, where its text goes, its baseline, a scroll offset, whether layout hid
   it), sent for the nodes whose paint inputs or geometry changed; no layout input reaches native. The scene builder
   (`SceneBuilder`) resolves transforms,
   clips, content and hit bounds, shapes text at the given widths, and emits the paint primitives in paint order. The
   solver measures text with `nkui_layout_session_measure_text` on the session's fonts and keeps the results per node,
   and measures custom content through `LayoutContent`, keeping each node's last results per version and constraints.
   The C API keeps no layout: a C host supplies its own geometry, as `native/examples/ui_c_api` does. Hit testing is
   the solver's too (`LayoutSession.hitTest`): the topmost node under a point in paint order, from the geometry it
   resolved, so native keeps no picker and no hit flags.
3. **Retained and incremental.** Each node keeps its layout from the last solve. A node is changed when the frame
   comparison reports its inputs or children changed, or its text, content version or children did; one sized against
   another node (an anchor's `matchAnchor` or `limitToRoom`) always is. A subtree with no change keeps its widths, text
   and fitted heights when it is given the width it had, and its arrangement when given the height too, so a change is
   laid out up to the nearest node whose size did not change. Placement (scroll offsets, placers, anchors, transforms)
   runs on every solve, since it reads state from outside the subtree. A new viewport or fonts lay everything out.
   Native hears of the nodes whose scene record changed. Verify mode (or `HAXEON_UI_VERIFY_LAYOUT=1`) compares every
   retained solve with a full one; `UiFrameMetrics.layoutNodesLaidOut` counts what a frame laid out again.
4. **Builders that run during layout.** A node may build its children from its constraints: a virtual list asks for the
   rows that fit, during the solve, and the window rebuild passes go.
5. **Floating nodes after the flow**, placed by `LayoutAnchor`, which can size its node from the anchor: at least as wide
   as the anchor across its side (`matchAnchor`), at most as long as the room along it (`limitToRoom`). A selection popup
   is placed and sized this way against its trigger, so it no longer records the trigger's geometry after layout.
6. **Scrolling settles during layout.** A scroll container's content carries a `LayoutScroll`; layout settles the offset
   once the viewport and content sizes are known, clamping it and applying a pending reveal (`ScrollController.revealRange`
   and `revealNode`, finding nodes with a `LayoutLocator`), and the geometry record carries the offset. An absolute node
   can carry a `LayoutPlacer`, run after the rest of the tree is placed, which places it (and can hide it) from state such
   as a scroll controller: the scrollbar's track and thumb are placed so. Painted scrollbars with hit regions, as first
   proposed here, were not needed.
7. **Truncation during layout**: a text node declares end or middle truncation (`LayoutNode.truncation`), and the solver
   picks the longest cut with an ellipsis that fits the width it gives the node, which NativeKit shows instead of the text.
8. **No layout feedback.** With these, a geometry callback reads geometry and never edits the tree.
   `requestLayoutFeedback`, the pass loop in `UiContext` and, with ADR 0002's stage 7 (layers), `willEditRetained` and
   `RetainedAnimation` are deleted, and layout becomes one pure stage of the frame pipeline.

## Migration

1. Done: the solver, the geometry hand-off and text measurement; Clay, its backend, its native tests, the native measure
   callback and the linear reference engine deleted. The node record became a scene record, with the layout-only fields
   and the separate geometry call gone; native tests place their fixture nodes with `tests/scene_record.h`.
2. Done: a frame's passes lay out in Haxe and publish to NativeKit once; the solver resolves the geometry callbacks read
   and answers hit tests, and the native picker and the render-tree one are deleted.
3. Done: scroll offsets, reveals and scrollbars settle during layout; truncation (`LayoutNode.truncation`); the anchor's
   sizing, with `SelectionPopup` on it; `requestLayoutFeedback` and the pass loop deleted.
4. Deferred: layout-time builders for the virtual collections, whose window rebuilds are the build feedback that remains
   (`requestBuildFeedbackBeforeLayout`). They would call the build system during a solve: build rows in the list's saved
   scope, track their reads to its component, and compare the new subtree after the solve. Measured once layout was
   retained (2026-11-28, the native explorer smoke, `HAXEON_UI_RENDER_COST=1`, whose submit lines now give each pass):
   15 extra build passes over 34 frames, each about 0.3 ms to build and 0.1 to 0.4 ms to lay out, 2.8% of submit time
   warm and 4% cold. Retention made the pass cheap, since it lays out only the list again; builders wait until that
   share is worth calling into builds mid-solve. The state-writing callbacks moved to `BuildContext.afterBuild`, and
   the scroll view's to its `LayoutScroll`, which runs once layout settles the offset: a virtual window built for
   another viewport or offset asks for its rebuild there, and the scrollbars learn whether there is anything to
   scroll. A range reveal (`ScrollController.revealBeforeBuild`) moves the offset before a virtual list builds its
   window, so a reveal costs no extra pass; a viewport or content that changes size still does.

   Proposed again (2026-12-02), once the native frame cost what changed. On the large scroll scene
   (`--ui-scroll-measure-large`, a `ListView` scrolled a row a frame beside 260 still rows), a frame's Haxe submit is
   about 3 ms, and the list's window rebuild is its largest part: 0.27 ms median (0.52 ms at most) to run the list's
   body again, which measures the window, builds the scroll view and its spacers again and matches the window's 30 keyed
   rows, though one row came and one went; then the comparison and the layout of what it rebuilt. The design:

   - The scroll view's content is a window node: a `LayoutNode` carrying a builder (the count, each item's key and
     extent, and a function that builds the item at an index), in place of the column of rows and spacers.
   - During the solve, once the offset settles (decision 6), the solver works out the range the viewport and overscan
     need, asks the builder only for the items entering it, detaches those leaving, and places the items at their
     offsets in a content of the total extent. Items are kept by key, so a scroll builds the rows that appear.
   - An item builds in the scope the list's body captured, as a `RenderScope` keeps its own (`capturedScope`), and is
     a render scope of its own as `ListViewRow` is now, so what it reads reruns that item alone. The solver lays out the
     new items with the rest of what changed.
   - After the solve the new items are compared with what their keys held, as a scope refresh is; the window node's
     changed children reach accessibility, focus and NativeKit through its marks, as any other change does.
   - The list's body no longer reads the offset: it runs again for the model, the selection or the viewport's size.
     Items of uneven extent are measured by the builder as they enter, where the body measures the window now.
   - What an item build may do mid-solve is what a geometry callback may: it reads, and edits only its own new
     subtree; verify mode checks it, and its full rebuild runs the same builder, so the window it lays out is compared
     with the kept one as today.
   - `ListView` first, then `VirtualList`, `VirtualGrid`, `TreeView` and `TableView` on the same builder; the window
     rebuild pass (`requestBuildFeedbackBeforeLayout`) goes with the last of them.

   Measured again before building it (2026-12-03), it is deferred once more. With widget IDs kept in their key scopes,
   a kept row costs about 3.5 us and the row that enters 14 us; most of the window rebuild (about 0.17 ms of 0.35) was
   the scroll view built again around the rows, because the list's body read the offset. The window is now a scope of
   its own, the one part that follows the offset (`ScrollController.follow`, which records the offset and viewport it
   was built for, so layout asks for a rebuild only when it settles another): the submit's build phase on that scene
   went from 0.70-0.90 to 0.49-0.64 ms. What builders would still remove, the kept rows' matching and the rare rebuild
   pass after layout clamps the offset or the viewport resizes, is not yet worth calling builds mid-solve.
5. Done: retained relayout, checked against a full solve in verify mode; geometry callbacks only read, which verify mode
   checks. Stage 7's Haxe half deleted `willEditRetained` and `RetainedAnimation` (ADR 0002).

On the native explorer smoke, 40 of 46 frames lay out once; the others rebuild a virtual window.

## Consequences

- Layout costs a fraction of a millisecond on the measured trees, and follows what changed: on the native explorer
  smoke, 39 of 40 solves laid part of the tree out again, 38% of its nodes in all. Measured again on 2026-11-29 (40 solves of about 208
  nodes): a solve takes 2.6 ms, of which 2.06 ms is measuring text, 0.39 ms the rest of the solver, and about 0.2 ms
  the walks over the whole tree that placement and resolution still make on every solve. Making those walks follow
  only what changed would save that 0.2 ms, so they stay. Nor is text measured again needlessly: over the run, 508
  native measurements met about 1,100 answered from earlier ones, and a cache keyed by text and style instead of by
  node saved under 3%. Text is measured once per new text and width, at about 0.16 ms a call, so the lever is the cost
  of a native measurement itself.
- Text is measured by the solver and shaped by the scene builder; both use the text engine's layout cache, so text is
  shaped once per text, style and width.
- Layout semantics are tested in Haxe (`LayoutSessionSmoke`, the framework and showcase suites, the web visual suite);
  the native tests cover the scene builder, records and rendering.
- Some layouts differ from Clay's where the rules differ, such as measured content widening a fitting parent; the web
  visual goldens were updated where they did.

## Alternatives considered

- **A native engine of our own in C++** (this ADR's first draft). Fast per operation, but it mirrors the tree, cannot see
  what changed without a diff, and needs re-entrant calls into Haxe for layout-time builders and painter regions.
- **Re-solve only changed floating subtrees with Clay** (ADR 0002's revised decision 6). It cuts the scrollbar's passes
  but keeps the loop, the whole-tree solves and the post-layout code.
- **Keep Clay and accept the passes.** Each cost about 7 ms on the measured trees, on most frames that change anything.
