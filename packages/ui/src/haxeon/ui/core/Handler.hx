package haxeon.ui.core;

/**
 * An event callback a description holds. Two are equal whatever function they hold, so a description built again with a
 * new closure for the same callback still equals the last one and keeps its body; a missing callback (`Null<Handler<F>>`)
 * differs from a present one. That is sound because the framework never calls a callback through the description that
 * built a body, but through the newest equal one (`BuildContext.latest`, `latestHandler`): the closure that runs is always current.
 * A callback a body calls while it builds (to compute what it shows) is not an event callback, and compares by identity.
 */
struct Handler<F> implements Equatable {
	/** The callback. */
	public final call:F;

	/** A handler holding `call`. */
	public function new(call:F)
		this.call = call;

	/** Present on both sides: equal (see above). */
	public function equals(other:Handler<F>):Bool
		return true;
}
