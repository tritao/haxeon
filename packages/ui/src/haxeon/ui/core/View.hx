package haxeon.ui.core;

/**
 * A description of part of the UI, built from its inputs each time its parent describes it. A plain view writes `build`
 * itself: it builds in its parent's scope, as part of the parent's build, and state it keeps and values it reads belong to
 * the enclosing component. A `Component` is a view with a scope of its own (ADR 0044).
 *
 * Callers build a view with `build`, or with `BuildContext.build` to modify its root.
 */
interface View {
	/** Describes this view as a render node, in `context`'s frame, from its own inputs and from `context`. */
	function build(context:BuildContext):ViewRoot;
}
