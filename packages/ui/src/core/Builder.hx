package haxeon.ui.core;

/**
 * A function a description's body calls while it builds: a row builder, a reader of the caller's data. What the body
 * shows depends on what the function returns, so two are equal only when they hold the same function value: a caller
 * that passes the same function keeps the body, and one that makes a new function each run builds it again. An event
 * callback, which the framework calls through the newest description, is a `Handler` instead (ADR 0046, decision 2).
 */
struct Builder<F> implements Equatable {
	/** The function. */
	public final call:F;

	/** A builder holding `call`. */
	public function new(call:F)
		this.call = call;

	/** The same function value. */
	public function equals(other:Builder<F>):Bool
		return call == other.call;
}
