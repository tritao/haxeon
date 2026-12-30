package haxeon.ui.host;

import haxeon.gpu.SurfaceOptions;
import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitException;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.app.App;
import haxeon.platform.app.AppLaunch;
import haxeon.platform.app.PlatformClock;
import haxeon.platform.app.Runtime;
import haxeon.platform.app.RuntimeOptions;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.resource.Resource;
import haxeon.platform.window.FrameLimit;
import haxeon.platform.window.FrameTick;
import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrame;
import haxeon.platform.window.WindowOptions;
import haxeon.ui.FontCollection;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiDiagnostics;
import haxeon.ui.core.View;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.host.UiHostError.UiHostStage;
import haxeon.ui.host.UiHostOptions;
import haxeon.ui.host.UiHostRuntime;
import haxeon.ui.host.UiHostRuntime.UiHostLifecycle;
import haxeon.ui.host.ViewApplication;
import haxeon.ui.theme.Theme;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.ResourceFlags;
import nativekit.ffi.NativeKitTypes.ResourceValue;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import nativekit.ffi.NativeKitWindow;
import nativekit.ffi.NativeKitWindowTypes.SurfaceFrameMode;
import nativekit.ffi.NativeKitWindowTypes.WindowFlags;
import std.async.Future;
import std.bytes.Bytes;

#if !wasm
import haxeon.ui.host.DesktopWindowSetup.EventRecording;
import std.io.Stdio;
import std.process.Environment;
#end

/** Runs a UI application on the current platform: in a desktop window, or in the browser page on Wasm. */
class UiHost {
	/**
	 * Opens a window with `options`, makes the application with `create` once the window and its fonts are ready, and
	 * renders it until it quits. The factory gets the desktop context, with the window and surface native dialogs name.
	 * On the desktop it returns when the application has quit; in a browser, once the page drives it. A desktop host
	 * also reads its flags from the command line (`HostDiagnostics.withArguments`) and throws for one it cannot apply. A
	 * failure of the application is a `UiHostError`, given to `options.onError` and then thrown.
	 */
	public static function run(escaping create:(DesktopUiHostContext) -> UiApplication, options:UiHostOptions):Void {
		var runtimeOptions = configure(create, options);
		Runtime.launch(runtime -> HostedUiApp(runtime, options, create), runtimeOptions);
	}

	/**
	 * Runs one view function as an application titled `title`, as `run` runs a `UiApplication`:
	 *
	 *     final count = Signal(0);
	 *     UiHost.runView("Counter", ui -> Button('Clicked ${count.value} times', null, () -> count.value++));
	 *
	 * The window is filled with the theme's surface color under the view, and `build` runs again when observed state it
	 * read changes (`ViewApplication`). `title` replaces the title of `options`.
	 */
	public static function runView(title:String, escaping build:(UiContext) -> View, ?options:UiHostOptions,
			?theme:Theme):Void {
		var settings = options ?? UiHostOptions();
		settings.title = title;
		run(host -> ViewApplication(host, build, theme), settings);
	}

	/** Opens a UI application for a desktop runner that supplies ticks, such as live mode. */
	public static function open(escaping create:(DesktopUiHostContext) -> UiApplication,
			options:UiHostOptions):AppLaunch {
		var runtimeOptions = configure(create, options);
		return Runtime.openApp(runtime -> HostedUiApp(runtime, options, create), runtimeOptions);
	}

	static function configure(create:(DesktopUiHostContext) -> UiApplication, options:UiHostOptions):RuntimeOptions {
		if (options == null || create == null)
			throw BindingError.invalidArgument("UiHost.run", "UI options and an application factory are required");
		options.validate();
		var runtimeOptions = RuntimeOptions {
			applicationId = options.applicationId,
			applicationName = options.title,
			eventQueueCapacity = options.eventQueueCapacity
		};
		return runtimeOptions;
	}
}

/** Adapts a UI application to the platform's acquired-frame loop. */
internal class HostedUiApp implements App implements std.Disposable {
	final options:UiHostOptions;
	final create:(DesktopUiHostContext) -> UiApplication;
	final surface:Surface;
	/** What `surface` was last told of `UiHostContext.overlapFrames`. */
	var overlappingFrames = false;
	final fonts:FontCollection;
	final context:DesktopUiHostContext;
	final ui:UiHostRuntime;
	var resize:Null<EventSubscription> = null;
	/** The font loads in flight, stopped when the host is disposed. */
	final loads:Array<Future<Result<Bytes, NativeKitError>>> = [];
	final loaded:Array<Null<Bytes>> = [];
	var remaining = 0;
	var readyToStart = false;
	var logicalWidth:Int;
	var logicalHeight:Int;
	var animationAt = -1.0;
	var caretAt = -1.0;
	#if !wasm
	var recorder:DesktopFrameRecorder;
	var script:Null<ScriptedInput> = null;
	var capturePending = false;
	var contentReady = false;
	var frameLimit:Null<FrameLimit>;
	var captureToken:Null<Int64>;
	var captureSubscription:Null<EventSubscription> = null;
	var traceSubscription:Null<EventSubscription> = null;
	var frameGc:FrameGcScheduler;
	final diagnostics = UiDiagnostics.parse(Environment.variable);
	var hostDiagnostics:HostDiagnostics;
	var windowSetup:DesktopWindowSetup;
	var windowEvents:Null<EventSubscription>;
	var recording:Null<EventRecording>;
	#end

	public function new(runtime:Runtime, options:UiHostOptions,
			escaping create:(DesktopUiHostContext) -> UiApplication) {
		this.options = options;
		this.create = create;
		logicalWidth = options.width;
		logicalHeight = options.height;
		var windowOptions = WindowOptions(options.width, options.height) {
			title = options.title,
			flags = WindowFlags.Resizable
		};
		#if !wasm
		hostDiagnostics = switch options.diagnostics.withArguments(runtime.arguments) {
			case Ok(applied): applied;
			case Err(InvalidValue(option, value, expected)):
				throw Exception('$option takes $expected, not "$value"');
			case Err(Requires(option, required)): throw Exception('$option needs $required');
			case Err(error): throw Exception('Invalid host argument: $error');
		};
		windowSetup = DesktopWindowSetup(options);
		logicalWidth = windowSetup.width();
		logicalHeight = windowSetup.height();
		windowOptions = WindowOptions(logicalWidth, logicalHeight);
		windowOptions.title = options.title;
		windowOptions.flags = windowSetup.flags();
		#end
		var window = runtime.createWindow(windowOptions);
		surface = window.createSurface(SurfaceOptions.forGpu(logicalWidth, logicalHeight));
		surface.setFrameMode(SurfaceFrameMode.OnDemand);
		fonts = FontCollection.create();
		try {
			fonts.addDefaultFonts();
		} catch (e:Exception) {
			fonts.dispose();
			surface.dispose();
			throw e;
		}
		context = DesktopUiHostContext(runtime, fonts, window, surface.nativeHandle(),
			() -> ui.stop(), surface.requestFrame);
		#if !wasm
		ui = UiHostRuntime(context, window.nativeHandle(), surface.nativeHandle(), logicalWidth,
			logicalHeight, windowSetup.applySizeLimits);
		#else
		ui = UiHostRuntime(context, window.nativeHandle(), surface.nativeHandle(), logicalWidth,
			logicalHeight);
		#end
		#if !wasm
		frameGc = FrameGcScheduler.fromSettings(hostDiagnostics.frameCollection, Environment.variable,
			options.collectorMode);
		recorder = DesktopFrameRecorder(hostDiagnostics);
		#end
		var initialized = false;
		defer if (!initialized) dispose();

		#if wasm
		var assets = options.fonts;
		if (assets != null && assets.length > 0) {
			ui.transition(UiHostLifecycle.LoadingResources);
			remaining = assets.length;
			// The loads finish in any order and each keeps its bytes at its own index.
			loaded.resize(assets.length);
			for (i in 0...assets.length)
				loadFont(runtime, assets, i);
		}
		#end

		#if !wasm
		windowSetup.apply(context.window, context);
		windowEvents = runtime.events.listen(event -> windowSetup.observe(event, context));
		recording = EventRecording.start(hostDiagnostics, logicalWidth, logicalHeight, runtime.events);
		// A capture counts only the frames the recorder can write.
		frameLimit = FrameLimit(frameCount(hostDiagnostics.capture, runtime.frameLimit),
			recorder.enabled ? () -> contentReady : null);
		traceSubscription = recorder.attach(runtime.events, context.window);
		var inputScript = hostDiagnostics.inputScriptPath;
		if (inputScript != null)
			script = ScriptedInput(inputScript);
		captureSubscription = surface.onFrameComplete((token, outcome) -> {
			if (captureToken == token) {
				captureToken = null;
				capturePending = outcome.isOk();
			}
		});
		#end
		window.onClose(context.requestClose);
		resize = surface.onResize((width, height, _, _) -> {
			if (width > 0 && height > 0) {
				logicalWidth = width;
				logicalHeight = height;
				surface.requestFrame();
			}
		});
		#if !wasm
		runtime.drive(surface, null, poll, frameLimit);
		#else
		runtime.drive(surface, null, poll);
		#end
		initialized = true;
	}

	public function ready():Void {
		var size = NativeKitWindow.nk_window_get_size(context.window);
		if (size.status == NativeResult.Ok && size.out_width > 0 && size.out_height > 0) {
			logicalWidth = size.out_width;
			logicalHeight = size.out_height;
		}
		readyToStart = true;
		startApplication();
	}

	function startApplication():Void {
		if (!readyToStart || remaining != 0 || !ui.isActive() || ui.state == UiHostLifecycle.Running)
			return;
		// The runtime makes the application with the context it was made with, this host's desktop one.
		final make = create, desktop = context;
		ui.start(_ -> make(desktop), true);
		var app = ui.app();
		if (app != null) {
			app.context().coalesceScrollAccessibility = true;
			#if !wasm
			app.context().diagnose(diagnostics);
			windowSetup.show();
			#end
		}
		surface.requestFrame();
	}

	public function frame(tick:FrameTick, acquired:SurfaceFrame):Void {
		if (ui.state != UiHostLifecycle.Running) return;
		var size = NativeKitWindow.nk_window_get_size(context.window);
		if (size.status == NativeResult.Ok && size.out_width > 0 && size.out_height > 0) {
			logicalWidth = size.out_width;
			logicalHeight = size.out_height;
		}
		if (tick.width <= 0 || tick.height <= 0 || logicalWidth <= 0 || logicalHeight <= 0) return;
		ui.setScale(tick.width / logicalWidth);
		ui.resize(logicalWidth, logicalHeight, tick.width, tick.height);
		ui.setSurfaceReady(true);
		var now = PlatformClock.now();
		#if !wasm
		recorder.begin(surface, tick.timeSeconds, 0, -1, -1, 0);
		ui.measureFrameTimings = recorder.enabled;
		var rendered = false;
		var skippedFrameRequest = false;
		{
			frameGc.beginFrame();
			defer frameGc.endFrame();
			// The frame reads the animations' wait below, so one that starts by waiting needs no frame request.
			var app = ui.app();
			var animations = app?.context()?.animations;
			animations?.beginHostWaitScope();
			defer if (animations != null) skippedFrameRequest = animations.endHostWaitScope();
			rendered = ui.render(tick.timeSeconds, false, acquired);
			recorder.submitted(rendered);
		}
		recorder.endRender();
		#else
		var rendered = ui.render(tick.timeSeconds, false, acquired);
		#end
		if (context.overlapFrames != overlappingFrames) {
			overlappingFrames = context.overlapFrames;
			surface.setFrameOverlap(overlappingFrames);
		}
		if (!rendered) {
			#if !wasm
			// The wait is read only after a rendered frame: ask for the frame an animation tracked during this one skipped.
			if (skippedFrameRequest && ui.state == UiHostLifecycle.Running) surface.requestFrame();
			#end
			return;
		}
		var onFrameRendered = options.onFrameRendered;
		if (onFrameRendered != null) onFrameRendered();
		var renderedApp = ui.app();
		var appContext = renderedApp?.context();
		if (appContext != null) {
			var animationWait = appContext.animationWaitSeconds();
			animationAt = animationWait < 0 ? -1.0 : now + animationWait;
			caretAt = appContext.textInput.takeCaretFrameAt();
		}
		#if !wasm
		var ready = options.contentReady;
		contentReady = ready == null || ready();
		if (contentReady) {
			recorder.contentReady();
			var activeScript = script;
			activeScript?.start(now);
		}
		recorder.finishFrame(ui, false, recorder.finishedAt());
		if (recorder.elapsed() && (script == null || script.complete))
			captureToken = acquired.token();
		#end
		if (appContext != null && appContext.needsAnimationFrame) {
			surface.requestFrame();
		}
		// The application's own clock, such as a running simulation, changes what it shows without input.
		else {
			var continuous = options.continuousFrames;
			if (continuous != null && continuous()) surface.requestFrame();
		}
	}

	public function afterFrame():Void {}

	function poll():Float {
		var onPoll = context.onPoll;
		if (onPoll != null && ui.isActive()) {
			try onPoll() catch (error:Exception) ui.fail(UiHostStage.Frame, error);
		}
		var now = PlatformClock.now();
		#if !wasm
		if (capturePending) {
			capturePending = false;
			if (recorder.enabled) recorder.write(context.window, ui);
			ui.stop();
			return Math.POSITIVE_INFINITY;
		}
		var nextInput:Null<Float> = null;
		var activeScript = script;
		if (activeScript != null) {
			while (activeScript.tick(now, context.events, context.window, null, null, null, context.handleBack)) {}
			nextInput = activeScript.secondsUntilNext(now);
		}
		if (recorder.elapsed() && (script == null || script.complete)) surface.requestFrame();
		#else
		var nextInput:Null<Float> = null;
		#end
		var frameDue = false;
		if (animationAt >= 0.0 && now >= animationAt) {
			animationAt = -1.0;
			frameDue = true;
		}
		if (caretAt >= 0.0 && now >= caretAt) {
			caretAt = -1.0;
			frameDue = true;
		}
		if (frameDue) surface.requestFrame();
		var nextFrame = animationAt >= 0.0 && caretAt >= 0.0 ? animationAt.min(caretAt)
			: animationAt.max(caretAt);
		var interval = context.pollIntervalSeconds;
		var wake = onPoll == null ? Math.POSITIVE_INFINITY : (interval > 0.0 ? interval : 1.0 / options.targetFps);
		if (nextInput != null) wake = wake.min(nextInput);
		if (nextFrame >= 0.0) wake = wake.min((nextFrame - now).max(0.0));
		var currentApp = ui.app();
		var appContext = currentApp?.context();
		if (appContext != null) {
			appContext.flushDeferredAccessibility(now);
			var axAt = appContext.nextAccessibilityFlushAt();
			if (axAt >= 0.0) wake = wake.min((axAt - now).max(0.0));
		}
		#if !wasm
		// Keep the desktop loop's idle housekeeping cadence.
		if (onPoll == null) wake = wake.min(0.1);
		if (captureToken == null && (script == null || script.complete))
			wake = wake.min(recorder.remainingCaptureSeconds());
		if (nextFrame < 0.0 && nextInput == null && (frameLimit == null || !frameLimit.needsFrames())) frameGc.idle();
		#end
		return wake;
	}

	#if !wasm
	/** The frames the runner renders: `--frames` (`frames`, 0 for no limit), or a capture's own count. */
	static function frameCount(capture:Null<Capture>, frames:Int):Int {
		if (capture == null) return frames;
		return switch capture.trigger {
			case Frames(count): frames > 0 ? frames : count;
			case After(_) if (frames > 0): throw Exception("A timed capture cannot also use --frames");
			case After(_): 0;
		}
	}
	#end

	public function shouldQuit():Bool {
		var error = ui.error;
		if (error != null) {
			#if !wasm
			var trace = recording;
			trace?.failure(error, ui.app());
			#end
			var notify = options.onError;
			defer {
				if (notify != null) {
					notify(error);
				}
				#if !wasm
				else {
					var stderr = Stdio.stderr();
					_ = stderr.writeText('UiHostError (${error.stage}): ${error.details()}\n');
					_ = stderr.flush();
				}
				if (ui.cleanupErrors.length > 0) {
					var stderr = Stdio.stderr();
					for (cleanup in ui.cleanupErrors)
						_ = stderr.writeText('UiHostError cleanup (${cleanup.stage}): ${cleanup.details()}\n');
					_ = stderr.flush();
				}
				#end
			}
			throw error;
		}
		return !ui.isActive();
	}

	#if wasm
	/** Loads font `index` of `assets`, starting the application once the last one has loaded. */
	function loadFont(runtime:Runtime, assets:Array<UiFontAsset>, index:Int):Void {
		var asset = assets[index];
		var load = runtime.events.requests.loadResource(Resource(asset.uri, "font/ttf", asset.name));
		loads.push(load);
		load.onComplete(function(outcome) switch outcome {
			case Success(Ok(data)) if (data.length > 0):
				loaded[index] = data;
				remaining--;
				if (remaining == 0) {
					for (i in 0...assets.length) {
						var bytes = loaded[i];
						if (bytes != null) fonts.addData(assets[i].name, bytes, assets[i].family);
					}
					startApplication();
				}
			case Success(Ok(_)):
				ui.fail(UiHostStage.FontLoad,
					NativeKitException(InvalidData('${asset.uri} is empty'), "UiHost.loadFont", 0));
			case Success(Err(error)):
				ui.fail(UiHostStage.FontLoad, NativeKitException(error, "UiHost.loadFont", 0));
			case Failed(error):
				ui.fail(UiHostStage.FontLoad, error);
			case Cancelled | Stopped:
		});
	}
	#end

	var disposed = false;

	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		// Last, after the renderer and the input that use it; the runtime then disposes of the window.
		defer surface.dispose();
		defer fonts.dispose();
		defer if (ui != null) {
			var hadError = ui.error != null;
			ui.dispose();
			#if !wasm
			if (!hadError && ui.cleanupErrors.length > 0) {
				var stderr = Stdio.stderr();
				for (cleanup in ui.cleanupErrors)
					_ = stderr.writeText('UiHostError cleanup (${cleanup.stage}): ${cleanup.details()}\n');
				_ = stderr.flush();
			}
			#end
		}
		defer for (load in loads)
			load.cancel();
		defer resize?.dispose();
		#if !wasm
		defer captureSubscription?.dispose();
		defer traceSubscription?.dispose();
		defer windowEvents?.dispose();
		defer recording?.stop(ui != null && ui.error != null ? 1 : 0);
		if (recorder != null) {
			defer recorder.stopCensus();
			if (recorder.enabled && frameLimit != null && frameLimit.reached) recorder.write(context.window, ui);
		}
		#end
	}
}
