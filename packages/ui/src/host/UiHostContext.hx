package haxeon.ui.host;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.app.Runtime;
import haxeon.platform.event.EventPump;
import haxeon.platform.window.SurfaceFrameStep;
import haxeon.platform.window.Window;
import haxeon.ui.FontCollection;
import haxeon.ui.Renderer;
import haxeon.ui.Renderer.RendererStats;
import haxeon.ui.host.UiHostOptions;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;

/** Live, platform-neutral services available to a hosted application. */
class UiHostContext {
	/** The fonts the host loaded for the application, which its text styles name. */
	public final fonts:FontCollection;
	/** Present only when the desktop host has enabled custom native chrome. */
	public var windowControls:Null<WindowControls> = null;
	/**
		Reads where the window is now, for the application to save; null when the host has no native window. The
		function returns null when the placement cannot be read, or is not worth keeping (minimized, fullscreen).
	**/
	public var windowPlacement:Null<Void->Null<WindowPlacement>> = null;
	/** Whether the window is the active (foreground) window; null when the host has no native window. */
	public var windowActive:Null<Void->Bool> = null;
	/** Application zoom is independent of the monitor pixel scale. */
	public var zoom(get, set):Float;
	var applicationZoom:Float = 1.0;
	@:allow(haxeon.ui.host.UiHostRuntime)
	var onZoomChanged:Null<Float->Void>;
	/** True when touch is the primary input (a phone or tablet): hover-only help such as tooltips and autofocus stays off. */
	public var touchPrimary:Bool = false;
	/**
		Where the application may draw without being covered by system bars, a display cutout or the software keyboard, as
		distances in logical pixels from each edge of the surface. All zero on a desktop window.
	**/
	public var safeLeft(default, null):Float = 0;

	/** The inset from the top edge, below the status bar or a display cutout (see `safeLeft`). */
	public var safeTop(default, null):Float = 0;

	/** The inset from the right edge (see `safeLeft`). */
	public var safeRight(default, null):Float = 0;

	/** The inset from the bottom edge, above the navigation bar and the software keyboard (see `safeLeft`). */
	public var safeBottom(default, null):Float = 0;
	/** The part of `safeBottom` the software keyboard covers. */
	public var keyboardBottom(default, null):Float = 0;
	/** Changes whenever the safe area does, so retained views can be rebuilt. */
	public var safeAreaRevision(default, null):Int = 0;
	/** Set by the application: handles a system Back request and returns true when it consumed it. */
	public var onBack:Null<Void->Bool> = null;
	/** The platform event pump the host delivers input and window events through. */
	public final events:EventPump;
	/** An application may defer closing while it asks to save or confirm. */
	public var onCloseRequested:Null < (@:escaping close:Void->Void) -> Void > = null;
	final close:Void->Void;
	final scheduleFrame:Void->Void;
	/** Runs background work during host iterations, independently of rendering. */
	public var onPoll:Null<Void->Void> = null;
	/**
		The longest the host waits between `onPoll` calls when no event arrives, in seconds; `0.0` (the default) uses
		one frame of `UiHostOptions.targetFps`, and `Math.POSITIVE_INFINITY` waits for events alone. Events (input,
		transport data, a wake) run `onPoll` at once whatever this is, so an application whose background work is
		evented can raise it while idle instead of waking at `targetFps` for nothing. Throws for negative or `NaN`
		values.
	**/
	public var pollIntervalSeconds(default, set):Float = 0.0;
	/** True only while delivering a frame requested exclusively for caret repaint. */
	@:allow(haxeon.ui.host.UiHostRuntime)
	public var repaintOnly(default, null):Bool = false;
	/**
	 * The native GPU renderer the UI draws with, for an application whose GPU work shares its device; 0 until it exists.
	 * It belongs to the render executor, which may be a thread of its own: use it in frame steps (`submitFrameStep`),
	 * not on the UI thread.
	 */
	public var gpuRendererId(default, null):Int = 0;

	/** The frame steps queued for the frame being drawn; the host submits them ahead of the UI's own. */
	@:allow(haxeon.ui.host.UiHostRuntime)
	final frameSteps:Array<SurfaceFrameStep> = [];

	/** A context over `fonts` and `events`; `close` closes the window, `scheduleFrame` asks the host for a frame. */
	internal function new(fonts:FontCollection, events:EventPump,
			@:escaping close:Void->Void, @:escaping scheduleFrame:Void->Void) {
		this.fonts = fonts;
		this.events = events;
		this.close = close;
		this.scheduleFrame = scheduleFrame;
	}

	/**
	 * A context no host stands behind, for running an application or its views without a window or a frame loop: tests and
	 * offline tools. Closing does nothing, a frame request calls `onFrameRequest` when given, and there are no window
	 * controls or placement.
	 */
	public static function detached(fonts:FontCollection, events:EventPump,
			@:escaping ?onFrameRequest:Void->Void):UiHostContext {
		var requested:Void->Void = onFrameRequest ?? () -> {};
		return new UiHostContext(fonts, events, () -> {}, requested);
	}

	function set_pollIntervalSeconds(value:Float):Float {
		if (value.isNaN() || value < 0.0)
			throw BindingError.invalidArgument("UiHostContext.pollIntervalSeconds",
				"Poll interval must be non-negative (or Math.POSITIVE_INFINITY for event-only)");
		return pollIntervalSeconds = value;
	}

	function get_zoom():Float return applicationZoom;
	function set_zoom(value:Float):Float {
		if (!value.isFinite() || value <= 0) throw new Exception("Application zoom must be positive and finite");
		if (value != applicationZoom) {
			applicationZoom = value;
			if (onZoomChanged != null) onZoomChanged(value);
			requestFrame();
		}
		return applicationZoom;
	}

	/** Whether the platform has `capability`, one of NativeKit's capability flags. */
	public function supports(capability:Capabilities):Bool {
		return NativeKit.nk_get_capabilities().contains(capability);
	}

	/** Called by a host that has system bars or a software keyboard; `bottom` includes the keyboard. */
	public function setSafeArea(left:Float, top:Float, right:Float, bottom:Float, keyboard:Float):Void {
		if (left == safeLeft && top == safeTop && right == safeRight && bottom == safeBottom
			&& keyboard == keyboardBottom) return;
		safeLeft = left;
		safeTop = top;
		safeRight = right;
		safeBottom = bottom;
		keyboardBottom = keyboard;
		safeAreaRevision++;
		requestFrame();
	}

	/** Gives the application the chance to consume a system Back request; false means the host should handle it. */
	public function handleBack():Bool return onBack != null && onBack();

	/** Requests another frame without prescribing how the host schedules it. */
	public function requestFrame():Void scheduleFrame();

	var renderer:Null<Renderer> = null;

	/** The counters of the renderer that draws the application, through its last frame; null before it starts. */
	public function rendererStats():Null<RendererStats> {
		var current = renderer;
		return current == null ? null : current.stats();
	}

	@:allow(haxeon.ui.host.UiHostRuntime)
	function setRenderer(value:Null<Renderer>):Void
		renderer = value;

	@:allow(haxeon.ui.host.UiHostRuntime)
	function setGpuRenderer(value:Int):Void gpuRendererId = value;

	/**
	 * Queues GPU work for the frame being drawn, to run on the render executor before the UI draws: work whose result
	 * the UI shows, such as an image a view paints. Call while the frame builds or paints. The host takes ownership:
	 * it submits the step with the frame, or disposes of it when the frame is not submitted.
	 */
	public function submitFrameStep(step:SurfaceFrameStep):Void
		frameSteps.push(step);

	/** Begins the application-defined close-confirmation flow. */
	public function requestClose():Void {
		if (onCloseRequested == null) close();
		else onCloseRequested(close);
	}
}

/** Live services, with the window and surface, available while constructing a hosted desktop or browser application. */
class DesktopUiHostContext extends UiHostContext {
	/** Borrowed window handle for application-owned native dialogs. */
	public final window:WindowHandle;
	/** The host's window, for the requests that take one, such as `events.requests.messageDialog` and `openResource`. */
	public final platformWindow:Window;
	/** Borrowed main graphics surface used to create compatible auxiliary renderers. */
	public final surface:SurfaceHandle;
	/**
	 * The platform runtime the host runs on, for what the application drives itself beside the host's window, such as a
	 * second window with its own surface and frames.
	 */
	public final runtime:Runtime;

	@:allow(haxeon.ui.host.HostedUiApp)
	private function new(runtime:Runtime, fonts:FontCollection, platformWindow:Window, surface:SurfaceHandle,
			@:escaping close:Void->Void, @:escaping scheduleFrame:Void->Void) {
		super(fonts, runtime.events, close, scheduleFrame);
		this.runtime = runtime;
		this.platformWindow = platformWindow;
		this.window = platformWindow.nativeHandle();
		this.surface = surface;
	}
}

/** Borrowed desktop window operations; close always uses the host's confirmation flow. */
class WindowControls {
	final window:WindowHandle;
	final host:UiHostContext;
	/** Whether the window is maximized now. */
	public var maximized(default, null):Bool = false;

	/** Whether the window is fullscreen now. */
	public var fullscreen(default, null):Bool = false;

	/** Changes whenever `maximized` or `fullscreen` does, so a titlebar can be rebuilt to show the right buttons. */
	public var revision(default, null):Int = 0;

	/** Controls for `window`, closing through `host`'s confirmation flow. */
	internal function new(window:WindowHandle, host:UiHostContext) {
		this.window = window;
		this.host = host;
		var state = NativeKit.nk_window_get_state(window);
		check(state.status, "window.state");
		observe(state.out_state.get_flags());
	}
	/** Takes the window's new state from a window-state event, and asks for a frame when it changed. */
	internal function observe(flags:WindowStateFlags):Void {
		var nextMaximized = flags.contains(WindowStateFlags.Maximized);
		var nextFullscreen = flags.contains(WindowStateFlags.Fullscreen);
		if (maximized == nextMaximized && fullscreen == nextFullscreen) return;
		maximized = nextMaximized;
		fullscreen = nextFullscreen;
		revision++;
		host.requestFrame();
	}
	/** Minimizes the window. */
	public function minimize():Void check(NativeKit.nk_window_minimize(window), "window.minimize");
	/** Maximizes the window, or restores it when it is maximized. */
	public function toggleMaximize():Void {
		check(maximized ? NativeKit.nk_window_restore(window) : NativeKit.nk_window_maximize(window),
			"window.maximize");
	}
	/** Asks to close the window, through the application's close confirmation (`UiHostContext.requestClose`). */
	public function close():Void host.requestClose();
	static function check(status:Result, operation:String):Void {
		if (status != Result.Ok) throw NativeKitStatus.failure(status, operation, NativeKit.nk_last_error());
	}
}
