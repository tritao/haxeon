# 10. A retained native scene: kept text layouts, translation-independent rendering, a patched snapshot

Date: 2026-11-29

## Status

Proposed; steps 1 (kept text layouts), 2 (the epoch from the patch), 3 (translation-independent rendering, both
halves) and 4 (5a and 5b: the changes reach the compiler, the executor hashes only what is read) have landed. It is the native half of [ADR 0002](0002-reactive-ui-model.md)'s stage 7 ("retained layers"), whose Haxe half
has landed, and it builds on [ADR 0009](0009-retained-layout-engine.md), which moved layout into Haxe.

## Context

Since ADR 0009, Haxe lays the scene out and publishes only the scene records that changed. NativeKit UI's native side
(`packages/ui/native`) still treats every submit as a new scene:

- **The snapshot is rebuilt from every node.** `nkui_layout_session_submit` parses the patch, then
  `SceneBuilder::build` makes a fresh `LayoutSnapshot` (`out = {}`): it recomputes each node's world geometry, looks
  up every text node's shaped layout again, and assembles every primitive, each with its own copy of its text. The
  result is then hashed whole (`hash_layout_snapshot`) to decide the frame epoch.
- **Haxe already publishes scroll content in its own coordinates.** A node's placement is in its parent's content
  space and a scroll container carries its offset (`scroll_x`, `scroll_y`), which native composes into its
  descendants' transforms. A scroll frame on the lists page republishes about 6 records (the container's offset, the
  window's spacers, the status text, the scrollbar thumb, the row entering) and removes 1.5. Native then resolves every
  node's world transform, clip and bounds into the snapshot.
- **The render compiler matches segments on world geometry.** A display-list segment is reused when its node's
  revisions, its world transform and its world clip are unchanged (`matches_segment` in
  `layout/layout_render_compiler.cpp`), so every row a scroll moves is compiled again: a third of the segments and
  meshes each scroll frame.
- **A layer mechanism exists in one place.** Raster roots (`RasterRoot`: `world_to_cache`, `cache_to_world`) cache a
  subtree in its own plane and composite it; only `CachePolicy.Raster` (the plot view) uses them.
- **Accessibility bounds are absolute.** The bridge sends only changed nodes, and NativeKit now applies updates in
  place, but a scroll still changes the absolute bounds of every visible row.

Measured with `tools/showcase.sh --ui-scroll-measure-large` (the lists page scrolled 24 px a frame inside about 1,700
nodes, most of them still; HashLink JIT, software GL, a loaded machine, and `showcase.sh` built the native side at
`-O0` until 1b79a6982, about 2.4 times slower, so splits rather than absolute times):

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
This waits for section 3: the snapshot holds each node's resolved world geometry, so a scroll still changes every node
under the scrolled content there, and patching saves little on the frames that matter until the snapshot keeps
geometry relative to the scroll container and the translation-independent compiler composes it.

(Tried after step 4, and not landed. On the optimised build the large scene's whole native submit is about 1.4 ms
a frame, not the 15 ms measured at `-O0`: parsing 0.13, preparing 0.09, the text step 0.45, the snapshot 0.6 to
0.8. A build that took each unchanged node's item, text layout and primitives from the last snapshot, and resolved
again only the nodes a patch set and the subtrees whose inherited geometry came out different, matched a full build
on every frame of both scroll scenes, but made the snapshot no faster: 0.62 to 0.68 ms against 0.58 to 0.94 in
interleaved runs, its text step a little slower. What remains there is copying a node's parts, not computing them,
and every scroll frame of the measure scenes changes topology (a row enters and one leaves), so the snapshot's
order moves anyway. A profile put the plan's compilation at about four times the snapshot's cost, so section 5's
third part comes first; the snapshot is patched in place when 5c needs its index of runs, if then.)

Verification follows ADR 0009's: under `HAXEON_UI_VERIFY_LAYOUT=1` (and so in the `ui-verified` suite) each patched
snapshot is compared with a full rebuild of the same input, and a difference fails the frame.

### 3. Rendering is translation-independent

A scroll moves a layer by a translation. Two places bake that translation into what they keep, so every row a
scroll moves is prepared again:

- **The render compiler** tessellates paths with the world transform (`params.transform`) and keys segments, and each
  command's `content_generation`, on the full transform and clip. Glyph batches are already prepared at the origin
  and placed by the command's transform; they miss only because of the key.
- **The renderer's retained GPU geometry** is keyed on the full command transform, and its meshes hold device-space
  vertices transformed on the CPU when prepared (`drawPath`, `drawGlyphs` in preparing mode), so a moved command
  prepares and uploads its mesh again.

The decision, in two halves:

- **3a, the compiler.** Paths are tessellated with the transform's linear part only, and the translation goes in the
  command's transform, which the renderer already applies; glyph batches keep doing so. Segments and
  `content_generation` are keyed without the translation, and a reused segment gets its command transform and scissor
  from this frame. The full compile uses the same representation, so the compiler's verify mode (incremental against
  full, byte for byte) still holds. (Landed. Segment reuse also checks the content generation, so a node whose
  bounds or paint changed without a revision is still compiled again; the per-frame comparison of every node's
  resolved world record, which dropped the segments of every node a scroll moved, is gone. Segments compiled again
  on a small-scene scroll frame fell from 29 of 86 to 2, and plan compilation from 1.55 to 1.09 ms.)
- **3b, the renderer.** Retained meshes are prepared without the command's translation and keyed without it; the draw
  applies the translation as a per-draw offset in the vertex stage. This changes the UI shaders and the pipelines on
  nkgpu's backends, with the renderer's own verification (retained against full preparation) kept. (Landed. The
  offset is the vertex uniform's unused `value.zw`, so no uniform layout or binding changed. Only the whole-pixel
  part of a translation moves a kept mesh; the fraction stays in its preparation and key, so glyphs snap as they would
  drawn directly and a whole-pixel scroll draws the same pixels. A mesh that drew nothing is kept too. A prepared
  glyph mesh is not culled against the target, since its draw, not its preparation, places it: culling it there
  emptied the meshes of rows far down a scrolled list, which the render verification could not see, as retained
  and full preparation culled alike; the web visual suite did. Meshes prepared on a scroll frame fell from 28 of 89 to 4 on the small scene and from 1,269 of
  1,390 to 4 on the large one.)

Raster roots stay as they are: they already composite a cached subtree with a transform. Hit testing stays in Haxe,
which keeps world rectangles from its own solve; nothing reads world geometry back from native.

### 4. Accessibility bounds are relative

NativeKit's accessibility node carries flags (in what was a reserved field, so zero keeps the old meaning): its bounds
relative to its parent's top-left corner, and the axes it clips its relative descendants on. Every backend keeps the
tree in place (`core/accessibility_tree.hpp`) and resolves where a node is when the platform asks, by one rule
(`accessibility_bounds`): GTK's extents, the macOS frame, iOS element frames, UI Automation's bounding rectangle and
hit test; Android resolves the same rule in Java over its node map, and the web host nests elements, so relative
bounds are an element's offset in its parent's and a clipping node clips with overflow per axis.

On the Haxe side, a scroll or clip without semantics that holds content is projected as a node of its own (a scroll
area for a viewport, a group for the scrolled content), as its scroll or clip has to be a node for the bounds below
it to be relative to it. Below a transform other than a translation, or from a node escaping its parent's clip,
bounds stay surface-local. Order among siblings (`child_index`) is a key NativeKit only compares: a kept node keeps
its key, and nodes coming in take keys in the gaps beside their neighbours, so a window sliding over a list resends
the rows that come and go rather than every row that moved up a place. A scroll then sends the scrolled content's
node and the rows entering the window.

### 5. The render plan is kept, and a frame visits what changed

With rendering translation-independent, a scroll frame on the large scene compiles 2 of 1,387 segments and prepares 4
of 1,390 meshes, yet compiling the plan still takes about 3.45 ms (optimised build): every frame resets the frame's
resources, visits every primitive in paint order (segment lookup, the content-generation hash of section 3, a glyph
currency check, a resource binding, a command pushed), and the executor then hashes every command of every pass
(`runtime_pass_hash`), the window pass included, though that hash is only read for effect and raster passes and by
passes that sample the target. The cost is per primitive and per command, spread thin, so it is removed by not
visiting what did not change, in three parts:

- **5a, the changes reach the compiler.** The session accumulates the nodes the submits since the last compile
  changed (the patch's records, topology and layer changes, a frame-size change, a font or atlas generation change
  meaning all). A primitive whose node is not among them reuses its segment without hashing its content or checking
  its glyphs: nothing it was prepared from can have changed. The content generation is still computed, and compared,
  for the nodes that changed and under verification. (Landed.)
- **5b, the executor hashes only what is read.** A pass's runtime hash is computed for effect and raster passes and for
  passes whose target a later pass samples, not for the window pass. (Landed, with 5a: on the large scene plan
  compilation fell from about 3.45 to 2.9 ms a frame and the frame's render from 7.9 to 6.8 ms. The passes whose hash
  is read are found in the executor's scheduled order, not the plan's, since a pass may be scheduled before one
  listed ahead of it.)
- **5c, unchanged runs are kept whole.** On top of the patched snapshot (section 2), whose index knows each node's run
  of primitives, the compiler keeps the commands and resource bindings of each run between frames, with resource ids
  stable per run rather than allocated per frame. A frame recompiles the runs the changes touch and copies the rest as
  blocks; a run under a moved scroll container takes the container's new translation into its commands' transforms.
  Raster roots and clip runs are runs like any other.

  Two of the per-frame costs this was to remove went another way first. 5a had skipped only the content hash of an
  unchanged node; both text phases still checked every label's glyphs against its layout and the atlas, the
  compiler's largest single cost in a profile, and now skip that for unchanged nodes too (checked under
  verification). The frame's resource bindings were hash maps walked on every reset and filled with a hash insert
  per binding; they are now rows by resource slot. With both, plan compilation on the large scene fell from about
  2.9 to about 1.7 ms a frame, and what remains is the walk itself, spread thin. Keeping runs whole waits until that
  walk is measured to matter beside execution, which on software GL is most of the frame.

  Measured on a real GPU (Intel Arrow Lake, Mesa, X11; large scroll scene, two runs, medians, machine under other
  load): execution falls to about 4.0 ms (6.3 on software GL) and the GPU replay to 2.0 (4.9), while plan compilation
  (2.5 to 2.6 ms), the snapshot (1.5 to 1.7), the scene builder's geometry pass (0.5 to 0.6) and parsing (0.25) stay:
  about 5 ms of preparation against 4 of execution. The walk now matters beside execution, so 5c and the patched
  snapshot are worth doing. `packages/ui/tools/cost-summary.py` prints these medians from a run's cost lines.

The compiler's verify mode (incremental against full, byte for byte) and the renderer's (retained against full
preparation and encoding) cover all three; 5a also keeps a check, under verification, that every skipped primitive's
content generation is unchanged.

### 6. Draws are batched where neighbouring meshes differ only in placement (accepted, in progress)

On a real GPU, the largest native cost of a large scene's scroll frame is issuing draws, not compiling or executing
them: about 1,400 commands each draw their retained mesh with its own pipeline, buffers, atlas and uniforms, which
takes about 3.1 ms to record and 2.0 ms to replay on the GPU thread (large scroll scene, Intel Arrow Lake, Mesa).
A census of neighbouring meshes in paint order found that 1,390 meshes fall into 86 runs that share the pipeline, the
image or atlas, the sampler, the scissor and the fragment uniforms: within a run, the one difference is the placement
shift, the whole-pixel part of each command's translation that the renderer writes into two floats of the vertex
uniforms before each draw. A varied page gains little (188 meshes in 175 runs on the showcase's static page; 89 in 84
on the small scroll scene), but it also draws little; repetitive content (lists, tables, trees), where draws cost,
gains about sixteen times fewer.

- **Meshes are placed against their scroll container.** A kept mesh is prepared today without the whole-pixel part of
  its own command's translation and drawn with that shift, so every row's draw carries a different shift. It is
  prepared instead relative to its placement anchor, the nearest scroll container above it (the node whose content a
  scroll moves, flagged in its record), and drawn with the anchor's whole-pixel shift; without one, the anchor is the
  command itself, as now. A scroll moves every mesh under the container by the same shift, so it still prepares
  nothing again, and the meshes under one container carry the same uniforms. A mesh that moves within its
  container (a row reordered, a layout change) is prepared again, as a mesh that moves is today.
- **Neighbouring meshes merge into one draw.** The encoder walks a pass's meshes in paint order and starts a new draw
  when the pipeline, image, sampler, scissor, vertex or fragment uniforms change, or when the next mesh's vertices
  are in another buffer page. A run draws its meshes' indices rebased onto the page from one index list, kept with
  the run while its members are the same meshes in the same order.
- **Paint order and clipping are unchanged:** a run only joins meshes that are adjacent in paint order and share a
  scissor. No shader, vertex layout or uniform layout changes.

Verification: the renderer's verify mode compares retained commands with a full encoding byte for byte, which
batched draws cannot match by design, so under render verification draws are not batched and that comparison runs as
before. The native visual test captures its cases again with batching off (`NKUI_RENDER_BATCHING=0`) and requires the
batched captures to be identical, pixel for pixel; the lists case merges 131 draws into 116 there.

Landed (steps A and B): on the large scroll scene on the real GPU, 1,393 draws a frame become 100; interleaved over
355 frames a side, recording draws fell from 1.97 to 1.29 ms, the executor from 2.60 to 1.91 and the GPU replay from
1.07 to 0.32 ms, about 1.5 ms a frame. What remains of recording is the walk over commands and the rebasing of each
run's indices, which a run could keep while its members stay the same.
It is independent of 5c, which would further keep the commands whose runs did not change.

### Order and gates

Each step lands alone, measured on both scroll scenes before and after, with `ui-verified`, the framework and layout
suites, and NativeKit's tests where it changes NativeKit:

1. Kept text layouts (section 1). Landed.
2. The epoch from the patch, the hash deleted (section 2, first part). Landed.
3. Translation-independent rendering: the compiler (3a), then the renderer's retained meshes (3b) (section 3).
4. The changes reach the compiler (5a) and the executor hashes only what is read (5b): each alone, measured. Landed.
5. The patched snapshot, with the verify-mode comparison (section 2, second part), then unchanged plan runs kept whole
   on its index (5c), designed together since the snapshot's index is what tells the plan which runs changed.
6. Relative accessibility bounds, across the six NativeKit backends (section 4). Landed: a scroll frame on the large
   scene sends 3 to 5 records of 1,380, where it sent about 30.

What each should reach, from the measurements above: step 1 most of the 8.5 ms of text lookups (it reached 1.5); step
2 the hash's 1.4; step 3 the recompiled third of segments (3a) and of meshes (3b) down to the rows entering the window; step 4 the plan's per-primitive work for unchanged nodes and the window pass's hash; step 5 the
snapshot's 3.6 and the plan's remaining walk down to what the patch touched; step 6 the accessibility nodes a scroll
sends down likewise.

## Consequences

- A scroll's cost becomes proportional to the rows entering the window and the layers that moved, on both sides of
  the boundary, where today the native half grows with the whole scene.
- The native side gains state between submits (text layouts, the snapshot's index), released with the session.
- What this leaves: execution on software GL is the rasteriser, not the scene, and is to be judged on a real GPU.
