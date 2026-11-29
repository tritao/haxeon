# 10. A retained native scene: layer-local coordinates, a patched snapshot, kept text layouts

Date: 2026-11-29

## Status

Proposed; steps 1 (kept text layouts) and 2 (the epoch from the patch) have landed. It is the native half of [ADR 0002](0002-reactive-ui-model.md)'s stage 7 ("retained layers"), whose Haxe half
has landed, and it builds on [ADR 0009](0009-retained-layout-engine.md), which moved layout into Haxe.

## Context

Since ADR 0009, Haxe lays the scene out and publishes only the scene records that changed. NativeKit UI's native side
(`packages/ui/native`) still treats every submit as a new scene:

- **The snapshot is rebuilt from every node.** `nkui_layout_session_submit` parses the patch, then
  `SceneBuilder::build` makes a fresh `LayoutSnapshot` (`out = {}`): it recomputes each node's world geometry, looks
  up every text node's shaped layout again, and assembles every primitive, each with its own copy of its text. The
  result is then hashed whole (`hash_layout_snapshot`) to decide the frame epoch.
- **Geometry is in world coordinates, from Haxe down.** The solver publishes each node's world placement, so a scroll
  changes the placement of every node under the scrolled content: about 30 records a frame on the showcase's lists page,
  where one offset and the rows entering the window changed.
- **The render compiler matches segments on world geometry.** A display-list segment is reused when its node's
  revisions, its world transform and its world clip are unchanged (`matches_segment` in
  `layout/layout_render_compiler.cpp`), so every row a scroll moves is compiled again: a third of the segments and
  meshes each scroll frame.
- **A layer mechanism exists in one place.** Raster roots (`RasterRoot`: `world_to_cache`, `cache_to_world`) cache a
  subtree in its own plane and composite it; only `CachePolicy.Raster` (the plot view) uses them.
- **Accessibility bounds are absolute.** The bridge sends only changed nodes, and NativeKit now applies updates in
  place, but a scroll still changes the absolute bounds of every visible row.

Measured with `tools/showcase.sh --ui-scroll-measure-large` (the lists page scrolled 24 px a frame inside about 1,700
nodes, most of them still; HashLink JIT, software GL, a loaded machine, so splits rather than absolute times):

| Native submit step | ms per scroll frame |
|---|---|
| Looking up every text node's layout (`shape_text` for each) | 8.5 |
| Assembling the snapshot | 3.6 |
| Hashing the whole snapshot | 1.4 |
| Preparing (topology, layers) | 0.7 |
| Parsing the patch | 0.5 |

That is about 15 ms of a scroll frame, growing with the whole scene rather than with what changed. On the small
showcase scene (about 146 nodes) the same work is about 1.1 ms. Rendering then takes about 1.4 ms to compile the plan
on the small scene, a third of it compiling segments again.

## Decision

The native scene is retained like the Haxe one: kept between submits, patched by what changed, and kept in each
layer's own coordinates so that moving a layer changes one record.

### 1. Text layouts are kept per node

The scene builder keeps each text node's shaped layout with the inputs it was shaped from (text, style, wrap width,
font generation). A submit shapes only the text nodes the patch changed, or whose inputs differ; the others keep their
layout. Font changes drop them all. This needs no change to coordinates, and is the largest single cost above. (Landed: on the large scene the text step fell from 8.5 to 1.5 ms a frame.)

### 2. The snapshot is patched, not rebuilt, once a change's reach is small

The frame epoch moves when what the snapshot is made from changed, decided without building or hashing it: a patch
lists every record it set, added or removed; a full submit is compared with the records it replaces; and the frame
size is the one other input, since floating nodes clip to it. `hash_layout_snapshot` is deleted. (Landed: 1.25 ms a
frame on the large scene.)

The session then keeps its `LayoutSnapshot` and updates it from the patch's changed nodes (`LayoutInputChanges.nodes`),
with an index from node to its items and primitives. A topology change (nodes added, removed or reordered) rebuilds the
affected parent's run of primitives, not the whole list. Primitives refer to their node's text instead of copying it.
This waits for section 3: with world geometry a scroll changes every node under the scrolled content, so patching by
changed node saves little on the frames that matter until a layer's offset is one record.

Verification follows ADR 0009's: under `HAXEON_UI_VERIFY_LAYOUT=1` (and so in the `ui-verified` suite) each patched
snapshot is compared with a full rebuild of the same input, and a difference fails the frame.

### 3. Geometry is layer-local

A **layer** is a node whose subtree moves or is composited as a unit: a scroll viewport's content, a node with a
transform, and a raster root, which becomes one kind of layer rather than a separate mechanism. Every node's geometry
is stored relative to its nearest enclosing layer, and each layer carries its offset or transform relative to its own
enclosing layer.

- **Haxe** publishes layer-local placements. The solver already keeps positions relative to parents (`relX`,
  `relY`); a node's record changes only when its position within its layer does. A scroll publishes the content
  layer's offset and the rows entering or leaving the window.
- **The native snapshot** keeps layer-local bounds and clips, and composes world geometry when it compiles a layer's
  draw, by walking layers rather than every node.
- **Clips** are kept per layer, and the compose step intersects a layer's clip with its ancestors' at draw time, where
  today they are pre-intersected in world space (`clip_bounds`, `primitive_clip`).
- **The render compiler** keys segments in layer-local terms (revisions, local transform, local clip). Moving a layer
  reuses all its segments, and only the layer's composed transform is new.

Hit testing stays in Haxe, which keeps world rectangles from its own solve; nothing reads world geometry back from
native.

### 4. Accessibility bounds are relative

NativeKit's accessibility node gains bounds relative to its parent node (a flag on the update, so callers choose).
Every backend already keeps the tree in place (`core/accessibility_tree.hpp`) and computes what the platform asks
for, so each resolves absolute bounds when queried: GTK's extents, the macOS element frame (already computed when
asked), UI Automation's bounding rectangle, Android's node info, and the web host's layout pass. A scroll then updates
the scrolled content's node and the rows entering the window.

### Order and gates

Each step lands alone, measured on both scroll scenes before and after, with `ui-verified`, the framework and layout
suites, and NativeKit's tests where it changes NativeKit:

1. Kept text layouts (section 1). Landed.
2. The epoch from the patch, the hash deleted (section 2, first part). Landed.
3. Layer-local geometry: Haxe records and the transaction format first (an encoding change, with the transaction
   verification it has), then the native snapshot and compiler (section 3). Raster roots fold into layers here.
4. The patched snapshot, with the verify-mode comparison (section 2, second part).
5. Relative accessibility bounds, across the five NativeKit backends (section 4).

What each should reach, from the measurements above: step 1 most of the 8.5 ms of text lookups (it reached 1.5); step
2 the hash's 1.4; step 3 the 30 records a scroll publishes down to a few, and the recompiled third of segments down to
the rows entering the window; step 4 the snapshot's 3.6 down to what the patch touched; step 5 the accessibility nodes
a scroll sends down likewise.

## Consequences

- A scroll's cost becomes proportional to the rows entering the window and the layers that moved, on both sides of
  the boundary, where today the native half grows with the whole scene.
- The transaction format changes (step 3) for every NativeKit UI host, desktop and web, in one step; no old format is
  kept.
- The native side gains state between submits (text layouts, the snapshot's index), released with the session.
- Raster roots stop being a special case; anything that composites as a unit is a layer.
- What this leaves: execution on software GL (about 4.8 ms a frame here) is the rasteriser, not the scene, and is to be
  judged on a real GPU; and the render plan is still walked every frame, which layer-level command reuse could remove
  later if measurement on a large scene says it matters.
