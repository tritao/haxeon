import haxeon.gpu.SurfaceOptions as GpuSurfaceOptions;
import haxeon.platform.BindingError;
import haxeon.platform.app.PlatformClock;
import haxeon.platform.app.Runtime;
import haxeon.platform.window.WindowOptions;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.PlatformEvent;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.host.EmbeddedUiHost;
import haxeon.ui.host.UiApplication;
import haxeon.ui.host.UiHost.HostedUiApp;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.host.UiHostError;
import haxeon.ui.host.UiHostError.UiHostStage;
import haxeon.ui.host.UiHostOptions;
import haxeon.ui.style.Density;
import haxeon.ui.widgets.controls.Button;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitWindowTypes;
import std.test.Expect;
import std.time.Instant;

/** One button filling a fixed corner of the surface, counting its clicks, Back requests and disposal. */
private class EmbeddedApp implements UiApplication {
	public var clicks = 0;
	public var backs = 0;
	public var polls = 0;
	public var disposed = 0;
	public var submits = 0;
	final ui:UiContext;

	public function new(host:UiHostContext) {
		ui = new UiContext(null, host.fonts);
		host.onBack = () -> {
			backs++;
			return true;
		};
		host.onPoll = () -> polls++;
	}

	public function context():UiContext return ui;

	public function submit(frame:LayoutFrame):RenderNode {
		submits++;
		var style = new LayoutStyle {width = LayoutAxis.fixed(200), height = LayoutAxis.fixed(100)};
		return ui.submit(new Button("Press", style, () -> clicks++), frame);
	}

	public function dispose():Void {
		disposed++;
		ui.dispose();
	}
}

// Starts a NativeKit runtime for the embedder's window and surface; a Wasm test run has no native libraries.
#if !wasm
/**
 * Drives an application on a surface the test owns, as an Android activity does: it polls the events, delivers the
 * surface's readiness, size and a tap through them, gives Back and the safe area to the host, and asks for frames. The
 * window and its surface stay hidden, so the surface delivers no frame to draw in: a frame either draws directly, as on
 * Android, or fails as the application's `UiHostError`. The surface is hidden itself because a shown one is ready only
 * once the platform lays it out, which GTK never does in a hidden window; a hidden surface is ready at creation everywhere.
 */
@:test function embeddedHostOnAnOwnedSurface():Void {
	scoped var runtime = Runtime.start();
	var windowOptions = new WindowOptions(320, 192) {title = "Embedded UI host", flags = WindowFlags.Hidden};
	var window = runtime.createWindow(windowOptions);
	var surface = window.createSurface(GpuSurfaceOptions.forGpu(320, 192, SurfaceFlags.Hidden));
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();

	var rejected = false;
	try EmbeddedUiHost.attach(host -> new EmbeddedApp(host), SurfaceHandle.invalid(), runtime.events, fonts, 320, 192)
	catch (_:BindingError) rejected = true;
	Expect.that(rejected, "an invalid surface is a BindingError");
	var failedStage:Null<UiHostStage> = null;
	try EmbeddedUiHost.attach(_ -> {
		throw new Exception("no application");
	}, surface.nativeHandle(), runtime.events, fonts, 320, 192)
	catch (error:UiHostError) failedStage = error.stage;
	Expect.that(failedStage == UiHostStage.ApplicationStart, "a failing factory is a UiHostError of the start");

	var app:Null<EmbeddedApp> = null;
	var frameRequests = 0;
	var host = EmbeddedUiHost.attach(created -> {
		var made = new EmbeddedApp(created);
		app = made;
		return made;
	}, surface.nativeHandle(), runtime.events, fonts, 320, 192, 2.0, true, () -> frameRequests++);
	defer host.dispose();
	var embedded:EmbeddedApp = cast app;
	Expect.that(host.isActive() && host.app() == embedded, "the application runs once attached");
	Expect.that(embedded.context().density == Density.Touch, "a touch-primary host makes a touch-density application");

	// nextWakeSeconds reflects pollIntervalSeconds (default 1/60, finite, and event-only infinity), skips frame wakes
	// while the surface is unavailable (avoiding a spin loop while backgrounded), and includes caret deadlines once ready.
	var now = PlatformClock.now();
	Expect.that((host.nextWakeSeconds(now) - 1.0 / 60.0).abs() < 0.001, "default onPoll wakes at 60 Hz");
	host.context.pollIntervalSeconds = 0.75;
	Expect.that((host.nextWakeSeconds(now) - 0.75).abs() < 0.001, "explicit pollIntervalSeconds controls wake");
	host.context.pollIntervalSeconds = Math.POSITIVE_INFINITY;
	Expect.that(host.nextWakeSeconds(now) == Math.POSITIVE_INFINITY, "event-only pollIntervalSeconds returns infinity");
	embedded.context().textInput.activate();
	embedded.context().textInput.requestCaretFrameAt(now + 0.25);
	Expect.that(host.nextWakeSeconds(now) == Math.POSITIVE_INFINITY,
		"caret wake is suppressed while the surface is unavailable");
	host.setSurfaceAvailable(true);
	Expect.that((host.nextWakeSeconds(now) - 0.25).abs() < 0.001, "nextWakeSeconds includes caret deadline");
	Expect.that((host.nextWakeSeconds(now + 0.1) - 0.15).abs() < 0.001,
		"repeated nextWakeSeconds calls retain the caret deadline until the next frame");
	embedded.context().textInput.deactivate();
	host.context.pollIntervalSeconds = 0.0;

	// The host follows its surface's events: lost, then the platform's own ready event, which is still queued.
	var source = new Handle(surface.nativeHandle().rawValue);
	runtime.events.dispatch(SurfaceLost(source));
	Expect.that(!host.surfaceAvailable(), "a lost surface is not drawn to");
	Expect.that(!host.frame(PlatformClock.now()) && embedded.polls == 1, "a frame without a surface only polls");
	var deadline = Instant.now().after(5.0);
	while (!host.surfaceAvailable() && Instant.now().isBefore(deadline)) {
		if (!runtime.events.poll()) runtime.events.wait(0.01);
	}
	Expect.that(host.surfaceAvailable(), "the surface's ready event makes it drawable");
	host.setSurfaceAvailable(false);
	Expect.that(!host.surfaceAvailable(), "the embedder can say the surface went away before its event");
	host.resize(320, 192, 640, 384, 2.0);

	// Touch arrives through the pump the embedder polls, with the surface as its source, in logical pixels.
	embedded.submit(new LayoutFrame(320, 192));
	for (action in [TouchAction.Begin, TouchAction.End]) {
		runtime.events.dispatch(Touch(source, 0, action, TouchTool.Finger, Modifiers.empty(), 50.0, 50.0,
			action == TouchAction.Begin ? 1.0 : 0.0, 0.0, 0.0));
	}
	Expect.equal(embedded.clicks, 1);

	host.setSafeArea(0.0, 24.0, 0.0, 300.0, 260.0);
	Expect.that(host.context.safeTop == 24.0 && host.context.safeBottom == 300.0
		&& host.context.keyboardBottom == 260.0, "the safe area reaches the application");
	Expect.that(host.back() && embedded.backs == 1, "the application consumes Back");

	// A frame on the available surface builds the application's view, then draws or fails as a UiHostError.
	var requestsBeforeSurface = frameRequests;
	runtime.events.dispatch(SurfaceResize(source, 160, 96, 320, 192));
	runtime.events.dispatch(SurfaceReady(source));
	Expect.that(frameRequests >= requestsBeforeSurface + 2, "SurfaceResize and SurfaceReady request a frame");
	var submits = embedded.submits;
	var frameStage:Null<UiHostStage> = null;
	try host.frame(PlatformClock.now()) catch (error:UiHostError) frameStage = error.stage;
	Expect.that(embedded.submits == submits + 1 && embedded.polls == 2, "a frame polls and builds the view");
	if (frameStage != null) {
		Expect.that(frameStage == UiHostStage.Frame && !host.isActive() && embedded.disposed == 1,
			"a failed frame is a UiHostError of the frame, and the application is disposed");
		var again = false;
		try host.frame(PlatformClock.now()) catch (_:UiHostError) again = true;
		Expect.that(again, "a failed host throws its error from every frame after");
	}

	host.stop();
	Expect.that(!host.isActive(), "a stopped application is not active");
	host.dispose();
	Expect.that(embedded.disposed == 1 && host.app() == null, "disposing disposes the application once");
	host.dispose();
	Expect.equal(embedded.disposed, 1);
	// Disposed guards: post-dispose calls are safe no-ops rather than touching torn-down state.
	host.resize(320, 192, 640, 384, 2.0);
	host.setSurfaceAvailable(true);
	host.setSafeArea(1.0, 2.0, 3.0, 4.0, 5.0);
	Expect.that(!host.back(), "a disposed host does not consume Back");
	Expect.that(host.nextWakeSeconds(PlatformClock.now()) == Math.POSITIVE_INFINITY,
		"a disposed host needs no timed wake");
}

/**
 * Without a pump from the embedder, the host makes one for the NativeKit already running, which the embedder polls as
 * `host.events`, and shuts it down with itself. The test's `Runtime` only initializes NativeKit here; its own pump is
 * not polled while the host's runs.
 */
@:test function embeddedHostMakesItsPump():Void {
	scoped var runtime = Runtime.start();
	var windowOptions = new WindowOptions(320, 192) {title = "Embedded UI host pump", flags = WindowFlags.Hidden};
	var window = runtime.createWindow(windowOptions);
	var surface = window.createSurface(GpuSurfaceOptions.forGpu(320, 192, SurfaceFlags.Hidden));
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();

	var failedPump:Null<EventPump> = null;
	try EmbeddedUiHost.attach(created -> {
		failedPump = created.events;
		throw new Exception("no application");
	}, surface.nativeHandle(), null, fonts, 320, 192)
	catch (_:UiHostError) {}
	Expect.that(failedPump != null && failedPump.isDisposed(), "a failed start shuts down the pump it made");

	var app:Null<EmbeddedApp> = null;
	var host = EmbeddedUiHost.attach(created -> {
		var made = new EmbeddedApp(created);
		app = made;
		return made;
	}, surface.nativeHandle(), null, fonts, 320, 192);
	var embedded:EmbeddedApp = cast app;
	var events = host.events;
	Expect.that(events != runtime.events && !events.isDisposed() && host.context.events == events,
		"the host makes its own pump and gives it to the application");

	// The surface's queued ready event arrives through the host's pump.
	var source = new Handle(surface.nativeHandle().rawValue);
	events.dispatch(SurfaceLost(source));
	Expect.that(!host.surfaceAvailable(), "the host's pump routes the surface's events to it");
	var deadline = Instant.now().after(5.0);
	while (!host.surfaceAvailable() && Instant.now().isBefore(deadline)) {
		if (!events.poll()) events.wait(0.01);
	}
	Expect.that(host.surfaceAvailable(), "polling the host's pump delivers the surface's ready event");
	embedded.submit(new LayoutFrame(320, 192));
	for (action in [TouchAction.Begin, TouchAction.End]) {
		events.dispatch(Touch(source, 0, action, TouchTool.Finger, Modifiers.empty(), 50.0, 50.0,
			action == TouchAction.Begin ? 1.0 : 0.0, 0.0, 0.0));
	}
	Expect.equal(embedded.clicks, 1);

	host.dispose();
	Expect.that(events.isDisposed() && !runtime.events.isDisposed() && embedded.disposed == 1,
		"disposing the host shuts down its pump and leaves the runtime's");
	host.dispose();
	Expect.equal(embedded.disposed, 1);

	// An exception from onPoll is routed through UiHostRuntime.fail as a UiHostError and disposes the application.
	var pollApp:Null<EmbeddedApp> = null;
	var pollHost = EmbeddedUiHost.attach(created -> {
		var made = new EmbeddedApp(created);
		created.onPoll = () -> throw new Exception("poll failed");
		pollApp = made;
		return made;
	}, surface.nativeHandle(), runtime.events, fonts, 320, 192);
	defer pollHost.dispose();
	var pollStage:Null<UiHostStage> = null;
	try pollHost.frame(PlatformClock.now()) catch (error:UiHostError) pollStage = error.stage;
	Expect.that(pollStage == UiHostStage.Frame && !pollHost.isActive() && pollApp != null && pollApp.disposed == 1,
		"an onPoll exception fails the host with UiHostStage.Frame and disposes the application");
}

/**
 * The desktop host owns the surface it draws to: it disposes of it once the application and its renderer are gone, before the
 * window, which the runtime disposes of. The application is started without showing the window.
 */
@:access(haxeon.ui.host.HostedUiApp)
@:test function desktopHostDisposesItsSurface():Void {
	scoped var runtime = Runtime.start();
	var options = new UiHostOptions {title = "Desktop UI host", width = 320, height = 192};
	var app:Null<EmbeddedApp> = null;
	var host = new HostedUiApp(runtime, options, created -> {
		var made = new EmbeddedApp(created);
		app = made;
		return made;
	});
	var surface = host.surface, window = host.context.platformWindow;
	var surfaceAlive = false;
	host.ui.onDisposed = () -> surfaceAlive = !surface.isDisposed();
	host.ui.start(_ -> host.create(host.context), true);
	Expect.that(host.ui.error == null && host.ui.frameRenderer() != null, "the application starts on the surface");
	Expect.that(!surface.isDisposed(), "the surface lives while the host does");
	host.dispose();
	Expect.that(app != null && app.disposed == 1 && surfaceAlive,
		"the application and its renderer are disposed of before the surface");
	Expect.equal(host.ui.cleanupErrors.length, 0);
	Expect.that(surface.isDisposed() && !window.isDisposed(), "the host disposes of its surface and leaves the window");
	host.dispose();
	Expect.that(app != null && app.disposed == 1, "disposing of the host again does nothing");
	window.dispose();
	Expect.that(window.isDisposed(), "the window has no surface left to dispose of");
}
#end
