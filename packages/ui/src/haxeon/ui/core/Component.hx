package haxeon.ui.core;

/**
 * A view with a scope of its own: its body runs in that scope, which keeps its state, and is kept while its parent
 * describes it again with equal inputs and nothing the body read changed; it runs again by itself when something it read
 * changes. Two descriptions that are `Equatable` (structs) compare by value; a class compares by `inputsEqual`.
 */
interface Component extends View {
	/** Describes the component as a render node; it runs inside the component's scope. */
	function body(context:BuildContext):ViewRoot;

	/** Identifies the component among its siblings: its state lives as long as each build gives it the same key. */
	function scopeKey():String;

	/**
	 * For a class component: whether `previous`, the description this one replaces, has the same inputs, so its body would
	 * build the same. Descriptions that are `Equatable` compare by value instead.
	 */
	function inputsEqual(previous:View):Bool
		return false;

	/** Mounts the component in its own scope. */
	function build(context:BuildContext):ViewRoot
		return context.mountComponent(this);
}
