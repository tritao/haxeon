package haxeon.ui.core;

/**
 * A component with one state object per mount (ADR 0044): made by `createState` on the mount's first run, kept while the
 * component stays placed at its path, and disposed (when it is `Disposable`) when the mount ends. A new render scope of
 * the same mount (new inputs, style, viewport, or a live patch) keeps the state and brings it up to the description with
 * `updateState`.
 */
interface Stateful<S> extends ScopedView {
	/** The state of a new mount, from this description and the context it mounts in. Its reads are not tracked. */
	function createState(context:BuildContext):S;

	/**
	 * Brings `state` up to this description, before every body run in a new render scope; a rerun caused only by what the
	 * body read does not call it. It must be idempotent: compare what this description gives with what `state` last took.
	 * Its reads are not tracked, and it may write `state`'s observable fields and nothing else's.
	 */
	function updateState(state:S):Void {}

	/** Describes the component as a render node, with its mount's state; it runs inside the component's scope. */
	function body(context:BuildContext, state:S):ViewRoot;
}
