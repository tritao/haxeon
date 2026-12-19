package haxeon.ui.host;

/**
 * A failure of a hosted application that the host caught, while it started or in a frame. The host stops the application,
 * passes the error to `UiHostOptions.onError`, and throws it from `UiHost.shouldQuit`. What was thrown is `previous`,
 * whose `stack` is where it was thrown.
 */
class UiHostError extends Exception {
	/** When it failed. */
	public final stage:UiHostStage;

	/** An error for `cause`, thrown during `stage`. */
	public function new(stage:UiHostStage, cause:Exception) {
		super(cause.message, cause);
		this.stage = stage;
	}

	/** The stage and the message, as `stage: message`. */
	override public function toString():String
		return '$stage: $message';
}

/** What the host was doing when an application failed. */
enum UiHostStage {
	/** Loading a font the options name (`UiHostOptions.fonts`). */
	FontLoad;

	/** Making and attaching the application. */
	ApplicationStart;

	/** Building, laying out or rendering a frame. */
	Frame;

	/** Releasing the application's input during disposal. */
	InputDetach;

	/** Disposing of the application. */
	ApplicationDispose;

	/** Disposing of the renderer. */
	RendererDispose;

	/** Releasing the window's surface. */
	SurfaceRelease;
}
