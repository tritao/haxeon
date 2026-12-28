# Retained subtrees

How Haxeon UI keeps the work of earlier frames: which parts of a frame are kept, what makes one run again, where state
lives, and how a missed dependency is caught. Authors write builds as if the whole UI were rebuilt each frame; the
framework skips what it can prove unchanged, and verify mode proves the skip invisible.

The per-panel retention logs of the editor this design was first measured on (camera, BIM, machine control, mission,
CNC and typing scenarios, October 2026) described mechanisms since replaced, and are kept in history:
`git show c38a21748:packages/ui/docs/RETAINED_SUBTREES.md`.

## Components are the unit of retention

A view is either plain or a component (ADR 0044):

- A **plain view** (`View`) writes `build`, which runs in its parent's scope: it runs whenever its parent's body does.
- A **component** writes `body` and declares its `kind`, and mounts in a render scope of its own. `Component` is the
  stateless form; `Stateful<S>` adds one state object per mount (below). Both extend `ScopedView`.

A component's mount is its slot and its kind: it mounts at the slot of its kind under the slot building it, so one of
each kind needs no key. A caller placing two of one kind side by side gives each a slot of its own, with `Keyed` or
`BuildContext.buildKeyed`; two components placed at one slot in one build throw. Another description of the same kind
at the same slot is the same mount, so it keeps the state; a caller that shows something else there keys it apart.

A component's body is **kept** while its parent describes it again with equal inputs and nothing the body read has
changed. Inputs compare by value when both descriptions are `Equatable` structs (`BuildContext.sameInputs`); a
description that is not is never equal. A kept body keeps the description that built it, whose handlers take the new
description's callbacks, its children's included (`Handler`, ADR 0046 decision 8).

A component also **runs alone**: when something its body read changes, its scope is marked and the next frame runs just
that body, without its parent. A frame whose only work is such runs builds no other view. The frame's root is mounted as
a component too, so every frame is built the same way: the root's body is kept when the root view's inputs are the
same, and runs when what it read changes.

`TrackedScope` makes a component from a plain function, for a part of a view that should run on its own. It compares the
function by identity, so a parent that writes it as a closure builds it again each time. Two others are kept then:

- `ReadScope` runs again only when something its body read changed. The body must take all it shows from tracked state.
- `MemoScope` also runs again when its input differs (`!=`) from the last one, for a plain value the body needs.

What the body of either captures otherwise is not seen to change; verify mode reports it. When one does run again, it runs
the newest function it was given.

## Dependencies are what a body read, tracked

A body depends on exactly the reactive values it read while running: `Signal` and `Derived` values, and the fields of
`Observable` classes, which the compiler tracks. Nothing else is a dependency. A plain field, or a value read with
`peek` or inside `ReactiveRuntime.withoutTracking`, does not run the body again when it changes; when it should, that
read is the bug verify mode reports.

**Interaction states are tracked reads.** `InteractionStateStore` holds each widget's routed states (hovered, pressed,
focused) as a reactive source with one field per state. A widget's styled node (`BuildContext.styled`) reads only the
states some style rule selects for it, so a hover runs again only the components whose style changes on hover. A
change undone within the frame wakes nobody. A part of a control (a check box's indicator) records the states of its
control that its own rules select on (`statesFor`), so it is built again when they change.

**A build does not write what other builds read.** Writing a pre-existing `Observable` field inside a tracking scope
(a body, a painter) throws, unless the object was created in that scope. A write a build may legitimately cause is a
command whose value its readers see on their next run (an animation controller starting a tween writes its own value
untracked); anything else belongs in an event handler.

## State lives with the mount

A `Stateful<S>` component's state is made by `createState` on the mount's first run, and kept while the component
stays at its path. A new render scope of the same mount (new inputs, style, viewport, or a live patch) keeps the state
and calls `updateState`, which brings it up to the new description. The state is disposed when the mount ends.

A component that is not shown in a frame normally unmounts. A view that shows one of several children and wants the
hidden ones to keep their state (and their bodies, for when they show again) keeps them with
`BuildContext.keepAlive(kind)`: the body that keeps a component becomes its parent, so it lives exactly as long as its
keeper. The dock keeps its hidden panes and panels this way, `NavigationStack` the screens below the top, and `Tabs` the
pages already visited when `keepPages` is set. A live-edit release drops every scope; the states the kept children held
are recorded and given back to their keepers on the next frame.

## Collections window their rows

`ListView`, `TreeView`, `VirtualList` and `VirtualGrid` show their rows through one `VirtualWindow` component, the only
part of a collection that reads the scroll offset. A scroll runs the window alone: while the collection's generation is
the same, it moves the rows it has, builds only the rows that enter, and lets go of those that leave. Each row is keyed
by its item, so a row that stays on screen keeps its body. The window keeps no node in its state.

## Painters are tracked computations

A custom painter (`RenderNode.onPaint`, `CanvasView`, `Shape`, decorations) records a display list. The list is kept
while none of these changed:

- a reactive value the painter read as it painted;
- the node's painter callbacks and decorations, its style's decorations and layer, and its paint revision;
- its size, or the placement of any node whose geometry it read (`ResolvedLayoutItem.localToViewport`,
  `viewportBounds` and the conversions from viewport coordinates record what they read);
- its visible bounds, for a painter that culls to them (`ResolvedLayoutItem.visibleLocalBounds`).

A painter's dependencies are tracked as a body's are (`PaintEntry` in `CustomPaintCache`). When one changes, the painter
is reported stale and a frame is requested; nothing else repaints, and there are no cache keys to write. Animated
painters read the animation's value: `AnimationController`, `SpringController`, `LoopAnimation` and the spinner's clock
are `Observable`, and the caret's blink is a `Signal` (`TextInputBridge.caretBlink`) advanced once per frame. A body
that runs again builds its painters' nodes again, and those painters paint again.

## Verification

Every retention decision is checked against a full rebuild in the gates:

| Switch | Checks |
|---|---|
| `HAXEON_UI_VERIFY_RETENTION=N` (`UiDiagnostics.verifyRetentionEvery`) | every Nth frame that did work, the view built again from scratch, bypassing every kept body, must give the same tree |
| `HAXEON_UI_VERIFY_LAYOUT=1` | each retained layout solve against a full one |
| `HAXEON_UI_VERIFY_RENDER=1` | each retained render preparation against a full one |
| `HAXEON_UI_CHECK_COMPONENT_ROOTS=1` | that no caller changes a component's root, which only its body may |
| `HAXEON_UI_EXPLAIN_REBUILDS=1` | not a check but a report: why each body was built again (the soak's `unequal_by`), and every description whose equality disagrees with its fields, printed once each |

The showcase's seeded soak (`--ui-soak=N`, see its README) walks real input over every page under these checks, and its
census run fails when a released UI keeps render nodes. Tests that need a kept root submit a `KeyedRoot`, so the root
is a component; a plain root view runs on every submit.

Verify mode rebuilds trees each frame, so it cannot see a bug in the incremental path itself (a kept structure updated
wrongly but rebuilt correctly); tests that compare kept structures after the fact cover those, such as
`LayoutSessionSmoke.fuzzMarks`.
