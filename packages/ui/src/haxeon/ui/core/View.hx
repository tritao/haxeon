package haxeon.ui.core;

/**
 * A description of part of the UI, built from its inputs each time its parent describes it. A view comes in two forms:
 *
 * - **Plain** (the default): its body builds in its parent's scope, as part of the parent's build. It suits small
 *   views; state it keeps and values it reads belong to the enclosing component.
 * - **A component**, when `scopeKey` names it: its body runs in a scope of its own, which keeps its state, and is kept
 *   while its parent describes it again with equal inputs (`inputsEqual`) and nothing the body read changed; it runs
 *   again by itself when something it read changes.
 *
 * Callers build a view with `build`, or with `BuildContext.build` to modify its root.
 */
interface View {
	/**
	 * Describes this view as a render node, in `context`'s frame. Everything it shows comes from its own inputs and from
	 * `context`; a component's body runs inside its own scope.
	 */
	function body(context:BuildContext):ViewRoot;

	/**
	 * Identifies a component among its siblings: its state lives as long as each build gives it the same key. Null, the
	 * default, makes the view plain.
	 */
	function scopeKey():Null<String>
		return null;

	/**
	 * For a component: whether `previous`, the description this one replaces, has the same inputs, so its body would
	 * build the same. Plain views are never compared.
	 */
	function inputsEqual(previous:View):Bool
		return false;

	/** Builds the view: a component mounts in its own scope, a plain view builds its body here. */
	function build(context:BuildContext):ViewRoot
		return scopeKey() == null ? body(context) : context.mountComponent(this);
}
