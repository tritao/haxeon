package haxeon.ui.host;

/**
 * A failure of a hosted application that the host caught, while it started or in a frame. The host stops the application,
 * passes the error to `UiHostOptions.onError`, and throws it from `UiHost.shouldQuit`. What was thrown is `previous`,
 * whose `stack` is where it was thrown.
 */
class UiHostError extends Exception {
	/** When it failed: `"font-load"`, `"application-start"` or `"frame"`, or for a cleanup, what was being released. */
	public final stage:String;

	/** An error for `cause`, thrown during `stage`. */
	public function new(stage:String, cause:Exception) {
		super(cause.message, cause);
		this.stage = stage;
	}

	/** The stage and the message, as `stage: message`. */
	override public function toString():String
		return stage + ": " + message;
}
