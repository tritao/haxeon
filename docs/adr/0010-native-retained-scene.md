# 10. A retained native scene: kept text layouts, translation-independent rendering, a patched snapshot

Date: 2026-11-29

## Status

Proposed; steps 1 (kept text layouts), 2 (the epoch from the patch), 3 (translation-independent rendering, both
halves), 4 (5a and 5b: the changes reach the compiler, the executor hashes only what is read) and 6 (relative
accessibility bounds) have landed, with section 6's batching. Section 7, one tree in Haxe with native rendering
kept per-node runs, is proposed for review. It is the native half of [ADR 0002](0002-reactive-ui-model.md)'s stage 7 ("retained layers"), whose Haxe half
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

#### 4, amended: a clip is a rectangle

As first landed, a node clipped its relative descendants at its own edges. Layout clips more than that: a node
floating clipped to its parent (`Absolute` with `clipToParent`) is clipped, with its subtree, to its parent's bounds
on both axes, and that parent need be neither projected nor clipping. Its records then kept what layout cut: a panel
whose content was 4 pixels wider than the container it floats in was read 4 pixels too wide.

- **The node carries its clip.** `nk_accessibility_node` gains `clip_x`, `clip_y`, `clip_width` and `clip_height`,
  relative to the node's top-left corner and used on the axes its flags name. A node clipping at its own edges sends
  (0, 0, width, height).
- **The clip covers the node too.** The flags are `NK_ACCESSIBILITY_NODE_CLIPS_HORIZONTALLY` and `_VERTICALLY`: the
  rectangle clips the node as well as its relative descendants. A node clipped to a container's bounds needs that,
  and a clip at the node's own edges leaves the node as it was. `accessibility_bounds` applies the node's own clip,
  then each ancestor's it is relative through; Android's Java rule does the same.
- **Haxe sends the clip layout makes.** A floating node clipped to its parent is projected (a group, when it has no
  semantics) with its parent's bounds as its clip, narrowed to its own edges on the axes it clips itself. Layout marks
  a node placed when its clip changes, so a resize of the parent alone reaches the record.
- **The web host clips by the rectangle.** A clip at the node's own edges stays CSS overflow per axis; any other is a
  `clip-path` polygon, unbounded on an axis the node does not clip.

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
- **Paint order and clipping are unchanged where they show:** as first landed, a run joined only meshes adjacent in
  paint order under one scissor, with no shader, vertex layout or uniform layout changed. The amendment below lets a
  mesh join an earlier batch when nothing between can paint where it can, and another scissor when it clips the mesh
  alike; what is drawn stays the same, pixel for pixel.

Verification: the renderer's verify mode compares retained commands with a full encoding byte for byte, which
batched draws cannot match by design, so under render verification draws are not batched and that comparison runs as
before. The native visual test captures its cases again with batching off (`NKUI_RENDER_BATCHING=0`) and requires the
batched captures to be identical, pixel for pixel; the lists case merges 131 draws into 116 there.

Landed (steps A and B): on the large scroll scene on the real GPU, 1,393 draws a frame become 100; interleaved over
355 frames a side, recording draws fell from 1.97 to 1.29 ms, the executor from 2.60 to 1.91 and the GPU replay from
1.07 to 0.32 ms, about 1.5 ms a frame. What remains of recording is the walk over commands and the rebasing of each
run's indices, which a run could keep while its members stay the same.
It is independent of 5c, which would further keep the commands whose runs did not change.

#### 6, amended: one primitive shader, and batches joined across what they do not overlap

What the first landing left on the table showed in a varied frame, where neighbours rarely match: an editor-like
frame of 152 commands (`nativekit_ui_render_draw_benchmark`) drew 150 draws with 139 pipeline changes. Three things
kept meshes apart. Row backgrounds and labels alternate pipelines, so no two neighbours share one. Every solid box
carries its color in fragment uniforms, and a box shadow its shape, so boxes of different colors, and any two shadows,
differ in uniforms. And a command without an anchor is drawn at its own whole pixels, so no two of them share a shift.
The amendment removes each, at preparation, inside the kept-batch builder, and keeps what the first landing kept: a
batch stores its joined indices once and replays them, and a scroll prepares nothing again.

- **A primitive shader, `ui_quad`.** Solid-paint fills and strokes (one color, no image or gradient), axis-aligned
  rectangular borders and box shadows draw through one program whose color and shadow parameters ride on each vertex
  as flat inputs (80-byte vertices), so any mix of them shares a pipeline and has no fragment uniforms. Its one
  uniform is the placement every kept mesh has (the target size and the shift, `value.zw`). It computes what the
  shaders it replaces did, from the same values: a fill's fringe coverage as `path.glsl` does, a shadow as the box
  shadow program did, which leaves `effect.glsl`. `path.glsl` keeps gradients, image paints and the stencil fills.
  It does no clipping: clips stay scissors, so nothing about a clip is in a kept vertex. (Amended again below: glyphs
  draw through it too, and a clip that cuts a kept mesh rides in a copy of its vertices.)
- **Parametric primitives are kept.** A box shadow or a rectangular border is wholly described by its command, so its
  parameters are its content generation: it is kept as a mesh like a node's path, keyed by those and its placement,
  whether a node retains it or not, and batches with the boxes around it.
- **A mesh joins the latest batch it draws like, unless something between can paint where it can.** Each kept mesh
  knows the rectangle of its vertices before placement, and a border its inside, a hole it leaves as it is. A mesh's
  area is that rectangle moved by its shift, in the whole pixels whose centers it can cover, within its scissor and
  the target, less its hole. A command drawn directly has its scissor, within the rectangle its kind is known to stay
  in (images, composites, borders and shadows, with a pixel of margin), or the whole target. Preparation looks back
  over at most 32 steps for the latest batch with the mesh's pipeline, image, sampler, layout, uniform blocks and
  batch shift, and stops at the first step it overlaps. Joining moves the mesh ahead of only what it cannot touch, so
  every pixel sees its draws in paint order. A mesh whose area is empty, clipped away or within its own hole, paints
  nothing and is not drawn.
- **Another scissor joins when it clips the mesh alike.** A batch draws under its first member's scissor. A member
  under another joins when both let through the same pixels of the mesh's area: a row wholly inside both its own and
  its panel's clip joins its panel's batch; one that its clip cuts does not.
- **A batch is drawn at one shift: its anchor's.** A member drawn further, at whole pixels of its own (a command
  without an anchor, or under one but placed apart), joins either in place, when the members share their own pixels
  and a page, the batch's shift then including them, or as a copy: the batch keeps a copy of its members' vertices
  with each position moved by the member's own whole pixels, in a page of their layout. A copy is made only of meshes
  whose paint follows their positions alone (`ui_quad`, glyphs, the stencil fills), never of a `path.glsl` paint,
  which reads the position before placement. The rule that keeps it exact: a copied position is `position + own`, one
  float sum, drawn at the anchor's shift; a mesh with pixels both of its own and of its anchor counts its own into the
  shift instead and joins only batches at that shift. So either term is zero, and each position the GPU sees is the
  sum the shader made before, bit for bit.
- **Scrolling keeps every kept batch.** A scroll changes the whole pixels of the anchor its content is placed
  against. That is a batch's shift, written into its uniform at the draw. A member's own pixels are relative to the
  anchor, and its clip is a window-space scissor, which the scroll does not move for content clipped by its viewport,
  so the batch's members, its kept indices and its copy are what they were. A row its own clip cuts re-makes its run,
  as section 7 already notes, and its mesh is still kept, being free of the clip. Nothing a batch keeps depends on
  where the anchor is.
- **Kept pages by layout, kept batches for a few frames.** Vertices of one layout share pages, so meshes in a page are
  whole strides apart and join in place without a copy. A batch drawn again within a few frames is given its indices,
  and a copy its vertices, kept in pages; one seen for the first time is streamed. A kept batch is given back after
  8 frames undrawn rather than at the first: a composition gone for a moment (a row hovered, then left) comes back to
  its pages instead of storing them again, which uploads a page whole. On the benchmark's hover, which changes one row
  a frame, steady frames upload no page at all.

Verification: under render verification, each prepared pass checks that no draw moved ahead of an earlier one it can
paint over (pairwise, over their areas), that every member draws as its own draw would (bindings, uniform blocks,
its scissor letting through the same pixels, a copy only of a movable mesh), and that kept indices and copies equal
ones built afresh; with the overlap barrier disabled, the benchmark fails under verification. Kept storage (pages by
layout, bounds and holes, kept copies) has a unit test in `nativekit_ui_stream_buffers`. The benchmark's raw frame
dumps (`--dump`) are byte-identical to the previous renderer's for both label placements (`--hanging-labels` puts
each label's glyphs 7 pixels into the next row, an order the batching must keep), on software GL and on the real GPU,
with and without `HAXEON_UI_VERIFY_RENDER=1`.

Measured on `nativekit_ui_render_draw_benchmark`, main-thread CPU time a frame (median of each run's median, 10
alternating pairs of the previous and the amended renderer, optimised build; real GPU Intel Arrow Lake with Mesa
pinned to performance cores, software GL under Xvfb). Per frame, both label placements went from 150 draws, 139
pipeline changes, 505 bindings, 249 uniform uploads and 46,436 submitted bytes; the amended renderer is faster in
every pair:

| Labels | Target | Before | After | Change | Draws | Pipelines | Bindings | Uniforms | Bytes |
|---|---|---|---|---|---|---|---|---|---|
| in their rows | real GPU | 462 µs | 164 µs | -64% | 45 | 42 | 95 | 44 | 5,184 |
| hanging | real GPU | 374 µs | 234 µs | -37% | 106 | 102 | 217 | 104 | 11,268 |
| in their rows | software GL | 4,633 µs | 1,383 µs | -70% | 45 | 42 | 95 | 44 | 5,184 |
| hanging | software GL | 2,936 µs | 2,233 µs | -24% | 106 | 102 | 217 | 104 | 11,268 |

The hanging labels keep most of their order by design: each row's background must follow the label above it, which
reaches into it. Software GL's frames are noisy beside the rasteriser's threads; the medians still split cleanly.

The real GPU's frames were not quite deterministic: in about one run in fifteen the composited layer's box shadows
differed at a few corners (at most 13 levels), with the same pixels on every such run, and the plan the renderer made
was the same in good runs and bad. Kept batches given back after one frame instead of eight, which upload a kept page
every frame, made it frequent (59 runs in 100 differ). The page was not the cause: uploading each page into a fresh
buffer changed nothing. The cause was the layer's clear. Every differing pixel equals what the frame gives when the
layer is not cleared (the frame before's pixels drawn over again), in 8x4-pixel blocks aligned to the layer, the
granularity of the Intel GPU's compression blocks. Mesa's Intel driver (iris, Mesa 25.2 on Arrow Lake) makes a pass's
clear action a fast clear of those blocks, and when the layer is fast-cleared while the frame before, which drew and
composited it, is still on the GPU, some blocks miss the clear. Anything that lets the GPU finish first hides it
(`glFinish` or a 3 ms sleep before the frame, `INTEL_DEBUG=sync`), and so does turning the fast clear off
(`INTEL_DEBUG=nofc` or `noccs`); the kept page uploads only made the CPU reach the next frame sooner. Every call is legal
GL, so the race is in the driver. The renderer avoids it: on GL an offscreen pass that starts cleared loads its target
and clears it with one unblended draw of transparent black over the whole target, which the driver orders as ordinary
rendering. Metal and D3D11 keep the clear action. It costs that draw (and its pipeline, bindings and uniforms, 160
bytes) for each cleared offscreen pass: one a frame on the benchmark, about 7 µs on the real GPU, so the table's rows
are now 46 and 107 draws. With it, 100 of 100 runs are identical with kept batches kept eight frames and with them given
back after one, against 41 of 100 for the latter before; the frames are the same as the good runs' before.
`nativekit_ui_stream_buffers` checks that the clear is a draw and that it clears what the frame before left.

#### 6, amended again: one pipeline for boxes and text, and the clip in the shader

After the first amendment the benchmark still drew 46 draws with 43 pipeline changes a frame (107 and 103 with
hanging labels). Two things kept the window pass apart. Row backgrounds and labels still alternated pipelines: boxes
drew through `ui_quad` and each glyph mode through a text program of its own, so every label began a batch and every
row after it another. And a mesh its scissor cuts (a panel's background taller than its clip, the last row of a
panel) joined only batches under a scissor letting through the same pixels of it, so each panel's clip split the
pass again. This amendment removes both, and keeps what the earlier ones kept: kept meshes are free of where they are
drawn, a scroll prepares nothing again, and what is drawn stays the same.

- **Glyphs draw through `ui_quad`.** `text.glsl` and its three programs are gone. A glyph is a `ui_quad` primitive whose
  `params.z` selects its paint (-1 a fill, -2 an alpha-mask glyph, -3 a distance-field glyph, -4 a color glyph; a box
  shadow keeps its sigma, never negative, there), whose `uv` is its atlas coordinate and whose `color` its straight
  color as floats (a color glyph's premultiplied, as before). The fragment stage samples the bound texture and takes
  its derivative before choosing the paint, since derivatives are defined only in uniform control flow and a 2x2 block
  of fragments can span primitives of different kinds. Every paint leaves the shader premultiplied, so the pipeline
  blends one way; an alpha-mask or distance-field glyph, blended before from its straight color by the fixed-function
  `SRC_ALPHA` factor, now multiplies its color by its coverage in the shader.
- **One atlas page bound, or none needed.** The program declares one texture. A mesh that samples nothing (a fill, a
  border, a shadow) joins a batch whatever atlas page it binds, and a batch of such meshes binds the first page one of
  its members samples, or the white image when none does. Glyphs on another page, and every image, SVG paint,
  external texture and composite, still bind their own: they are other batches or other pipelines, as before.
- **The clip rides in the vertex.** Each `ui_quad` vertex carries a clip (left, top, right, bottom, in the target's
  pixels; 96-byte vertices), compared in the fragment stage with the placed position (`position + value.zw`): a pixel
  is painted when its center is inside, right and bottom exclusive, which is the scissor's rule for whole-pixel clips,
  so the comparison is exact (the interpolated center is far nearer its half pixel than the half pixel is to an edge).
  A pixel outside is painted transparent, which the premultiplied blend leaves as it was. Kept meshes carry a clip far
  outside any target, so a kept vertex still says nothing about where its mesh is drawn.
- **A cut mesh is copied with its clip.** When gathering a pass, a `ui_quad` mesh whose scissor does not cut what it
  can paint needs no clip at all; one its scissor cuts is drawn from a copy of its vertices with the scissor's pixels
  in each, kept in a page of its layout by the mesh's identity and those pixels, and given back after 8 frames undrawn
  as a kept batch is. The clip is in the target's pixels and the mesh's positions before its shift, so a scroll, which
  moves the mesh and not its viewport, finds the copy it made: a row the viewport cuts is copied once, not each frame.
  A copy has an identity of its own, new for each copy made, so a kept batch is never drawn over a copy it was not
  built from. Either kind clips itself, joins a batch whose scissor lets through all it paints, and a batch begun by one
  draws under no scissor; where there is no room for a copy, the mesh keeps to its scissor as before. Every other
  pipeline keeps the scissor: path paints, stencil fills, images and composites, so non-axis-aligned and rounded clips
  (stencils and masks) are what they were.
- **No glyph stream.** Glyph vertices are `ui_quad` vertices in the shared vertex stream, so the glyph stream pool is
  gone: four stream pools instead of five (4 MB less of default stream pages).

The cost is vertex size: a glyph vertex was 20 bytes and a box vertex 80; every `ui_quad` vertex is now 96. A copied
batch is bounded by a kept page (64 KB, about 680 vertices), so the benchmark's window pass, about 630 KB of copied
vertices (its panels are commands with no anchor, each drawn at its own whole pixels), is still 10 batches, about one a
panel. Pages of 256 KB drew 7 draws a frame instead of 14, but were slower (about 140 µs against 90 on the real GPU):
the batch holding the hovered row is a new composition every frame and streams its copy again, four times larger.
Content under a scroll container joins in place without copies and is not bounded so.

Verification: under render verification each member of a batch must also, when it clips itself and its scissor cuts
it, carry that scissor's pixels in every vertex, and its scissor must let through all it paints; batching off
(`NKUI_RENDER_BATCHING=0`) draws one mesh a draw under the hardware scissor with no clip in any vertex, so the native
visual test's batched and unbatched captures compare the shader's clip with the scissor's. On software GL the
benchmark's raw frame dumps (`--dump`) are byte-identical to the previous renderer's for both label placements,
batched, unbatched and under `HAXEON_UI_VERIFY_RENDER=1`, and its checksums on the real GPU are those of the previous
renderer. The showcase's inspector case is identical too; its scrolled lists case differs in 143 of its 1,152,000
pixels by one level of one channel, all at the antialiased edges of colored text: the glyph's color is multiplied by its
coverage in floats before it is stored, where the straight-alpha blend multiplied the stored 8-bit color by the stored
8-bit alpha. White text, whose color is one, is unchanged.

Measured as before (`nativekit_ui_render_draw_benchmark`, main-thread CPU time a frame, median of each run's median,
alternating runs of the previous and the amended renderer, pinned to performance cores; 6 pairs on the real GPU, 5 on
software GL; the amended renderer was faster in every pair). The benchmark now also reports the user-space
instructions the executor retires a frame, steady to a tenth of a percent where its time is not. Per frame,
the previous renderer drew 46 draws (in their rows) and 107 (hanging), with 43 and 103 pipeline changes, 97 and 219
bindings, 46 and 106 uniform uploads and 5,344 and 11,428 submitted bytes; the amended one draws both alike:

| Labels | Target | Before | After | Instructions before | after | Draws | Pipelines | Bindings | Uniforms | Bytes |
|---|---|---|---|---|---|---|---|---|---|---|
| in their rows | real GPU | 148 µs | 97 µs | 924,000 | 473,000 | 14 | 4 | 35 | 7 | 1,252 |
| hanging | real GPU | 268 µs | 86 µs | 1,658,000 | 476,000 | 14 | 4 | 35 | 7 | 1,252 |
| in their rows | software GL | 1,448 µs | 1,285 µs | 7,120,000 | 7,242,000 | 14 | 4 | 35 | 7 | 1,252 |
| hanging | software GL | 2,198 µs | 1,318 µs | 8,908,000 | 7,201,000 | 14 | 4 | 35 | 7 | 1,252 |

Pipeline changes count what the encoder leaves after dropping repeated state: the 14 draws are one pipeline, but for
the layer's clearing draw and the two composites. The hanging labels no longer cost an order: a label and the row it
reaches into are members of one batch, drawn in paint order. On software GL the main thread's instructions are mostly
the rasteriser's setup, and the in-row case's few more are the hovered panel's larger copy, streamed again each frame.

#### 6, amended a third time: one instance a primitive

After the second amendment, the window pass drew 10 batches of copied vertices because a copied batch is bounded by a
kept page: at 96 bytes a vertex, a 64 KB page holds about 680 vertices, or 170 quads. Most of each vertex is the
primitive's color, shadow and clip, repeated at every corner: a glyph or a box's side costs 4 vertices of 96 bytes and
6 indices, 408 bytes kept and 384 copied. This amendment draws `ui_quad` as instances of one unit quad, so a
primitive's values are written once, and keeps everything else: one pipeline, kept meshes free of where they are drawn,
a scroll that prepares nothing again, and the same pixels.

- **An instance is two triangles of four corners.** `ui_quad` takes no per-vertex data: the vertex stage draws six
  vertices an instance from `gl_VertexIndex` (`SV_VertexID`, `vertex_id`), the triangles `(c0, c1, c2)` and
  `(c0, c2, c3)`, and *selects* each vertex's position and `uv` from the instance's four corners, never computing them,
  so every vertex the GPU sees is the one the CPU made before. A glyph, a shadow and each side of a border's ring are
  one instance. A path's triangles go two to an instance when the second is (the first's first corner, its third,
  another), which a fan's and a strip's neighbours are, and alone otherwise, the last corner repeating the third (the
  second triangle then covers nothing). The triangles, their corners and their order are the ones the indexed mesh
  drew, so the rasteriser, the interpolated `uv` and the blending see what they saw.
- **The instance (120 bytes).** Four corners (32 bytes); four `uv` (32 bytes), or for a shadow its `uv` rectangle and
  its casting box; color, params and radii (16 bytes each, floats as before: the paint's premultiplied floats are not
  8-bit values, so a packed color would change pixels); and the clip as four signed normalized 16-bit values (pixels
  divided by 32767), which the vertex stage multiplies back and rounds, exactly, to whole pixels; one no clip cuts is
  beyond any target. Integer attributes would carry the clip as it is, but the shader table generator does not reflect
  them. The radii are a shadow's only; packing them into the corners would hold only for axis-aligned shadows.
- **NativeKit's instancing as it is.** A pipeline's buffer slot steps per instance
  (`nkgpu_pipeline_vertex_buffer(..., NKGPU_VERTEXSTEP_PER_INSTANCE, 1)`) with no index type, and a draw is
  `nkgpu_draw(0, 6, instances)`. There is no base instance, so a draw binds its instances' buffer at the first one's
  offset, as every batch already bound its vertices. GL 4.1, GLES 3 and WebGL 2, Metal and D3D 11 all have per-instance
  attributes and a vertex index; only GL (Mesa: Intel and llvmpipe) was run for these measurements.
- **Instances join in place only when they follow one another.** Without indices a draw takes instances end to end, so
  a batch of kept meshes is drawn in place only while each member's instances follow the last's in its page; otherwise
  it is a copy, as one with own pixels was. Its kept form is the copy alone; there are no joined indices to keep.
- **A changed member is rewritten in its kept copy.** A batch whose composition is new (a row hovered) would stream its
  whole copy, up to a page, every frame. Instead, when the copy kept at its place the last time the pass was prepared
  was not drawn yet this frame and its members have as many instances each as this one's, the members that differ are
  written into it, the copy is kept under the new composition, and its page uploads the span those writes cover. A
  place keeps the last copy it stored, so a batch split for a frame around a command whose new content is not kept yet
  finds it again the next frame.

Verification: as before, and a rewritten copy must equal the copy built afresh. The benchmark's raw frame dumps
(`--dump`) are byte-identical to the previous renderer's for both label placements and with `--churn`, on software GL
batched, unbatched (`NKUI_RENDER_BATCHING=0`) and under `HAXEON_UI_VERIFY_RENDER=1`, and on the real GPU (all 36 runs
of the measurement below gave the previous renderer's checksums). The showcase's inspector and scrolled lists cases are
identical to the previous renderer's, pixel for pixel, and `nativekit_ui_stream_buffers` checks instanced kept meshes
(no indices, bounds over every corner) and a copy rewritten in place.

Measured as before (`nativekit_ui_render_draw_benchmark --frames 300`, main-thread CPU time and user-space instructions
a frame, median of each run's median; 6 alternating pairs on the real GPU, the new renderer faster in 17 of 18, and 5
on software GL, pinned to performance cores). Per frame, both label placements went from 14 draws, 35 bindings and
1,252 submitted bytes to 9 draws, 19 bindings and 876 bytes (pipelines 4 and uniforms 7 as before); with `--churn` from
14.5 draws to 9.7. Kept pages (whole 64 KB pages of kept meshes and kept copies) went from 1,179,648 bytes (1,245,184
hanging) to 524,288, and with `--churn` from 2,097,152 to 720,896:

| Labels | Target | Before | After | Instructions before | after | Upload before | after |
|---|---|---|---|---|---|---|---|
| in their rows | real GPU | 89 µs | 73 µs | 473,000 | 445,000 | 70,118 | 10,151 |
| hanging | real GPU | 123 µs | 80 µs | 476,000 | 447,000 | 70,118 | 10,151 |
| churn | real GPU | 154 µs | 107 µs | 518,000 | 493,000 | 238,643 | 108,041 |
| in their rows | software GL | 1,593 µs | 2,046 µs | 7,242,000 | 11,510,000 | 70,118 | 10,151 |
| hanging | software GL | 1,545 µs | 2,016 µs | 7,202,000 | 11,583,000 | 70,118 | 10,151 |
| churn | software GL | 1,628 µs | 1,986 µs | 7,291,000 | 11,618,000 | 238,643 | 108,041 |

Upload is bytes given to the GPU a frame: the steady hover's is now the two rows it changes, rewritten in their copy,
where it streamed the copy that held them. With `--churn` what remains is mostly the frame a label's new content is not
yet kept, whose batch is split around it and streamed. The real GPU's times are noisy (the instructions are steady).
Software GL is slower, by about 4.3 million instructions a frame: llvmpipe runs the vertex stage on the submitting
thread, and its draw module, as we read it, runs its vertex pipeline once per instance, six vertices at a time, where
the indexed mesh ran it once per draw. That is the cost of instancing on a software rasteriser; native render costs are
judged on the GPU, and software GL stays the suites' pixel oracle.

### 7. One tree, in Haxe; native renders kept per-node runs (proposed, for review)

This replaces section 2's second part and 5c, which it designs together, as step 5 required.

**Where the time is.** On the large scroll scene, after section 6 and the Haxe side's accessibility and focus work,
a scroll frame's native publish is about 1.95 ms and its plan compilation about 2 ms on the real GPU, against a
Haxe-side encode of 0.05 ms. Of the publish, the scene builder's snapshot is 0.75 ms, its per-text-node pass 0.41,
parsing 0.17, preparing 0.07, and about 0.5 the call around them. Each grows with the scene's 1,707 nodes, not with
the 3 to 6 records a scroll frame sends.

**Why not keep the native scene.** A first version of this section kept the native scene per node and patched it.
That would keep two trees. Since ADR 0009 Haxe owns layout, and since ADR 0011 it keeps, and verifies, placement
relative to the parent, world geometry made when asked, clips, visibility, stacking (the solver's `order`, `owner`,
`ownRank`), the scroll containers and the marks that say what changed. The native scene builder works almost all of
it out again from the records: world transforms, clips, visibility, stacking contexts and z-order, paint order.
Keeping it would add a second dirty propagation, a second set of kept indexes and a second verification, in C++,
for a copy: the duplication ADR 0009 removed for layout, one layer down. The earlier patched snapshot (section 2)
did not pay for the same reason: it rebuilt a flat copy of what it did not need to own.

So native stops being a scene. It becomes a retained renderer of per-node paint runs, fed by Haxe's tree.

#### 7a. What Haxe publishes

For the nodes a frame changed, and only those, a record carries what native draws and where:

- its paint content, as today: background, corner radii, text and its style and colour, custom paint, the clip axes;
- its placement relative to its anchor (section 6: the nearest scroll container's content above it, or the root),
  and for an anchor, the anchor's own placement, so a scroll changes one record;
- its clip, in its anchor's space when the clip is set inside the anchor, else in the window;
- its paint position: its stacking context's rank and an order key within the context, which native only compares,
  as the accessibility projection's sibling keys are (ADR 0011, stage 5), so a node coming or going leaves the
  others theirs;
- whether it is drawn.

The solver already computes all of it: paint order is its stacking (contexts ranked as native ranks them: floating
children by z-index, negative ones before their owner, overlays to the nearest overlay owner; within a context, tree
order), the anchors are its scroll containers, the clips its own. Haxe's marks and retention verification cover it as
they cover layout.

#### 7b. What native keeps

Per node id, only what native is for:

- the shaped text, at the width Haxe gave it: the text engine stays native, as a service (section 1's kept layouts);
- the prepared paths and meshes (sections 3 and 6);
- the node's run of compiled commands, with its resource slots, allocated with the run and released with it;
- for each pass, its runs in paint order, as references kept sorted by the records' paint positions.

The scene builder's geometry resolution, its stacking and ordering, and the flat `LayoutSnapshot` are deleted, not
optimised. What is left of the native submit is parsing the records, shaping the text that changed, and compiling
the runs of the nodes that changed.

#### 7c. Runs

A frame recompiles the runs of the nodes it received, inserts or removes run references for nodes that came or went
(a move of 8-byte references, not of commands), and draws every pass by walking its runs, then each run's commands.
A run's commands carry their placement relative to their anchor (the anchor's whole-pixel shift taken out, as the
renderer computes a kept mesh's placement now), and a pass's table of anchors gives each anchor's shift, so an
anchored command does not change when its anchor scrolls by whole pixels. Clips set in the window stay in the
window; a run whose clip is set inside a moved anchor is compiled again. Section 6's batching works on the
paint-order stream and joins neighbouring meshes across runs; a batch can keep its index list while its runs are the
same. Clip begin and end, raster roots (a contiguous range of runs, drawn into their own target) and custom paint
(a run embedding its plan) are runs like any other. 5a's changed set becomes the runs to compile; 5b's pass hash is
made from the runs' kept hashes.

#### 7d. Frames in flight

A plan may still be executing on the render thread while the next submit arrives. Runs are immutable once published:
a changed node gets a new run, and the old one is released when no frame in flight references it, as sealed frames'
bindings already are. A frame copies its passes' run references, a pointer per node.

#### Verification

- Haxe's side as now: retention verification, the marks fuzz, and the layout comparison against a full solve; and,
  as for the accessibility projection, a full projection of the paint records compared with the kept ones after each
  publish under verification.
- Native's kept runs against a full compile of the same records, byte for byte, by flattening the runs in paint
  order: the compiler's verify mode, in what it compares.
- The renderer's retained-against-full preparation and the native visual test's batched-against-unbatched pixels,
  unchanged; the web visual suite, which compares against references.
- A randomized test of sessions (edits, scrolls, stacking changes), each frame's runs checked against a full compile,
  which fails with each update path disabled in turn.

#### What it should reach, and order

On the large scroll scene: the native publish from about 1.95 ms to parsing a few records (target under 0.3 ms), and
plan compilation from about 2 ms to the runs a scroll touches (target under 0.3 ms). Before code:

1. Check that the solver's stacking gives native's paint order exactly on every showcase page, by comparing, under
   verification, the order native builds today with one made from the solver's ranks and tree order. (Done, as a
   one-off comparison: over 805 publishes (the smoke run's pages, the large scroll scene, and 1,000 frames of the
   explorer soak's random walk) every painted node's order agreed with the solver's key (context rank, then tree
   order), and so did every node's world bounds, inherited clip and drawn state. The comparison is sensitive: with
   tree order alone, the rank left out, it fails hundreds of times on both the smoke run and the soak.)
2. Measure the encode of the added fields (paint positions, anchor-relative placement) on the large scene. (Done, by
   counting what would be sent: plain tree indices as paint positions would resend about 1,590 of 1,707 nodes every
   scroll frame, as a row entering shifts every index after it, so order keys are required; context ranks never
   change while scrolling, and rarely in the soak (median 0, at most 39 on a page change). The added fields so ride
   on the records already sent, a few bytes on each of a scroll frame's 3 to 6; step 3 times the real encoder.)

Then, each landing alone, measured interleaved on the real GPU, with its verification first:

3. Haxe publishes the paint positions and anchor-relative placement and clips (7a), native still building its scene,
   and checks under verification that its order and geometry agree with what native builds. (Landed. Each record
   carries only what is its own or a reference: its context rank and order key, its anchor (the nearest box that
   scrolls or has a transform) with its transform relative to it, its clip source (the box whose clip it inherits:
   the nearest above it that clips, or the parent a floating box is clipped to, by its bounds on both axes; 0 for the
   window) and whether it is drawn. Native resolves a clip through the references, from the sources' bounds, so a
   scroll sends the scrolled content's record, a clip box resized sends its own, a viewport resized sends none, and a
   transform animating on an anchor sends none. What a node passes to its subtree (whether it clips, is visible,
   floats, is clipped to its parent, is an anchor) changing, or a subtree moving under another parent, sends the
   subtree, as every reference and flag below it changes. A first version published each node's resolved world clip
   instead; it needed a rule for every way an ancestor changes a clip (clip boxes placed again, floating children,
   the viewport, a registry of the anchors each clip moves with), each found by the fuzz, and was replaced. Native's
   `verify_tree` compares the published fields with the scene it builds and, through the node's equality, the
   retained records with a full encode; both are on under transaction verification, so the marks fuzz (64 seeds by 300
   rounds), the explorer soak and the verified scenes check every publish, and disabling either cascade fails the
   fuzz. Order keys respace a window around an exhausted gap instead of the whole list: on the large scene every row
   enters just before a fixed sibling, which emptied a gap every 16 rows and renumbered all 1,605 members. A scroll
   frame on the large scene now sends 8 records at the median and 31 at most (6 before), and the Haxe encode is about
   0.07 ms (0.05 before). `OrderKeys`, which the accessibility projection shares, has a property test that fails with
   whole-list renumbering.)
4. Native draws from kept runs ordered by the published positions (7b, 7c, 7d); the scene builder's geometry,
   stacking and snapshot are deleted. In two landings:

   4a (landed). A `PaintScene` replaces the scene builder and the snapshot. It keeps each node by ID with its record,
   the nodes its record names (anchor, clip source, parent), its shaped text and its entry in a paint order sorted by
   rank and key; a submit touches only the records it carries, moving their order entries one by one (a large change
   sorts again). World transforms and clips are resolved from the references when asked, memoised per submit. The
   compiler keeps each node's run in a slot the scene gives the node, valid while the node's record (a revision the
   scene moves on each set), the pixel scale, the linear part of where it is drawn and the fonts are as they were; it
   decides that once per node per frame, and a current run's text asks nothing of the atlas. Clip begin and end are
   gone: each run carries its clip, resolved through its source; inside a raster-cached subtree only the clips within
   it, so moving the subtree keeps its cached commands, its outer clip applied where the cache is drawn. Text layouts
   are held by the scene's nodes: the text engine counts holds and keeps unheld layouts, most recently used last, up
   to a limit, so its trim costs what it drops (the earlier prune walked every layout on each submit that shaped,
   0.4 to 0.9 ms a scroll frame). The resolved-geometry C API, which only native tests read, is removed.

   Verification: `verify_tree` compares the kept scene with the records (references, order, shaped text) after
   every verified publish, and the compiler's verify mode compares the kept runs with a full compile byte for byte.
   The explorer soak catches a stale run and stale text, the marks fuzz a stale order entry and a stale reference,
   each disabled in turn. Native tests now publish paint fields by the framework's rules (a test fixture), as Haxe
   does.

   Large scroll scene, real GPU, optimised build, interleaved with the previous library: the native publish from
   about 2.0 ms (parse 0.2, snapshot 1.3 to 1.5, text pass 0.5) to 0.26 (parse 0.2, scene 0.06); plan compilation
   from about 2.25 ms to 1.2 to 1.3. What is left of compilation is per command: copying each kept command into the
   frame's pass and binding its resources to a new transient slot, twice (borrowed and owned), every frame.

   4b. Passes refer to runs instead of holding copies of their commands (7d), and execution follows them. Measured
   after 4a and Haxe's incremental stacking (large scroll scene, real GPU, optimised): plan compilation 1.38 ms;
   execution 2.55 ms, of which preparing kept meshes 0.56 (a geometry key hashed and looked up per command), drawing
   1.71 (100 draws for 1,393 commands, almost all of it per-command work outside the draws themselves) and submission
   0.14; the render thread's replay 0.45. Every part walks every command although a scroll changes a few runs.

   - Runs are immutable once compiled and shared (a run changed is a new run), each with its resources bound once,
     at slots it owns for its life, in a binding table the session keeps; a frame does not bind anything a current
     run holds.
   - A pass is its runs in paint order, a reference per node, kept like the paint scene's order (entries moved, not
     rebuilt); a frame takes a copy of the references, which keeps the runs it draws alive while it is in flight
     (proposed for the open question: a pointer per node is about 14 KB for the large scene).
   - Commands are placed relative to their anchor; each pass carries a table of its anchors' whole-pixel shifts, so
     a scroll changes one table entry, not the commands under it (7c).
   - The renderer keeps per run what it prepared (meshes, and the run's contribution to section 6's batches) keyed by
     the run and its anchor's shift, so preparing and batching visit the runs that changed and the batches they join;
     drawing issues the kept batches.
   - Verification as now: kept runs flattened against a full compile byte for byte, the renderer's retained
     preparation against a full one, batched against unbatched pixels, and the web visual suite.

   Target: compilation and execution proportional to the runs a frame changed, under 0.3 ms each on a scroll frame,
   with the GPU replay of the kept batches what remains.

   Landed so far:
   - The paint scene checks and applies a patch by what it lists, with no walk of the tree, and makes the tree-order
     view only when read (a full submit, a rebuild, verification): native parse 0.16 -> 0.06 ms a scroll frame.
   - Passes refer to runs. A run is immutable and shared, owns the prepared paths and glyphs its commands point at,
     and holds its commands placed relative to its anchor, whose translation is in the pass's table. A pass is its
     runs and, between them, items of its own commands (custom paint), which the frame path still edits. Nothing is
     bound per frame for a run, and a sealed frame copies references to runs instead of every command. Verification
     writes a run by its placed commands and what they draw, so kept runs are still compared with a full compile;
     disabling the clip or the placement in a run's reuse fails the compiler test (the placement only matters inside
     a raster-cached subtree, whose cache origin follows the subtree's extent). Plan compilation 1.2 -> 1.0 ms.

   - The compiler looks only at the nodes something they draw from reached: those whose records were set since the
     last compile, the clip dependents (through clip sources, transitively) of a node set or of a clip source inside
     an anchor that moved, the nodes of an anchor whose linear part changed, and the text of an anchor that moved
     across (its glyph window). The scene keeps, per node, the nodes naming it as anchor or clip source, which its
     verification checks against the references. Every node is looked at when what all runs were made with changed
     (scale, fonts, atlas, viewport), a raster-cached subtree is drawn, or the atlas repacks during the compile. The
     others are drawn from their runs by reference. Each dependency has a compiler test case that fails with it
     disabled. Plan compilation 1.05 -> 0.68 ms; what is left is three cheap passes over the nodes (choosing, the
     atlas phase's skip, the references), which a pass's items kept between frames would remove.

   - The renderer keeps what a run draws, by the run: its kept meshes as compact draw records (bindings, interned
     uniform blocks, vertex and index places, scissor, and shift beyond its anchor's whole pixels), valid while the
     pass size, the part of the anchor's offset within a pixel, the atlas images and each mesh's version hold. Mesh
     entries are pooled with a version serial, so a kept run notices one evicted under it. A kept mesh is made at a
     placement that depends on the anchor's offset within a pixel only, so a whole-pixel scroll keeps every mesh and
     every run.
   - Preparation turns each pass into steps: batches of kept meshes, and the commands drawn directly. A batch joining
     the same meshes as one drawn the frame before is given indices kept in a geometry page and uploads nothing; one
     seen first is streamed. Drawing is the steps; the per-mesh joining at draw time, the per-entry packet cache and
     its byte check are gone. Batching is no longer switched off under verification: verification checks the path
     that ships, comparing kept runs and kept batch indices with ones made afresh, and each batch's meshes with what
     their own draws would emit. `nativekit_ui_kept_draws` covers a run kept across a whole-pixel move and not across
     a move within a pixel, two anchors' texts at different shifts side by side, and a kept run whose mesh is evicted
     in the frame before it is reached; each check fails its case when disabled.
   - Large scroll scene, real GPU: execution 2.3 -> 1.5 ms, of which 0.45 ms is the driver replaying about 100 draws.

   - The compiler keeps the main pass between frames when it is the only pass: no raster-cached subtree, custom paint
     of one pass without a composite or a cache of its own, and every record with revisions (the scene counts those
     without). It then visits only the nodes it looks at: their placement, their text's atlas preparation and their
     runs. Their items leave and arrive by paint position (rank, key, and run before custom paint), and the items
     change in one merge. Custom paint is made again every frame, its resources being bound per frame. The pass
     carries a revision, the revision it continues, and the merge's edits in increasing position. A repacked atlas, a
     sealed-away plan or a failed compile makes the pass afresh. Verification compares every kept compile with a full
     one byte for byte.
   - The renderer keeps an item record per item of a prepared pass: the run and what it draws, with the run's meshes
     held so none is evicted under it. A pass that continues the record's revision has the edits applied in one merge;
     otherwise the records are made afresh, taking over what was made for runs still drawn. Only records inserted, or
     made for another part of a pixel, are prepared again.
   - Large scroll scene, real GPU, interleaved with the previous library: plan compilation 0.62-0.72 -> 0.26-0.29 ms,
     preparation 0.57-0.67 -> 0.39-0.46 ms, native frame 2.1-2.4 -> 1.75-1.95 ms.

   On the large scroll scene a steady frame now looks at the 5 to 8 nodes whose records Haxe set; no clip dependents
   are reached, as nothing clipped moves with the scrolled content's anchor. Clips are in window coordinates, so a
   scene whose rows clip their own content would re-make those rows' runs each scroll frame; clips relative to their
   anchor would leave them, and are worth doing when a scene shows that cost.

   Left: a plan sealed for a render thread is moved out of the frame, so threaded rendering makes the pass afresh every
   frame until sealing copies it. Kept geometry pages are uploaded whole when dirty (about 0.14 ms a frame). The
   renderer still rebuilds its batches from the kept records each frame.

#### Open questions for review

Answered by 4a: each run carries its clip (no clip runs), and text layouts are owned by the node, in the scene. For
4b, proposed: the session keeps the passes' run references, and a frame copies them (a pointer per node).

### Order and gates

Each step lands alone, measured on both scroll scenes before and after, with `ui-verified`, the framework and layout
suites, and NativeKit's tests where it changes NativeKit:

1. Kept text layouts (section 1). Landed.
2. The epoch from the patch, the hash deleted (section 2, first part). Landed.
3. Translation-independent rendering: the compiler (3a), then the renderer's retained meshes (3b) (section 3).
4. The changes reach the compiler (5a) and the executor hashes only what is read (5b): each alone, measured. Landed.
5. One tree in Haxe, native rendering kept per-node runs (section 7, which replaces section 2's second part and 5c):
   the paint order and geometry checked against native's first, then published from Haxe, then native's scene
   deleted for kept runs. Proposed, for review.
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
