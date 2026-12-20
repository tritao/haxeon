# 46. A description compares by its fields' types

Date: 2026-12-19

## Status

Accepted. Builds on [ADR 0044](0044-component-state-lives-with-its-mount.md), whose step 5 made "the same inputs" mean
two `Equatable` descriptions that are `==`, and on [ADR 0013](0013-reference-bound.md), which keeps identity
comparison something a field's type says. Decision 8, how a kept body reaches the newest callbacks, was added once the
widgets moved to field types.

## Context

A component keeps its body when its new description equals the one that built it (`BuildContext.sameInputs`). Since
ADR 0044 that equality is the description's own `==`, and descriptions are structs. Their `==` is written by hand: 54
UI descriptions have an `equals`, because the compiler's synthesized equality (STRUCTS.md, "Equality and hashing")
refuses the fields descriptions hold. A child view is an interface, a controller is a class, a callback is a function,
and none of them conforms to `Equatable` (`DeclaredConformance.supportsEquality`).

Writing equality by hand has three costs.

1. **A forgotten field is a stale view.** An `equals` that leaves out an input says two descriptions are the same when
   they are not. The component keeps a body built for the old input, and nothing fails: every test that does not
   change exactly that input passes. Each new input on a description is a chance to forget it, and each conversion of
   a class description adds another `equals`.
2. **The same comparisons, spelled out each time.** Of the 54: 23 compare a `LayoutStyle` with `Diff.mask`, 12 loop
   over an array, 9 compare views with `Child.same`, and the rest use small helpers (`sameIds`, `sameKeys`,
   `Semantics.same`). That is boilerplate whose only content is the field list.
3. **Nothing says why a body ran again.** A hand-written `equals` answers yes or no. Finding the field that made a
   scroll view rebuild took a trace edit of its `equals`, a soak run, and another for the column inside it.

The UI already has types that say how a field compares: `Child` (a view: equal values, or the same object), `Shared<T>`
(a reference: the same instance) and `Handler<F>` (an event callback: always equal, since a kept body calls the newest
one, decision 8). Each is an `Equatable` struct, so a description whose fields use them can have its equality
synthesized today.

## Decision

1. **A description's equality is synthesized from its fields.** A UI description declares `Equatable` and writes no
   `equals`. Each field compares as its type does. A description keeps a hand-written `equals` only where equality is
   not fieldwise (a normalized input, a field derived from others that need not be compared), and says why.

2. **A field's type says how it compares.**

   | A description holds | Its field's type | Compares |
   |---|---|---|
   | a child view | `Child` | equal `Equatable` values, or the same view (`Child.same`) |
   | children | `Array<Keyed>`, `Array<Child>` | element by element, as `Array<T:Equatable>` does |
   | a controller, a model, a node | `Shared<T>` | the same instance (ADR 0013) |
   | an event callback | `Handler<F>` | always equal: a kept handler takes the new one's function (decision 8) |
   | a function its body calls (a builder, a reader) | `Builder<F>` (new) | the same function value |
   | a style | `LayoutStyle` | its synthesized equality |
   | values (strings, numbers, enums, value structs) | themselves | their own equality |

   `Builder<F>` is the one new type: a struct around a function the body calls while it builds, equal when it holds
   the same function value. It is named, like `Child`, `Shared` and `Handler`, by the role of what it holds: the body's
   output depends on what the function returns, where a `Handler` is only called later, on an event. A function is not
   a `Reference` (ADR 0013, decision 2), so `Shared` does not take it. A builder made anew by every caller run compares
   unequal, as it does by identity today.

3. **Constructors keep their parameter types.** A description's constructor still takes a `View`, a `ScrollController`,
   a `String->Void`, and wraps each into its field type. Callers do not change. Bodies read through the wrapper
   (`child.view`, `controller.value`, `onScroll.call(event)`).

4. **The compiler gains no implicit rule.** Synthesized equality does not start comparing classes, interfaces or
   functions by identity. ADR 0013 rejected that for every struct (a struct holding a mutable model would compare equal
   while the model changed), and the reason holds. Identity stays something a field's type says.

5. **Why a body ran again is reported by field.** A debug report compares the two descriptions field by field through
   reflection and `haxeon.Equality.equals`, and names the first field that differs. Behind a flag, the showcase soak
   prints it beside `rebuilt_by` (`unequal_by=scroll-view.child,...`). It needs nothing from the compiler, because a
   struct's fields are listed by reflection and each field's own equality is the synthesized one.

6. **Descriptions are structs.** Once the hand-written `equals` are gone, a lint rejects a class implementing `View`,
   `Component` or `Stateful` in the UI package. The remaining class descriptions are converted first, in the order the
   report gives (decision 5), containers before what they contain.

7. **`Semantics` is split into what is declared and what is read live.** `Semantics` becomes an immutable
   `Equatable` struct of what a description declares: role, label, value, states, actions, the numeric range, the text
   position and selection, the set, table and tree positions, and the orientation. Its synthesized equality replaces
   `Semantics.same`. A value or range read while the node is shown (`SemanticsValueSource`, `SemanticsRangeSource`,
   with the revision that says it changed) is not a description's input but the node's: it moves to a class the
   `RenderNode` holds beside its semantics, which the projection reads as it reads them today. A caller that builds a
   variant (a selected button, another label) makes a new value, so a description no longer changes the `Semantics`
   its caller passed in, as `Button` does today when it adds `Selected`. Only `Button` and `RootModifier` hold one in a
   description; the many widgets passing a `Semantics` to `Button` keep doing so.

8. **A kept body's handlers take the new callbacks.** A `Handler` holds its function in a cell that every copy of the
   handler shares. When a body is kept, the comparison that kept it (`BuildContext.keepBlocker`) has met each handler of
   the old description beside the new description's, through every field it compared: children's descriptions under
   `Child`, arrays, nullables and enum payloads included. Each old handler takes the new one's function, and the scope
   keeps the description that built its body. Whatever the body handed a handler to (a node's listener, a child's
   description, a row, a controller) then calls the caller's newest callback.

   Before this, a kept scope recorded the new description, and bodies read callbacks through it
   (`BuildContext.latest`, `latestHandler`). That reached the kept component's own callbacks but not those it had
   passed down: a kept `Tooltip` left the `Button` under it, whose own scope was never compared, calling the first
   closure it was given. Forwarding closures and controllers that held a `latest` getter worked around the same gap.
   Both go: a body calls its own fields.

   The pairs are recorded only while a keep comparison runs (`HandlerPairs.recording`), so `==` elsewhere has no
   effect, and they are dropped when the body is built again. One handler given to two places is one cell: a later
   build that gives the two places different callbacks keeps at most the first with it, and builds the second again
   (`shared-handler` in the report). A handler's `call` is read when it is called; a function read from it while
   building, and kept, is the function of that build.

## Consequences

- A new input on a description is compared because it is a field. Forgetting it is no longer possible; choosing the
  wrong field type is, and the type is visible where the field is declared.
- About 50 `equals` methods go, with their helpers (`LinearLayout.sameChildren`, `sameIds`, `sameKeys`,
  `sameWidths`). `Child.same` stays as `Child`'s equality.
- Field reads get one level longer (`.view`, `.value`, `.call`).
- A handler is a cell, one allocation per handler a caller gives. Keeping a body costs one record per handler its
  description reaches, and one write per handler when it is kept.
- Synthesized equality compares fields in declaration order and stops at the first difference. Hand-written `equals`
  often put cheap fields first; descriptions declare their fields in that order where it matters.
- Derived fields (computed in the constructor from other inputs, such as `VirtualList.rowNodeStyle`) are compared too.
  When one is not `Equatable`, it moves to the body or to the mount's state, where it belongs.
- `Semantics` is a mutable class that descriptions compare with `Semantics.same`. It is split (decision 7): what a
  description declares becomes a value, and what the node reads while it is shown stays with the node.
- The report of decision 5 is also the migration's oracle: run over the UI suites and the soak while the hand-written
  `equals` still exist, any disagreement is either a field the hand-written one forgot (a bug found) or one it skipped
  on purpose (decision 1's exception, to keep and justify).

## Alternatives considered

- **Synthesize with implicit rules for references and functions**, as C# records and Kotlin data classes do: class
  and function fields by identity, interface fields by the runtime equality of what they hold. No wrapper types and no
  migration of field types. It reverses ADR 0013's rule for every struct, not only descriptions, and an interface
  field holding a class would compare by identity silently.
- **Per-field attributes** (`@:compare(identity)`, `@:compare(ignore)`) on a raw field type. They keep field reads
  short, but they need compiler support, they do not compose (`Array<Child>`, `Null<Handler<F>>`), and a field read
  elsewhere does not carry its rule with it. A type does.
- **Keep hand-written equality** and test it. Each test covers the inputs it changes; the failure is the input nobody
  thought to change.
- **Compare descriptions by identity, as Flutter compares widgets** (`const` widgets and the same instance are skipped).
  Parents describe their children anew on every run, so identity would keep almost nothing; ADR 0044 chose value
  descriptions for that reason.

## Implementation

1. The field report (decision 5): `BuildContext` records, under `HAXEON_UI_EXPLAIN_REBUILDS=1`, the first unequal field
   of each description that did not keep its body; the soak prints `unequal_by`. A test covers a description with one
   field changed at a time.
2. The oracle run: with the report on, the UI suites and three soak seeds compare each hand-written `equals` with the
   fieldwise answer and list the disagreements. Each is fixed (a forgotten field) or kept as an exception with its
   reason.
3. `Builder<F>` in `haxeon.ui.core`, beside `Handler` and `Shared`, with a test.
4. Descriptions move to field types and lose their `equals`, a few files per commit, each with the UI suites on HL and
   wasm32 and the soak. `Semantics` is split first (decision 7), as `Button` and its callers depend on it.
5. The remaining class descriptions convert, ordered by the report, containers first (Stack, Padding, Align, SizedBox,
   GestureDetector, DefaultTextStyle, ScopedStyleSheet), then the rest as the report shows them rebuilding.
6. The lint of decision 6, with the UI package clean under it.
7. Decision 8: `Handler` as a cell, adoption in the keep path, `latest` and `latestHandler` removed with the forwarders
   and getters built on them. Tests cover a kept parent passing new callbacks to its child and one handler shared by two
   places that a later build splits.
