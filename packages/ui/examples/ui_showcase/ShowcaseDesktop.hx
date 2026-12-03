import haxeon.platform.Runtime;
import haxeon.platform.SurfaceFrameSubscription;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.event.PlatformEvent;
import nativekit.ffi.NativeKitTypes.SurfaceOptions as NativeSurfaceOptions;
import nativekit.ffi.NativeKitTypes.WindowOptions as NativeWindowOptions;

import haxeon.ui.FontCollection;

import WindowChromeDemo;
import haxeon.platform.PlatformError;
import haxeon.ui.core.UiDiagnostics;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitConstants;
import nativekit.ffi.NativeKitGpu;
import nativekit.ffi.NativeKitTypes;
import std.process.Environment;
import std.text.Numbers;
import testing.ExplorerSoak;

private class ShowcaseFrameState {
	public var running:Bool = true;
	public var ready:Bool = false;
	public var logicalWidth:Float = 0.0;
	public var logicalHeight:Float = 0.0;
	public var framebufferWidth:Int = 0;
	public var framebufferHeight:Int = 0;
	public var scale:Float = 1.0;
	public var rendered:Int = 0;
	public var callbackFailed:Bool = false;
	public var callbackError:Null<Dynamic> = null;
	public var graphics:Null<Showcase> = null;
	public var explorer:Null<UiExplorer> = null;
}

/** Desktop frame-loop host for the NativeKit UI Explorer. */
class ShowcaseDesktop {
	/** Frames a soak checkpoint renders of the settled state before it reads memory: about half a second. */
	static inline final SOAK_SETTLE_FRAMES = 30;

	static function platformName():String {
		return switch Environment.operatingSystem() {
			case Windows: "WINDOWS";
			case MacOs: "MACOS";
			case Linux: "LINUX";
			case other: '$other'.toUpperCase();
		};
	}

	static function graphicsApiName(api:GraphicsApi):String {
		return switch (api) {
			case GraphicsApi.D3d11: "D3D11";
			case GraphicsApi.Metal: "METAL";
			case GraphicsApi.OpenglEs: "GLES";
			case GraphicsApi.Vulkan: "VULKAN";
			default: "OPENGL";
		};
	}

	static function has(args:Array<String>, name:String):Bool
		return args.indexOf(name) >= 0;

	static function main():Int {
		var args = Environment.arguments();
		var smoke = has(args, "--smoke-test");
		var uiSmoke = has(args, "--ui-smoke-test");
		// Scrolls the lists page a little every frame, to measure what a scroll frame costs. It submits through the
		// retained path, as a static frame does: after the first frame only the list's controller changes, and that is tracked.
		var uiScrollMeasureLarge = has(args, "--ui-scroll-measure-large");
		var uiScrollMeasure = uiScrollMeasureLarge || has(args, "--ui-scroll-measure");
		var uiStaticFrame = has(args, "--ui-static-frame");
		var uiWindowChromeTest = has(args, "--ui-window-chrome-test");
		var staticFrame = has(args, "--static-frame");
		var printStats = has(args, "--stats");
		var startOptions:Array<String> = [];
		var uiVisualCase = -1;
		var uiVisualFrameLimit = 1;
		// A random walk of real input over the explorer for this many frames (ExplorerSoak), then its memory checkpoints.
		var uiSoakFrames = 0;
		var uiSoakSeed = 1;
		var uiSoakAllocationCensus:Null<String> = null;
		for (arg in args)
			if (arg.startsWith("--ui-visual-case=")) {
				switch Numbers.parseInt(arg.removePrefix("--ui-visual-case=")) {
					case Ok(parsed): uiVisualCase = parsed;
					case Err(_): return 2;
				}
			} else if (arg.startsWith("--page=") || arg.startsWith("--theme=")) {
				startOptions.push(arg);
			} else if (arg.startsWith("--ui-visual-frames=")) {
				switch Numbers.parseInt(arg.removePrefix("--ui-visual-frames=")) {
					case Ok(parsed) if (parsed > 0): uiVisualFrameLimit = parsed;
					case _: return 2;
				}
			} else if (arg.startsWith("--ui-soak=")) {
				switch Numbers.parseInt(arg.removePrefix("--ui-soak=")) {
					case Ok(parsed) if (parsed >= ExplorerSoak.tourFrames() + 10): uiSoakFrames = parsed;
					case _: return 2;
				}
			} else if (arg.startsWith("--ui-soak-seed=")) {
				switch Numbers.parseInt(arg.removePrefix("--ui-soak-seed=")) {
					case Ok(parsed): uiSoakSeed = parsed;
					case Err(_): return 2;
				}
			} else if (arg.startsWith("--ui-soak-alloc-census=")) {
				var path = arg.removePrefix("--ui-soak-alloc-census=");
				if (path == "") return 2;
				uiSoakAllocationCensus = path;
			}
		// The process shows the Graphics Lab (a fixed rendering workload) or the explorer, chosen here; it never switches.
		var graphicsMode = smoke || staticFrame;
		var initialWidth = graphicsMode ? 900 : UiExplorer.INITIAL_WIDTH;
		var initialHeight = graphicsMode ? 650 : UiExplorer.INITIAL_HEIGHT;
		for (arg in args)
			if (arg != "--smoke-test" && arg != "--ui-smoke-test" && arg != "--ui-scroll-measure"
				&& arg != "--ui-scroll-measure-large"
				&& arg != "--ui-static-frame"
				&& arg != "--ui-window-chrome-test" && arg != "--static-frame" && arg != "--stats"
				&& arg.indexOf("--ui-visual-case=") != 0 && arg.indexOf("--ui-visual-frames=") != 0
				&& arg.indexOf("--ui-soak=") != 0 && arg.indexOf("--ui-soak-seed=") != 0
				&& arg.indexOf("--ui-soak-alloc-census=") != 0
				&& arg.indexOf("--page=") != 0 && arg.indexOf("--theme=") != 0
				&& !Runtime.ownsArgument(arg))
				return 2;

		// The runtime owns NativeKit, the event pump, and the window with its surface: disposing it releases them all.
		var runtime:Null<Runtime> = null;
		var eventSubscription:Null<EventSubscription> = null;
		var graphics:Null<Showcase> = null;
		var explorer:Null<UiExplorer> = null;
		var chromeDemo:Null<WindowChromeDemo> = null;
		var frameSubscription:Null<SurfaceFrameSubscription> = null;
		var chromeTestResult:Int = -1;
		var result = 0;
		try {
			// Whatever is made below is released however this block ends: at the end, an early return or an error.
			defer {
				if (graphics != null)
					graphics.dispose();
				if (chromeDemo != null)
					chromeDemo.dispose();
				if (frameSubscription != null)
					frameSubscription.dispose();
				if (explorer != null)
					explorer.dispose();
				if (eventSubscription != null)
					eventSubscription.dispose();
				if (runtime != null)
					runtime.dispose();
			}
			var init = new InitOptions();
			init.set_api_version(NativeKit.nk_api_version());
			init.set_event_queue_capacity(64);
			var activeRuntime = Runtime.startNative(init);
			runtime = activeRuntime;

			var windowOptions = new NativeWindowOptions();
			windowOptions.set_width(initialWidth);
			windowOptions.set_height(initialHeight);
			windowOptions.set_title("Haxeon UI Explorer");
			windowOptions.set_flags(WindowFlags.Resizable);
			windowOptions.set_owner(WindowHandle.invalid());
			windowOptions.set_kind(WindowKind.Normal);
			var window = activeRuntime.createWindowNative(windowOptions);
			var windowId = window.nativeHandle().rawValue;

			var surfaceOptions = new NativeSurfaceOptions();
			var graphicsApi:GraphicsApi = NativeKitGpu.nkgpu_default_graphics_api();
			var surfaceFlags = SurfaceFlags.Stencil;
			if (graphicsApi == GraphicsApi.Opengl) {
				surfaceFlags = SurfaceFlags.ForwardCompatible | SurfaceFlags.Stencil;
				surfaceOptions.set_major_version(3);
				surfaceOptions.set_minor_version(3);
			}
			surfaceOptions.set_flags(surfaceFlags);
			surfaceOptions.set_api(graphicsApi);
			surfaceOptions.set_width(initialWidth);
			surfaceOptions.set_height(initialHeight);
			var frameSurface = window.createSurfaceNative(surfaceOptions);
			var surfaceId = frameSurface.nativeHandle().rawValue;
			var running = true;
			var started = Date.now().getTime();
			var activePump = activeRuntime.events;
			var frameState = new ShowcaseFrameState();
			frameState.logicalWidth = initialWidth;
			frameState.logicalHeight = initialHeight;

			if (graphicsMode) {
				var fonts = FontCollection.create();
				try {
					fonts.addDefaultFonts();
					graphics = new Showcase(fonts);
				} catch (error:Dynamic) {
					fonts.dispose();
					throw error;
				}
				graphics.setViewport(frameState.logicalWidth, frameState.logicalHeight);
			} else {
				var fonts = FontCollection.create();
				try {
					fonts.addDefaultFonts();
					explorer = new UiExplorer(fonts,
						'${platformName()} · ${graphicsApiName(graphicsApi)}',
						Environment.variable("NKUI_SHOWCASE_IMAGE_PATH"), () -> {
							if (chromeDemo != null && !chromeDemo.isCloseRequested())
								return false;
							if (chromeDemo != null) {
								chromeDemo.dispose();
								chromeDemo = null;
							}
							try {
								var theme = explorer == null ? UiExplorer.makeTheme(true) : explorer.currentTheme();
								chromeDemo = WindowChromeDemo.open(activeRuntime, graphicsApi, window, theme);
								return true;
							} catch (error:Dynamic) {
								println("nativekit_ui_showcase window_chrome: " + error);
								chromeDemo = null;
								return false;
							}
						}, light -> {
						if (chromeDemo != null)
							chromeDemo.setTheme(UiExplorer.makeTheme(light));
					});
				} catch (error:Dynamic) {
					fonts.dispose();
					throw error;
				}
				explorer.diagnose(UiDiagnostics.parse(Environment.variable));
				explorer.connect(window, frameSurface, activePump);
				for (option in startOptions)
					if (!explorer.applyStartOption(option))
						return 2;
				if (uiVisualCase >= 0 && !explorer.setVisualCase(uiVisualCase))
					return 2;
				explorer.setViewport(frameState.logicalWidth, frameState.logicalHeight, initialWidth,
					initialHeight, 1.0);
			}
			frameState.graphics = graphics;
			frameState.explorer = explorer;
			var soak = uiSoakFrames > 0 && explorer != null ? new ExplorerSoak(uiSoakSeed) : null;
			// The first checkpoint follows the tour of every page and some of the walk, at two fifths of the run.
			var soakWarmUp = (uiSoakFrames * 2 / 5).max(ExplorerSoak.tourFrames() + 3).toInt();
			var soakBefore:Null<testing.ExplorerSoak.SoakMemory> = null;
			var soakFailure:Null<String> = null;
			var renderFrame = (framebufferWidth:Int, framebufferHeight:Int) -> {
				if (!frameState.ready || !frameState.running || framebufferWidth <= 0 || framebufferHeight <= 0)
					return;
				frameState.framebufferWidth = framebufferWidth;
				frameState.framebufferHeight = framebufferHeight;
				var elapsed = (Date.now().getTime() - started) / 1000.0;
				if (staticFrame || uiStaticFrame)
					elapsed = 0.0;
				if (frameState.graphics != null) {
					var activeGraphics = frameState.graphics;
					activeGraphics.encodeFrame(elapsed, frameState.logicalWidth, frameState.logicalHeight,
						framebufferWidth, framebufferHeight, frameState.scale, staticFrame);
					activeGraphics.render(frameSurface, frameState.logicalWidth, frameState.logicalHeight,
						framebufferWidth, framebufferHeight, frameState.scale);
				} else if (frameState.explorer != null) {
					if (uiSmoke)
						frameState.explorer.setSmokeFrame(frameState.rendered);
					else if (uiScrollMeasure)
						frameState.explorer.setScrollMeasureFrame(frameState.rendered, uiScrollMeasureLarge ? 260 : 0);
					else if (uiStaticFrame)
						frameState.explorer.setSmokeFrame(1);
					// The two checkpoints each render SOAK_SETTLE_FRAMES frames of the settled state, then read memory: enough for
					// the live readings it shows to be sampled again (UiExplorer.sampleLiveReadings).
					var soakCheckpoint = uiSoakFrames > 0 && (frameState.rendered == soakWarmUp
						|| frameState.rendered == uiSoakFrames - 1);
					var soakSettling = uiSoakFrames > 0 && ((frameState.rendered >= soakWarmUp - SOAK_SETTLE_FRAMES + 1
						&& frameState.rendered <= soakWarmUp)
						|| frameState.rendered >= uiSoakFrames - SOAK_SETTLE_FRAMES);
					if (soak != null) {
						if (soakSettling)
							soak.settle(frameState.explorer);
						else
							soak.step(frameState.explorer, frameState.rendered, frameState.logicalWidth,
								frameState.logicalHeight);
					}
					frameState.explorer.setViewport(frameState.logicalWidth, frameState.logicalHeight,
						framebufferWidth, framebufferHeight, frameState.scale);
					frameState.explorer.render(elapsed);
					if (soakCheckpoint) {
						if (soakBefore != null && uiSoakAllocationCensus != null)
							ExplorerSoak.endAllocationCensus(uiSoakAllocationCensus);
						var reading = ExplorerSoak.measure(frameState.explorer, 'soak-${frameState.rendered}');
						println('nativekit_ui_showcase soak frame=${frameState.rendered} $reading');
						if (soakBefore == null) {
							soakBefore = reading;
							if (uiSoakAllocationCensus != null) ExplorerSoak.beginAllocationCensus();
						} else {
							soakFailure = ExplorerSoak.growth(soakBefore, reading);
							println('nativekit_ui_showcase soak '
								+ ExplorerSoak.allocation(soakBefore, reading, frameState.rendered - soakWarmUp));
						}
					}
				}
				frameState.rendered++;
				if (staticFrame || (uiVisualCase >= 0 && frameState.rendered >= uiVisualFrameLimit)
					|| ((smoke || uiSmoke || uiStaticFrame) && frameState.rendered >= 30)
					|| (uiScrollMeasure && frameState.rendered >= 60)
					|| (uiSoakFrames > 0 && frameState.rendered >= uiSoakFrames))
					frameState.running = false;
			};

			eventSubscription = activePump.listen(value -> {
				if (chromeDemo != null)
					chromeDemo.handleEvent(value);
				switch (value) {
					case WindowClose(source) if (source.rawValue == windowId):
						running = false;
						frameState.running = false;
					case WindowResize(source, width, height) if (source.rawValue == windowId):
						frameSurface.setBounds(0, 0, width, height);
						frameState.logicalWidth = width;
						frameState.logicalHeight = height;
					case WindowScaleChanged(source, newScale) if (source.rawValue == windowId):
						frameState.scale = newScale;
					case SurfaceReady(source) if (source.rawValue == surfaceId):
						frameState.ready = true;
						var size = NativeKit.nk_surface_get_framebuffer_size(frameSurface.nativeHandle());
						if (size.status != Result.Ok)
							throw "framebuffer size query failed";
						frameState.framebufferWidth = size.out_width;
						frameState.framebufferHeight = size.out_height;
						var windowScale = NativeKit.nk_window_get_scale(window.nativeHandle());
						if (windowScale.status != Result.Ok)
							throw "window scale query failed";
						frameState.scale = windowScale.out_scale;
						if (graphics != null)
							graphics.setViewport(frameState.logicalWidth, frameState.logicalHeight);
						if (explorer != null)
							explorer.setViewport(frameState.logicalWidth, frameState.logicalHeight,
								frameState.framebufferWidth, frameState.framebufferHeight,
								frameState.scale);
						if (frameSubscription == null)
							frameSubscription = frameSurface.onFrame((width, height) -> {
								try {
									if (!uiWindowChromeTest)
										renderFrame(width, height);
									if (!uiWindowChromeTest && frameState.running)
										frameSurface.requestFrame();
								} catch (error:Dynamic) {
									frameState.callbackFailed = true;
									frameState.callbackError = error;
									frameState.running = false;
								}
							});
						frameSurface.requestFrame();
						if (uiWindowChromeTest && chromeDemo == null && explorer != null) {
							try {
								chromeDemo = WindowChromeDemo.open(activeRuntime, graphicsApi, window,
									explorer.currentTheme());
								chromeDemo.enableDiagnosticRun(3, () -> {
									if (chromeDemo == null)
										return;
									var failureMessage = chromeDemo.failureMessage();
									if (failureMessage != null) {
										println("nativekit_ui_showcase window_chrome_test: " + failureMessage);
										chromeTestResult = 22;
									} else if (chromeDemo.renderedFrameCount() <= 0) {
										println("nativekit_ui_showcase window_chrome_test: "
											+ "no demo frame rendered");
										chromeTestResult = 23;
									} else {
										println('nativekit_ui_showcase window_chrome_test: '
											+ 'PASS frames=${chromeDemo.renderedFrameCount()}');
										chromeTestResult = 0;
									}
									frameState.running = false;
									running = false;
								});
							} catch (error:Dynamic) {
								println("nativekit_ui_showcase window_chrome_test: open failed: "
									+ error);
								chromeTestResult = 21;
								running = false;
								frameState.running = false;
							}
						}
					case SurfaceResize(source, width, height, newFramebufferWidth, newFramebufferHeight)
						if (source.rawValue == surfaceId):
						frameState.logicalWidth = width;
						frameState.logicalHeight = height;
						frameState.framebufferWidth = newFramebufferWidth;
						frameState.framebufferHeight = newFramebufferHeight;
						if (graphics != null)
							graphics.setViewport(frameState.logicalWidth, frameState.logicalHeight);
						if (explorer != null)
							explorer.setViewport(frameState.logicalWidth, frameState.logicalHeight,
								frameState.framebufferWidth, frameState.framebufferHeight,
								frameState.scale);
					case SurfaceLost(source) if (source.rawValue == surfaceId):
						frameState.ready = false;
					case PointerMove(source, x, y) if (source.rawValue == windowId):
						if (graphics != null)
							graphics.updatePointer(x, y);
					case PointerButton(source, _, action, _, x, y) if (source.rawValue == windowId):
						if (graphics != null)
							graphics.pointerButton(x, y, action == InputAction.Press);
					case Key(source, key, _, action, _) if (source.rawValue == windowId
						&& action == InputAction.Press && key == Key.Escape):
						running = false;
						frameState.running = false;
					case _:
				}
			});

			while (running) {
				var hadEvent = activePump.poll();
				if (chromeDemo != null && chromeDemo.isCloseRequested() && chromeTestResult < 0) {
					var closingDemo = chromeDemo;
					chromeDemo = null;
					var failureMessage = closingDemo.failureMessage();
					if (uiWindowChromeTest) {
						if (failureMessage != null) {
							println("nativekit_ui_showcase window_chrome_test: " + failureMessage);
							chromeTestResult = 22;
						} else if (closingDemo.renderedFrameCount() <= 0) {
							println("nativekit_ui_showcase window_chrome_test: no demo frame rendered");
							chromeTestResult = 23;
						} else {
							println('nativekit_ui_showcase window_chrome_test: PASS frames=${closingDemo.renderedFrameCount()}');
							chromeTestResult = 0;
						}
						running = false;
						frameState.running = false;
					} else if (failureMessage != null)
						println("nativekit_ui_showcase window_chrome: " + failureMessage);
					closingDemo.dispose();
				}
				if (frameState.callbackFailed) {
					var callbackError = frameState.callbackError;
					throw callbackError == null ? "surface frame callback failed" : callbackError;
				}
				if (!frameState.running)
					running = false;
				else if (!hadEvent)
					activePump.wait(1.0 / Showcase.TARGET_FPS);
			}
			if ((printStats || smoke || staticFrame) && graphics != null)
				graphics.printStats();
			if ((printStats || uiSmoke || uiStaticFrame) && explorer != null)
				explorer.printStats();
			if (uiSmoke || uiStaticFrame)
				println('nativekit_ui_showcase explorer_frames=${frameState.rendered}');
			result = chromeTestResult < 0 ? (frameState.rendered > 0 ? 0 : 17) : chromeTestResult;
			if (uiSoakFrames > 0) {
				if (frameState.rendered < uiSoakFrames) {
					println('nativekit_ui_showcase soak: stopped after ${frameState.rendered} of $uiSoakFrames frames');
					result = 24;
				} else if (soakFailure != null) {
					println('nativekit_ui_showcase soak: $soakFailure (seed $uiSoakSeed)');
					result = 24;
				} else {
					println('nativekit_ui_showcase soak: PASS frames=$uiSoakFrames seed=$uiSoakSeed');
					if (explorer != null)
						ExplorerSoak.releaseCheck(explorer);
				}
			}
		} catch (error:Dynamic) {
			if (error is PlatformError) {
				var platformError:PlatformError = cast error;
				println('nativekit_ui_showcase: ${platformError.message}');
			} else
				println("nativekit_ui_showcase: " + error);
			result = 20;
		}
		return result;
	}
}
