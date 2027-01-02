import haxeon.platform.event.EventPump;
import haxeon.platform.window.Surface;
import haxeon.platform.window.WebView;
import haxeon.platform.window.Window;
import haxeon.ui.Renderer.RendererStats;

import haxeon.ui.TextStyle;

import ExplorerCatalog;
import components.PageHeader;
import components.ShowcaseKit;
import components.WebViewSlot;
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
import haxeon.ui.core.Command;
import haxeon.ui.core.CommandRegistry;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.Shortcut;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiDiagnostics;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.host.UiSurfaceBinding;
import haxeon.ui.semantics.AccessibilityAudit.AccessibilityIssue;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics.AccessibilityState;
import haxeon.ui.style.Density;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.Keyed;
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
import nativekit.ffi.NativeKitWindowTypes;
import pages.DecorationsPage;
import pages.EffectsPage;
import pages.ListsPage;
import pages.StyledTextPage;
import shell.ExplorerShell;
import shell.OverlayHost;
import std.bytes.Bytes;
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
	public static inline final TARGET_FPS:Float = 60.0;
	public static inline final INITIAL_WIDTH:Int = 1320;
	public static inline final INITIAL_HEIGHT:Int = 900;
	static inline final WINDOW_RESIZE_EDGE:Float = 6.0;
	static inline final LIST_COUNT:Int = 10000;
	static inline final LIST_ROW_HEIGHT:Float = 32.0;
	static inline final LIST_HEIGHT:Float = 350.0;

	final context:UiContext;
	final paletteCommands:CommandRegistry;
	final state:ExplorerState;
	final fonts:FontCollection;
	final ownsFonts:Bool;
	final platformLabel:String;
	final onOpenWindowDemo:Null<() -> Bool>;
	final onThemeChanged:Null<(Bool) -> Void>;
	var listView:Null<ListView> = null;
	final tweenController:AnimationController;
	final springController:SpringController;
	final demoImage:Image;
	final demoOverlayImage:Image;
	final demoNineSliceImage:Image;
	final demoLoadedImage:Image;
	final demoPixelLinear:Image;
	final demoPixelNearest:Image;
	var nativeWindow:Null<Window>;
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
	var frames:Int = 0;
	var diagnosticStage:Int = 0;

	public function new(fonts:FontCollection, platformLabel:String,
			?demoImagePath:String,
			?onOpenWindowDemo:() -> Bool, ?onThemeChanged:(Bool) -> Void, ?ownsFonts:Bool) {
		if (fonts == null || fonts.isDisposed())
			throw Exception("UI Explorer requires a live font collection");
		this.fonts = fonts;
		this.ownsFonts = ownsFonts != false;
		state = ExplorerState();
		this.platformLabel = platformLabel ?? "NativeKit runtime";
		this.onOpenWindowDemo = onOpenWindowDemo;
		this.onThemeChanged = onThemeChanged;
		context = UiContext(null, fonts, makeTheme(state.lightTheme));
		context.density = state.density;
		paletteCommands = CommandRegistry();
		context.buildContext.styleSheet.rule(StyleSelector.id("retained-layer"), [
			StyleValue.opacity(0.86)
		]);
		width = INITIAL_WIDTH;
		height = INITIAL_HEIGHT;
		tweenController = AnimationController(context.animations, value -> {
			state.gestures.tweenValue = value;
		});
		springController = SpringController(state.gestures.springValue, 180.0, 24.0, 1.0, 0.001,
			context.animations, value -> {
				state.gestures.springValue = value;
			});
		demoImage = createDemoImage(160, 96);
		demoOverlayImage = createOverlayImage(64);
		demoNineSliceImage = createNineSliceImage(48);
		demoLoadedImage = loadDemoImage(demoImagePath);
		demoPixelLinear = createPixelImage(ImageFilter.Linear);
		demoPixelNearest = createPixelImage(ImageFilter.Nearest);
		EffectsPage.installStyles(this);
		listView = ListsPage.createListView(this);
		DecorationsPage.installStyles(this);
		StyledTextPage.installStyles(this);
		populatePaletteCommands();
		registerGlobalShortcuts();
	}

	/** Turns on the UI's checks and cost reports that `diagnostics` asks for. */
	public function diagnose(diagnostics:UiDiagnostics):Void
		context.diagnose(diagnostics);

	/** Gives the web view page the desktop window it opens its view in, where the platform has web views. */
	public function attachWindow(window:Window):Void {
		nativeWindow = window;
		webViewSupported = supportsCapability(Capabilities.Webview);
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
		} catch (error:Exception) {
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
		applyTextSize();
		if (onThemeChanged != null)
			onThemeChanged(light);
	}

	public function toggleTheme():Void
		setLightTheme(!state.lightTheme);

	public function isLightTheme():Bool
		return state.lightTheme;

	public function currentTheme():Theme
		return makeTheme(state.lightTheme);

	/** Switches control sizing between Pointer and Touch density. */
	public function setDensity(density:Density):Void {
		if (state.density == density)
			return;
		state.density = density;
		context.density = density;
	}

	public function toggleDensity():Void
		setDensity(state.density == Density.Pointer ? Density.Touch : Density.Pointer);

	/** The Explorer's own text size, over the user's system setting (the environment's text scale), which it keeps. */
	public function textScale():Float
		return state.textSize;

	/**
	 * Shows the Explorer at `scale` times its default text size, on top of the user's: it scales the theme's root size,
	 * which every rem counts, so what is sized in rems follows.
	 */
	public function setTextScale(scale:Float):Void {
		state.textSize = scale;
		applyTextSize();
	}

	function applyTextSize():Void
		context.buildContext.theme.tokens.rootFontSize = 16.0 * state.textSize;

	/** Steps the text size up by a quarter to 150%, then back to 100%. */
	public function cycleTextScale():Void {
		var scale = textScale();
		setTextScale(scale >= 1.5 ? 1.0 : ((scale + 0.25) * 4.0).floor() / 4.0);
	}

	/** `amount` rems at the Explorer's text size, for the showcase's own sizes. */
	public function rem(amount:Float):Float
		return context.buildContext.rem(amount);

	public function currentDensity():Density
		return state.density;

	public function openCommandPalette():Void
		state.commandPaletteOpen = true;

	public function closeCommandPalette():Void
		state.commandPaletteOpen = false;

	public function toggleCommandPalette():Void
		state.commandPaletteOpen = !state.commandPaletteOpen;

	public function toggleSidebar():Void
		state.sidebarOpen = !state.sidebarOpen;

	public function toggleInspector():Void {
		if (state.inspector.picking) {
			state.inspector.picking = false;
			state.inspector.hoveredNodeId = 0;
		} else if (state.inspector.open) {
			closeInspector();
		} else {
			state.inspector.open = true;
			state.inspector.picking = width >= 880.0;
			state.inspector.hoveredNodeId = width >= 880.0 ? InspectionOverlay.pointerTarget(this) : 0;
		}
	}

	/** Selects and pins a specific node in the inspector tree. */
	public function selectInspectedNode(nodeId:Int):Void {
		if (nodeId == 0)
			return;
		state.inspector.selectedNodeId = nodeId;
		state.inspector.hoveredNodeId = 0;
		state.inspector.picking = false;
		state.inspector.copiedSnippet = "";
	}

	/** Copies a widget snippet from the inspector to the platform clipboard. */
	public function copyInspectorSnippet(code:String):Void {
		if (code == null || code.isEmpty())
			return;
		try {
			context.buildContext.clipboard.writeText(code);
		} catch (_:Exception) {}
		state.inspector.copiedSnippet = code;
	}

	function populatePaletteCommands():Void {
		for (page in ExplorerCatalog.all()) {
			var pageId = page.id;
			paletteCommands.register(Command("page." + pageId, 'Go to ${page.title}', () -> {
				openPage(pageId);
			}));
		}
		paletteCommands.register(Command("theme.toggle", "Toggle Light / Dark Theme", () -> {
			toggleTheme();
		}));
		paletteCommands.register(Command("density.toggle", "Toggle Density (Pointer / Touch)", () -> {
			toggleDensity();
		}));
		paletteCommands.register(Command("text.size", "Cycle Text Size (100% / 125% / 150%)", () -> {
			cycleTextScale();
		}));
		paletteCommands.register(Command("inspector.toggle", "Toggle Inspector", () -> {
			toggleInspector();
		}));
	}

	function registerGlobalShortcuts():Void {
		var openPalette = Command("palette.open", "Open Command Palette", () -> {
			toggleCommandPalette();
		}, Shortcut(UiKey.K, UiModifier.Control));
		openPalette.addShortcut(Shortcut(UiKey.K, UiModifier.Super));
		context.commands.register(openPalette);
	}

	function supportsCapability(capability:Capabilities):Bool
		return NativeKit.nk_get_capabilities().contains(capability);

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
		state.listScroll.jumpTo(0.0, frame * 24.0);
	}

	/** Shows the Styled Text page's long paragraph of mixed runs, its styles shifted by `frame` words. */
	public function setStyledMeasureFrame(frame:Int):Void {
		state.selectedPage = "styled-text";
		state.styledMeasureFrame = frame;
		state.inspector.open = false;
	}

	/**
	 * Closes the inspector: its panel, its picking, and the snapshot it sampled, which is taken again when it opens.
	 */
	public function closeInspector():Void {
		var inspection = state.inspector;
		inspection.open = false;
		inspection.picking = false;
		inspection.hoveredNodeId = 0;
		inspection.copiedSnippet = "";
		inspectedSampled = false;
		issuesSampled = false;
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
		state.sidebarOpen = false;
		state.inspector.selectedNodeId = 0;
		state.inspector.hoveredNodeId = 0;
		state.inspector.copiedSnippet = "";
		state.inspector.tab = "overview";
		return true;
	}

	/**
	 * Applies one of the start options both builds take as arguments, `--page=<id>` (a catalog page) and
	 * `--theme=light|dark`; false for any other argument or an unknown page or theme.
	 */
	public function applyStartOption(argument:String):Bool {
		if (argument.startsWith("--page="))
			return openPage(argument.removePrefix("--page="));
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

	/** The context the host renders. */
	public function hostContext():UiContext return context;

	public function submitHostFrame(hostFrame:LayoutFrame):haxeon.ui.core.RenderNode {
		width = hostFrame.width;
		height = hostFrame.height;
		diagnosticStage = 3;
		var submitted = submitRoot(hostFrame);
		ExplorerFocusSequence.applyAfterSubmit(this);
		submitted = applySmokeSelectState(hostFrame) ?? submitted;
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
		context.dispose();
		demoNineSliceImage.dispose();
		demoPixelNearest.dispose();
		demoPixelLinear.dispose();
		demoLoadedImage.dispose();
		demoOverlayImage.dispose();
		demoImage.dispose();
		nativeWindow = null;
		if (ownsFonts) fonts.dispose();
	}

	function webViewAvailable():Bool
		return webViewSupported;

	function reloadWebView():Void {
		ensureWebView();
		webView?.setHtml(webViewDemoHtml());
	}

	function ensureWebView():Void {
		var parent = nativeWindow;
		if (webView != null || webViewAttempted || !webViewSupported || parent == null)
			return;
		webViewAttempted = true;
		try {
			var options = WebviewOptions();
			options.set_x(-10000);
			options.set_y(-10000);
			options.set_width(1);
			options.set_height(1);
			var view = parent.createWebViewNative(options);
			webView = view;
			view.show(false);
			view.setHtml(webViewDemoHtml());
		} catch (_:Exception) {
			webView = null;
		}
	}

	function syncWebView():Void {
		var shouldShow = state.selectedPage == "webview" && !state.inspector.open && !state.overlays.dialogOpen
			&& !state.overlays.popupOpen && !state.overlays.menuOpen && !state.commandPaletteOpen
			&& !(width < 800.0 && state.sidebarOpen);
		if (!shouldShow) {
			setWebViewVisible(false);
			return;
		}
		ensureWebView();
		var view = webView;
		if (view == null)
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
				view.setBounds(viewX, viewY, viewWidth, viewHeight);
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
		for (y in 0...height) {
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
		}
		return Image.create(width, height, ImageFormat.Rgba8, pixels);
	}

	static function createOverlayImage(size:Int):Image {
		var pixels = Bytes.alloc(size * size * 4);
		var center = (size - 1) * 0.5;
		for (y in 0...size) {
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
		}
		return Image.create(size, size, ImageFormat.Rgba8, pixels);
	}

	static function createNineSliceImage(size:Int):Image {
		var pixels = Bytes.alloc(size * size * 4);
		for (y in 0...size) {
			for (x in 0...size) {
				var edge = x < 10 || y < 10 || x >= size - 10 || y >= size - 10;
				var corner = (x < 10 || x >= size - 10) && (y < 10 || y >= size - 10);
				var offset = (y * size + x) * 4;
				pixels.set(offset, corner ? 39 : edge ? 54 : 225);
				pixels.set(offset + 1, corner ? 104 : edge ? 132 : 234);
				pixels.set(offset + 2, corner ? 205 : edge ? 224 : 248);
				pixels.set(offset + 3, 255);
			}
		}
		return Image.create(size, size, ImageFormat.Rgba8, pixels);
	}

	static function loadDemoImage(path:Null<String>):Image {
		if (path != null && !path.isEmpty()) {
			try {
				return Image.loadFile(path);
			} catch (_:Exception) {}
		}
		return createDemoImage(160, 96);
	}

	static function createPixelImage(filter:ImageFilter):Image {
		var size = 12;
		var pixels = Bytes.alloc(size * size * 4);
		for (y in 0...size) {
			for (x in 0...size) {
				var bright = ((x >> 1) + (y >> 1)) % 2 == 0;
				var offset = (y * size + x) * 4;
				pixels.set(offset, bright ? 248 : 39);
				pixels.set(offset + 1, bright ? 179 : 105);
				pixels.set(offset + 2, bright ? 74 : 214);
				pixels.set(offset + 3, 255);
			}
		}
		return Image.create(size, size, ImageFormat.Rgba8, pixels, filter);
	}

	public function getDiagnosticStage():Int
		return diagnosticStage;

	/**
	 * Opens or closes the smoke sequence's Select as its state asks, submitting `frame` again when that changed the UI;
	 * returns the node of that submission, or null when there was none.
	 */
	function applySmokeSelectState(frame:LayoutFrame):Null<haxeon.ui.core.RenderNode> {
		if (!state.smokeSelectManaged)
			return null;
		var resubmitted:Null<haxeon.ui.core.RenderNode> = null;
		if (state.smokeOpenSelect) {
			if (findExpandedCombo() == null) {
				var combo = findCombo();
				if (combo == null || !context.focusWidget(combo))
					throw Exception("UI smoke test could not focus the Select control");
				context.key(UiEventKind.KeyDown, UiKey.Enter);
				resubmitted = submitRoot(frame);
			}
			if (findExpandedCombo() == null)
				throw Exception("UI smoke test could not open the Select control");
		} else if (findExpandedCombo() != null) {
			context.key(UiEventKind.KeyDown, UiKey.Escape);
			resubmitted = submitRoot(frame);
		}
		state.smokeSelectManaged = false;
		return resubmitted;
	}

	function findCombo():Null<NodeId> {
		var result:Null<NodeId> = null;
		var root = context.root;
		if (root != null) {
			root.walk(node -> {
				var semantics = node.semantics;
				if (result != null || semantics == null || semantics.role != AccessibilityRole.ComboBox)
					return;
				result = node.id;
			});
		}
		return result;
	}

	function findExpandedCombo():Null<NodeId> {
		var result:Null<NodeId> = null;
		var root = context.root;
		if (root != null) {
			root.walk(node -> {
				var semantics = node.semantics;
				if (result != null || semantics == null)
					return;
				if (semantics.role == AccessibilityRole.ComboBox
					&& semantics.states.contains(AccessibilityState.Expanded)) {
					result = node.id;
				}
			});
		}
		return result;
	}

	/**
	 * Frames between refreshes of the readings showing them changes (a frame's work, cache counters): the frame after a
	 * refresh does not refresh, so they settle, and counting frames keeps a capture the same from run to run.
	 */
	static inline final RESHOWN_READING_FRAMES = 15;

	var framesSinceReshownReadings = RESHOWN_READING_FRAMES;

	/**
	 * What the inspector's records were taken of (`inspectedSignature`): equal, the records stay, so the panel showing them
	 * runs only when what it shows changed.
	 */
	final inspectedSignature = haxeon.ui.core.Key.KeyHash();

	var inspectedA = 0;
	var inspectedB = 0;
	var inspectedSampled = false;

	/** Whether the audit was read since the inspector opened: it is read at once then, and with the readings after. */
	var issuesSampled = false;

	/**
	 * The nodes the inspector shows, the chosen one first (`collectInspected`): scratch for one sample, emptied after it,
	 * so the explorer never keeps a tree's nodes.
	 */
	final inspectedNodes:Array<haxeon.ui.core.RenderNode> = [];

	/** The chosen node, and when the Tree tab is active its ancestors and first children, into `inspectedNodes`. */
	function collectInspected(chosen:haxeon.ui.core.RenderNode, includeTree:Bool):Void {
		inspectedNodes.truncate(0);
		inspectedNodes.push(chosen);
		if (!includeTree)
			return;
		var parent = chosen.parent;
		while (parent != null && inspectedNodes.length <= MAX_INSPECTED_ANCESTORS) {
			inspectedNodes.push(parent);
			parent = parent.parent;
		}
		for (index in 0...chosen.children.length.min(MAX_INSPECTED_CHILDREN))
			inspectedNodes.push(chosen.children[index]);
	}

	/**
	 * Adds to `hash` what a snapshot of `node` reads that can change: its own inputs (`RenderNode.fingerprint`), its
	 * revisions, which follow its computed style, its interaction states, where it was placed, and its semantics.
	 */
	static function addInspectedNode(hash:haxeon.ui.core.Key.KeyHash, node:haxeon.ui.core.RenderNode):Void {
		hash.addInt(node.id.value).addInt(node.fingerprint()).addInt(cast node.states).addInt(node.contentRevision)
			.addInt(node.geometryRevision).addInt(node.compositeRevision);
		var placed = node.resolved;
		if (placed != null) {
			hash.addBool(placed.visible).addFloat(placed.x).addFloat(placed.y).addFloat(placed.width)
				.addFloat(placed.height);
		}
		var semantics = node.semantics;
		if (semantics != null) {
			hash.addInt(cast semantics.role).addInt(cast semantics.states).addInt(cast semantics.actions)
				.addString(node.accessibleValue());
		}
	}

	/** Whether two audits found the same issues in the same order. */
	static function sameIssues(left:Array<AccessibilityIssue>, right:Array<AccessibilityIssue>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length) {
			if (left[index] != right[index])
				return false;
		}
		return true;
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
		var workloadNodes = pages.GraphicsPage.workloadNodesText(metrics);
		if (live.workloadNodes != workloadNodes)
			live.workloadNodes = workloadNodes;
		var diagnostics = pages.TextPage.diagnosticsText(textDiagnostics);
		if (live.textDiagnostics != diagnostics)
			live.textDiagnostics = diagnostics;
		var input = pages.TextPage.textInputStatus(textDiagnostics, context.textInput.platformChecked,
			context.textInput.platformSupported);
		if (live.textInputStatus != input)
			live.textInputStatus = input;
		var reshown = ++framesSinceReshownReadings >= RESHOWN_READING_FRAMES;
		if (reshown) {
			framesSinceReshownReadings = 0;
			var work = pages.GraphicsPage.submitWorkText(metrics),
				cache = pages.GraphicsPage.rasterCacheText(latestRendererStats()),
				frame = InspectorPanel.frameMetricsText(metrics);
			if (live.submitWork != work)
				live.submitWork = work;
			if (live.rasterCache != cache)
				live.rasterCache = cache;
			if (live.frameMetrics != frame)
				live.frameMetrics = frame;
			var paint = pages.GraphicsPage.workloadPaintText(metrics),
				workloadCache = pages.GraphicsPage.workloadCacheText(latestRendererStats(), frames);
			if (live.workloadPaint != paint)
				live.workloadPaint = paint;
			if (live.workloadCache != workloadCache)
				live.workloadCache = workloadCache;
		}
		if (!state.inspector.open)
			return;
		// The audit reads the whole tree, so it is not keyed to the inspected nodes: it is read with the other readings.
		if (reshown || !issuesSampled) {
			issuesSampled = true;
			var issues = context.auditAccessibility();
			if (!sameIssues(live.issues, issues))
				live.issues = issues;
		}
		var inspection = state.inspector, target = context.keyboardFocusTarget();
		var focusTarget = target == null ? 0 : target.value;
		var activeTab = InspectorPanel.normalizeTab(inspection.tab);
		var wantsStyleDetails = activeTab == "layout-style";
		var wantsTree = activeTab == "tree";
		var root = context.root, chosen = root == null ? null : chooseInspectedNode(root, focusTarget);
		var hash = inspectedSignature.reset().addInt(inspection.hoveredNodeId).addInt(inspection.selectedNodeId)
			.addInt(focusTarget).addBool(wantsStyleDetails).addBool(wantsTree);
		if (chosen != null) {
			collectInspected(chosen, wantsTree);
			for (node in inspectedNodes)
				addInspectedNode(hash, node);
		}
		if (inspectedSampled && hash.a == inspectedA && hash.b == inspectedB) {
			inspectedNodes.truncate(0);
			return;
		}
		inspectedSampled = true;
		inspectedA = hash.a;
		inspectedB = hash.b;
		// Style details only for the chosen node when the layout-style tab shows them.
		var records:Array<haxeon.ui.core.UiInspector.UiNodeSnapshot> = [];
		for (node in inspectedNodes) {
			var record = context.inspectNode(node.id, node == chosen && wantsStyleDetails);
			if (record != null)
				records.push(record);
		}
		inspectedNodes.truncate(0);
		live.inspectedId = chosen == null ? 0 : chosen.id.value;
		live.records = records;
	}

	static inline final MAX_INSPECTED_ANCESTORS = 32;
	static inline final MAX_INSPECTED_CHILDREN = 8;

	/**
	 * The node the inspector shows: the hovered one, else the selected one, else the keyboard target when it is in the
	 * preview, else the preview's first visible focusable node with a role.
	 */
	function chooseInspectedNode(root:haxeon.ui.core.RenderNode, focusTarget:Int):Null<haxeon.ui.core.RenderNode> {
		var inspection = state.inspector;
		for (id in [inspection.hoveredNodeId, inspection.selectedNodeId]) {
			if (id != 0) {
				var node = root.find(NodeId(id));
				if (node != null)
					return node;
			}
		}
		if (focusTarget != 0) {
			var node = root.find(NodeId(focusTarget));
			if (node != null && InspectionOverlay.isNodeInPreview(this, node))
				return node;
		}
		var found:Null<haxeon.ui.core.RenderNode> = null;
		root.walk(node -> {
			if (found == null && node.focusable && node.semantics != null && node.semantics.role != null
				&& node.isDrawn() && InspectionOverlay.isNodeInPreview(this, node)) {
				found = node;
			}
		});
		return found;
	}

	/** Returns the most recent submit/render metrics for the inspector and smoke runs. */
	public function latestFrameMetrics():Null<UiFrameMetrics>
		return context.frameMetrics;

	/** Where the counters of the renderer that draws the explorer come from: its host. */
	public var rendererStatsSource:Null<() -> Null<RendererStats>> = null;

	/** The counters of the renderer that draws the explorer, through its latest frame, or null before one. */
	public function latestRendererStats():Null<RendererStats> {
		var source = rendererStatsSource;
		return source == null ? null : source();
	}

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
		return context.submit(ExplorerRoot(this), layout);

	internal function buildRoot():Stack {
		var rootStyle = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};
		var layers:Array<StackChild> = [
			StackChild("explorer-shell", buildShell()),
			StackChild("window-resize-zones", buildWindowResizeZones(), 0.0, 0.0, -1)
		];
		OverlayHost.appendLayers(this, layers);
		InspectionOverlay.addHighlight(this, layers);
		return Stack(layers, rootStyle);
	}

	function buildWindowResizeZones():Column {
		var edge = WINDOW_RESIZE_EDGE;
		var rowStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(edge),
			direction = LayoutDirection.LeftToRight
		};
		var middleStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight
		};
		var columnStyle = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()};

		var north = Row([
			Keyed("northwest", resizeZone("northwest", WindowDecorationRegionKind.ResizeNorthwest,
				LayoutAxis.fixed(edge), LayoutAxis.fixed(edge))),
			Keyed("north", resizeZone("north", WindowDecorationRegionKind.ResizeNorth,
				LayoutAxis.grow(), LayoutAxis.fixed(edge))),
			Keyed("northeast", resizeZone("northeast", WindowDecorationRegionKind.ResizeNortheast,
				LayoutAxis.fixed(edge), LayoutAxis.fixed(edge)))
		], rowStyle);
		var middle = Row([
			Keyed("west", resizeZone("west", WindowDecorationRegionKind.ResizeWest,
				LayoutAxis.fixed(edge), LayoutAxis.grow())),
			Keyed("center", SizedBox(Text(""),
				LayoutAxis.grow(), LayoutAxis.grow())),
			Keyed("east", resizeZone("east", WindowDecorationRegionKind.ResizeEast,
				LayoutAxis.fixed(edge), LayoutAxis.grow()))
		], middleStyle);
		var south = Row([
			Keyed("southwest", resizeZone("southwest", WindowDecorationRegionKind.ResizeSouthwest,
				LayoutAxis.fixed(edge), LayoutAxis.fixed(edge))),
			Keyed("south", resizeZone("south", WindowDecorationRegionKind.ResizeSouth,
				LayoutAxis.grow(), LayoutAxis.fixed(edge))),
			Keyed("southeast", resizeZone("southeast", WindowDecorationRegionKind.ResizeSoutheast,
				LayoutAxis.fixed(edge), LayoutAxis.fixed(edge)))
		], rowStyle);
		return Column([
			Keyed("north", north),
			Keyed("middle", middle),
			Keyed("south", south)
		], columnStyle);
	}

	function resizeZone(key:String, kind:WindowDecorationRegionKind,
			width:LayoutAxis, height:LayoutAxis):View
		return WindowChrome(kind, SizedBox(Text(""), width, height));

	function buildShell():View {
		return ExplorerShell.build(this);
	}

	function buildPage():View {
		var items:Array<Keyed> = [];
		var page = ExplorerCatalog.find(state.selectedPage);
		if (page == null)
			page = ExplorerCatalog.find("overview");
		page?.builder(this, items);
		var style = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fit(), childGap = 16.0};
		// The scroll view's gutter, which its overlay scrollbar draws in (ExplorerShell).
		style.padding = Insets(0.0, 0.0, 22.0, 0.0);
		var pageContent = Column(items, style);
		return DefaultTextStyle(pageContent,
			TextStyleOverride.paragraph(TextWrap.WordCharacter));
	}

	function pageHeading(items:Array<Keyed>, title:String, description:String):Void {
		PageHeader.append(items, title, description);
	}

	function buildInspector():View
		return inspector.InspectorView(this);

	function textField():TextField {
		return ShowcaseKit.textField(this);
	}

	function textArea():TextField
		return ShowcaseKit.textArea(this);

	/** Focuses a text editor by its semantic label for showcase test controls. */
	function focusTextEditor(label:String):Bool {
		for (record in context.inspect()) {
			if (record.visible && record.enabled && record.focusable && record.label == label)
				return context.focusWidget(NodeId(record.id));
		}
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
		else if (textDiagnostics != null && textDiagnostics.id.equals(value.id))
			textDiagnostics = null;
	}

	function recordTextClipboardAction(action:String):Void
		state.textLastClipboardAction = action;

	function recordTextSubmit(label:String):Void
		state.textLastSubmit = label;

	function slider():Slider
		return ShowcaseKit.slider(this);

	function button(label:String, key:String, @:escaping action:() -> Void, selected:Bool = false):Button
		return ShowcaseKit.button(this, label, key, action, selected);

	function disabledButton(label:String):Button
		return ShowcaseKit.disabledButton(this, label);

	function panel(key:String, children:Array<Keyed>):Column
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

	function keyed(key:String, view:View):Keyed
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

	static function containsInsensitive(value:String, needle:String):Bool {
		// Only ASCII letters fold, and no byte of a longer character is one, so the bytes are compared as they are.
		final text = value.utf8Bytes(), part = needle.utf8Bytes();
		for (start in 0...(text.length - part.length + 1)) {
			var match = true;
			for (offset in 0...part.length) {
				if (lowerAscii(text.get(start + offset)) != lowerAscii(part.get(offset))) {
					match = false;
					break;
				}
			}
			if (match)
				return true;
		}
		return needle.isEmpty();
	}

	static inline function lowerAscii(code:Int):Int
		return code >= 65 && code <= 90 ? code + 32 : code;
}
