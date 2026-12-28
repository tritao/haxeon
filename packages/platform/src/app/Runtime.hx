package haxeon.platform.app;

import haxeon.platform.BindingError;
import haxeon.platform.window.FrameLimit;
import haxeon.platform.window.FrameRecorder;
import haxeon.platform.window.Surface;
import haxeon.platform.window.Window;
import haxeon.platform.window.WindowOptions;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.InitOptions;
import nativekit.ffi.NativeKitTypes.RenderThread;
import nativekit.ffi.NativeKitWindow;
import nativekit.ffi.NativeKitWindowTypes.WindowOptions as NativeWindowOptions;

/**
 * Owns one initialized NativeKit generation and all windows created through it. A program without windows needs only what it
 * extends, the `haxeon-platform-core` package's.
 */
class Runtime extends haxeon.platform.core.Runtime {
	var drivingSurface:Null<Surface>;
	var frameRecorder:Null<FrameRecorder>;
	var presentationLimit:Null<FrameLimit>;
	var pollWork:Null<() -> Float>;

	/** Requested diagnostic frame count, or zero when no limit was supplied. */
	public private(set) var frameLimit:Int = 0;

	/** Every launch argument, the runtime's own included. */
	final launched:Array<String>;

	private function new(launched:Array<String>) {
		super([for (argument in launched) if (!ownsArgument(argument)) argument]);
		this.launched = launched;
	}

	/**
	 * Whether `argument` is one the runtime takes, which a program that checks its own arguments skips:
	 * `--frames=N` stops after N presented frames, and `--render-thread=ui|dedicated|default` chooses where frames
	 * render (`RuntimeOptions.renderThread`), for a GL driver that shares contexts badly.
	 */
	public static function ownsArgument(argument:String):Bool
		return argument == "--frames" || argument.startsWith("--frames=") || argument.startsWith(RENDER_THREAD);

	static inline final RENDER_THREAD = "--render-thread=";

	static function renderThreadArgument(launched:Array<String>):Null<RenderThread> {
		var chosen:Null<RenderThread> = null;
		for (argument in launched) {
			if (!argument.startsWith(RENDER_THREAD)) continue;
			chosen = switch argument.removePrefix(RENDER_THREAD) {
				case "ui": RenderThread.Ui;
				case "dedicated": RenderThread.Dedicated;
				case "default": RenderThread.Default;
				case value: throw BindingError.invalidArgument("Runtime.start",
					'Unknown --render-thread "$value"; expected ui, dedicated or default');
			};
		}
		return chosen;
	}

	/** Starts NativeKit for a program without windows, as `haxeon.platform.core.Runtime.startHeadless` does. */
	public static function startHeadless(?options:RuntimeOptions):haxeon.platform.core.Runtime
		return haxeon.platform.core.Runtime.startHeadless(options);

	/** Starts NativeKit, configured by `options` and by the runtime's own launch arguments (`ownsArgument`). */
	public static function start(?options:RuntimeOptions):Runtime
		return startNative((options ?? RuntimeOptions()).nativeValue());

	/** Opens a window. */
	public function createWindow(options:WindowOptions):Window
		return createWindowNative(options.nativeValue());

	/** Starts NativeKit from a generated init record, which the runtime's own launch arguments override. */
	public static function startNative(?options:InitOptions):Runtime {
		var launched = haxeon.platform.core.Runtime.launchArguments();
		var configured = options;
		if (configured == null) {
			configured = InitOptions();
			configured.set_api_version(NativeKit.nk_api_version());
		}
		var renderThread = renderThreadArgument(launched);
		if (renderThread != null) configured.render_thread = renderThread;
		haxeon.platform.core.Runtime.initialize(configured);
		return Runtime(launched);
	}

	/** Opens a window from a generated options record. */
	public function createWindowNative(options:NativeWindowOptions):Window {
		ensureLive();
		var window = Window(NativeKitWindow.nk_window_create_checked(options), events);
		window.attachOwner(owned.register(window.dispose));
		return window;
	}

	/** Owns the app until it quits. On web, the browser drives the registered app. */
	public static function launch(create:(Runtime) -> App, ?options:RuntimeOptions):Void {
		#if wasm
		BrowserHost.requireIdle();
		BrowserHost.attach(openApp(create, options));
		#else
		openApp(create, options).run();
		#end
	}

	/** Opens a managed app for a host that supplies the individual ticks. */
	public static function openApp(create:(Runtime) -> App, ?options:RuntimeOptions):AppLaunch {
		if (create == null)
			throw BindingError.invalidArgument("Runtime.openApp", "An application factory is required");
		var runtime = start(options);
		var app:Null<App> = null;
		var opened = false;
		defer if (!opened) {
			defer runtime.dispose();
			app?.dispose();
		}
		var frameLimit = FrameLimit.fromArguments(runtime.launched);
		runtime.frameLimit = frameLimit;
		app = create(runtime);
		var surface = runtime.drivingSurface;
		if (app == null || surface == null) {
			throw BindingError.invalidArgument("Runtime.launch",
				"The application must register a frame-driving surface");
		}
		var launch = AppLaunch(runtime, app,
			AppLoop(runtime.events, surface, app, runtime.frameRecorder, runtime.pollWork,
			runtime.presentationLimit ?? FrameLimit(frameLimit)));
		opened = true;
		return launch;
	}

	/**
	 * Registers the surface that schedules application frames. Other windows can own their own surfaces.
	 * Optional poll work runs after native events and returns the longest the desktop loop may wait for the next, in seconds
	 * (`Math.POSITIVE_INFINITY` for no limit of its own).
	 * A custom limit lets hosts restrict which presentations count toward a capture.
	 */
	public function drive(surface:Surface, ?recorder:FrameRecorder, ?poll:() -> Float, ?limit:FrameLimit):Void {
		ensureLive();
		if (surface == null || !surface.usesEventPump(events) || drivingSurface != null)
			throw BindingError.invalidArgument("Runtime.drive", "An unused frame driver from this runtime is required");
		drivingSurface = surface;
		frameRecorder = recorder;
		pollWork = poll;
		presentationLimit = limit;
	}
}
