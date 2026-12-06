import haxeon.platform.SurfaceFrame;
import haxeon.platform.event.EventSubscription;
import haxeon.ui.FrameInfo;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.host.UiApplication;
import haxeon.ui.host.UiHostContext;
import nativekit.ffi.NativeKitTypes;
#if !wasm
import nativekit.ffi.NativeKitGpu;
import testing.ExplorerSoak;
#end

/** A fixed workload the Graphics Lab runs for a benchmark, chosen by the web page. */
enum ShowcaseBenchmark:Int {
	None = -1;
	Full = 0;
	Static = 1;
	TextHeavy = 2;
	Editing = 3;
}

/** What a showcase run does beside showing the explorer or the lab: a person's session, or a test that ends itself. */
enum ShowcaseRun {
	/** Runs until the window closes. */
	Interactive;

	/** Renders this many frames, as a visual case's capture does, then ends. */
	Frames(count:Int);

	/** Walks the explorer's smoke sequence, or animates the lab, for `TEST_FRAMES` frames. */
	Smoke;

	/** The lab's first frame at time zero; for the explorer, the smoke sequence's first state for `TEST_FRAMES` frames. */
	StaticFrame;

	/** Scrolls the lists page a little each frame for `SCROLL_FRAMES` frames, with `fillerRows` rows above the list. */
	ScrollMeasure(fillerRows:Int);

	/**
	 * A seeded random walk of real input over the explorer (`ExplorerSoak`) for `frames` frames, with two memory
	 * checkpoints, and an allocation census between them written to `allocationCensus` when one is named.
	 */
	Soak(frames:Int, seed:Int, allocationCensus:Null<String>);

	/** Opens the window-chrome demo, renders it a few frames and ends with its verdict. */
	WindowChromeTest;
}

/** What a showcase run shows and does. */
class ShowcaseConfig {
	/** The Graphics Lab instead of the explorer. */
	public final graphics:Bool;

	/** What the run does. */
	public final run:ShowcaseRun;

	/** The explorer's visual case to show (`ExplorerVisualCases`), or -1. */
	public final visualCase:Int;

	/** `--page=` and `--theme=` start options the explorer applies. */
	public final startOptions:Array<String>;

	/** The lab's benchmark workload; `None` outside web benchmarks. */
	public final benchmark:ShowcaseBenchmark;

	/** The platform and graphics API the explorer names in its header. */
	public final platformLabel:String;

	/** Prints the explorer's or the lab's counters when the run ends. */
	public final printStats:Bool;

	/** A configuration of every part. */
	public function new(graphics:Bool, run:ShowcaseRun, visualCase:Int, startOptions:Array<String>,
			benchmark:ShowcaseBenchmark, platformLabel:String, printStats:Bool) {
		this.graphics = graphics;
		this.run = run;
		this.visualCase = visualCase;
		this.startOptions = startOptions;
		this.benchmark = benchmark;
		this.platformLabel = platformLabel;
		this.printStats = printStats;
	}
}

/**
 * The UI Explorer and the Graphics Lab, as one application of the UI host on the desktop and in the browser. The page
 * or the command line chooses which it shows; it never switches. A test run (`ShowcaseRun`) counts the frames the host
 * presents and closes the window when it is done, leaving its exit status in `result`.
 */
class ShowcaseApp implements UiFrameApplication {
	/** Frames a smoke or static run renders. */
	public static inline final TEST_FRAMES = 30;

	/** Frames a scroll measurement renders. */
	public static inline final SCROLL_FRAMES = 60;

	/** Frames a soak checkpoint renders of the settled state before it reads memory: about half a second. */
	static inline final SOAK_SETTLE_FRAMES = 30;

	final host:DesktopUiHostContext;
	final config:ShowcaseConfig;
	final explorer:UiExplorer;
	final input:EventSubscription;
	var graphics:Null<Showcase>;
	var labStartedAt:Null<Float>;

	/** Frames the host has presented. */
	public var rendered(default, null):Int = 0;

	/** The run's exit status once it ends: 0 when it passed. */
	public var result(default, null):Int = 0;

	var finished = false;
	#if !wasm
	var chromeDemo:Null<WindowChromeDemo>;
	var chromeTestResult = -1;
	var soak:Null<ExplorerSoak>;
	var soakBefore:Null<testing.ExplorerSoak.SoakMemory>;
	var soakBuildBefore:Null<testing.ExplorerSoak.SoakBuild>;
	var soakFrameCosts:Null<testing.ExplorerSoak.SoakFrameCosts>;
	var soakFailure:Null<String>;
	var releaseCheckPending = false;
	/** The frame of the soak's first checkpoint: after the tour, and at least two fifths of the run in. */
	var soakWarmUpFrame = 0;
	#end

	public function new(host:DesktopUiHostContext, config:ShowcaseConfig) {
		this.host = host;
		this.config = config;
		#if !wasm
		var imagePath = std.process.Environment.variable("NKUI_SHOWCASE_IMAGE_PATH");
		explorer = new UiExplorer(host.fonts, config.platformLabel, imagePath, openWindowDemo, light -> {
			var demo = chromeDemo;
			if (demo != null) demo.setTheme(UiExplorer.makeTheme(light));
		}, false);
		explorer.attachWindow(host.platformWindow);
		#else
		explorer = new UiExplorer(host.fonts, config.platformLabel, null, null, null, false);
		#end
		explorer.rendererStatsSource = host.rendererStats;
		var opened = false;
		defer if (!opened) dispose();
		for (option in config.startOptions)
			if (!explorer.applyStartOption(option))
				throw new Exception('The explorer does not take the start option $option');
		if (config.visualCase >= 0 && !explorer.setVisualCase(config.visualCase))
			throw new Exception('The explorer has no visual case ${config.visualCase}');
		if (config.graphics) openGraphics();
		#if !wasm
		switch config.run {
			case Soak(frames, seed, _):
				soak = new ExplorerSoak(seed);
				soakWarmUpFrame = (frames * 2 / 5).max(ExplorerSoak.tourFrames() + 3).toInt();
			case _:
		}
		#end
		input = host.events.listen(event -> {
			#if !wasm
			var demo = chromeDemo;
			if (demo != null) demo.handleEvent(event);
			#end
			var lab = graphics;
			switch event {
				case PointerMove(source, x, y) if (lab != null && matches(source)):
					lab.updatePointer(x, y);
					host.requestFrame();
				case PointerButton(source, _, action, _, x, y) if (lab != null && matches(source)):
					lab.pointerButton(x, y, action == InputAction.Press);
					host.requestFrame();
				case Key(source, key, _, action, _) if (matches(source) && action == InputAction.Press
					&& key == Key.Escape && config.graphics):
					host.requestClose();
				case _:
			}
		});
		#if !wasm
		host.onPoll = pollChromeDemo;
		#end
		opened = true;
	}

	/** Whether the run needs frames although nothing changed: a test run until it ends. */
	public function needsFrames():Bool
		return !finished && !config.run.match(Interactive | WindowChromeTest);

	function matches(source:Handle):Bool
		return source.rawValue == host.window.rawValue || source.rawValue == host.surface.rawValue;

	function openGraphics():Void {
		var text:Null<String> = null;
		if (config.benchmark == TextHeavy) {
			var repeated = new StringBuf();
			for (_ in 0...8)
				repeated.add("NativeKit — مرحبا — שלום — こんにちは 👋 · ");
			text = repeated.toString();
		}
		var lab = new Showcase(host.fonts, text, false);
		if (config.benchmark == Static) lab.setBenchmarkAnimation(false);
		graphics = lab;
		host.requestFrame();
	}

	public function context():UiContext return explorer.hostContext();

	public function submit(frame:LayoutFrame):RenderNode {
		switch config.run {
			case Smoke: explorer.setSmokeFrame(rendered);
			case StaticFrame: explorer.setSmokeFrame(1);
			case ScrollMeasure(fillerRows): explorer.setScrollMeasureFrame(rendered, fillerRows);
				#if !wasm
			case Soak(frames, _, _):
				var activeSoak = soak;
				if (activeSoak != null) {
					if (soakSettling(frames)) activeSoak.settle(explorer);
					else activeSoak.step(explorer, rendered, frame.width, frame.height);
				}
				#end
			case _:
		}
		return explorer.submitHostFrame(frame);
	}

	public function submitFrame(frame:SurfaceFrame, info:FrameInfo, timeSeconds:Float):Bool {
		var lab = graphics;
		if (lab == null) return false;
		if (config.benchmark == Editing) lab.benchmarkTextEdit(rendered);
		var startedAt = labStartedAt ?? timeSeconds;
		labStartedAt = startedAt;
		var still = config.run.match(StaticFrame);
		var elapsed = still ? 0.0 : (timeSeconds - startedAt).max(0.0);
		lab.encodeFrame(elapsed, info.logicalWidth, info.logicalHeight, info.framebufferWidth,
			info.framebufferHeight, info.pixelScale, still);
		lab.submitFrame(frame, info);
		host.requestFrame();
		return true;
	}

	/** Counts a presented frame: a test run's checkpoints and its end follow the frames it has shown. */
	public function frameRendered():Void {
		if (finished) return;
		#if !wasm
		if (config.run.match(WindowChromeTest) && rendered == 0) openChromeTest();
		switch config.run {
			case Soak(frames, _, census): checkSoak(frames, census);
			case _:
		}
		#end
		rendered++;
		var done = switch config.run {
			case Interactive, WindowChromeTest: false;
			case Frames(count): rendered >= count;
			case Smoke: rendered >= TEST_FRAMES;
			case StaticFrame: rendered >= (config.graphics ? 1 : TEST_FRAMES);
			case ScrollMeasure(_): rendered >= SCROLL_FRAMES;
			case Soak(frames, _, _): rendered >= frames;
		}
		if (done) finish();
	}

	function finish():Void {
		if (finished) return;
		finished = true;
		host.requestClose();
	}

	#if !wasm
	/** Whether this frame renders the settled state a checkpoint reads: the frames before each. */
	function soakSettling(frames:Int):Bool {
		var warmUp = soakWarmUpFrame;
		return (rendered >= warmUp - SOAK_SETTLE_FRAMES + 1 && rendered <= warmUp)
			|| rendered >= frames - SOAK_SETTLE_FRAMES;
	}

	/** Reads memory after the frames a checkpoint settles: once after the warm-up, once at the end. */
	function checkSoak(frames:Int, census:Null<String>):Void {
		var costs = soakFrameCosts;
		if (costs != null && rendered > soakWarmUpFrame) costs.frame(ExplorerSoak.nodesBuilt(explorer));
		if (rendered != soakWarmUpFrame && rendered != frames - 1) return;
		var before = soakBefore;
		if (before != null && census != null) ExplorerSoak.endAllocationCensus(census);
		var stats = host.rendererStats();
		if (stats == null) throw new Exception("The soak's checkpoint found no renderer");
		var reading = ExplorerSoak.measure(stats, 'soak-$rendered');
		println('nativekit_ui_showcase soak frame=$rendered $reading');
		var build = ExplorerSoak.build(explorer);
		var buildBefore = soakBuildBefore;
		if (before == null) {
			soakBefore = reading;
			soakBuildBefore = build;
			soakFrameCosts = new testing.ExplorerSoak.SoakFrameCosts(ExplorerSoak.nodesBuilt(explorer));
			if (census != null) ExplorerSoak.beginAllocationCensus();
		} else {
			soakFailure = ExplorerSoak.growth(before, reading);
			println('nativekit_ui_showcase soak ' + ExplorerSoak.allocation(before, reading,
				rendered - soakWarmUpFrame));
			if (buildBefore != null)
				println('nativekit_ui_showcase soak ' + buildBefore.perFrame(build, rendered - soakWarmUpFrame));
			if (costs != null) println('nativekit_ui_showcase soak ' + costs.summary());
		}
	}

	/** Opens the second window of the custom-chrome page, unless it is open; false when it already was. */
	function openWindowDemo():Bool {
		var demo = chromeDemo;
		if (demo != null && !demo.isCloseRequested()) return false;
		if (demo != null) {
			demo.dispose();
			chromeDemo = null;
		}
		try {
			chromeDemo = WindowChromeDemo.open(host.runtime, NativeKitGpu.nkgpu_default_graphics_api(),
				host.platformWindow, explorer.currentTheme());
			return true;
		} catch (error:Exception) {
			println("nativekit_ui_showcase window_chrome: " + error.message);
			chromeDemo = null;
			return false;
		}
	}

	/** Opens the demo window for the chrome test, which ends with the demo's verdict after three of its frames. */
	function openChromeTest():Void {
		try {
			var demo = WindowChromeDemo.open(host.runtime, NativeKitGpu.nkgpu_default_graphics_api(),
				host.platformWindow, explorer.currentTheme());
			chromeDemo = demo;
			demo.enableDiagnosticRun(3, () -> endChromeTest(demo));
		} catch (error:Exception) {
			println("nativekit_ui_showcase window_chrome_test: open failed: " + error.message);
			chromeTestResult = 21;
			finish();
		}
	}

	function endChromeTest(demo:WindowChromeDemo):Void {
		if (chromeTestResult >= 0) return;
		var failure = demo.failureMessage();
		if (failure != null) {
			println("nativekit_ui_showcase window_chrome_test: " + failure);
			chromeTestResult = 22;
		} else if (demo.renderedFrameCount() <= 0) {
			println("nativekit_ui_showcase window_chrome_test: no demo frame rendered");
			chromeTestResult = 23;
		} else {
			println('nativekit_ui_showcase window_chrome_test: PASS frames=${demo.renderedFrameCount()}');
			chromeTestResult = 0;
		}
		finish();
	}

	/** Closes the demo window once its own close was asked for; in the chrome test that ends the run. */
	function pollChromeDemo():Void {
		var demo = chromeDemo;
		if (demo == null || !demo.isCloseRequested()) return;
		if (config.run.match(WindowChromeTest)) {
			endChromeTest(demo);
			return;
		}
		chromeDemo = null;
		var failure = demo.failureMessage();
		if (failure != null) println("nativekit_ui_showcase window_chrome: " + failure);
		demo.dispose();
	}
	#end

	/** Prints what the run asks for and settles `result`, before the parts are released. */
	function report():Void {
		var lab = graphics;
		if (config.printStats && lab != null) lab.printStats();
		if (config.printStats && lab == null) explorer.printStats();
		if (!config.graphics && config.run.match(Smoke | StaticFrame))
			println('nativekit_ui_showcase explorer_frames=$rendered');
		result = rendered > 0 ? 0 : 17;
		#if !wasm
		if (chromeTestResult >= 0) result = chromeTestResult;
		switch config.run {
			case WindowChromeTest if (chromeTestResult < 0):
				println("nativekit_ui_showcase window_chrome_test: the window closed before the demo finished");
				result = 22;
			case Soak(frames, seed, _):
				if (rendered < frames) {
					println('nativekit_ui_showcase soak: stopped after $rendered of $frames frames');
					result = 24;
				} else if (soakFailure != null) {
					println('nativekit_ui_showcase soak: $soakFailure (seed $seed)');
					result = 24;
				} else {
					println('nativekit_ui_showcase soak: PASS frames=$frames seed=$seed');
					releaseCheckPending = true;
				}
			case _:
		}
		#end
	}

	public function dispose():Void {
		report();
		var lab = graphics;
		graphics = null;
		defer if (!keepsExplorer()) explorer.dispose();
		defer if (lab != null) lab.dispose();
		#if !wasm
		defer if (chromeDemo != null) chromeDemo.dispose();
		#end
		if (input != null) input.dispose();
	}

	/**
	 * Whether the explorer outlives the host, for the soak's release check: the collector scans the stack
	 * conservatively, so run while the host is still on it, the check would count the host frames' stale slots as
	 * holders of released nodes. `afterHost` runs the check and releases the explorer.
	 */
	function keepsExplorer():Bool
		return config.run.match(Soak(_, _, _));

	/** Finishes what a run leaves for after the host has returned; call it once `UiHost.run` has. */
	public function afterHost():Void {
		if (!keepsExplorer()) return;
		defer explorer.dispose();
		#if !wasm
		if (releaseCheckPending) ExplorerSoak.releaseCheck(explorer);
		#end
	}

	/** The lab's caret, for the web page's text tests: its offset, or -1 without the lab. */
	public function caretOffset():Int
		return graphics == null ? -1 : graphics.caretOffset();

	/** The lab caret's affinity, or -1 without the lab. */
	public function caretAffinity():Int
		return graphics == null ? -1 : graphics.caretAffinity();

	/** The lab caret's direction, or -1 without the lab. */
	public function caretDirection():Int
		return graphics == null ? -1 : graphics.caretDirection();
}
