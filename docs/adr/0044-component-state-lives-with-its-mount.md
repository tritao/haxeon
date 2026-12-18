# 44. A component's state lives with its mount

Date: 2026-12-17

## Status

Accepted; steps 1 to 6 have landed. Builds on [ADR 0002](0002-reactive-ui-model.md) (tracked values, re-running component scopes) and on the
value descriptions decided in `packages/ui/docs/ARCHITECTURE_NOTES.md` ("Beyond the end state: descriptions as values").
It decides the part those leave open: where a component keeps what it remembers, for how long, and by what identity.

## Context

ADR 0002 settled how the UI learns that something changed: tracked reads of signals and `Observable` fields, with
component scopes that run again by themselves. It did not settle where a widget's own state lives. That grew by
accretion, and the review of 2026-12-17 found its shape, not its speed, to be the problem.

1. **Six entry points, and the name picks the lifetime.** `BuildContext.state` and `lazyState` put a value in
   `StateStore.handles` without making it `managed`, so `endFrame` never releases it: it lives until the `UiContext` is
   disposed, and a widget unmounted and mounted again under the same key path finds its old value. `adopted` makes two
   such permanent slots. `scopedState` and `resourceState` mark the value managed, so it goes at the first frame that
   does not use it. `stateStore.onDispose`, called directly (TextInput), registers a disposer that runs only when the
   store is disposed. Tooltip uses both lifetimes on adjacent lines. Nothing at a call site says which one it has.
2. **The permanent lifetime is mostly wrong.** Of about 79 call sites in 31 files, 51 want exactly one mount's
   lifetime, 5 are caches whose lifetime does not matter, 7 want their value to outlive the mount (SplitView's extent,
   VirtualList and VirtualGrid's scroll position, TreeView's expansion, TableView's sort, Tabs' uncontrolled
   selection), and 15 are likely bugs caused by the permanent slot. A bottom sheet opened again appeared fully open,
   with no slide (`ba8357638`, fixed by moving it to `resourceState`). Still open: SearchPicker does not focus its field
   when opened again; CommandPalette opens with the last query and selection although its documentation says it starts
   with the given query; Select and ComboBox mount open when they were unmounted open; Tooltip shows at once on
   remount; TextInput's text layout leaks one per key;
   StructuredPropertyEditor keeps drafts with `retainDrafts=false`. (Tabs was thought to keep a pair of signals for
   every tab key it had closed; it does not, since the store sweeps an entry no build touches. Step 3's regression tests
   did not reproduce Tooltip's or SearchPicker's either, when they are unmounted for a frame.)
3. **String ids and wrapping.** Each slot is addressed by `context.id("name")`, a node id or a concatenated key
   (`"..:" + tabKey`). Values arrive wrapped: a `State<T>` handle is itself a `Signal`, and four sites store a `Signal`
   inside one (`lazyState(id, () -> new Signal("")).value`). Hand-made revision counters, which ADR 0002 set out to
   remove, are back in every `adopted` call, in TreeView, TreeItemDrag, TableView and StructuredPropertyEditor.
4. **A render scope is not a mount.** `RenderScope` is the unit that re-runs a body. A new one replaces the old whenever
   `canReuseScope` fails (inputs, style revision, viewport size, scoped sheets) and every one is disposed at a live-edit
   release (`clearRenderScopes`). One identity can also hold several scopes, for cached alternatives. State survives
   all this today only because it is keyed by path rather than by scope; moving it into the scope as it is would reset
   it on every resize and every live patch. A live patch during the sheet's slide shows the cost of the opposite
   mistake: the animation is cancelled, `started` survives, and the sheet stays part-way.
5. **State blocks value descriptions.** A description that also holds state cannot become an `Equatable` struct.
   BinaryControl is a `View` and an `Observable` whose `checked` activation writes on the mounted instance, with `build`
   overridden to compensate; TreeView and PropertyInspector are objects their owner keeps and calls. ARCHITECTURE_NOTES
   defers these to "the view's own state" without defining it.
6. **Identity is given twice, and keys do a second job.** About 89 widget constructors require a `key:String`, and
   containers place their children under a slot key already (`KeyedView`, `withScope`), so a child's path holds both.
   `Button` defaults its key to its label, so editing the label changes its identity. 23 widget files also use the key
   as the style id (`StyleIdentity(type, key, key)`), so style sheets select by it. Duplicate identities are rejected
   only in a full build: `claimId` skips the check while a render scope reruns.
7. **Of 31 files that keep state, 18 are not components.** SplitView, Select, ComboBox, Tooltip, TableView, TextInput,
   CommandPalette and Menu keep state from a plain view, whose state then belongs to whatever component encloses it.

## Decision

1. **A mount is a component of one kind placed at an identity path, and it is the existing liveness record.** The path
   is the parent's path and the slot this component is placed in (decision 5). The mount is the managed resource at the
   component's identity id that `StateStore` already sweeps: `handles` holds mount records (the state, the kind, the
   frame it was last placed in) instead of `State<T>` handles, and `disposers` and `mountedScopes` fold into them.
   `mountComponent` marks the mount on both of its paths, a kept body and a body run, so a mount is live exactly while
   something places it; marks come from placement, never from reading state. `endFrame` and the dropped list then end
   it unchanged: at the end of the first full frame that does not place it, or of the rerun-only frame whose rerun body
   dropped it, unless a keep-alive holds it (decision 4). Render scopes are separate from mounts: a mount has zero or
   more, replaced on new inputs, style, viewport or sheets, and all dropped at a live-edit release, which keeps every
   mount and calls `releaseBuild` on state that holds build callbacks, as it does for widget state now. A component of
   another kind placed at the same path ends the old mount and begins a new one.

2. **A component with state says so in its type and gets exactly one state object.**

   ```haxe
   /** A description of part of the UI; a plain view writes `build` itself, and it is its body. */
   interface View {
     function build(context:BuildContext):ViewRoot;
   }

   /** What the two forms of component share: a scope of its own, its identity and its equality. */
   interface ScopedView extends View {
     function scopeKey():String;
     function inputsEqual(previous:View):Bool return false;
     function build(context:BuildContext):ViewRoot return context.mountComponent(this);
   }

   /** A component without state of its own. */
   interface Component extends ScopedView {
     function body(context:BuildContext):ViewRoot;
   }

   /** A component with one state object per mount. */
   interface Stateful<S> extends ScopedView {
     /** The state of a new mount, from this description and the context it mounts in. */
     function createState(context:BuildContext):S;
     /** Brings `state` up to this description; runs before every body run in a new render scope. */
     function updateState(state:S):Void {}
     function body(context:BuildContext, state:S):ViewRoot;
   }
   ```

   `View` keeps only the entry point, so each form declares the `body` it needs; Haxe has no overloading, and a `body`
   on `View` would leave the stateful form without its name. `mountComponent` holds the description boxed as a `View`
   already; for a `Stateful` it finds or creates the mount's state and calls `body(context, state)` through that box,
   with `S` erased, so nothing boxes again and no closure is made. A prototype checked this, a generic stateful struct
   included, on HashLink, Wasm32 and Wasm GC.

   `ScopedView` is the framework's type for either form; `scopeKey` and `inputsEqual` leave it in steps 4 and 5. Neither
   `Component` nor `Stateful` extends `Equatable`, so a class can implement either while the components convert
   to structs. The framework keeps a body when the new description is equal to the last: two descriptions that are
   `Equatable` (structs, whose `==` the compiler writes) compare by value through `Equatable`, which needed HashLink's
   type test against a value capability to answer as Wasm's does; a class compares by its `inputsEqual` until it
   converts. `ValueView` merges into `Component`. A plain view cannot have state, a component
   has at most one state object, and its lifetime is its placement: each holds by construction, with no runtime rule to
   check. The state is an ordinary class: `Observable` for fields that readers track, `Disposable` if it holds
   resources, disposed when the mount ends. A public component's state type is part of its signature, so it is public
   too; what only the widget writes is `internal` (BottomSheet's `SheetMotion`). Its type is erased in the framework's record; the prototype for step 1
   checks a struct component called through `Stateful<S>` with `S` erased, on HashLink and both Wasm targets.

   **When `updateState` runs and what it may write.** It runs, outside tracking, before every body run in a new render
   scope: a new description, and also a style, viewport or sheet change, a pending scope, a verify-mode build and the
   first build after a live-edit release. It must therefore be idempotent: it compares what the description gives with
   what the state last took, as `adopted` does now. That is also what resumes the sheet's slide after a live patch. A
   rerun caused only by the state's own dependencies keeps its scope and does not call it. It may write its own state
   object and nothing else: the tracked-write check exempts that one object (as it exempts objects created in the
   running computation), so a child writing its caller's controller from `updateState` is still a write during the
   caller's build and throws. The scope being replaced still listens until the sweep releases it, so a write in
   `updateState` can schedule it and request one more frame; it cannot simply stop listening, since a cached alternative
   may hold it. Only a changed input writes, so this is left until the idle-frame measure shows it.

   This deletes `state`, `lazyState`, `adopted`, `scopedState`, `resourceState`, `existingState`, the direct
   `onDispose`, `State<T>` and `AdoptedValue` with its revision counter. A signal inside a state handle becomes an
   `Observable` field. Per-node bindings (`bindStyle`, `bindSemanticsLabel`, `LiveText`) are not component state: they
   keep one internal primitive keyed by node id, live while their node is placed, and the root becomes a mount so that a
   binding under it has an owner. Tests that read a widget's state by node id (`existingState(root.id)` in
   FrameworkSmoke and SelectionDragChecks, ExplorerFocusSequence and TextEditorBenchmark) get one test-facing accessor on
   `UiContext`, by node id, that returns the mount's state.

3. **Per-item state belongs to a child component.** State per tab, column or row is the state of a component placed in
   that item's slot, ended with it by the sweep. A map in the owner's state, pruned by hand each run, is a fallback only
   where the item has no view of its own. No more slots made from concatenated keys.

4. **Keeping a subtree mounted while it is not shown is one core mechanism: the dock's, moved into core.** The dock
   keeps a hidden panel today by holding its root, the state ids its build used (`stateIdsUsedSince`) and its
   dependencies, retaining them each frame and placing the tree again with `claimRetainedTree`. That becomes a core
   record a container asks for: while it holds a child, the child's mounts stay live, its nodes are kept but not
   submitted, its bodies do not run until it is shown, and a change it depends on runs it when it is shown again. A
   live-edit release drops the kept nodes and keeps the mounts, so the record belongs to core, not to the container. The
   dock uses it for its cached panels, NavigationStack for the entries below the top, and Tabs for visited tabs when
   asked to (`keepPages`). This is Flutter's `Offstage` with `KeepAlive`.

   The record is `BuildContext.keepAlive(scopeKey)`: a body names a component it built in an earlier frame and not in
   this one, which keeps the component's scope, and the states it holds, as that body's own, so it lasts while each run
   of the body names it again, or while the body is kept. A live-edit release drops every scope; what a kept one held
   stays recorded by its identity until it is mounted again, so a hidden child keeps its state through the release.

   **State that must outlive its mount is owned by the caller.** Tabs (controlled mode) and TreeView
   (`onExpandedChanged`) can already be driven by their caller, and ScrollView already takes a `ScrollController`.
   VirtualList and VirtualGrid's position, ListView's selection (`ListController`) and TreeView's selection and
   expansion (`TreeController`, which `onStateReady` is given) take a controller the same way, replacing the methods
   their retained instances had (`select`, `scrollTo`, `setExpanded` and the rest); their own state remains the default
   for a caller that passes none. A controller holds plain values and one revision signal, which the widget's body
   reads, so the widget can take its caller's given selection (`selectedIndex`, `selectedKey`, which replace
   `selectionProvider`) during a build without a tracked write. TreeView's `selectedPath` gives the selection with its
   ancestors: the tree opens them and scrolls the item into view after the build, so a caller that follows a selection made
   elsewhere needs no synchronization of its own. SplitView takes none: its caller already owns the
   extent and collapse it gives (`extent` with `onResize`, `collapsed` with `onCollapsedChanged`), and a controller
   would be a second way to hold the same value. PropertyInspector takes a `PropertyInspectorController`, which holds
   its open sections, each section's rows' drafts, errors and edits in flight, and its scroll position. TableView's selection and sort are given the same way
   (`selectedRow` with `onRowSelected`, `sortColumn` with `onSort`, whose caller reorders its rows), and its scroll
   position by the `ScrollController` it already takes. No storage bucket owned by a page (Flutter's `PageStorage`)
   is added until a site needs one that hoisting and keep-alive do not serve.

   This is a visible change beyond those seven sites: every `adopted` value and the selection of ListView, TableView and
   TreeView reset when their widget is mounted again, unless a container keeps it or the caller owns it.
   ARCHITECTURE_NOTES' promise that an adopted value survives is amended when step 2 lands.

5. **A component's identity is its slot and its kind; widgets drop their own key.** Each component declares its kind,
   the `StyleType` it is styled by (typed identities, ADR 0043), as a static named `Kind` (`BottomBar.Kind`, today
   `Kind`), so `Foo<T>` is one kind and a struct, which has no class at run time, still has one. The class keeps
   the name `StyleType`, since style sheets select by it. A component is placed at the parent's path plus its slot key: the one `Keyed` or
   `buildKeyed` gives it, or else its kind's name. The mount records the body run that last placed it, so two siblings
   that resolve to one path are an error in every build, reruns included: two components of one kind side by side need
   slot keys, and a conditional does not shift identities the way position does. Widget constructors lose
   `key:String`, except `TrackedScope` and `LiveText`, whose key is the slot they make. `scopeKey()` goes. The style id
   becomes its own optional field, and style sheets that select by key select by it. Identity from the call site is not
   adopted: descriptions are made in helpers and loops and built later, `SourceLocation` is not unique per call, and it
   moves when the text above it changes, which would reset state on a live edit.

6. **Names.** `ValueView` merges into `Component`. This reverses the "one kind of view" merge of 2026-11-27 in name: a view
   is a component by its type, not by a nullable `scopeKey`. Class components that name a key and `Component` structs
   coexist until the last class converts (ARCHITECTURE_NOTES' order); then `inputsEqual` goes. (As landed: it went with
   the last class that compared its inputs; a description that is not `Equatable` is never equal, which the few class
   components that never compared theirs, `ScrollView` and `TextInput` among them, already were.) `WidgetId` and
   `WidgetPath` become `NodeId` and `NodePath`. `RenderScope` becomes `ComponentScope`, and `KeyScope`, the path a build
   is placing into, becomes `Slot` (with `currentSlot`; `withScopeUnder` becomes `buildAt(slot, view)`), so "scope"
   means only a component's scope. The closure-free `buildKeyed(key, view)` is the public keyed form and
   `withScope(key, callback)` goes. (As landed: the dock, the only site that builds below a slot other than the current
   one, builds closures there, so that form stayed internal to the package as `withSlotAt`; `buildAt` waits for a
   caller. Widgets give their own parts ids with the internal `withSlot`.)
   `KeyedView`, which is not a view, becomes `Keyed`. `BoundText` becomes `LiveText`, matching `LiveTextBinding`.
   `TrackedScope` keeps its name: a scope runs a body again, a live binding does not, and that is ADR 0002's main
   distinction. The vocabulary that results: a *view* is a description, a *component* a view with a scope of its own, a
   *node* what a build outputs, and a *widget* only one of the ready-made components of the `widgets` package (the word
   names no type or id). Renames get no aliases.

7. **`BuildContext` is what a body may do.** Members only the framework calls (`dispose`, `takeRetainedEdits`,
   `pruneRenderScopes`, `captureRootDependencies`, the `stateStore` field among them) become internal to `haxeon.ui.core`,
   so a body sees building, slots, bindings, style and the viewport.

## Order of work

Each step lands by itself, with a regression test for every bug it fixes (as `reopenedSheetSlidesIn` does for the
sheet), on HashLink and both Wasm targets. Each is measured on the showcase pages and the UI framework suite under verify
mode and the soak: the share of scope bodies kept on a parent rerun (`scopeBodiesKept` / `scopeBodiesRebuilt`),
allocations per frame, frame time, and frames requested while idle. A step lands when none of them regress.

1. **Mount records and `Stateful`.** `View` keeps only `build` (plain views rename `body` to `build`, components
   implement `Component`), and descriptions that are `Equatable` compare by value. Then mount records in
   `StateStore`, marked by placement, separate from render scopes; live-edit release keeps them; `updateState`'s write
   exemption and the replaced scope's unsubscription. Port first the widgets most likely to trip the tracked-write
   check, whose state needs nothing to outlive the mount: TextInput, BinaryControl (its enclosing-scope read in `build`
   goes and callers hold `checked` in tracked state, a caller change) and the sheet (fixing the live-patch case).
2. **Keep-alive and caller-owned state.** The dock's retention moves into core; NavigationStack and Tabs use it. SplitView,
   VirtualList, VirtualGrid, TableView and TreeView are ported here, with their controllers, so none of them resets in
   between.
3. **The remaining sites, in batches by widget family,** each converting its plain views to components and fixing its
   bugs from the list in Context. The last batch deletes the old entry points, `State<T>` and `AdoptedValue`.
4. **Identity.** Kinds declared, slots by `Keyed` or kind, duplicate paths an error in every build, widget keys and
   `scopeKey` removed, style ids their own field and the sheets that select by key moved to them.
5. **Value descriptions,** as ARCHITECTURE_NOTES orders them (`Child`, leaves first), now that no description holds
   state; `inputsEqual` goes with the last class component, and the remaining renames land.
6. **`BuildContext` narrowed.**

Every step updates the callers outside the UI package as it changes an API: `templates/app`, `docs/guides/examples`,
`packages/canvas`, the UI examples and showcase (CubeView among them), the bench and the 17 test files that use the old
state calls.

## Consequences

- A view that keeps state says so by its type, and its state lives exactly as long as it is placed, or as long as a
  container that keeps it says. The fifteen bugs above are one rule applied everywhere rather than fifteen fixes.
- A widget's state is one typed object with ordinary fields, read and written without ids, handles or revision counters,
  which makes it inspectable and lets descriptions become values.
- State outlives render scopes, so a resize, a style change or a live patch never resets it.
- Every caller of a widget constructor changes once (keys), and every stateful widget is rewritten once. The renames
  touch many files.
- Behaviour changes for callers that relied on the permanent slot (decision 4). Step 2 lands before the families whose
  state must outlive the mount are ported, so none of them resets in between.
- A window environment (safe area, viewport) as one tracked object on the context, so that a resize reruns only what
  read the size, is a related change and is not decided here.

## Alternatives considered

- **Keep id-addressed slots and make the per-mount lifetime the default.** Fixes most of the bugs with little churn,
  but keeps six concepts, string ids, wrapped signals and revision counters, and leaves state in descriptions.
- **`context.mountState(create, ?update)` called from the body.** Untyped at the framework boundary: a plain view runs
  inside its enclosing component's body and would take that component's slot, and a component of another kind at the
  same path would receive the old kind's state through an unchecked cast. The optional `update` closure would also
  escape (ADR 0015) and allocate on every run.
- **A state class that owns the body, as Flutter's `State.build`.** The body stays on the description, where value
  equality decides whether it is kept; the state object only holds what the mount remembers.
- **Slots by call order, as Compose's `remember`.** Order-dependent: a conditional shifts every later slot.
  ARCHITECTURE_NOTES already rejected positional keys.
- **Identity from the call's source location.** See decision 5.
- **A kind from the description's run-time type.** Structs have no class at run time (`docs/design/TYPE_VALUES.md`); a
  general type identity for them is compiler work on every target, while each widget already declares its `StyleType`.
- **A general inherited-value mechanism (Flutter's `InheritedWidget`).** Its only user so far is window-level, served by
  the related change named under Consequences.
