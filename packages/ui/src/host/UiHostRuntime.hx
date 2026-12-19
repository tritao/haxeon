package haxeon.ui.host;

import haxeon.platform.app.PlatformClock;
import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrame;
import haxeon.ui.Renderer;
import haxeon.ui.UiResult.UiException;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.host.UiApplication;
import haxeon.ui.host.UiHostError.UiHostStage;
import haxeon.ui.host.UiSurfaceBinding;
import haxeon.ui.style.Density;
import nativekit.ffi.NativeKitTypes;
import std.profile.ProfileCounter;
import std.profile.ProfileRecording;
import std.profile.ProfileSpan;

/**
 * A hosted application's lifetime, input, frames and disposal, apart from the platform's loop (`HostedUiApp`), so it
 * runs without a window in tests.
 */
internal class UiHostRuntime implements Disposable {
	/** Where the application is in its lifetime. */
	public var state(default, null):UiHostLifecycle = UiHostLifecycle.Starting;

	/** The first failure, kept once the application failed. */
	public var error(default, null):Null<UiHostError> = null;

	/** Failures while releasing what the application held, after a stop or a failure. */
	public final cleanupErrors:Array<UiHostError> = [];
	public var logicalWidth(get, never):Float;
	public var logicalHeight(get, never):Float;
	public var framebufferWidth(get, never):Int;
	public var framebufferHeight(get, never):Int;
	public var scale(get, never):Float;
	public var rendered(default, null):Int = 0;
	public var lastPrepareSeconds(default, null):Float = 0.0;
	public var lastApplicationSubmitSeconds(default, null):Float = 0.0;
	public var lastContextRenderSeconds(default, null):Float = 0.0;
	public var lastPrepareAllocatedBytes(default, null):Float = 0.0;
	public var lastSubmitAllocatedBytes(default, null):Float = 0.0;
	public var lastFrameAllocatedBytes(default, null):Float = 0.0;

	/** The allocations the last frame made, as `lastFrameAllocatedBytes` counts its bytes. */
	public var lastFrameAllocations(default, null):Float = 0.0;
	/**
	 * Whether a capture records the frames: only then, or while a profile records, are the allocation counts above
	 * read, as each read walks the collector's allocation buffers.
	 */
	public var measureFrameTimings:Bool = false;
	public var lastPaintSeconds(default, null):Float = 0.0;
	/** The most recent skipped frame; cleared by the next successful render. */
	public var lastRenderResourceError(default, null):Null<String> = null;
	public var surfaceReady(get, never):Bool;

	final window:WindowHandle;
	final surface:SurfaceHandle;
	final context:UiHostContext;
	var application:Null<UiApplication> = null;
	var binding:Null<UiSurfaceBinding> = null;
	var nativeSurface:Null<Surface> = null;
	var renderer:Null<Renderer> = null;
	var frame:Null<UiSurfaceFrame> = null;
	final frameState:UiHostFrameState;
	final zoomChanged:Null<Float->Void>;
	var disposed:Bool = false;
	var started:Bool = false;
	var callbackDepth:Int = 0;
	var disposeRequested:Bool = false;
	internal var onDisposed:Null<Void->Void> = null;

	public function new(context:UiHostContext, window:WindowHandle, surface:SurfaceHandle, width:Int, height:Int,
			?zoomChanged:Float->Void) {
		this.context = context;
		this.window = window;
		this.surface = surface;
		this.zoomChanged = zoomChanged;
		frameState = new UiHostFrameState(width, height);
		context.onZoomChanged = applyZoom;
		frameState.setZoom(context.zoom);
	}

	function get_logicalWidth():Float return frameState.logicalWidth;
	function get_logicalHeight():Float return frameState.logicalHeight;
	function get_framebufferWidth():Int return frameState.framebufferWidth;
	function get_framebufferHeight():Int return frameState.framebufferHeight;
	function get_scale():Float return frameState.scale;
	function get_surfaceReady():Bool return frameState.surfaceAvailable;

	public function start(create:UiHostContext->UiApplication, redrawOnInput:Bool = false):Void {
		if (started || disposed || state == UiHostLifecycle.Failed || state == UiHostLifecycle.Stopping
			|| state == UiHostLifecycle.Stopped) {
			fail(UiHostStage.ApplicationStart,
				new Exception("UI host runtime cannot be started more than once or after termination"));
			return;
		}
		started = true;
		callbackDepth++;
		try {
			var created = create(context);
			if (created == null) throw new Exception("UI application factory returned null");
			if (disposeRequested || state != UiHostLifecycle.Starting
				&& state != UiHostLifecycle.LoadingResources) {
				try created.dispose() catch (error:Exception) cleanupFailed(UiHostStage.ApplicationDispose,
					error);
			} else {
				application = created;
				var made = Renderer.create();
				renderer = made;
				context.setRenderer(made);
				var target = Surface.borrowNativeHandle(surface);
				nativeSurface = target;
				frame = new UiSurfaceFrame(target, frameState.framebufferWidth, frameState.framebufferHeight);
				created.context().density = context.touchPrimary ? Density.Touch : Density.Pointer;
				binding = UiSurfaceBinding.attachNative(created.context(), window, target, context.events,
					context.requestFrame, redrawOnInput);
				binding.setCoordinateScale(context.zoom);
				// The platform's accessibility tree follows each submitted frame once it has the surface.
				#if !wasm
				if (context.supports(Capabilities.Accessibility)) created.context().updateAccessibility(target);
				#end
				transition(UiHostLifecycle.Running);
			}
		} catch (error:Exception) {
			fail(UiHostStage.ApplicationStart, error);
		}
		callbackDepth--;
		if (callbackDepth == 0 && disposeRequested) disposeNow();
	}

	public function resize(width:Float, height:Float, framebufferWidth:Int,
			framebufferHeight:Int):Void {
		frameState.resize(width, height, framebufferWidth, framebufferHeight);
	}

	public function setScale(value:Float):Void frameState.setScale(value);

	function applyZoom(value:Float):Void {
		if (zoomChanged != null) zoomChanged(value);
		frameState.setZoom(value);
		if (binding != null) binding.setCoordinateScale(value);
	}
	public function setSurfaceReady(value:Bool):Void frameState.setSurfaceAvailable(value);

	/** Renders at most once for the adapter's scheduling callback. */
	public function render(timeSeconds:Float, repaintOnly:Bool = false, ?acquired:SurfaceFrame):Bool {
		lastRenderResourceError = null;
		var frame = this.frame;
		var rawApp = application;
		var rawRenderer = renderer;
		var rawFrame = frame;
		if (disposed || state != UiHostLifecycle.Running || !frameState.canRender() || rawApp == null
			|| rawRenderer == null || rawFrame == null)
			return false;
		final app:UiApplication = rawApp;
		final activeRenderer:Renderer = rawRenderer;
		final activeFrame = rawFrame;
		var measuring = measureFrameTimings || ProfileRecording.recording();
		var allocatedAt = measuring ? AllocationProbe.now() : 0.0;
		var allocationsAt = measuring ? AllocationProbe.allocations() : 0.0;
		try {
			callbackDepth++;
			var appAnimations = app.context().animations;
			// Include a whole animation wait only when the frame ends one that was already waiting before this frame.
			var animationWait = appAnimations.beginHostFrame();
			defer appAnimations.endHostFrame();
			var delta = frameState.nextDelta(timeSeconds, animationWait >= 0.0 ? animationWait + 0.1 : 0.1);
			activeFrame.configure(frameState.layoutWidth, frameState.layoutHeight, framebufferWidth, framebufferHeight,
				frameState.renderScale, delta);
			var custom:Null<UiFrameApplication> = acquired != null && (app is UiFrameApplication)
				? cast app : null;
			app.context().measureFrameTimings = measuring;
			var phaseStarted = measuring ? PlatformClock.now() : 0.0;
			var phaseAllocated = measuring ? AllocationProbe.now() : 0.0;
			var submitted = custom != null && acquired != null
				&& custom.submitFrame(acquired, activeFrame.dimensions, timeSeconds);
			if (submitted) {
				lastPrepareSeconds = 0.0;
				lastPrepareAllocatedBytes = 0.0;
				lastApplicationSubmitSeconds = 0.0;
				lastSubmitAllocatedBytes = 0.0;
			} else {
				{
					ProfileSpan.begin("ui.prepare");
					defer ProfileSpan.end("ui.prepare");
					context.setGpuRenderer(activeFrame.prepare(activeRenderer));
				}
				lastPrepareSeconds = measuring ? PlatformClock.now() - phaseStarted : 0.0;
				lastPrepareAllocatedBytes = measuring ? AllocationProbe.now() - phaseAllocated : 0.0;
				phaseStarted = measuring ? PlatformClock.now() : 0.0;
				phaseAllocated = measuring ? AllocationProbe.now() : 0.0;
				context.repaintOnly = repaintOnly;
				app.context().buildContext.environment.pixelDensity = frameState.renderScale;
				{
					ProfileSpan.begin("ui.submit");
					defer ProfileSpan.end("ui.submit");
					app.submit(activeFrame.layout);
				}
				lastApplicationSubmitSeconds = measuring ? PlatformClock.now() - phaseStarted : 0.0;
				lastSubmitAllocatedBytes = measuring ? AllocationProbe.now() - phaseAllocated : 0.0;
				context.repaintOnly = false;
				if (state != UiHostLifecycle.Running || disposeRequested) {
					callbackDepth--;
					if (callbackDepth == 0 && disposeRequested) disposeNow();
					return false;
				}
				phaseStarted = measuring ? PlatformClock.now() : 0.0;
				{
					ProfileSpan.begin("ui.render");
					defer ProfileSpan.end("ui.render");
					activeFrame.render(app.context(), activeRenderer, context.frameSteps, acquired);
				}
			}
			lastContextRenderSeconds = measuring ? PlatformClock.now() - phaseStarted : 0.0;
			lastPaintSeconds = lastContextRenderSeconds;
			lastFrameAllocatedBytes = measuring ? AllocationProbe.now() - allocatedAt : 0.0;
			lastFrameAllocations = measuring ? AllocationProbe.allocations() - allocationsAt : 0.0;
			if (measuring) ProfileCounter.set("ui.frame.allocated_bytes", lastFrameAllocatedBytes);
			// GPU time per frame, measured only while a capture records: it costs a GPU query per frame.
			var recording = ProfileRecording.recording();
			var timedRenderer = renderer;
			if (!submitted && timedRenderer != null) {
				timedRenderer.setGpuFrameTiming(recording);
				if (recording && timedRenderer.pollGpuFrameTime())
					ProfileCounter.set("ui.frame.gpu_ns", timedRenderer.gpuFrameNanoseconds);
				if (recording) {
					// Cumulative: a capture reads the difference, and the reasons add up to the compiles.
					var reuse = app.context().planReuse();
					ProfileCounter.set("ui.plan.compiles", reuse.compiles);
					ProfileCounter.set("ui.plan.reuses", reuse.reuses);
					ProfileCounter.set("ui.plan.miss.epoch", reuse.missEpoch);
					ProfileCounter.set("ui.plan.miss.frame", reuse.missFrame);
					ProfileCounter.set("ui.plan.miss.lists", reuse.missLists);
					ProfileCounter.set("ui.plan.miss.dependencies", reuse.missDependencies);
					ProfileCounter.set("ui.plan.miss.atlas", reuse.missAtlas);
					ProfileCounter.set("ui.plan.miss.unsettled", reuse.missUnsettled);
				}
			}
			lastRenderResourceError = null;
			rendered++;
			callbackDepth--;
			if (callbackDepth == 0 && disposeRequested) disposeNow();
			return true;
		} catch (error:Exception) {
			context.repaintOnly = false;
			if (callbackDepth > 0) callbackDepth--;
			if (error is UiException) {
				var uiError:UiException = cast error;
				if (uiError.failure == ResourceLimit) {
					lastRenderResourceError = uiError.message;
					if (callbackDepth == 0 && disposeRequested) disposeNow();
					return false;
				}
			}
			fail(UiHostStage.Frame, error);
			if (callbackDepth == 0 && disposeRequested) disposeNow();
			return false;
		}
	}

	public function app():Null<UiApplication> return application;
	public function frameRenderer():Null<Renderer> return renderer;

	/** Notes the failure, keeping only the first, and disposes of the application. */
	public function fail(stage:UiHostStage, cause:Exception):Void {
		if (error == null) error = new UiHostError(stage, cause);
		if (state != UiHostLifecycle.Stopped) state = UiHostLifecycle.Failed;
		dispose();
	}

	function cleanupFailed(stage:UiHostStage, cause:Exception):Void
		cleanupErrors.push(new UiHostError(stage, cause));

	/** Moves to the next state of the lifetime; throws for a move the lifetime does not allow. */
	public function transition(next:UiHostLifecycle):Void {
		if (state == next) return;
		var valid = switch state {
			case Starting: next == LoadingResources || next == Running || next == Stopping || next == Failed;
			case LoadingResources: next == Running || next == Stopping || next == Failed;
			case Running: next == Stopping || next == Failed;
			case Stopping: next == Stopped || next == Failed;
			case Stopped, Failed: false;
		};
		if (!valid) throw new Exception('A UI host cannot move from $state to $next');
		state = next;
	}

	/** Whether the application is starting or running: not stopping, stopped or failed. */
	public function isActive():Bool
		return state == UiHostLifecycle.Starting || state == UiHostLifecycle.LoadingResources
			|| state == UiHostLifecycle.Running;

	/** Asks the application to stop: the host quits once it sees the state; disposal follows. */
	public function stop():Void
		if (isActive()) state = UiHostLifecycle.Stopping;

	public function dispose():Void {
		if (disposed || disposeRequested) return;
		disposeRequested = true;
		stop();
		if (callbackDepth > 0) return;
		disposeNow();
	}

	public function isCallbackActive():Bool return callbackDepth > 0;

	function disposeNow():Void {
		if (disposed) return;
		disposed = true;
		context.onZoomChanged = null;
		var ownedBinding = binding;
		binding = null;
		if (ownedBinding != null)
			try ownedBinding.dispose() catch (error:Exception) cleanupFailed(UiHostStage.InputDetach, error);
		var ownedApplication = application;
		application = null;
		if (ownedApplication != null)
			try ownedApplication.dispose() catch (error:Exception) cleanupFailed(UiHostStage.ApplicationDispose,
				error);
		var ownedRenderer = renderer;
		renderer = null;
		context.setRenderer(null);
		if (ownedRenderer != null)
			try ownedRenderer.dispose() catch (error:Exception) cleanupFailed(UiHostStage.RendererDispose,
				error);
		var ownedSurface = nativeSurface;
		nativeSurface = null;
		frame = null;
		if (ownedSurface != null)
			try ownedSurface.releaseBorrowed() catch (error:Exception) cleanupFailed(UiHostStage.SurfaceRelease,
				error);
		if (state != UiHostLifecycle.Failed) state = UiHostLifecycle.Stopped;
		var disposedCallback = onDisposed;
		onDisposed = null;
		if (disposedCallback != null) disposedCallback();
	}
}

/** Platform-neutral surface, viewport, scale, and frame-timing state. */
internal class UiHostFrameState {
	public var logicalWidth(default, null):Float;
	public var logicalHeight(default, null):Float;
	public var framebufferWidth(default, null):Int;
	public var framebufferHeight(default, null):Int;
	public var scale(default, null):Float = 1.0;
	public var zoom(default, null):Float = 1.0;
	public var layoutWidth(get, never):Float;
	public var layoutHeight(get, never):Float;
	public var renderScale(get, never):Float;
	function get_layoutWidth():Float return logicalWidth / zoom;
	function get_layoutHeight():Float return logicalHeight / zoom;
	function get_renderScale():Float return scale * zoom;
	public var surfaceAvailable(default, null):Bool = false;
	var previousTime:Float = -1.0;

	public function new(width:Int, height:Int) {
		logicalWidth = width;
		logicalHeight = height;
		framebufferWidth = width;
		framebufferHeight = height;
	}

	/** Dimension changes never imply that a native surface is available. */
	public function resize(width:Float, height:Float, framebufferWidth:Int,
			framebufferHeight:Int):Void {
		logicalWidth = width;
		logicalHeight = height;
		this.framebufferWidth = framebufferWidth;
		this.framebufferHeight = framebufferHeight;
	}

	public function setScale(value:Float):Void if (value.isFinite() && value > 0.0) scale = value;
	public function setZoom(value:Float):Void if (value.isFinite() && value > 0.0) zoom = value;

	public function setSurfaceAvailable(value:Bool):Void {
		if (surfaceAvailable != value) previousTime = -1.0;
		surfaceAvailable = value;
	}

	public function canRender():Bool {
		return surfaceAvailable && logicalWidth > 0.0 && logicalHeight > 0.0 && framebufferWidth > 0
			&& framebufferHeight > 0;
	}

	/** Elapsed time since the last frame, capped so a stall does not jump an animation. */
	public function nextDelta(timeSeconds:Float, maxSeconds:Float = 0.1):Float {
		var delta = previousTime < 0.0 ? 0.0 : maxSeconds.min(timeSeconds - previousTime).max(0.0);
		previousTime = timeSeconds;
		return delta;
	}
}

/** Named states of a hosted application's lifetime; no numeric boundary representation. */
internal enum UiHostLifecycle implements Equatable {
	Starting;
	LoadingResources;
	Running;
	Stopping;
	Stopped;
	Failed;
}
