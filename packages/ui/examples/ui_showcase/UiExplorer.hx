import haxeon.platform.Surface;
import haxeon.platform.WebView;
import haxeon.platform.Window;
import haxeon.platform.event.EventPump;
import haxeon.ui.Renderer.RendererStats;

import haxeon.ui.TextStyle;

import ExplorerCatalog;
import components.PageHeader;
import components.ShowcaseKit;
import components.WebViewSlot;
import haxe.io.Bytes;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.FrameInfo;
import haxeon.ui.Image;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Renderer;
import haxeon.ui.animation.AnimationController;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiDiagnostics;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;
import haxeon.ui.host.UiSurfaceBinding;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.WindowChrome;
import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.SizedBox;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.text.DefaultTextStyle;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextEditorState;
import haxeon.ui.widgets.text.TextField;
import inspector.InspectionOverlay;
import inspector.InspectorPanel;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;
import pages.DecorationsPage;
import pages.EffectsPage;
import pages.ListsPage;
import shell.ExplorerShell;
import shell.OverlayHost;
import testing.ExplorerFocusSequence;
import testing.ExplorerSmokeSequence;
import testing.ExplorerVisualCases;

/** Interactive showcase for the Haxeon UI framework. */
// The page builders are the explorer's own parts, private classes of their modules included.
@:allow(pages)
@:allow(shell.CatalogSidebar)
@:allow(shell.ExplorerShell)
@:allow(shell.TopBar)
@:allow(inspector.InspectionOverlay)
@:allow(inspector.InspectorPanel)
@:allow(ExplorerCatalog)
@:allow(testing.ExplorerVisualCases)
@:allow(testing.ExplorerFocusSequence)
@:allow(testing.ExplorerSoak)
@:allow(components.ShowcaseKit)
@:allow(components.LiveCaption)
@:allow(shell.OverlayHost)
class UiExplorer implements Disposable {
	public static inline var TARGET_FPS:Float = 60.0;
	public static inline var INITIAL_WIDTH:Int = 1320;
	public static inline var INITIAL_HEIGHT:Int = 900;
	static inline var WINDOW_RESIZE_EDGE:Float = 6.0;
	static inline var LIST_COUNT:Int = 10000;
	static inline var LIST_ROW_HEIGHT:Float = 32.0;

	final context:UiContext;
	final state:ExplorerState;
	final renderer:Renderer;
	final fonts:FontCollection;
	final ownsFonts:Bool;
	final frame:LayoutFrame;
	final frameInfo:FrameInfo;
	final platformLabel:String;
	final onOpenWindowDemo:Null<Void->Bool>;
	final onThemeChanged:Null<Bool->Void>;
	final listView:ListView;
	final tweenController:AnimationController;
	final springController:SpringController;
	final demoImage:Image;
	final demoOverlayImage:Image;
	final demoNineSliceImage:Image;
	final demoLoadedImage:Image;
	final demoPixelLinear:Image;
	final demoPixelNearest:Image;
	var nativeSurface:Null<Surface>;
	var nativeWindow:Null<Window>;
	var binding:Null<UiSurfaceBinding>;
	var webView:Null<WebView>;
	var webViewAttempted:Bool = false;
	var webViewSupported:Bool = false;
	var webViewVisible:Bool = false;
	var webViewX:Int = -1;
	var webViewY:Int = -1;
	var webViewWidth:Int = -1;
	var webViewHeight:Int = -1;
	var width:Float;
	var height:Float;
	var framebufferWidth:Int;
	var framebufferHeight:Int;
	var pixelScale:Float;
	var previousTime:Float = -1.0;
	var frames:Int = 0;
	var diagnosticStage:Int = 0;

	public function new(fonts:FontCollection, platformLabel:String,
			?demoImagePath:String,
			?onOpenWindowDemo:Void->Bool, ?onThemeChanged:Bool->Void, ?ownsFonts:Bool) {
		if (fonts == null || fonts.isDisposed())
			throw "UI Explorer requires a live font collection";
		this.fonts = fonts;
		this.ownsFonts = ownsFonts != false;
		state = new ExplorerState();
		this.platformLabel = platformLabel == null ? "NativeKit runtime" : platformLabel;
		this.onOpenWindowDemo = onOpenWindowDemo;
		this.onThemeChanged = onThemeChanged;
		context = new UiContext(null, fonts, makeTheme(state.lightTheme));
		EffectsPage.installStyles(this);
		context.buildContext.styleSheet.rule(StyleSelector.key("retained-layer"), [
			StyleValue.opacity(0.86)
		]);
		renderer = Renderer.create();
		width = INITIAL_WIDTH;
		height = INITIAL_HEIGHT;
		framebufferWidth = INITIAL_WIDTH;
		framebufferHeight = INITIAL_HEIGHT;
		pixelScale = 1.0;
		frame = new LayoutFrame(width, height);
		frameInfo = new FrameInfo(width, height, framebufferWidth, framebufferHeight, pixelScale);
		listView = ListsPage.createListView(this);
		tweenController = new AnimationController(context.animations, value -> {
			state.gestures.tweenValue = value;
		});
		springController = new SpringController(state.gestures.springValue, 180.0, 24.0, 1.0, 0.001,
			context.animations, value -> {
				state.gestures.springValue = value;
			});
		demoImage = createDemoImage(160, 96);
		demoOverlayImage = createOverlayImage(64);
		demoNineSliceImage = createNineSliceImage(48);
		demoLoadedImage = loadDemoImage(demoImagePath);
		demoPixelLinear = createPixelImage(ImageFilter.Linear);
		demoPixelNearest = createPixelImage(ImageFilter.Nearest);
		DecorationsPage.installStyles(this);
	}

	/**
	 * Connects the explorer to the desktop window and surface it draws in, and the pump that feeds them: input,
	 * clipboard, text editing, accessibility, window chrome and the web view page all go through this connection.
	 */
	/** Turns on the UI's checks and cost reports that `diagnostics` asks for. */
	public function diagnose(diagnostics:UiDiagnostics):Void
		context.diagnose(diagnostics);

	public function connect(window:Window, surface:Surface, events:EventPump):Void {
		if (binding != null)
			throw "The explorer is already connected to a window";
		nativeSurface = surface;
		nativeWindow = window;
		webViewSupported = supportsCapability(Capabilities.webview());
		binding = UiSurfaceBinding.attach(context, window, surface, events);
		if (supportsNativeAccessibility())
			context.updateAccessibility(surface);
	}

	/** Opens the separate desktop window used by the custom-chrome showcase page. */
	public function openWindowChromeDemo():Void {
		if (onOpenWindowDemo == null) {
			state.windowChromeStatus = "The second-window demo is available on desktop only.";
			return;
		}
		try {
			state.windowChromeStatus = onOpenWindowDemo()
				? "Demo window opened — drag the header and resize its edges."
				: "The demo window is already open.";
		} catch (error:Dynamic) {
			state.windowChromeStatus = "Could not open the demo window: " + error;
		}
	}

	public function windowChromeStatus():String
		return state.windowChromeStatus;

	/** Changes the explorer palette and keeps any secondary showcase windows in sync. */
	public function setLightTheme(light:Bool):Void {
		if (state.lightTheme == light)
			return;
		state.lightTheme = light;
		context.setTheme(makeTheme(light));
		if (onThemeChanged != null)
			onThemeChanged(light);
	}

	public function toggleTheme():Void
		setLightTheme(!state.lightTheme);

	public function isLightTheme():Bool
		return state.lightTheme;

	public function currentTheme():Theme
		return makeTheme(state.lightTheme);

	function supportsNativeAccessibility():Bool
		return supportsCapability(Capabilities.accessibility());

	function supportsCapability(capability:haxe.Int64):Bool
		return haxe.Int64.compare(haxe.Int64.and(NativeKit.nk_get_capabilities(), capability),
			haxe.Int64.ofInt(0)) != 0;

	public function setViewport(width:Float, height:Float, framebufferWidth:Int,
			framebufferHeight:Int, pixelScale:Float):Void {
		if (width <= 0.0 || height <= 0.0 || framebufferWidth <= 0 || framebufferHeight <= 0 || pixelScale <= 0.0)
			return;
		this.width = width;
		this.height = height;
		this.framebufferWidth = framebufferWidth;
		this.framebufferHeight = framebufferHeight;
		this.pixelScale = pixelScale;
	}

	/** Selects a page/overlay sequence for deterministic desktop smoke coverage. */
	public function setSmokeFrame(frame:Int):Void {
		ExplorerSmokeSequence.apply(state, frame);
	}

	/**
	 * Shows the lists page scrolled `frame` steps of 24 px down its long list, for measuring scroll frames, with
	 * `fillerRows` rows of static labels below it.
	 */
	public function setScrollMeasureFrame(frame:Int, fillerRows:Int):Void {
		state.selectedPage = "lists";
		state.scrollMeasureFillerRows = fillerRows;
		state.inspector.open = false;
		state.listController.jumpTo(0.0, frame * 24.0);
	}

	/**
	 * Closes the inspector: its panel, its picking, and the snapshot it sampled, which is taken again when it opens.
	 */
	public function closeInspector():Void {
		var inspection = state.inspector;
		inspection.open = false;
		inspection.picking = false;
		inspection.hoveredNodeId = 0;
		inspectedTree = 0;
		var live = state.live;
		live.inspectedId = 0;
		live.records = [];
		live.issues = [];
	}

	/** Selects one of the deterministic browser screenshot states, 0-34. */
	/** Shows catalog page `id`, as its navigation entry does; false when the catalog has no such page. */
	public function openPage(id:String):Bool {
		if (ExplorerCatalog.find(id) == null)
			return false;
		state.selectedPage = id;
		state.inspector.selectedNodeId = 0;
		state.inspector.hoveredNodeId = 0;
		state.inspector.tab = "preview";
		return true;
	}

	/**
	 * Applies one of the start options both builds take as arguments, `--page=<id>` (a catalog page) and
	 * `--theme=light|dark`; false for any other argument or an unknown page or theme.
	 */
	public function applyStartOption(argument:String):Bool {
		if (argument.startsWith("--page="))
			return openPage(argument.substr(7));
		return switch argument {
			case "--theme=light":
				setLightTheme(true);
				true;
			case "--theme=dark":
				setLightTheme(false);
				true;
			case _: false;
		}
	}

	public function setVisualCase(caseId:Int):Bool {
		return ExplorerVisualCases.apply(this, caseId);
	}

	public function render(timeSeconds:Float):Void {
		var surface = nativeSurface;
		if (surface == null)
			throw "Connect the explorer to a window before rendering it";
		diagnosticStage = 1;
		frame.setViewport(width, height);
		frame.deltaSeconds = previousTime < 0.0 ? 1.0 / TARGET_FPS : (timeSeconds - previousTime).clamp(0.0, 0.1);
		previousTime = timeSeconds;
		frameInfo.set(width, height, framebufferWidth, framebufferHeight, pixelScale);
		diagnosticStage = 2;
		diagnosticStage = 3;
		try {
			submitRoot(frame);
		} catch (error:Dynamic) {
			diagnosticStage = 10 + context.getDiagnosticStage();
			throw error;
		}
		ExplorerFocusSequence.applyAfterSubmit(this);
		applySmokeSelectState();
		syncWebView();
		// Last, once what follows a submission (focus, the smoke test's select) has moved what the readings show.
		sampleLiveReadings();
		diagnosticStage = 5;
		try {
			context.render(renderer, surface, frameInfo);
		} catch (error:Dynamic) {
			diagnosticStage = 30 + context.getDiagnosticStage();
			throw error;
		}
		frames++;
		diagnosticStage = 0;
	}

	/** Shared-host application hooks; rendering remains owned by UiHostRuntime. */
	public function hostContext():UiContext return context;

	public function submitHostFrame(hostFrame:LayoutFrame):haxeon.ui.core.RenderNode {
		width = hostFrame.width;
		height = hostFrame.height;
		diagnosticStage = 3;
		var submitted = submitRoot(hostFrame);
		ExplorerFocusSequence.applyAfterSubmit(this);
		applySmokeSelectState();
		syncWebView();
		// Last, once what follows a submission (focus, the smoke test's select) has moved what the readings show.
		sampleLiveReadings();
		frames++;
		diagnosticStage = 0;
		return submitted;
	}

	public function dispose():Void {
		if (webView != null) {
			webView.dispose();
			webView = null;
		}
		if (binding != null) {
			binding.dispose();
			binding = null;
		}
		context.dispose();
		renderer.dispose();
		demoNineSliceImage.dispose();
		demoPixelNearest.dispose();
		demoPixelLinear.dispose();
		demoLoadedImage.dispose();
		demoOverlayImage.dispose();
		demoImage.dispose();
		nativeSurface = null;
		nativeWindow = null;
		if (ownsFonts) fonts.dispose();
	}

	function webViewAvailable():Bool
		return webViewSupported;

	function reloadWebView():Void {
		ensureWebView();
		if (webView != null)
			webView.setHtml(webViewDemoHtml());
	}

	function ensureWebView():Void {
		var parent = nativeWindow;
		if (webView != null || webViewAttempted || !webViewSupported || parent == null)
			return;
		webViewAttempted = true;
		try {
			var options = new WebviewOptions();
			options.set_x(-10000);
			options.set_y(-10000);
			options.set_width(1);
			options.set_height(1);
			webView = parent.createWebViewNative(options);
			webView.show(false);
			webView.setHtml(webViewDemoHtml());
		} catch (_:Dynamic) {
			webView = null;
		}
	}

	function syncWebView():Void {
		var shouldShow = state.selectedPage == "webview" && !state.inspector.open && !state.overlays.dialogOpen
			&& !state.overlays.popupOpen && !state.overlays.menuOpen;
		if (!shouldShow) {
			setWebViewVisible(false);
			return;
		}
		ensureWebView();
		if (webView == null)
			return;
		for (record in context.inspect()) {
			if (record.label != WebViewSlot.SemanticLabel || !record.visible)
				continue;
			var left = record.bounds.x.max(record.clipBounds.x);
			var top = record.bounds.y.max(record.clipBounds.y);
			var right = (record.bounds.x + record.bounds.width).min(record.clipBounds.x + record.clipBounds.width);
			var bottom = (record.bounds.y + record.bounds.height).min(record.clipBounds.y + record.clipBounds.height);
			var viewWidth = (right - left).max(0.0).toInt();
			var viewHeight = (bottom - top).max(0.0).toInt();
			var fullyVisible = (left - record.bounds.x).abs() < 0.5 && (top - record.bounds.y).abs() < 0.5
				&& (right - record.bounds.x - record.bounds.width).abs() < 0.5
				&& (bottom - record.bounds.y - record.bounds.height).abs() < 0.5;
			if (!fullyVisible || viewWidth < 2 || viewHeight < 2) {
				setWebViewVisible(false);
				return;
			}
			var viewX = left.toInt();
			var viewY = top.toInt();
			if (viewX != webViewX || viewY != webViewY || viewWidth != webViewWidth || viewHeight != webViewHeight) {
				webView.setBounds(viewX, viewY, viewWidth, viewHeight);
				webViewX = viewX;
				webViewY = viewY;
				webViewWidth = viewWidth;
				webViewHeight = viewHeight;
			}
			setWebViewVisible(true);
			return;
		}
		setWebViewVisible(false);
	}

	function setWebViewVisible(visible:Bool):Void {
		if (webView == null || webViewVisible == visible)
			return;
		webView.show(visible);
		webViewVisible = visible;
	}

	static function webViewDemoHtml():String
		return '<!doctype html><html><head><meta charset="utf-8"><style>
			body{margin:0;background:#101827;color:#e9f1ff;font:16px system-ui;display:grid;place-items:center;height:100vh}
			main{max-width:620px;padding:36px} small{color:#67c7ff;text-transform:uppercase;letter-spacing:.12em}
			h1{font-size:38px;margin:10px 0} p{color:#aebdd2;line-height:1.6}
			button{border:0;border-radius:7px;background:#2f6dcc;color:white;padding:11px 16px;font:inherit}
			#count{display:inline-block;min-width:2ch;font-weight:700}
		</style></head><body><main><small>Native child view</small><h1>Web content inside Haxeon</h1>
		<p>This HTML is rendered by the platform WebView while Haxeon controls the surrounding layout and lifecycle.</p>
		<button onclick="document.getElementById(\'count\').textContent=+document.getElementById(\'count\').textContent+1">
		Interactive count: <span id="count">0</span></button></main></body></html>';

	static function createDemoImage(width:Int, height:Int):Image {
		var pixels = Bytes.alloc(width * height * 4);
		for (y in 0...height)
			for (x in 0...width) {
				var horizon = y < (height * 0.58).toInt();
				var stripe = ((x + y) % 24) < 12;
				var red = horizon ? 45 + (50 * y / height).toInt() : (stripe ? 36 : 49);
				var green = horizon ? 105 + (80 * y / height).toInt() : (stripe ? 122 : 145);
				var blue = horizon ? 190 + (45 * y / height).toInt() : (stripe ? 82 : 96);
				var sunX = x - (width * 0.72).toInt();
				var sunY = y - (height * 0.28).toInt();
				if (sunX * sunX + sunY * sunY < 13 * 13) {
					red = 255;
					green = 190;
					blue = 72;
				}
				var offset = (y * width + x) * 4;
				pixels.set(offset, red);
				pixels.set(offset + 1, green);
				pixels.set(offset + 2, blue);
				pixels.set(offset + 3, 255);
			}
		return Image.create(width, height, ImageFormat.Rgba8, pixels);
	}

	static function createOverlayImage(size:Int):Image {
		var pixels = Bytes.alloc(size * size * 4);
		var center = (size - 1) * 0.5;
		for (y in 0...size)
			for (x in 0...size) {
				var dx = x - center;
				var dy = y - center;
				var inside = dx * dx + dy * dy <= center * center;
				var offset = (y * size + x) * 4;
				pixels.set(offset, inside ? 132 : 0);
				pixels.set(offset + 1, inside ? 92 : 0);
				pixels.set(offset + 2, inside ? 242 : 0);
				pixels.set(offset + 3, inside ? 255 : 0);
			}
		return Image.create(size, size, ImageFormat.Rgba8, pixels);
	}

	static function createNineSliceImage(size:Int):Image {
		var pixels = Bytes.alloc(size * size * 4);
		for (y in 0...size)
			for (x in 0...size) {
				var edge = x < 10 || y < 10 || x >= size - 10 || y >= size - 10;
				var corner = (x < 10 || x >= size - 10) && (y < 10 || y >= size - 10);
				var offset = (y * size + x) * 4;
				pixels.set(offset, corner ? 39 : edge ? 54 : 225);
				pixels.set(offset + 1, corner ? 104 : edge ? 132 : 234);
				pixels.set(offset + 2, corner ? 205 : edge ? 224 : 248);
				pixels.set(offset + 3, 255);
			}
		return Image.create(size, size, ImageFormat.Rgba8, pixels);
	}

	static function loadDemoImage(path:Null<String>):Image {
		if (path != null && path.length > 0) {
			try {
				return Image.loadFile(path);
			} catch (_:Dynamic) {}
		}
		return createDemoImage(160, 96);
	}

	static function createPixelImage(filter:ImageFilter):Image {
		var size = 12;
		var pixels = Bytes.alloc(size * size * 4);
		for (y in 0...size)
			for (x in 0...size) {
				var bright = ((x >> 1) + (y >> 1)) % 2 == 0;
				var offset = (y * size + x) * 4;
				pixels.set(offset, bright ? 248 : 39);
				pixels.set(offset + 1, bright ? 179 : 105);
				pixels.set(offset + 2, bright ? 74 : 214);
				pixels.set(offset + 3, 255);
			}
		return Image.create(size, size, ImageFormat.Rgba8, pixels, filter);
	}

	public function getDiagnosticStage():Int
		return diagnosticStage;

	function applySmokeSelectState():Void {
		if (!state.smokeSelectManaged)
			return;
		if (state.smokeOpenSelect) {
			if (findExpandedCombo() == null) {
				var combo = findCombo();
				if (combo == null || !context.focusWidget(combo))
					throw "UI smoke test could not focus the Select control";
				context.key(UiEventKind.KeyDown, UiKey.Enter);
				submitRoot(frame);
			}
			if (findExpandedCombo() == null)
				throw "UI smoke test could not open the Select control";
		} else if (findExpandedCombo() != null) {
			context.key(UiEventKind.KeyDown, UiKey.Escape);
			submitRoot(frame);
		}
		state.smokeSelectManaged = false;
	}

	function findCombo():Null<WidgetId> {
		var result:Null<WidgetId> = null;
		if (context.root != null)
			context.root.walk(node -> {
				var semantics:Semantics = cast node.semantics;
				if (result != null || semantics == null || semantics.role != AccessibilityRole.ComboBox)
					return;
				result = node.id;
			});
		return result;
	}

	function findExpandedCombo():Null<WidgetId> {
		var result:Null<WidgetId> = null;
		if (context.root != null)
			context.root.walk(node -> {
				if (result != null || node.semantics == null)
					return;
				var semantics:Semantics = cast node.semantics;
				if (semantics.role == AccessibilityRole.ComboBox
					&& semantics.states.contains(AccessibilityState.Expanded))
					result = node.id;
			});
		return result;
	}

	/**
	 * Frames between refreshes of the readings showing them changes (a frame's work, cache counters): the frame after a
	 * refresh does not refresh, so they settle, and counting frames keeps a capture the same from run to run.
	 */
	static inline final RESHOWN_READING_FRAMES = 15;

	var framesSinceReshownReadings = RESHOWN_READING_FRAMES;

	/** What the inspector's snapshot was taken of (inspectedTreeSignature), and the inspector's own state with it. */
	var inspectedTree = 0;

	/**
	 * A signature of what the inspector's snapshot shows: each node's own inputs (RenderNode.fingerprint), its interaction
	 * states and where it was placed. Taken after every frame while the inspector is open, so it builds no text.
	 */
	function inspectedTreeSignature():Int {
		var root = context.root;
		if (root == null)
			return 0;
		var hash = 17;
		root.walk(node -> {
			hash = hash * 31 + node.fingerprint();
			hash = hash * 31 + (cast node.states:Int);
			var placed = node.resolved;
			if (placed != null)
				hash = ((hash * 31 + (placed.x * 4).toInt()) * 31 + (placed.y * 4).toInt()) * 31
					+ (placed.width * 4).toInt() * 7 + (placed.height * 4).toInt();
		});
		return hash;
	}

	/** The focused text editor's latest diagnostics, as it published them (recordTextDiagnostics). */
	var textDiagnostics:Null<TextEditorDiagnostics> = null;

	/**
	 * Copies what the explorer shows of its frames into its state (ExplorerState.live) after every frame, each reading only
	 * when it changed: what reads it builds again then, and once the frames settle the readings do.
	 */
	function sampleLiveReadings():Void {
		var live = state.live, metrics = context.frameMetrics;
		var nodes = pages.OverviewPage.frameNodesText(metrics);
		if (live.frameNodes != nodes)
			live.frameNodes = nodes;
		var diagnostics = pages.TextPage.diagnosticsText(textDiagnostics);
		if (live.textDiagnostics != diagnostics)
			live.textDiagnostics = diagnostics;
		var input = pages.TextPage.textInputStatus(textDiagnostics, context.textInput.platformChecked,
			context.textInput.platformSupported);
		if (live.textInputStatus != input)
			live.textInputStatus = input;
		if (++framesSinceReshownReadings >= RESHOWN_READING_FRAMES) {
			framesSinceReshownReadings = 0;
			var work = pages.GraphicsPage.submitWorkText(metrics),
				cache = pages.GraphicsPage.rasterCacheText(renderer.stats()),
				frame = inspector.InspectorPanel.frameMetricsText(metrics);
			if (live.submitWork != work)
				live.submitWork = work;
			if (live.rasterCache != cache)
				live.rasterCache = cache;
			if (live.frameMetrics != frame)
				live.frameMetrics = frame;
		}
		if (!state.inspector.open)
			return;
		var inspection = state.inspector, target = context.keyboardFocusTarget();
		var focusTarget = target == null ? 0 : target.value;
		var tabHash = 0;
		for (index in 0...inspection.tab.length)
			tabHash = tabHash * 31 + inspection.tab.charCodeAt(index);
		var tree = ((inspectedTreeSignature() * 31 + tabHash) * 31 + inspection.hoveredNodeId) * 31
			+ inspection.selectedNodeId * 7 + focusTarget;
		if (tree == inspectedTree)
			return;
		inspectedTree = tree;
		var root = context.root, chosen = root == null ? null : chooseInspectedNode(root, focusTarget);
		var records:Array<haxeon.ui.core.UiInspector.UiNodeSnapshot> = [];
		if (chosen != null) {
			// What the panel shows of the tree: the node, its ancestry and its first children.
			function add(node:haxeon.ui.core.RenderNode):Void {
				var record = context.inspectNode(node.id);
				if (record != null)
					records.push(record);
			}
			add(chosen);
			var parent = chosen.parent;
			while (parent != null && records.length <= MAX_INSPECTED_ANCESTORS) {
				add(parent);
				parent = parent.parent;
			}
			for (index in 0...chosen.children.length.min(MAX_INSPECTED_CHILDREN))
				add(chosen.children[index]);
		}
		live.inspectedId = chosen == null ? 0 : chosen.id.value;
		live.records = records;
		live.issues = context.auditAccessibility();
	}

	static inline final MAX_INSPECTED_ANCESTORS = 32;
	static inline final MAX_INSPECTED_CHILDREN = 8;

	/**
	 * The node the inspector shows: the hovered one, else the selected one, else the keyboard target when it is in the
	 * preview, else the preview's first visible focusable node with a role.
	 */
	function chooseInspectedNode(root:haxeon.ui.core.RenderNode, focusTarget:Int):Null<haxeon.ui.core.RenderNode> {
		var inspection = state.inspector;
		for (id in [inspection.hoveredNodeId, inspection.selectedNodeId])
			if (id != 0) {
				var node = root.find(new WidgetId(id));
				if (node != null)
					return node;
			}
		if (focusTarget != 0) {
			var node = root.find(new WidgetId(focusTarget));
			if (node != null && inspector.InspectionOverlay.isNodeInPreview(this, node))
				return node;
		}
		var found:Null<haxeon.ui.core.RenderNode> = null;
		root.walk(node -> {
			var placed = node.resolved;
			if (found == null && node.focusable && node.semantics != null && node.semantics.role != null
				&& placed != null
				&& placed.visible && inspector.InspectionOverlay.isNodeInPreview(this, node))
				found = node;
		});
		return found;
	}

	/** Returns the most recent submit/render metrics for the inspector and smoke runs. */
	public function latestFrameMetrics():Null<UiFrameMetrics>
		return context.frameMetrics;

	/** Returns native renderer counters captured through the latest presented frame. */
	public function latestRendererStats():RendererStats
		return renderer.stats();

	/** Prints a compact real-workload style/cache sample for profiling smoke runs. */
	public function printStats():Void {
		var metrics = latestFrameMetrics();
		if (metrics == null)
			return;
		println('nativekit_ui_showcase style_frame=${metrics.frameNumber}' + ' nodes=${metrics.nodeCount}'
			+ ' style_resolutions=${metrics.styleResolutions}' + ' style_changed=${metrics.styleChangedNodes}'
			+ ' style_unchanged=${metrics.styleUnchangedNodes}'
			+ ' invalidated=layout:${metrics.layoutInvalidatedNodes},text:${metrics.textLayoutInvalidatedNodes},'
			+ 'paint:${metrics.paintInvalidatedNodes},composite:${metrics.compositeInvalidatedNodes},'
			+ 'semantics:${metrics.semanticsInvalidatedNodes}'
			+ ' paint_work=${metrics.paintedNodes} rebuilt,${metrics.paintSkippedNodes} skipped,${metrics.emptyPaintNodes} empty'
			+ ' cache_hits=${metrics.styleCacheHits}' + ' cache_misses=${metrics.styleCacheMisses}'
			+ ' cache_entries=${metrics.cachedStyleCount}'
			+ ' submit_mode=${metrics.reusedSubmission ? "reused" : "full"}'
			+ ' submit_ms=${milliseconds(metrics.submitSeconds)}' + ' render_ms=${milliseconds(metrics.renderSeconds)}'
			+ ' total_ms=${milliseconds(metrics.totalSeconds)}'
			+ ' scope_bodies=${context.buildContext.scopeBodiesKept} kept,${context.buildContext.scopeBodiesRebuilt} rebuilt,${context.buildContext.scopeBodiesStale} stale'
			+ ' rebuilt_by=${rebuiltBy(context.buildContext.rebuiltByComponent)}');
	}

	/** The components rebuilt most, as `Name:count,...`. */
	static function rebuiltBy(counts:Map<String, Int>):String {
		var names = [for (name in counts.keys()) name];
		names.sort((a, b) -> (counts.get(b) ?? 0) - (counts.get(a) ?? 0));
		return [for (name in names.slice(0, 8)) '$name:${counts.get(name) ?? 0}'].join(",");
	}

	static function milliseconds(seconds:Float):String
		return '${(seconds * 1000.0 * 100.0).toInt() / 100.0}';

	/**
	 * Submits the explorer's root, a component (ExplorerRoot), which a frame that changed nothing it read reuses whole:
	 * every submission of this context goes through here.
	 */
	function submitRoot(layout:LayoutFrame):haxeon.ui.core.RenderNode
		return context.submit(new ExplorerRoot(this), layout);

	function buildRoot():Stack {
		var rootStyle = new LayoutStyle();
		rootStyle.width = LayoutAxis.grow();
		rootStyle.height = LayoutAxis.grow();
		var layers:Array<StackChild> = [
			new StackChild("explorer-shell", buildShell()),
			new StackChild("window-resize-zones", buildWindowResizeZones(), 0.0, 0.0, -1)
		];
		OverlayHost.appendLayers(this, layers);
		InspectionOverlay.addHighlight(this, layers);
		return new Stack("showcase-root", layers, rootStyle);
	}

	function buildWindowResizeZones():Column {
		var edge = WINDOW_RESIZE_EDGE;
		var rowStyle = new LayoutStyle();
		rowStyle.width = LayoutAxis.grow();
		rowStyle.height = LayoutAxis.fixed(edge);
		rowStyle.direction = LayoutDirection.LeftToRight;
		var middleStyle = new LayoutStyle();
		middleStyle.width = LayoutAxis.grow();
		middleStyle.height = LayoutAxis.grow();
		middleStyle.direction = LayoutDirection.LeftToRight;
		var columnStyle = new LayoutStyle();
		columnStyle.width = LayoutAxis.grow();
		columnStyle.height = LayoutAxis.grow();

		var north = new Row("window-chrome-north", [
			new KeyedView("northwest", resizeZone("northwest", WindowDecorationRegionKind.ResizeNorthwest,
				LayoutAxis.fixed(edge), LayoutAxis.fixed(edge))),
			new KeyedView("north", resizeZone("north", WindowDecorationRegionKind.ResizeNorth,
				LayoutAxis.grow(), LayoutAxis.fixed(edge))),
			new KeyedView("northeast", resizeZone("northeast", WindowDecorationRegionKind.ResizeNortheast,
				LayoutAxis.fixed(edge), LayoutAxis.fixed(edge)))
		], rowStyle);
		var middle = new Row("window-chrome-middle", [
			new KeyedView("west", resizeZone("west", WindowDecorationRegionKind.ResizeWest,
				LayoutAxis.fixed(edge), LayoutAxis.grow())),
			new KeyedView("center", new SizedBox("window-chrome-center", new Text(""),
				LayoutAxis.grow(), LayoutAxis.grow())),
			new KeyedView("east", resizeZone("east", WindowDecorationRegionKind.ResizeEast,
				LayoutAxis.fixed(edge), LayoutAxis.grow()))
		], middleStyle);
		var south = new Row("window-chrome-south", [
			new KeyedView("southwest", resizeZone("southwest", WindowDecorationRegionKind.ResizeSouthwest,
				LayoutAxis.fixed(edge), LayoutAxis.fixed(edge))),
			new KeyedView("south", resizeZone("south", WindowDecorationRegionKind.ResizeSouth,
				LayoutAxis.grow(), LayoutAxis.fixed(edge))),
			new KeyedView("southeast", resizeZone("southeast", WindowDecorationRegionKind.ResizeSoutheast,
				LayoutAxis.fixed(edge), LayoutAxis.fixed(edge)))
		], rowStyle);
		return new Column("window-chrome-zones", [
			new KeyedView("north", north),
			new KeyedView("middle", middle),
			new KeyedView("south", south)
		], columnStyle);
	}

	function resizeZone(key:String, kind:WindowDecorationRegionKind,
			width:LayoutAxis, height:LayoutAxis):View
		return new WindowChrome(key, kind, new SizedBox(key + "-box", new Text(""), width, height));

	function buildShell():View {
		return ExplorerShell.build(this);
	}

	function buildPage():View {
		var items:Array<KeyedView> = [];
		var page = ExplorerCatalog.find(state.selectedPage);
		if (page == null)
			page = ExplorerCatalog.find("overview");
		if (page != null)
			page.builder(this, items);
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.fit();
		style.childGap = 16.0;
		// The scroll view's gutter, which its overlay scrollbar draws in (ExplorerShell).
		style.padding = new Insets(0.0, 0.0, 22.0, 0.0);
		var pageContent = new Column("page-content-" + (page == null ? "overview" : page.id), items, style);
		return new DefaultTextStyle(pageContent,
			TextStyleOverride.paragraph(TextWrap.WordCharacter));
	}

	function pageHeading(items:Array<KeyedView>, title:String, description:String):Void {
		PageHeader.append(items, title, description);
	}

	function buildInspector():View
		return new inspector.InspectorView(this);

	function textField():TextField {
		return ShowcaseKit.textField(this);
	}

	function textArea():TextField
		return ShowcaseKit.textArea(this);

	/** Focuses a text editor by its semantic label for showcase test controls. */
	function focusTextEditor(label:String):Bool {
		for (record in context.inspect())
			if (record.visible && record.enabled && record.focusable && record.label == label)
				return context.focusWidget(new WidgetId(record.id));
		return false;
	}

	/** Sends a platform-equivalent editing shortcut to a named showcase editor. */
	function textCommand(label:String, key:UiKey):Bool {
		if (!focusTextEditor(label))
			return false;
		var modifiers = #if (mac || ios) UiModifier.Super;
		#else
		UiModifier.Control;
		#end
		context.key(UiEventKind.KeyDown, key, modifiers);
		return true;
	}

	function recordTextDiagnostics(value:TextEditorDiagnostics):Void {
		if (value == null)
			return;
		// Published as the editor is laid out: kept here, and shown once sampled (sampleLiveReadings).
		if (value.focused)
			textDiagnostics = value;
		else if (textDiagnostics != null && textDiagnostics.key == value.key)
			textDiagnostics = null;
	}

	function recordTextClipboardAction(action:String):Void
		state.textLastClipboardAction = action;

	function recordTextSubmit(label:String):Void
		state.textLastSubmit = label;

	function slider():Slider
		return ShowcaseKit.slider(this);

	function button(label:String, key:String, @:escaping action:Void->Void, selected:Bool = false):Button
		return ShowcaseKit.button(this, label, key, action, selected);

	function disabledButton(label:String):Button
		return ShowcaseKit.disabledButton(this, label);

	function panel(key:String, children:Array<KeyedView>):Column
		return ShowcaseKit.panel(this, key, children);

	function panelStyle(?fixedWidth:Float):LayoutStyle
		return ShowcaseKit.panelStyle(this, fixedWidth);

	function columnStyle(width:Float, height:Float):LayoutStyle
		return ShowcaseKit.columnStyle(this, width, height);

	function rowStyle(gap:Float):LayoutStyle
		return ShowcaseKit.rowStyle(gap);

	function fixedBoxStyle(width:Float, height:Float):LayoutStyle
		return ShowcaseKit.fixedBoxStyle(this, width, height);

	function colorTile(label:String, background:Color, growWeight:Float = 1.0):View
		return ShowcaseKit.colorTile(label, background, growWeight);

	function stackDemo():View
		return ShowcaseKit.stackDemo(this);

	function keyed(key:String, view:View):KeyedView
		return ShowcaseKit.keyed(key, view);

	function text(value:String, ?color:Color):Text
		return ShowcaseKit.text(value, color);

	function heading(value:String):Text
		return ShowcaseKit.heading(value);

	function caption(value:String):Text
		return ShowcaseKit.caption(value);

	function label(value:String):Text
		return ShowcaseKit.label(value);

	function paletteBackground():Color
		return ShowcaseKit.paletteBackground(this);

	function paletteSidebar():Color
		return ShowcaseKit.paletteSidebar(this);

	function paletteText():Color
		return ShowcaseKit.paletteText(this);

	function paletteMuted():Color
		return ShowcaseKit.paletteMuted(this);

	public static function makeTheme(light:Bool):Theme
		return light ? Theme.light() : Theme.dark();

	static inline function color(red:Float, green:Float, blue:Float, alpha:Float = 1.0):Color
		return ShowcaseKit.color(red, green, blue, alpha);

	static inline function clamp(value:Float, minimum:Float, maximum:Float):Float
		return value < minimum ? minimum : value > maximum ? maximum : value;

	static function containsInsensitive(value:String, needle:String):Bool {
		if (needle.length == 0)
			return true;
		if (needle.length > value.length)
			return false;
		for (start in 0...(value.length - needle.length + 1)) {
			var match = true;
			for (offset in 0...needle.length) {
				if (lowerAscii(value.charCodeAt(start + offset)) != lowerAscii(needle.charCodeAt(offset))) {
					match = false;
					break;
				}
			}
			if (match)
				return true;
		}
		return false;
	}

	static inline function lowerAscii(code:Int):Int
		return code >= 65 && code <= 90 ? code + 32 : code;
}
