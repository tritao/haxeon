package haxeon.platform.app;

import haxeon.platform.NativeKitException;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.app.PlatformClock;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.window.FrameLimit;
import haxeon.platform.window.FrameRecorder;
import haxeon.platform.window.FrameTick;
import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrameSubscription;
import haxeon.platform.window.SurfaceFrameTiming;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
#if !wasm
import haxeon.platform.system.FileWatch;
#end

/** Drives an app from native surface callbacks and the runtime's event pump. */
class AppLoop implements Disposable {
	static inline var maxFrameDeltaSeconds = 0.1;

	final loop:EventLoop;
	final surface:Surface;
	final app:App;
	final recorder:Null<FrameRecorder>;
	final limit:FrameLimit;
	final poll:Null<Void->Float>;
	final readySubscription:EventSubscription;
	final lostSubscription:EventSubscription;
	final completionSubscription:EventSubscription;
	#if !wasm
	/** Under the live host, the watch of the module's directory: a published patch wakes a waiting tick (`livePublications`). */
	final publications:Null<FileWatch>;
	#end

	/** What the event loop calls after polling (`afterPoll`), waiting or not: made once, so a step allocates no closure. */
	final afterPollWaiting:Bool->Float;
	final afterPollNotWaiting:Bool->Float;
	var frameSubscription:Null<SurfaceFrameSubscription>;
	var pending:Null<Int64>;
	var submittedTiming:Null<SurfaceFrameTiming>;
	var frameRan = false;
	#if wasm
	public var browserWakeDelay(default, null) = Math.POSITIVE_INFINITY;
	public var browserSubmissions(default, null) = 0;
	public var browserPresentations(default, null) = 0;
	#end
	var lastFrameAt:Null<Float>;
	var stopped = false;
	var surfaceLost = false;
	var started = false;
	var manualFrames = false;
	var redrawDeferred = false;
	var disposed = false;
	var disposalRequested = false;
	var failure:Null<Exception>;

	/** Whether a frame has reached the screen yet. */
	public var firstFramePresented(default, null) = false;

	@:allow(haxeon.platform.app.Runtime)
	private function new(events:EventPump, surface:Surface, app:App, recorder:Null<FrameRecorder>,
			?poll:Void->Float, ?limit:FrameLimit) {
		loop = new EventLoop(events);
		this.surface = surface;
		this.app = app;
		this.recorder = recorder;
		this.poll = poll;
		this.limit = limit ?? new FrameLimit(0);
		#if !wasm
		publications = livePublications(events);
		#end
		afterPollWaiting = hadEvent -> afterPoll(hadEvent, true);
		afterPollNotWaiting = hadEvent -> afterPoll(hadEvent, false);
		readySubscription = surface.onReady(() -> {
			var wasLost = surfaceLost;
			surfaceLost = false;
			startFrames();
			if (wasLost && !stopped && !app.shouldQuit()) surface.requestFrame();
		});
		var lost:Null<EventSubscription> = null;
		var completion:EventSubscription;
		try {
			lost = surface.onLost(() -> surfaceLost = true);
			completion = surface.onFrameComplete((token, outcome) -> {
				if (pending != null && token == pending) {
					pending = null;
					switch outcome {
						case Ok(_):
							presented();
						// A frame cancelled or lost with its surface is drawn again; anything else stops the loop.
						case Err(Cancelled | SurfaceLost):
							if (!stopped && !app.shouldQuit()) surface.requestFrame();
						case Err(error):
							fail(new NativeKitException(error, "AppLoop.frame", 0));
					}
					requestRedraw();
				}
			});
		} catch (error:Exception) {
			#if !wasm
			if (publications != null) publications.dispose();
			#end
			defer readySubscription.dispose();
			if (lost != null) lost.dispose();
			throw error;
		}
		lostSubscription = lost;
		completionSubscription = completion;
	}

	#if !wasm
	/**
	 * Under the live host (`HAXEON_LIVE_MODULE`, the module it runs), a watch of the module's directory, where the compiler
	 * publishes patches: a change there wakes a tick waiting for events, so the host, which reads the publication between ticks,
	 * takes a patch up when it is published rather than when the wait ends. Null outside the host or where nothing can watch.
	 */
	static function livePublications(events:EventPump):Null<FileWatch> {
		var module = std.process.Environment.variable("HAXEON_LIVE_MODULE");
		var directory = module == null ? null : std.fs.Path.of(module).parent();
		if (directory == null)
			return null;
		var watch = switch FileWatch.create(events, _ -> {}) {
			case Ok(created): created;
			case Err(_): return null;
		};
		if (watch.add(directory.toString(), false).isOk())
			return watch;
		watch.dispose();
		return null;
	}

	#end
	/** Requests shutdown and reports whether all submitted work has completed. */
	public function stop():Bool {
		stopped = true;
		return pending == null;
	}

	/** Pumps one tick. Returns false after the app stops and any submitted frame completes. */
	public function tick(wait:Bool = false):Bool
		return advance(wait);

	@:allow(haxeon.platform.app.AppLaunch)
	function run():Void
		EventLoop.run(() -> advance(true));

	@:allow(haxeon.platform.app.AppLaunch)
	function stepFrame(timeSeconds:Float):Bool {
		if (!manualFrames) {
			manualFrames = true;
			#if wasm
			frameWidth = frameHeight = 0;
			#end
			if (frameSubscription != null) {
				frameSubscription.dispose();
				frameSubscription = null;
			}
			lastFrameAt = null;
		}
		if (!advance(false)) return false;
		if (!started || stopped || surfaceLost || pending != null) return true;
		var size = nativekit.ffi.NativeKit.nk_surface_get_framebuffer_size(surface.nativeHandle());
		if (size.status != NativeResult.Ok)
			fail(NativeKitStatus.failure(size.status, "AppLoop.stepFrame", "Could not query the framebuffer"));
		else draw(size.out_width, size.out_height, timeSeconds);
		return advance(false);
	}

	#if wasm
	var frameWidth = 0;
	var frameHeight = 0;

	function queueFrame(width:Int, height:Int):Void {
		frameWidth = width;
		frameHeight = height;
	}

	function drawQueuedFrame():Void {
		var width = frameWidth;
		var height = frameHeight;
		frameWidth = frameHeight = 0;
		draw(width, height);
	}
	#end

	/** After the events are polled: whether to stop, and how long to wait for the next (0: do not wait). */
	function afterPoll(hadEvent:Bool, wait:Bool):Float {
		stopped = stopped || app.shouldQuit();
		var wake = stopped || poll == null ? Math.POSITIVE_INFINITY : poll();
		stopped = stopped || app.shouldQuit();
		if (wake.isNaN() || wake < 0.0)
			wake = 0.0;
		#if wasm
		browserWakeDelay = stopped ? Math.POSITIVE_INFINITY : wake;
		#else
		if (poll == null) wake = 0.1;
		#end
		if (stopped)
			return wait && !hadEvent && !frameRan && pending != null ? 0.1 : 0.0;
		return wait && !hadEvent && !frameRan ? wake : 0.0;
	}

	function advance(wait:Bool):Bool {
		if (disposed)
			return false;
		try {
			#if wasm
			// A frame notification can precede edits already queued by the browser.
			// Drain input before publishing text and selection back to the DOM.
			// If draining input requests a redraw while the on-demand frame loop is disarmed,
			// draw in this same animation frame instead of waiting an extra rAF.
			surface.browserFrameRequested = false;
			surface.browserDraining = !manualFrames && started && !stopped && !surfaceLost;
			var hadEvent = false;
			{
				defer surface.browserDraining = false;
				hadEvent = loop.drain();
			}
			if (surface.browserFrameRequested) {
				surface.browserFrameRequested = false;
				if (frameWidth == 0 && !loop.batchExhausted && !stopped && !surfaceLost && pending == null) {
					var size = nativekit.ffi.NativeKit.nk_surface_get_framebuffer_size(surface.nativeHandle());
					if (size.status == NativeResult.Ok && size.out_width > 0 && size.out_height > 0)
						queueFrame(size.out_width, size.out_height);
					else
						surface.requestFrame();
				} else if (loop.batchExhausted || pending != null) {
					surface.requestFrame();
				}
			}
			if (frameWidth > 0 && !loop.batchExhausted) drawQueuedFrame();
			afterPollNotWaiting(hadEvent);
			if (loop.batchExhausted) browserWakeDelay = 0.0;
			#else
			loop.step(wait ? afterPollWaiting : afterPollNotWaiting);
			#end
			if (recorder != null) {
				var timing = submittedTiming;
				submittedTiming = null;
				if (timing != null) recorder.track(timing);
				recorder.collect();
			}
			if (frameRan) {
				frameRan = false;
				if (failure == null)
					app.afterFrame();
				requestRedraw();
			}
			stopped = stopped || app.shouldQuit();
		} catch (error:Exception) {
			fail(error);
		}
		if (!stopped || pending != null)
			return true;
		if (disposalRequested)
			detach();
		if (failure != null)
			throw failure;
		return false;
	}

	function startFrames():Void {
		if (stopped || started)
			return;
		try {
			if (app.shouldQuit())
				return;
			app.ready();
			started = true;
			if (!manualFrames) {
				#if wasm
				frameSubscription = surface.onFrame(queueFrame);
				#else
				frameSubscription = surface.onFrame((w, h) -> draw(w, h));
				#end
				if (limit.needsFrames()) surface.requestFrame();
			}
		} catch (error:Exception) fail(error);
	}

	function draw(width:Int, height:Int, ?timeSeconds:Float):Void {
		if (stopped || surfaceLost || width <= 0 || height <= 0)
			return;
		if (frameRan || pending != null) {
			redrawDeferred = true;
			return;
		}
		try {
			if (app.shouldQuit())
				return;
			var now = timeSeconds ?? PlatformClock.now();
			var previous = lastFrameAt;
			var delta = previous == null ? 0.0 : (now - previous).min(maxFrameDeltaSeconds).max(0.0);
			var tick = new FrameTick(now, width, height, delta);
			var timing = recorder == null ? null : recorder.begin(surface, tick.timeSeconds);
			var frame = surface.acquireFrame();
			defer {
				#if wasm
				if (frame.wasSubmitted() || frame.wasPresented()) browserSubmissions++;
				#end
				if (frame.wasSubmitted())
					pending = frame.token();
				else if (frame.wasPresented())
					presented();
				else if (!frame.isFinished())
					frame.cancel();
				if (timing != null && (frame.wasSubmitted() || frame.wasPresented())) {
					timing.markSubmitted();
					submittedTiming = timing;
				}
			}
			frameRan = true;
			lastFrameAt = now;
			app.frame(tick, frame);
		} catch (error:Exception) fail(error);
	}

	function requestRedraw():Void {
		if ((redrawDeferred || limit.needsFrames()) && pending == null && !stopped && !surfaceLost
			&& !app.shouldQuit()) {
			redrawDeferred = false;
			surface.requestFrame();
		}
	}

	function presented():Void {
		#if wasm
		browserPresentations++;
		#end
		firstFramePresented = true;
		limit.presented();
		if (limit.reached) stopped = true;
	}

	function fail(error:Exception):Void {
		if (failure == null)
			failure = error;
		stopped = true;
	}

	/** Stops the loop. A browser host continues ticking until any pending frame completes. */
	public function dispose():Void {
		if (disposed)
			return;
		disposalRequested = true;
		if (stop()) {
			detach();
			return;
		}
		#if !wasm
		run();
		#end
	}

	function detach():Void {
		#if !wasm
		if (publications != null) publications.dispose();
		#end
		defer readySubscription.dispose();
		defer lostSubscription.dispose();
		defer completionSubscription.dispose();
		if (frameSubscription != null)
			frameSubscription.dispose();
		disposed = true;
	}
}
