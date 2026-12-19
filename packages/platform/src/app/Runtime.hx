package haxeon.platform.app;

import haxeon.platform.BindingError;
import haxeon.platform.BrowserHost;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistry;
import haxeon.platform.window.FrameLimit;
import haxeon.platform.window.FrameRecorder;
import haxeon.platform.window.Surface;
import haxeon.platform.window.Window;
import haxeon.platform.window.WindowOptions;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.InitOptions;
import nativekit.ffi.NativeKitTypes.RenderThread;
import nativekit.ffi.NativeKitTypes.WindowOptions as NativeWindowOptions;
#if !wasm
import std.process.Environment;
#end

/** Owns one initialized NativeKit generation and all windows created through it. */
class Runtime implements Disposable {
	final windows = new DisposalRegistry();

	/** The event pump every window and request reports to. */
	public final events:EventPump;
	var disposed:Bool = false;
	var disposing:Bool = false;

	var drivingSurface:Null<Surface>;
	var frameRecorder:Null<FrameRecorder>;
	var presentationLimit:Null<FrameLimit>;
	var pollWork:Null<Void->Float>;

	/** Requested diagnostic frame count, or zero when no limit was supplied. */
	public var frameLimit(default, null):Int = 0;

	/**
	 * What the app was launched with, on every target, less the runtime's own (`ownsArgument`): the process's arguments
	 * on desktop; on the web, the ones the page gives the host, which `HaxeonWasmHost.mountApp` makes from the page's
	 * query (`?name=value` is `--name=value`). An app takes its switches here, never from the process's environment,
	 * which the web does not have.
	 */
	public final arguments:Array<String>;

	/** Every launch argument, the runtime's own included. */
	final launched:Array<String>;

	private function new(launched:Array<String>) {
		events = new EventPump();
		this.launched = launched;
		arguments = [for (argument in launched) if (!ownsArgument(argument)) argument];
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
			chosen = switch argument.substr(RENDER_THREAD.length) {
				case "ui": RenderThread.Ui;
				case "dedicated": RenderThread.Dedicated;
				case "default": RenderThread.Default;
				case value: throw BindingError.invalidArgument("Runtime.start",
					'Unknown --render-thread "$value"; expected ui, dedicated or default');
			};
		}
		return chosen;
	}

	static function launchArguments():Array<String> {
		#if wasmgc
		// The host's arguments are strings in linear memory, which a Wasm GC program does not have.
		return [];
		#elseif wasm
		return [for (index in 0...runtime.wasm.HaxeonHost.argument_count()) runtime.wasm.HaxeonHost.argument(index)];
		#else
		return Environment.arguments();
		#end
	}

	/** Starts NativeKit, configured by `options` and by the runtime's own launch arguments (`ownsArgument`). */
	public static function start(?options:RuntimeOptions):Runtime
		return startNative((options ?? new RuntimeOptions()).nativeValue());

	/** Opens a window. */
	public function createWindow(options:WindowOptions):Window
		return createWindowNative(options.nativeValue());

	/** Starts NativeKit from a generated init record, which the runtime's own launch arguments override. */
	public static function startNative(?options:InitOptions):Runtime {
		var launched = launchArguments();
		var configured = options;
		if (configured == null) {
			configured = new InitOptions();
			configured.set_api_version(NativeKit.nk_api_version());
		}
		var renderThread = renderThreadArgument(launched);
		if (renderThread != null) configured.render_thread = renderThread;
		NativeKit.nk_init_checked(configured);
		std.profile.ProfileNativeTrace.install("nativekit");
		return new Runtime(launched);
	}

	/** Opens a window from a generated options record. */
	public function createWindowNative(options:NativeWindowOptions):Window {
		ensureLive();
		var owned = NativeKit.nk_window_create_checked(options);
		var window = new Window(owned, events);
		window.attachOwner(windows.register(window.dispose));
		return window;
	}

	/** Owns the app until it quits. On web, the browser drives the registered app. */
	public static function launch(create:Runtime->App, ?options:RuntimeOptions):Void {
		#if wasm
		BrowserHost.requireIdle();
		BrowserHost.attach(openApp(create, options));
		#else
		openApp(create, options).run();
		#end
	}

	/** Opens a managed app for a host that supplies the individual ticks. */
	public static function openApp(create:Runtime->App, ?options:RuntimeOptions):AppLaunch {
		if (create == null)
			throw BindingError.invalidArgument("Runtime.openApp", "An application factory is required");
		var runtime = start(options);
		var app:Null<App> = null;
		var opened = false;
		defer if (!opened) {
			defer runtime.dispose();
			if (app != null) app.dispose();
		}
		var frameLimit = FrameLimit.fromArguments(runtime.launched);
		runtime.frameLimit = frameLimit;
		app = create(runtime);
		var surface = runtime.drivingSurface;
		if (app == null || surface == null)
			throw BindingError.invalidArgument("Runtime.launch",
				"The application must register a frame-driving surface");
		var launch = new AppLaunch(runtime, app,
			new AppLoop(runtime.events, surface, app, runtime.frameRecorder, runtime.pollWork,
			runtime.presentationLimit ?? new FrameLimit(frameLimit)));
		opened = true;
		return launch;
	}

	/**
	 * Registers the surface that schedules application frames. Other windows can own their own surfaces.
	 * Optional poll work runs after native events and returns the longest the desktop loop may wait for the next, in seconds
	 * (`Math.POSITIVE_INFINITY` for no limit of its own).
	 * A custom limit lets hosts restrict which presentations count toward a capture.
	 */
	public function drive(surface:Surface, ?recorder:FrameRecorder, ?poll:Void->Float, ?limit:FrameLimit):Void {
		ensureLive();
		if (surface == null || !surface.usesEventPump(events) || drivingSurface != null)
			throw BindingError.invalidArgument("Runtime.drive", "An unused frame driver from this runtime is required");
		drivingSurface = surface;
		frameRecorder = recorder;
		pollWork = poll;
		presentationLimit = limit;
	}

	/** Destroys owned children, then ends the NativeKit generation. */
	public function dispose():Void {
		if (disposed || disposing)
			return;
		disposing = true;
		try {
			windows.releaseAll();
			NativeKit.nk_shutdown();
		} catch (error:Exception) {
			disposing = false;
			throw error;
		}
		disposing = false;
		disposed = true;
		events.runtimeShutdown();
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	function ensureLive():Void {
		if (disposed || disposing)
			throw BindingError.disposed("Runtime.ensureLive", "NativeKit runtime has been disposed");
	}
}
