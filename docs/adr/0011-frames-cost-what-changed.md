# 11. A UI frame costs what changed, on the Haxe side too

Date: 2026-11-30

## Status

Accepted, and in progress: the change set and the comparison of what it reaches have landed (steps 1 and 2 merged,
first part); see Order and gates. It continues [ADR 0002](0002-reactive-ui-model.md) (retained views: a frame re-runs only the scopes whose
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

### 5. Verification covers every kept structure

Under `HAXEON_UI_VERIFY_RETENTION=1` and `HAXEON_UI_VERIFY_LAYOUT=1`, each kept index and structure is compared, each
frame, with one rebuilt from the tree. Composed world geometry is compared with a full solve's, and the change set's
encoded patch with a full encode (`verifyTree` already compares the tree). A difference fails the frame, as the
existing checks do. The scroll measure scenes now pass all three verification modes, so they gate this work too.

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
3. The solver's box list and index kept, and `collect` visiting re-run subtrees (part of section 2, for the solver).
4. Relative placement, with `place` and `resolve` visiting what moved or changed (section 4), and world geometry
   composed on demand.
5. Focus order and the hit-test structure kept (section 2), on the relative geometry.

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
