# 27. Live style bindings: a node's style follows what it reads, without its component running again

Date: 2026-12-05

## Status

Accepted and implemented (`BuildContext.bindStyle`, with the scrollbar its first user). It extends decision 2 of [ADR 0002](0002-reactive-ui-model.md) (re-running scopes for structure, explicit
bindings for live values) from text to style, under [ADR 0011](0011-frames-cost-what-changed.md)'s rule that a frame
costs what changed.

## Context

ADR 0002 kept two ways for a value to reach the screen. A component re-runs its body when something it read changed,
building its nodes again; `BoundText` changes one text node in place, and only that node is compared. The architecture
notes expect the split to settle as "bindings for leaf widgets and live values, small re-running scopes where structure
is dynamic". Text is the only value with a binding, so a widget whose look follows live state re-runs its whole body
for it.

The explorer soak (`--ui-soak`, which now prints `build_per_frame`) shows the cost. In a 599-frame window the scroll
view's scrollbar ran its body 544 times: on every step of its fade and on every hover. Each run builds the track, thumb
and thumb visual again, two placers, the thumb's semantics, about a dozen handler closures and a resource-state lookup,
to change two colours, a width and an offset. Its runs built 1,923 nodes, after the explorer's page (3,357) and
inspector (2,810), and it is framework code that every scroll view in every application runs.

Most widgets style hover, press and focus through the interaction states, which restyle a node without running its
body; the scrollbar's fade, driven by its own controller, is what a body read, and the measured case.

## Decision

1. **A style binding writes a node's style from what it reads.** While building, a body binds a node it made:

   ```haxe
   context.bindStyle(visual, style -> {
       var opacity = visibility.opacity, active = visibility.hovered || visibility.dragging || visibility.focused;
       style.value.background = Color.rgba(color.red, color.green, color.blue,
           color.alpha * opacity * (active ? 0.65 : 0.4));
       style.value.width = LayoutAxis.fixed(active ? 10.0 : 8.0);
   });
   ```

   The function receives the style the body gave the node and writes the fields that follow live state. Its reads are
   the binding's own dependencies, not the body's, so a change runs the binding alone. Each run starts again from the
   body's style; nothing a run writes carries into the next. The style is handed over in a holder (`style.value`), so
   the value-type record is written in place and not boxed for the call.

2. **A binding changes style and nothing else.** Structure, handlers, semantics and hit testing stay with the body,
   which runs again when they change. A style that differs from the node's current one is assigned whole, through the
   setter that marks the node; one equal to it changes nothing.

3. **Bindings run in the binding phase, with text bindings.** A changed read schedules a frame, as `BoundText` does;
   the frame runs the pending bindings after structure settles, recording each edited node's prior first, so the frame
   compares only what they changed. `LiveTextBinding` and the style binding share one base for this (pending, flush,
   failure, disposal) and one list in the build context; there are two users, so there is one base, not a framework.

4. **A binding belongs to its node in its component.** It is a resource of the enclosing scope, keyed by the node's id,
   as `BoundText`'s binding is. When the body runs again it binds the new node with the new style (a rebind, not a new
   binding); when the scope goes, the binding is disposed. A binding on a node no longer in the tree does nothing until
   it is back.

5. **The scrollbar is the first user.** Its body builds structure, handlers and semantics; its fade, hover, drag and
   focus colours and sizes move into bindings, and it no longer reads `visibility.changes`.

## Gates

- The scrollbar's fade and hover run no body: in the soak, `vertical-scrollbar` leaves `rerun_by`, and nodes built and
  allocations per frame fall.
- Retained frames stay equal to full ones: the UI tests, the marks fuzz, the soak's retention check, and the native
  visual check, which shows scrollbars.
- A test: a binding's change edits one node and runs no body; a body run after it rebinds without stacking edits; a
  disposed binding never writes.

## Hit testing stays with the body

The scrollbar's thumb stops taking the pointer while it is faded out, so a pointer over an invisible scrollbar reaches the
content. That is hit testing, which decision 2 leaves to the body: the body reads `ScrollbarVisibilityController.shown`
(whether its opacity is above zero) and runs again when the scrollbar shows or hides, twice per fade instead of once per
step. Bindings stay limited to style.

## Result

Explorer soak, 600-frame window: the scrollbar's runs fell from 544 to about 70, and the nodes they built from 1,923 to
474. The walk's fades follow real frame time, so totals over the whole explorer vary between runs by about half a node
per frame; the scrollbar's own counts are the measure.

## Consequences

- A widget's look can follow live state at the cost of its own style, not of its body. A body stays the place for
  structure, and a binding is the place for values, as ADR 0002 intended.
- Writing a field in place stays impossible outside a binding (`LayoutNode.style` is assigned whole); inside one, the
  holder is the only way in.
- Bindings add a phase's worth of work per changed binding and a resource per bound node. A binding for a value that
  changes no more often than its body runs is not worth it.

## Alternatives considered

- **Smaller components** (the scrollbar's visual as its own component): each step still builds that component's nodes,
  handlers and closures again; it moves the cost, not removes it.
- **Animating in the native scene**: the fade is state the Haxe side owns (hover, drag, focus); one tree, with the
  native side rendering it, is the established split.
- **A general "patch any node property" binding**: wider than the measured need, and it would let a binding change
  structure or handlers behind the body's back.
