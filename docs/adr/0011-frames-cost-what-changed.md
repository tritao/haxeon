# 11. A UI frame costs what changed, on the Haxe side too

Date: 2026-11-30

## Status

Accepted, and in progress: the change set, the comparison of what it reaches, and the patch encoder have landed (steps
1 and 2 merged), and so have the node marks of section 6 with the solver and the encoder reading them. Section 4 was
made concrete after measuring the passes that remain (see its plan); see Order and gates. It continues [ADR 0002](0002-reactive-ui-model.md) (retained views: a frame re-runs only the scopes whose
inputs changed) and [ADR 0009](0009-retained-layout-engine.md) (retained layout: a solve lays out again only what a
change reaches) into the passes around them, and is the Haxe half of what
[ADR 0010](0010-native-retained-scene.md) did natively.

## Context

ADR 0002 made building incremental, and ADR 0009 made laying out incremental. Every other pass a frame makes over the
UI tree still visits every node. Measured on `tools/showcase.sh --ui-scroll-measure-large` (the lists page scrolled
24 px a frame among about 1,700 nodes; HashLink JIT, on a loaded machine, so read the proportions rather than the
absolute times), a scroll frame on the Haxe side spends:

| Stage of `UiContext.submitInternal` | ms per frame | Visits |
|---|---|---|
| Building: one scope re-runs (the list's window) | 0.01 | the scope |
| Settling walks: `settleStructure`, text bindings, paint kinds | 0.95 | every node |
| `TreeDiff.compare`: indexes the previous tree, compares the new one | 0.63 | every node, twice |
| `LayoutSolver.solve` | 2.91 | |
| &nbsp;&nbsp;`collect`: rebuilds the box list, a map lookup and a text-input comparison per node | 0.68 | every node |
| &nbsp;&nbsp;measuring and laying out | 0.14 | the 37 nodes the change reaches |
| &nbsp;&nbsp;`place`: world positions and 32-bit outputs | 0.66 | every node |
| &nbsp;&nbsp;`resolve`: visibility, clips, content bounds, a record per node, hit-test structure | 1.31 | every node |
| The resolved walk: index the records, attach each to its node | 0.61 | every node |
| Geometry callbacks | 0.05 | registered nodes |
| `publish`: encoding the patch (finding removals and changed records), then NativeKit's submit | 2.85 | every node, then native |
| Focus order, event roots, five prunes keyed by every mounted node | 0.89 | every node |
| Indexing the previous frame's nodes | 0.14 | every node |

About 0.15 ms of a 9 ms frame is work on what changed; the rest is a dozen passes over the whole tree. They have
four causes:

- **Indexes rebuilt every frame.** `previousNodesById`, `currentNodesById`, `resolvedById`, the solver's `indexOf` and
  box list, the focus order, the hit-test structure and the event roots are rebuilt from the tree, though a frame
  mounts and unmounts a handful of nodes.
- **Passes that look for changes by visiting everything.** The tree comparison, the settling walks, the encoder's
  search for removed and changed records and the prunes each find the few nodes that matter by visiting all of them,
  though the build already knows which scopes it re-ran and which nodes those scopes created, kept and dropped.
- **Changes found by polling.** Some inputs say nothing when they change, so the only way to find a change is to look
  at every node: the comparison reads each node's intrinsic content version, `syncLayoutInputs` copies each node's
  revisions and hit-test policy into its layout node, `syncPaintKind` checks each node for a decoration a wrapper
  added, and every live text binding is flushed. A change set cannot replace these visits until each such input
  announces its change.
- **Geometry kept in world coordinates.** `place` and `resolve` compute every node's world position, clip and
  visibility. A scroll moves the world position of everything under the scrolled content, so those passes cannot skip
  it, as ADR 0010 found natively.

## Decision

A frame's passes are driven by what changed, and the tree-wide structures they need are kept and patched.

### 1. The build reports what it changed

A frame's build produces its change set: the scopes that re-ran, and for each the nodes it mounted, unmounted, kept
and edited, plus the retained edits and patches announced outside a build (`takeRetainedEdits`, patched priors). Every
later pass takes this change set. A full build reports everything, so there is one code path.

Inputs that are polled today announce their changes into the same set: an intrinsic content's version change marks
its node; a decoration, hit-test policy or revision is synced into the layout node when it is set, not on every
frame; a text binding flushes when its source changes. Under verification, the polled reading is kept and compared
with what was announced.

### 2. Tree-wide indexes are kept, not rebuilt

The node indexes (`currentNodesById`, the previous frame's membership, `resolvedById`), the solver's box list and id
index, the focus order, the hit-test structure, the event roots and the stores the prunes walk (render scope state,
state paths, key caches, retained edits) are updated from the change set: a node is added when mounted and removed
when unmounted. A prune visits what was unmounted, not what is mounted.

### 3. Comparison, settling and encoding visit the re-run scopes

`TreeDiff`, the settling walks and the encoder visit the subtrees the re-run scopes produced and the parents whose
children changed. The encoder takes removals from the unmounted set and changed records from the comparison, instead
of searching the tree for them.

### 4. Layout keeps positions relative

The solver's primary output is a box's placement in its parent's content space, which is what NativeKit's scene
records already carry. A scroll changes one box's scroll offset and nothing below it. `place` and `resolve` visit the
boxes a solve laid out or moved, and the subtrees whose inherited visibility or clip changed. World geometry is
composed when asked for:

- hit testing descends from the root and composes as it goes, as it already prunes;
- a geometry callback's world rectangle is composed from the node's ancestors;
- the inspector and accessibility compose what they show.

Clips are kept in the space of the node that clips. A scroll moves nothing it clips with, since the viewport's clip is
the viewport's own.

**What remains to remove, measured.** With the marks in place, a scroll frame on the large scene (1,703 nodes) still
walks the whole tree in six places, each once per solve: the solver's kept collect, which rebuilds its box list (about
0.65 ms), `place` (0.57), the resolved items (0.53), the hit-test pass (0.83), and the context's walk over every node's
resolved item (0.38); and outside layout, the accessibility projection (about 2.2 ms), which rebuilds a snapshot of
every node and re-sends every scrolled row's bounds. (Medians on a loaded machine, so high in absolute terms; the
proportions held across runs.) Layout coordinates are already free of scrolling (a scroll offset travels on the
scrolled box, and the native records carry both), so a scroll changes few records; what every scrolled row still
recomputes is the world: its composed transform and clip, its hit-test bounds, and its resolved item, all of which
take the scroll offsets above it. These go together, in this order, each landing alone:

1. **Hit testing composes as it descends.** The hit-test pass stops computing world bounds and paint ranks for every
   node. Each box keeps its pruning bounds in its own space, recomputed only below a mark, and the hit test transforms
   the point into each box's space on the way down, as it already prunes.
2. **Placement visits what moved.** `place` stops composing world transforms and clips, and descends only where a
   solve laid out or a mark reaches; a scroll changes the scrolled box's offset and stops.
3. **World geometry is composed on demand.** `RenderNode.resolved` stays the one way to read a node's geometry, but
   the item is made when asked, from the node's ancestors, and kept until a placement above it changes (an epoch the
   solver moves). The per-frame resolved items go, and so does the context's walk: geometry callbacks and custom paint
   are kept as registries of the nodes that have them, which run when the node or an ancestor was placed.
4. **The solver walks the nodes.** With the box list no longer read by `place`, `resolve` or hit testing, `collect`
   goes: the layout pass reads the tree through the nodes, as section 6 planned.
5. **Accessibility from the marks, with relative bounds** (with [ADR 0010](0010-native-retained-scene.md), step 6):
   the bridge sends what the marks and the semantics changes show, with bounds relative to the parent node, and a
   scroll updates the scrolled node and the rows entering the window. Landed: the context keeps the accessibility tree
   (`AccessibilityProjection`) while a surface shows it or retention verification checks it, and changes it as the
   layout encoder changes the native tree. A parent whose children changed has its children visited, not their
   subtrees, new ones put in place between their neighbours by order keys; a node that left the tree (the comparison's
   unmounted ids) goes with its subtree; a node whose semantics or layout inputs changed has its record made again,
   and its subtree only when what it passes on changed; a placement remakes the records it moved; a node the
   comparison visited, and one whose semantics read a live source, have their records made again, which compares
   them with the copies the records hold. The bridge only sends. Verification compares the tree with a full projection after every update, and every record's bounds,
   resolved as NativeKit resolves them, with layout's; `tests/accessibility-updates` takes each kind of change in turn
   and fails, step by step, with any one of those paths disabled.

**Where it stands.** Stages 1 to 3 landed: hit testing keeps bounds in each box's space, refreshed along the marks;
`place` visits what moved; world geometry and items are made when asked, and the context's walk became registries.
On the large scene a scroll frame's layout went from about 3.8 to 1.5 ms (interleaved, loaded machine), with the
solver's `place` from 0.57 to 0.09 ms. A randomized test of the marks (random edits, each frame checked against full
encodes, solves and hit-test bounds) found two bugs in the marks and guards them. What the measurements then showed:

- `collect` is now most of the solve (about 0.7 ms of 1.1): the box list rebuilt every solve, and on this scene the
  tree's shape changes every frame (rows enter and leave), so indices shift and no slice of the list can be kept.
  Stage 4 is the solver walking the nodes, a rewrite of most of it.
- Accessibility sent about 30 of 1,377 nodes a frame, and its cost was the projection, a walk over every node.
  Stage 5 landed: a scroll frame sends 3 to 5 records, its update takes about 0.26 ms where the walk took about 3,
  and the time outside layout went from 5.7 to 2.9 ms (interleaved, 336 frames a side).
- The focus order is rebuilt every frame from the whole tree. Skipping the rebuild when nothing it reads changed did
  not pay here, as the shape changes every frame; it needs the order kept from mounts and unmounts.
- The native half of a publish (about 1.9 ms: the scene builder's snapshot 1.1, its geometry pass 0.5, parsing 0.2)
  still rebuilds the whole snapshot from each patch: ADR 0010's patched snapshot.
- A still frame costs nothing: the context reuses the submitted frame without building.

**Stage 4.** The solver keeps its boxes in a list in tree order and addresses them by position:
a child is the next index, a sibling is `size` further on, a parent is an index, and its work lists, stacking
contexts and lookups by ID hold indices. That is why every solve rebuilds the list (`collect`), and why a row entering
the window shifts every index after it. Stage 4 makes the boxes address each other through the nodes, so a solve
touches what changed and nothing else. In four steps, each landing alone behind the randomized test of the marks
(64 seeds of 300 rounds) and layout verification:

- **4a. Boxes refer to boxes.** A box knows its parent box; its children are its node's children's boxes. Every pass
  that steps through the list by position (`place`, world geometry, items, hit testing, stacking, anchors) walks
  boxes instead, and the work lists and stacking contexts hold boxes. Tree order, which a few things still read (paint
  order ties in hit testing, an anchor's target coming before it, the order geometry callbacks run in, `items()` for
  tests), comes from order keys numbered by a walk only when a structural change has made them stale and one is
  read. Lookups by ID (`itemOfId`, `shownText`, `laidOutNode`) go through the node's box. This step may not pay
  alone: it removes the index arithmetic, not the list.
- **4b. Changes are found by descending the marks, not by collecting.** What `collect` decides per node (its own
  change, its text, its content version, an anchor read every solve, its children) is decided on the marked paths
  only: the nodes the marks reach and the boxes checked every solve with their ancestors, which `markChanges`
  already stamps. A subtree with no mark is not visited. The box list, `count`, `indexOf` and `collectKept` go.
- **4c. The layout passes take their boxes from that descent.** Fitting, assigning, text and arranging run over the
  boxes the descent gathered in tree order (what `fitted`, `widthsAssigned` and `heightsAssigned` hold now), with
  the rules for keeping widths and arrangements unchanged; no pass scans a range of the tree.
- **4d. The reference solver shares the code.** A solver that does not own its nodes (the verification reference)
  keeps its boxes by ID and lays everything out, as now; it walks the same way, with the boxes from its own table.

What it should reach: the solve's `collect` (about 0.7 ms on the large scene, loaded), its index rebuild (0.17) and
the range scans in `layOut` (part of 0.13), so a scroll frame's solve costs the boxes a change reaches.

Landed (4a to 4c together, as they pay only together; 4d needed no change, the reference keeping its boxes by ID).
Boxes hold their parent box and their own child list, which a solve builds again only for a parent it visits; the
descent returns at once for a node with no mark; the children that left are found from a visited parent's old list,
and a box whose node the tree still holds is never detached, as an old list can name a box that moved since. The
randomized test of the marks found that case. On the large scroll scene, interleaved over 336 frames a side: solve
0.88 -> 0.30 ms, layout 2.00 -> 1.64 ms; the small scene is flat.

Stacking followed (with ADR 0010 section 7's paint keys). A child list changing used to rebuild every stacking
context, its members and their keys, two walks of the tree: 0.8 ms of a large scroll frame. Now a box that leaves
(detached, or moved under another parent) leaves its context's members, found by its key; a box a visited parent's
list brings is stacked after the solve, with its subtree, right after the member of its context before it in tree
order, its keys ordered within a window of neighbours that widens until it has room. What changes the contexts
themselves rebuilds as before: a floating box coming, going or changing its z-index or overlay, or a floating child
moved among its siblings (a signature of the floating children, each with the flow sibling before it), as is a kept
child out of key order. Hit testing orders boxes by rank and key, so the tree-order numbers it read are gone. Layout
verification compares the kept members, ranks and keys with a rebuild, which keeps every key whose order is right;
the randomized test of the marks fails with any of the five incremental paths disabled (one of them only at 64 seeds
of 300 rounds). The scroll frame's stacking: 0.8 -> 0.012 ms, two boxes stacked a frame and no rebuild.

### 5. Verification covers every kept structure

Under `HAXEON_UI_VERIFY_RETENTION=1` and `HAXEON_UI_VERIFY_LAYOUT=1`, each kept index and structure is compared, each
frame, with one rebuilt from the tree. Composed world geometry is compared with a full solve's, and the change set's
encoded patch with a full encode (`verifyTree` already compares the tree). A difference fails the frame, as the
existing checks do. The scroll measure scenes now pass all three verification modes, so they gate this work too.

### 6. One retained tree, with changes flagged on it (proposed revision)

The steps that landed made each pass incremental by giving it its own copy of the tree to update: the comparison keeps
an index, a per-node topology and the content and decoration nodes; the encoder keeps every submitted node's child
list and the content nodes; the solver, as planned, would keep its box list and ID index too, beside its own
`retainedById`. Each copy is right and verified, but each is state that must follow the tree, a check to keep it
honest, and memory; and a node's state is split between `RenderNode`, `LayoutNode` and the solver's `LayoutBox`, with
values copied between them every frame (revisions, hit policy, paint kind). The remaining steps would add more of the
same. Instead, the remaining work changes the foundation, as retained UI engines do (Flutter's render objects, the
browsers' layout trees): one tree carries the state and the marks of what changed, and every pass reads them.

- **State lives on the node.** The solver's per-node state (`LayoutBox`) becomes part of `LayoutNode`, so the solver
  walks the layout tree itself: no box list, no ID index, no `collect`. `LayoutNode` stays the layout layer's node,
  usable without `RenderNode` (the layout session's API takes it alone); `RenderNode` keeps one, and what `RenderNode`
  holds only to copy into it each frame moves to it.
- **Changes are marked where they happen.** A layout input's setter marks its node's inputs changed; adding, removing
  or reordering children marks the parent's children changed, and a removal records the removed node with the parent;
  each mark also marks the ancestors as holding a change, up to the root. `LayoutNode`'s inputs become properties for
  this, which a whole-value `LayoutStyle` makes cheap (style becomes a value assigned whole, not edited in place).
- **Every pass descends only into marked subtrees** of that one tree: the comparison where scopes re-ran, the solve,
  placement and resolution (with positions relative, section 4), and the encoder, which takes changed records, changed
  child lists and recorded removals from the marks. A pass clears what it consumed; the publish clears the rest.
- **Comparison remains only where a subtree is built again.** A scope rerun replaces nodes; their new inputs are
  compared with the old ones there, and the differences become marks. Edits outside builds mark directly, so the edit
  priors (`recordPrior`, `RetainedEditCache`) that exist for a later comparison to find an edit go.

What it retires, once each pass reads the marks: the comparison's topology, index of kept nodes (beyond the node
lookups callers need) and touched list; the encoder's submitted child lists; the solver's box list, ID index and
`retainedById`; the per-frame input syncs between `RenderNode` and `LayoutNode`. Prunes and the focus order follow
mounts and unmounts read the same way. Verification is unchanged in kind: every incremental solve, encode and comparison
is compared with a full one, and a missed mark shows as a difference.

### Order and gates

Each step lands alone, measured on both scroll scenes and on a frame that changes nothing, interleaved with the build
before it. Each needs `ui-verified`, the framework, layout, haxeon, native visual and web visual suites, and the scroll
scenes under all three verification modes.

Steps 1 and 2 were merged, as the comparison that fills the indexes is what step 2 removes. Landed: a frame records
what it touched (nodes whose children changed, told by the nodes through the context that made or adopted them; live
text a binding set; with the comparison priors), and a frame that kept its root compares only what that reaches,
keeping the node index, the tree shape and the content nodes, and syncing paint kinds and native inputs for the visited
nodes (on the large scroll scene about 50 of 1,703 nodes, and the build segment of a submit down by 0.7 to 1.1 ms).
Left of these steps: the previous-frame index and the prunes from the change set, the settling walks (scope flushing
over every scope), and the encoder's search for removals and changed records.

1. Mounts and unmounts as the build makes them (section 1), and the node indexes and prunes kept from them (section
   2). The comparison still visits every node, since polled inputs need it; what this step removes is the indexing and
   the prunes' scans.
2. Polled inputs announced (section 1), then comparison, settling, input sync and encoding visiting the re-run scopes
   and the announced nodes (section 3).
3. Under section 6, the layout tree carries the marks and the solver's state: `LayoutBox` into `LayoutNode`, inputs as
   marking properties, child changes and removals recorded on the parent, and the solver descending marked subtrees
   (no `collect`). Designed with the `LayoutStyle` value work, which touches the same inputs.
4. Relative placement, with `place` and `resolve` visiting what moved or changed (section 4), and world geometry
   composed on demand.
5. The encoder and the comparison read the marks, retiring the copies the earlier steps kept (section 6); prunes,
   focus order and the hit-test structure follow mounts and unmounts.

What each should reach, from the table: step 1 the indexing and the prunes (about 1 ms); step 2 the comparison,
settling, input sync and encoding search (about 2 ms with the encoder's part); step 3 `collect` (0.7 ms); step 4 `place` and
`resolve` and the resolved walk (about 2.5 ms); step 5 the rest of `resolve`'s hit-test pass. Together, a scroll frame's
Haxe side should cost the re-run scopes, the nodes they touched and the boxes the change reached, instead of
growing with the tree.

## Consequences

- Haxe frame cost follows the change, as building and layout already do. A large but still screen loses most of its
  per-frame cost.
- Several structures become state kept between frames, each with a verification counterpart; a missed update shows up
  as a verification failure, not as drift.
- World geometry stops being a stored per-node value. Code that read `ResolvedLayoutItem`'s world rectangle in bulk
  asks for it. The custom paint and GPU viewport callbacks already receive one node's geometry at a time.
- Native publishing is unchanged: it already takes patches and keeps records relative to the parent.
