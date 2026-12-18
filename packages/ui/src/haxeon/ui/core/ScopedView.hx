package haxeon.ui.core;

import haxeon.ui.style.StyleType;

/**
 * What the two forms of component share, `Component` and `Stateful`: a view with a scope of its own. Its body runs in that
 * scope and is kept while its parent describes it again with equal inputs and nothing the body read changed; it runs
 * again by itself when something it read changes. Two descriptions that are `Equatable` (structs) compare by value; a
 * class compares by `inputsEqual` (ADR 0044).
 */
interface ScopedView extends View {
	/**
	 * The component's kind, its static `Kind`: the component is placed at its parent's slot plus the kind's name, and its
	 * state lives as long as each build places it there. Two components of one kind side by side need slots of their own
	 * (`Keyed`, `BuildContext.buildKeyed`).
	 */
	function kind():StyleType;

	/**
	 * For a class component: whether `previous`, the description this one replaces, has the same inputs, so its body would
	 * build the same. Descriptions that are `Equatable` compare by value instead.
	 */
	function inputsEqual(previous:View):Bool
		return false;

	/**
	 * Mounts the component in its own scope. `BuildContext.build` mounts a component itself, from the view it is given,
	 * so a component does not override this: a placement of its own is its caller's (`Keyed`).
	 */
	function build(context:BuildContext):ViewRoot
		return context.mountComponent(this);
}
