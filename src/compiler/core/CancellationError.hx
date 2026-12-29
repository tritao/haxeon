package compiler.core;

/** Internal control-flow exception used to unwind a cancelled request. */
class CancellationError extends Exception {
	public function new()
		super("compiler.core.CancellationError");
}
