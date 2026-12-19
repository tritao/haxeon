package haxeon.ui.host;

import haxeon.platform.BindingError;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.window.SurfaceFrame;
import haxeon.ui.FontCollection;
import haxeon.ui.host.UiHostError.UiHostStage;
import nativekit.ffi.NativeKitTypes;

/**
 * Runs a UI application on a surface its embedder owns and drives, such as an Android activity's. The embedder makes
 * the surface, polls `events` and asks for each frame; the host follows the surface's readiness and size through those
 * events. Touch, keys and text input reach the application through them too, as under `UiHost`. Back and the safe area
 * come from the embedder, through `back` and `setSafeArea`. Use `UiHost` when the platform's window and loop should run
 * the application.
 */
class EmbeddedUiHost implements Disposable {
	/** The services the application was made with, for what the embedder reads or sets beyond this host. */
	public final context:UiHostContext;
	/** The pump the embedder polls: the one it gave `attach`, or the one the host made and disposes. */
	public final events:EventPump;

	final runtime:UiHostRuntime;
	final surfaceEvents:EventSubscription;
	final ownsEvents:Bool;
	var animationAt:Float = Math.POSITIVE_INFINITY;
	var caretAt:Float = -1.0;
	var frameRequested:Bool = true;
	var disposed:Bool = false;

	/**
	 * Makes the application with `create` on `surface`, `width` by `height` logical pixels of `scale` framebuffer pixels
	 * each. `events` is the pump the embedder polls, and stays the embedder's to dispose after this host; without one the
	 * host makes a pump for NativeKit, which the embedder must have initialized with no `Runtime` polling it, and
	 * disposes it with itself. Either way the embedder polls `host.events`. `fonts` are the application's fonts, the
	 * embedder's to dispose after this host. `touchPrimary` says touch is the main input, which picks the application's density.
	 * `requestFrame` is how the application asks for a frame and does nothing by default; `close` is how it asks to end
	 * and stops it by default. A failure while starting is a `UiHostError`, thrown after what was made is disposed.
	 */
	public static function attach(create:UiHostContext->UiApplication, surface:SurfaceHandle, ?events:EventPump,
			fonts:FontCollection, width:Int, height:Int, scale:Float = 1.0, touchPrimary:Bool = false,
			@:escaping ?requestFrame:Void->Void, @:escaping ?close:Void->Void):EmbeddedUiHost {
		if (create == null || !surface.isValid() || fonts == null || fonts.isDisposed()
			|| (events != null && events.isDisposed()) || width <= 0 || height <= 0 || !scale.isFinite()
			|| scale <= 0.0)
			throw BindingError.invalidArgument("EmbeddedUiHost.attach",
				"A factory, a valid surface, live fonts and event pump, a positive size and a positive scale are required");
		var ownsEvents = events == null;
		var pump = events ?? EventPump.forExternalRuntime();
		var started = false;
		defer if (!started && ownsEvents && !pump.isDisposed()) pump.shutdownExternal();
		var runtime:Null<UiHostRuntime> = null;
		var host:Null<EmbeddedUiHost> = null;
		var context = new UiHostContext(fonts, pump, close ?? () -> {
			var current = runtime;
			if (current != null) current.stop();
		}, () -> {
			var current = host;
			if (current != null) current.markFrameRequested();
			var request = requestFrame;
			if (request != null) request();
		});
		context.touchPrimary = touchPrimary;
		var made = new UiHostRuntime(context, WindowHandle.invalid(), surface, width, height);
		runtime = made;
		defer if (!started) made.dispose();
		made.setScale(scale);
		made.resize(width, height, (width * scale).ceil().toInt(), (height * scale).ceil().toInt());
		var source = new Handle(surface.rawValue);
		host = new EmbeddedUiHost(context, pump, ownsEvents, made, pump.listenSource(source, event -> {
			switch event {
				case SurfaceReady(_):
					made.setSurfaceReady(true);
					context.requestFrame();
				case SurfaceLost(_):
					made.setSurfaceReady(false);
				case SurfaceResize(_, logicalWidth, logicalHeight, framebufferWidth, framebufferHeight):
					if (logicalWidth > 0 && logicalHeight > 0 && framebufferWidth > 0 && framebufferHeight > 0) {
						made.setScale(framebufferWidth / logicalWidth);
						made.resize(logicalWidth, logicalHeight, framebufferWidth, framebufferHeight);
						context.requestFrame();
					}
				case _:
			}
			return false;
		}));
		defer if (!started) host.surfaceEvents.dispose();
		made.start(create, true);
		host.rethrow();
		started = true;
		return host;
	}

	function new(context:UiHostContext, events:EventPump, ownsEvents:Bool, runtime:UiHostRuntime,
			surfaceEvents:EventSubscription) {
		this.context = context;
		this.events = events;
		this.ownsEvents = ownsEvents;
		this.runtime = runtime;
		this.surfaceEvents = surfaceEvents;
	}

	/** The application, once made; null after it stopped or failed. */
	public function app():Null<UiApplication> return runtime.app();

	/** Whether the application runs: it has not stopped, been asked to stop, or failed. */
	public function isActive():Bool return runtime.isActive();

	/**
	 * Takes the surface's new size, `width` by `height` logical pixels on a `framebufferWidth` by `framebufferHeight`
	 * pixel framebuffer, `scale` pixels per logical pixel. The host also follows the surface's own resize events.
	 */
	public function resize(width:Float, height:Float, framebufferWidth:Int, framebufferHeight:Int, scale:Float):Void {
		if (disposed) return;
		if (!width.isFinite() || !height.isFinite() || width <= 0.0 || height <= 0.0 || framebufferWidth <= 0
			|| framebufferHeight <= 0 || !scale.isFinite() || scale <= 0.0)
			throw BindingError.invalidArgument("EmbeddedUiHost.resize", "A positive size and scale are required");
		runtime.setScale(scale);
		runtime.resize(width, height, framebufferWidth, framebufferHeight);
		context.requestFrame();
	}

	/**
	 * Whether the surface can be drawn to, for an embedder that learns it before the surface's ready or lost event
	 * arrives. Frames are skipped while it cannot.
	 */
	public function setSurfaceAvailable(available:Bool):Void {
		if (disposed) return;
		var wasReady = runtime.surfaceReady;
		runtime.setSurfaceReady(available);
		if (available && !wasReady) context.requestFrame();
	}

	/** Whether the surface can be drawn to now, as its events or `setSurfaceAvailable` last said. */
	public function surfaceAvailable():Bool return runtime.surfaceReady;

	/**
	 * The insets in logical pixels that system bars, a display cutout and the software keyboard cover, from each edge;
	 * `bottom` includes `keyboard`. The application lays out inside them (`UiHostContext.safeLeft` and the others).
	 */
	public function setSafeArea(left:Float, top:Float, right:Float, bottom:Float, keyboard:Float):Void {
		if (disposed) return;
		context.setSafeArea(left, top, right, bottom, keyboard);
	}

	/** Offers the system's Back request to the application: true when it consumed it, false when the embedder handles it. */
	public function back():Bool {
		if (disposed) return false;
		return context.handleBack();
	}

	/** Whether a redraw is currently requested or driven by an active animation. */
	public function needsFrame():Bool {
		if (disposed || !runtime.isActive() || !runtime.surfaceReady)
			return false;
		if (frameRequested)
			return true;
		var application = runtime.app();
		if (application == null)
			return false;
		var appContext = application.context();
		return appContext.needsAnimationFrame || appContext.animations.hasFreshDelayed();
	}

	function markFrameRequested():Void {
		if (!disposed) frameRequested = true;
	}

	/**
	 * Seconds until the embedder next needs to wake for an animation, caret blink, or `UiHostContext.onPoll` deadline,
	 * relative to `now` (on the same monotonic clock as `frame`). Returns `0.0` when a frame is needed immediately and
	 * `Math.POSITIVE_INFINITY` when only an external event needs to wake it.
	 */
	public function nextWakeSeconds(now:Float):Float {
		if (disposed || !runtime.isActive())
			return Math.POSITIVE_INFINITY;
		var wake = Math.POSITIVE_INFINITY;
		if (runtime.surfaceReady) {
			var application = runtime.app();
			if (application != null) {
				var appContext = application.context();
				var pendingCaret = appContext.textInput.takeCaretFrameAt();
				if (pendingCaret >= 0.0)
					caretAt = pendingCaret;
				if (!appContext.textInput.isActive() && caretAt >= 0.0)
					caretAt = -1.0;
				if (appContext.needsAnimationFrame || appContext.animations.hasFreshDelayed())
					return 0.0;
				var animationWait = appContext.animationWaitSeconds();
				if (animationWait <= 0.0)
					animationAt = Math.POSITIVE_INFINITY;
				else if (!animationAt.isFinite())
					wake = wake.min(animationWait);
			}
			if (animationAt.isFinite()) {
				var animationWait = now.isFinite() ? (animationAt - now).max(0.0) : 0.0;
				wake = wake.min(animationWait);
			}
			if (caretAt >= 0.0) {
				var caretWait = now.isFinite() ? (caretAt - now).max(0.0) : 0.0;
				wake = wake.min(caretWait);
			}
		}
		if (context.onPoll != null) {
			var interval = context.pollIntervalSeconds;
			wake = wake.min(interval > 0.0 ? interval : 1.0 / 60.0);
		}
		return wake;
	}

	/**
	 * Runs the application's background work (`UiHostContext.onPoll`), then renders a frame at `timeSeconds` if the
	 * surface can be drawn to. `acquired` is the frame the surface delivered, on a platform that draws only inside one;
	 * without it the frame draws to the surface directly. Returns whether it rendered. Throws the application's
	 * `UiHostError` once it failed, and from then on.
	 */
	public function frame(timeSeconds:Float, ?acquired:SurfaceFrame):Bool {
		rethrow();
		if (disposed) return false;
		var poll = context.onPoll;
		if (poll != null && runtime.isActive()) {
			try {
				poll();
			} catch (error:Exception) {
				runtime.fail(UiHostStage.Frame, error);
				rethrow();
			}
		}
		if (disposed) return false;
		var hadRequest = frameRequested;
		frameRequested = false;
		var skippedFrameRequest = false;
		var rendered = false;
		{
			var app = runtime.app();
			var animations = app == null ? null : app.context().animations;
			if (animations != null) animations.beginHostWaitScope();
			defer if (animations != null) skippedFrameRequest = animations.endHostWaitScope();
			rendered = runtime.render(timeSeconds, false, acquired);
		}
		rethrow();
		if (!rendered) {
			if (hadRequest || skippedFrameRequest || runtime.lastRenderResourceError != null) {
				if (!disposed && runtime.surfaceReady && runtime.isActive()) context.requestFrame();
				else frameRequested = true;
			}
		} else {
			var application = runtime.app();
			if (application == null) {
				animationAt = Math.POSITIVE_INFINITY;
				caretAt = -1.0;
			} else {
				var appContext = application.context();
				var animationWait = appContext.animationWaitSeconds();
				animationAt = animationWait > 0.0 && timeSeconds.isFinite() ? timeSeconds + animationWait
					: Math.POSITIVE_INFINITY;
				caretAt = appContext.textInput.takeCaretFrameAt();
			}
		}
		return rendered;
	}

	/** Asks the application to stop: `isActive` turns false, and the embedder disposes the host. */
	public function stop():Void runtime.stop();

	/**
	 * Disposes the application and its renderer, stops following the surface, and shuts down the pump the host made; the
	 * surface, fonts and a pump the embedder gave stay. If called reentrantly during a host callback, pump shutdown is
	 * deferred until the runtime finishes disposing.
	 */
	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		animationAt = Math.POSITIVE_INFINITY;
		caretAt = -1.0;
		frameRequested = false;
		surfaceEvents.dispose();
		if (ownsEvents && !events.isDisposed()) {
			if (runtime.isCallbackActive()) {
				runtime.onDisposed = () -> {
					if (!events.isDisposed()) events.shutdownExternal();
				};
				runtime.dispose();
				return;
			}
			defer if (!events.isDisposed()) events.shutdownExternal();
		}
		runtime.dispose();
	}

	function rethrow():Void {
		var error = runtime.error;
		if (error != null) throw error;
	}
}
