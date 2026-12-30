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
import nativekit.ffi.NativeKitWindow;
import nativekit.ffi.NativeKitWindowTypes;
import std.async.Scheduler;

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
	public var windowPlacement:Null<() -> Null<WindowPlacement>> = null;
	/** Whether the window is the active (foreground) window; null when the host has no native window. */
	public var windowActive:Null<() -> Bool> = null;
	/** Application zoom is independent of the monitor pixel scale. */
	public var zoom:Float {
		get return applicationZoom;
		set(value) {
			if (!value.isFinite() || value <= 0) throw Exception("Application zoom must be positive and finite");
			if (value != applicationZoom) {
				applicationZoom = value;
				if (onZoomChanged != null) onZoomChanged(value);
				requestFrame();
			}
			return applicationZoom;
		}
	}
	var applicationZoom:Float = 1.0;
	@:allow(haxeon.ui.host.UiHostRuntime)
	var onZoomChanged:Null<(Float) -> Void>;
	/** True when touch is the primary input (a phone or tablet): hover-only help such as tooltips and autofocus stays off. */
	public var touchPrimary:Bool = false;
	/**
		Where the application may draw without being covered by system bars, a display cutout or the software keyboard, as
		distances in logical pixels from each edge of the surface. All zero on a desktop window.
	 **/
	public private(set) var safeLeft:Float = 0;

	/** The inset from the top edge, below the status bar or a display cutout (see `safeLeft`). */
	public private(set) var safeTop:Float = 0;

	/** The inset from the right edge (see `safeLeft`). */
	public private(set) var safeRight:Float = 0;

	/** The inset from the bottom edge, above the navigation bar and the software keyboard (see `safeLeft`). */
	public private(set) var safeBottom:Float = 0;
	/** The part of `safeBottom` the software keyboard covers. */
	public private(set) var keyboardBottom:Float = 0;
	/** Changes whenever the safe area does, so retained views can be rebuilt. */
	public private(set) var safeAreaRevision:Int = 0;
	/** Set by the application: handles a system Back request and returns true when it consumed it. */
	public var onBack:Null<() -> Bool> = null;
	/** The platform event pump the host delivers input and window events through. */
	public final events:EventPump;
	/**
	 * Runs tasks scheduled from any thread on the UI thread, waking an idle host: what background work delivers its
	 * result through, as in `task.start(token -> Future.offThread(work, host.scheduler, token, "export"))`.
	 */
	public final scheduler:Scheduler;
	/** An application may defer closing while it asks to save or confirm. */
	public var onCloseRequested:Null<(escaping close:() -> Void) -> Void> = null;
	final close:() -> Void;
	final scheduleFrame:() -> Void;
	/** Runs background work during host iterations, independently of rendering. */
	public var onPoll:Null<() -> Void> = null;
	/**
		The longest the host waits between `onPoll` calls when no event arrives, in seconds; `0.0` (the default) uses
		one frame of `UiHostOptions.targetFps`, and `Math.POSITIVE_INFINITY` waits for events alone. Events (input,
		transport data, a wake) run `onPoll` at once whatever this is, so an application whose background work is
		evented can raise it while idle instead of waking at `targetFps` for nothing. Throws for negative or `NaN`
		values.
	 **/
	public var pollIntervalSeconds:Float = 0.0 {
		get;
		set(value) {
			if (value.isNaN() || value < 0.0) {
				throw BindingError.invalidArgument("UiHostContext.pollIntervalSeconds",
					"Poll interval must be non-negative (or Math.POSITIVE_INFINITY for event-only)");
			}
			return pollIntervalSeconds = value;
		}
	}
	/**
	 * Whether the host may draw a frame while it shows the one before. A heavy animation, such as turning a large scene,
	 * then shows more frames per second, each up to a display refresh later: set it for that animation only. It applies
	 * from the next frame. A host that does not schedule its own frames ignores it, as do platforms that cannot.
	 */
	public var overlapFrames:Bool = false;
	/** True only while delivering a frame requested exclusively for caret repaint. */
	@:allow(haxeon.ui.host.UiHostRuntime)
	public private(set) var repaintOnly:Bool = false;
	/**
	 * The native GPU renderer the UI draws with, for an application whose GPU work shares its device; 0 until it exists.
	 * It belongs to the render executor, which may be a thread of its own: use it in frame steps (`submitFrameStep`),
	 * not on the UI thread.
	 */
	public private(set) var gpuRendererId:Int = 0;

	/** The frame steps queued for the frame being drawn; the host submits them ahead of the UI's own. */
	@:allow(haxeon.ui.host.UiHostRuntime, haxeon.ui.host.HeadlessUiHost)
	final frameSteps:Array<SurfaceFrameStep> = [];

	/** A context over `fonts` and `events`; `close` closes the window, `scheduleFrame` asks the host for a frame. */
	internal function new(fonts:FontCollection, events:EventPump,
			escaping close:() -> Void, escaping scheduleFrame:() -> Void) {
		this.fonts = fonts;
		this.events = events;
		this.scheduler = EventPumpScheduler(events);
		this.close = close;
		this.scheduleFrame = scheduleFrame;
	}

	/**
	 * A context no host stands behind, for running an application or its views without a window or a frame loop: tests and
	 * offline tools. Closing does nothing, a frame request calls `onFrameRequest` when given, and there are no window
	 * controls or placement.
	 */
	public static function detached(fonts:FontCollection, events:EventPump,
			escaping ?onFrameRequest:() -> Void):UiHostContext {
		var requested:() -> Void = onFrameRequest ?? () -> {};
		return UiHostContext(fonts, events, () -> {}, requested);
	}

	/** Whether the platform has `capability`, one of NativeKit's capability flags. */
	public function supports(capability:Capabilities):Bool {
		return NativeKit.nk_get_capabilities().contains(capability);
	}

	/** Called by a host that has system bars or a software keyboard; `bottom` includes the keyboard. */
	public function setSafeArea(left:Float, top:Float, right:Float, bottom:Float, keyboard:Float):Void {
		if (left == safeLeft && top == safeTop && right == safeRight && bottom == safeBottom
			&& keyboard == keyboardBottom) {
			return;
		}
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
		return current?.stats();
	}

	@:allow(haxeon.ui.host.UiHostRuntime, haxeon.ui.host.HeadlessUiHost)
	function setRenderer(value:Null<Renderer>):Void
		renderer = value;

	@:allow(haxeon.ui.host.UiHostRuntime, haxeon.ui.host.HeadlessUiHost)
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
	/** The host's window, for the `DesktopRequests` that take one, such as `messageDialog` and `openResource`. */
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
			escaping close:() -> Void, escaping scheduleFrame:() -> Void) {
		super(fonts, runtime.events, close, scheduleFrame);
		this.runtime = runtime;
		this.platformWindow = platformWindow;
		this.window = platformWindow.nativeHandle();
		this.surface = surface;
	}
}

/** Borrowed desktop window operations; close always uses the host's confirmation flow. */
class WindowControls {
	/** Whether the window is maximized now. */
	public private(set) var maximized:Bool = false;

	/** Whether the window is fullscreen now. */
	public private(set) var fullscreen:Bool = false;

	/** Changes whenever `maximized` or `fullscreen` does, so a titlebar can be rebuilt to show the right buttons. */
	public private(set) var revision:Int = 0;

	/** Controls for `window`, closing through `host`'s confirmation flow. */
	internal function new(final window:WindowHandle, final host:UiHostContext) {
		var state = NativeKitWindow.nk_window_get_state(window);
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
	public function minimize():Void check(NativeKitWindow.nk_window_minimize(window), "window.minimize");
	/** Maximizes the window, or restores it when it is maximized. */
	public function toggleMaximize():Void {
		check(maximized ? NativeKitWindow.nk_window_restore(window) : NativeKitWindow.nk_window_maximize(window),
			"window.maximize");
	}
	/** Asks to close the window, through the application's close confirmation (`UiHostContext.requestClose`). */
	public function close():Void host.requestClose();
	static function check(status:Result, operation:String):Void {
		if (status != Result.Ok) throw NativeKitStatus.failure(status, operation, NativeKit.nk_last_error());
	}
}
