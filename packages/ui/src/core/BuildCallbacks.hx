package haxeon.ui.core;

/**
 * Widget state that keeps callbacks a build gave it, which reach that build's nodes, views and handlers. Widget state
 * outlives a release (`UiContext.releaseRetained`), so the release calls `releaseBuild` on each such value: it lets go
 * of those callbacks, and the next build gives them again. A live patch that removes code is refused while a callback
 * from the old tree is still reachable.
 */
interface BuildCallbacks {
	/** Lets go of every callback a build gave, keeping the state itself. */
	function releaseBuild():Void;
}
