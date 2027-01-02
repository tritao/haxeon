package haxeon.ui.core;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.style.Density;
import std.reactive.ReactiveRuntime;
import haxeon.platform.window.Surface;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitWindowTypes;
import nativekit.ffi.NativeKitWindowTypes.NativeCursorShape;
import nativekit.ffi.NativeKitWindowTypes.WindowDecorationRegionBuffer as NativeWindowDecorationRegionBuffer;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutSession.RenderPlanReuse;
import haxeon.ui.Canvas;
import haxeon.ui.Renderer;
import haxeon.ui.FrameInfo;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.FontCollection;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitWindow;
import haxeon.ui.core.RenderNode.CursorShape as UiCursorShape;
import haxeon.ui.semantics.AccessibilityBridge;
import haxeon.ui.semantics.AccessibilityProjection;
import haxeon.ui.semantics.AccessibilityRequest;
import haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.Theme;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.gestures.GestureArena;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.semantics.AccessibilityAudit;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.core.UiInspector;
import haxeon.ui.core.TreeDiff;
import haxeon.ui.core.TreeDiff.TreeDiffFrame;
import haxeon.platform.app.PlatformClock;
import std.StackTrace;
import std.text.StringBuilder;
import std.time.Instant;
import haxeon.ui.core.Command;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;

/** Owns the frame-local render tree and the Haxe-side UI subsystems. */
class UiContext implements Disposable {
	/** The style type of the node it draws, "devtools-overlay". */
	public static final DevtoolsOverlayType = StyleType("devtools-overlay");

	final session:LayoutSession;
	/** Native layout solves of the frame being submitted, over its build passes (`UiFrameMetrics.layoutSolves`). */
	var frameLayoutSolves:Int = 0;
	var frameNodesLaidOut:Int = 0;
	/** Whether the tree laid out last differs from the one NativeKit has: passes lay out in Haxe, and a frame publishes once. */
	var unpublished:Bool = false;
	final comparisonFrame:TreeDiffFrame;

	/** The layout session's cumulative render-plan compile and reuse counts. */
	internal function planReuse():RenderPlanReuse
		return session.planReuse();

	/** The state widgets keep between builds (`BuildContext.state`), by widget and scope. */
	public final stateStore:StateStore;

	/** The clipboard text fields copy to and paste from. */
	public final clipboard:ClipboardService;

	/** What views build with: the theme, the state, the services; the same for every frame of this context. */
	public final buildContext:BuildContext;

	/** Which widget has keyboard focus, and the order Tab moves it in. */
	public final focus:FocusManager;

	/** Routes pointer, key and text input to the widgets it is for. */
	public final events:EventDispatcher;

	/** Decides which gesture recognizer gets a pointer sequence when several could. */
	public final gestures:GestureArena;

	/** Runs the UI's animations and says when they need another frame. */
	public final animations:AnimationScheduler;

	/** Each widget's hovered, pressed and focused states, which styles select on. */
	public final interactionStates:InteractionStateStore;
	/** Control sizing for the input in use; the host sets Touch when touch is primary. */
	public var density:Density = Density.Pointer {
		get;
		set(value) {
			if (density == value) return value;
			density = value;
			buildContext.setDensity(value);
			submitted.styleRevision = -1;
			return value;
		}
	}

	var _commands:Null<CommandRegistry> = null;

	/** Application commands and shortcut scopes owned by this UI context. */
	public var commands:CommandRegistry {
		get {
			var registry = _commands;
			if (registry == null) {
				registry = CommandRegistry();
				_commands = registry;
				buildContext.attachCommands(registry);
				events.setCommandRegistry(registry);
			}
			return registry;
		}
	}

	var _commandContext:Null<CommandContext> = null;

	/** Current document/selection context used by command-bound UI. */
	public var commandContext:CommandContext {
		get {
			var current = _commandContext;
			if (current == null) {
				current = CommandContext();
				_commandContext = current;
				buildContext.setCommandContext(current);
				events.setCommandContext(current);
			}
			return current;
		}
	}

	/** The render tree of the last frame built, or null before the first. */
	public var root:Null<RenderNode> {
		inline get return submitted.root;
	}

	/**
	 * What is kept for the tree submitted last, and only as long as it: `releaseRetained` replaces it whole. State that
	 * reaches the tree's nodes, views or handlers goes there, not in a field of this context.
	 */
	var submitted:SubmittedTree = SubmittedTree();

	/** Opt-in developer selection. Drawn after application paint and excluded from hit testing. */
	public var inspectionHighlight:Int = 0 {
		get;
		set(value) {
			if (value != inspectionHighlight) {
				submitted.forRoot = false;
				// The overlay reads the highlighted id as it paints, untracked.
				var overlay = submitted.inspectionNode;
				overlay?.invalidatePaint();
			}
			if (value > 0) inspectionOverlayHook = appendInspectionOverlay;
			return inspectionHighlight = value;
		}
	}

	/** Optional detailed paint probe. Disabled unless an inspector explicitly subscribes. */
	public var onInspectionPaint:Null<(Int, Float) -> Void>;

	var inspectionOverlayHook:Null<(RenderNode, LayoutFrame) -> Void> = null;
	var pendingFocus:Null<NodeId> = null;
	var pendingFocusLabel:Null<String> = null;
	var windowFocused:Bool = true;
	var focusBeforeWindowBlur:Null<NodeId> = null;

	/** Called when an active animation needs another host frame. */
	public var onAnimationFrameRequested:Null<() -> Void>;

	/** Modifier observation independent of keyboard focus (for pointer affordances). */
	public var onModifiersChanged:Null<(UiModifier) -> Void>;

	/** The modifier keys held now, as the last input reported them. */
	public private(set) var modifiers:UiModifier = UiModifier.empty();

	function updateModifiers(value:UiModifier):Void {
		if (modifiers == value) return;
		modifiers = value;
		var handler = onModifiersChanged;
		if (handler != null) handler(value);
	}

	/** The root `submit` is building, set only while it builds. */
	var submittingView:Null<View>;

	/**
	 * The component over the root `submit` builds: the frame's tree is its body (`BuildContext.frameRootNode`). Boxed
	 * once, so a frame does not box it again.
	 */
	final rootView:ScopedView;
	final hitTestIds:Array<Int>;

	/** Picks the hit path from the submitted tree; made once, so a frame allocates no picker closure. */
	final hitTestProvider:(Float, Float) -> Array<RenderNode>;

	var disposed:Bool;
	var customPaint:Null<CustomPaintCache> = null;

	var accessibilityBridge:Null<AccessibilityBridge>;
	var accessibilitySurface:Null<Surface>;
	var decorationWindow:Null<WindowHandle>;

	static final EmptyDecorationRegions = NativeWindowDecorationRegionBuffer(0);
	static final EmptyHitPath:Array<RenderNode> = [];
	static final treeOrderPathA:Array<RenderNode> = [];
	static final treeOrderPathB:Array<RenderNode> = [];

	/**
	 * The window's decoration regions as last sent, and as this frame places them: six numbers a region (x, y, width,
	 * height in platform coordinates, kind, cursor), in tree order. They are sent only when they differ.
	 */
	final sentDecorations:Array<Float> = [];

	final frameDecorations:Array<Float> = [];

	/** The decorated nodes of this frame, in tree order. */
	final decorationOrder:Array<RenderNode> = [];
	// Borrowed only for the synchronous native decoration update; active count is cleared right after.
	final nativeDecorationRegions = NativeWindowDecorationRegionBuffer();
	var decorationCapabilityChecked:Bool;
	var decorationAvailable:Bool;
	var cursorHandler:Null<(UiCursorShape) -> Void>;
	var currentCursor:UiCursorShape;
	var lastFrameMetrics:Null<UiFrameMetrics>;
	var pendingReusedMetrics:Bool = false;
	var reusedMetricsSeconds:Float = 0.0;
	var reusedMetricsCachedStyles:Int = 0;
	var reusedMetricsHoverNodes:Int = -1;

	/**
	 * What rendering the last frame measured (`prepareRender`). A reused submission's metrics are made when read
	 * (`frameMetrics`), so an idle frame allocates none; these wait for that.
	 */
	var renderPending:Bool = false;
	var renderSeconds:Float = 0.0;
	var renderPaintedNodes:Int = 0;
	var renderPaintSkippedNodes:Int = 0;
	var renderEmptyPaintNodes:Int = 0;
	var renderCustomPaintSeconds:Float = 0.0;
	var renderNativeSeconds:Float = 0.0;
	var frameNumber:Int;
	var diagnosticStage:Int = 0;

	/** The platform's text input: the on-screen keyboard, and input method composition. */
	public final textInput:TextInputBridge;

	/** Application layout to window logical coordinates for platform geometry. */
	public var platformCoordinateScale:Float = 1.0;

	/**
	 * When true, off-focus scroll frames that keep the root defer accessibility projection and bridge sends until scroll
	 * settles (`flushDeferredAccessibility`). Enabled automatically by `UiHost` on all platforms; off by default so
	 * direct `UiContext.submit` callers without a host poll loop remain synchronous unless they opt in.
	 */
	public var coalesceScrollAccessibility:Bool = false;

	/**
	 * When true, `submitFrame` and `prepareRender` sample `PlatformClock.now()` for per-phase frame metrics.
	 * Off by default to avoid per-frame platform clock FFI calls; enabled by hosts when recording timings or when
	 * `RenderCost.enabled` is active.
	 */
	public var measureFrameTimings:Bool = false;

	/**
	 * A UI context with its own state, focus and input routing. A host makes one per window; `session`, `fonts` and
	 * `theme` default to fresh ones.
	 */
	public function new(?session:LayoutSession, ?fonts:FontCollection, ?theme:Theme) {
		this.session = session ?? LayoutSession.create();
		rootView = RootView(() -> {
			var view = submittingView;
			if (view == null) throw Exception("No active view is being submitted");
			return view;
		});
		stateStore = StateStore();
		clipboard = ClipboardService();
		textInput = TextInputBridge();
		gestures = GestureArena();
		animations = AnimationScheduler();
		interactionStates = InteractionStateStore();
		buildContext = BuildContext(stateStore,
			fonts,
			textInput,
			clipboard,
			theme,
			gestures,
			animations,
			null,
			interactionStates,
			null);
		comparisonFrame = TreeDiffFrame(buildContext);
		if (fonts != null) this.session.setFonts(fonts);
		focus = FocusManager();
		events = EventDispatcher(focus, interactionStates, null, null);
		buildContext.onCommandsCreated = registry -> {
			_commands = registry;
			events.setCommandRegistry(registry);
		};
		onAnimationFrameRequested = null;
		submittingView = null;
		hitTestIds = [];
		hitTestProvider = (x:Float, y:Float) -> {
			this.session.hitTestInto(x, y, hitTestIds);
			var tree = submitted;
			var cached = tree.hitPath;
			if (cached != null && cached.length == hitTestIds.length) {
				var same = true;
				for (index in 0...hitTestIds.length) {
					if (tree.nodesById.get(hitTestIds[index]) != cached[index]) {
						same = false;
						break;
					}
				}
				if (same) return cached;
			}
			if (hitTestIds.length == 0) {
				tree.hitPath = EmptyHitPath;
				return EmptyHitPath;
			}
			var path:Array<RenderNode> = [];
			for (index in 0...hitTestIds.length) {
				var node = tree.nodesById.get(hitTestIds[index]);
				if (node == null) {
					tree.hitPath = null;
					return EmptyHitPath;
				}
				path.push(node);
			}
			tree.hitPath = path;
			return path;
		};
		disposed = false;
		// The verification build lays out a throwaway copy of the tree: focus it asks for there (a widget that takes focus when
		// first laid out) must not move the real focus, or the compared trees differ by something no frame did.
		buildContext.setFocusRequester(id -> {
			return !verifying && focusWidget(id);
		});
		buildContext.setDeferredFocusRequester(id -> {
			if (verifying) return;
			ensureLive();
			pendingFocus = id;
			pendingFocusLabel = buildContext.deferredFocusLabel;
		});
		accessibilityBridge = null;
		accessibilitySurface = null;
		decorationWindow = null;
		decorationCapabilityChecked = false;
		decorationAvailable = false;
		cursorHandler = null;
		currentCursor = UiCursorShape.Arrow;
		animations.onFrameRequested = () -> {
			if (!disposed && onAnimationFrameRequested != null) onAnimationFrameRequested();
		};
		buildContext.onBindingFrameRequested = () -> {
			if (!disposed && onAnimationFrameRequested != null) onAnimationFrameRequested();
		};
		lastFrameMetrics = null;
		frameNumber = 0;
	}

	/** Sets the active document/selection context for contextual commands. */
	public function setCommandContext(context:Null<CommandContext>):Void {
		var current = context ?? CommandContext();
		_commandContext = current;
		buildContext.setCommandContext(current);
		events.setCommandContext(current);
	}

	/** Sets fonts for text-aware widgets and the native layout session. */
	public function setFonts(fonts:FontCollection):Void {
		ensureLive();
		if (fonts == null || fonts.isDisposed()) throw Exception("UI context requires a live font collection");
		session.setFonts(fonts);
		buildContext.setFonts(fonts);
		submitted.styleRevision = -1;
	}

	/** Sets the palette used by subsequent view builds. */
	public function setTheme(theme:Theme):Void {
		ensureLive();
		buildContext.setTheme(theme);
	}

	/** Sets the application rules layered above the active theme stylesheet. */
	public function setStyleSheet(styleSheet:StyleSheet):Void {
		ensureLive();
		buildContext.setStyleSheet(styleSheet);
	}

	/** Attaches the host surface used by platform text-input synchronization. */
	public function attachPlatformSurface(surface:Surface):Void {
		ensureLive();
		if (surface == null
			|| surface.isDisposed()) {
			throw Exception("UI context requires a live NativeKit surface");
		}
		buildContext.setPlatformSurface(surface);
	}

	/** Releases platform services for this surface when it is still attached. */
	public function detachPlatformSurface(surface:Surface):Void {
		ensureLive();
		buildContext.clearPlatformSurface(surface);
	}

	/** Attaches the NativeKit-owned window that receives declarative chrome regions. */
	public function attachPlatformWindow(window:WindowHandle):Void {
		ensureLive();
		if (window == null || !window.isValid()) throw Exception("UI context requires a live NativeKit window");
		if (decorationWindow != null) clearWindowDecorations();
		decorationWindow = window;
		sentDecorations.truncate(0);
		decorationCapabilityChecked = false;
		decorationAvailable = false;
		#if !wasm
		if (root != null) syncWindowDecorations();
		#end
	}

	/** Detaches the window and clears any regions previously projected by this context. */
	public function detachPlatformWindow():Void {
		ensureLive();
		if (decorationWindow != null) clearWindowDecorations();
		decorationWindow = null;
		sentDecorations.truncate(0);
	}

	/**
	 * Builds `view` as the frame's root, resolves native layout, and reconnects geometry by stable ID. A root equal to the
	 * last one submitted, a component or any other `Equatable` view such as a `TrackedScope`, is submitted as unchanged, and
	 * kept like any equal component's body (`BuildContext.keepsRoot`): the last description stays, calling `view`'s
	 * callbacks. When nothing it read has changed since, the submitted frame is reused, and only components that did are
	 * built again. An application's root is such a view over observed state (`UiApplication`); a view that is not
	 * `Equatable` is built whole every time.
	 */
	public function submit(view:View, frame:LayoutFrame):RenderNode {
		var focusBefore = focus.focusedId;
		var previous = submitted.view;
		var unchanged = view != null && previous != null
			&& buildContext.keepsRoot(previous, view);
		var root = unchanged ? previous : view;
		submittingView = root;
		var result = submitInternal(frame, unchanged, true, 0);
		submittingView = null;
		submitted.view = root;
		// Focus moved during this frame: the nodes take on their focused state in the next one, so this frame's tree is
		// not yet what a rebuild would give. The check waits for the following frame.
		if (focus.focusedId != focusBefore)
			return result;
		return maybeVerifyRetention(frame, result);
	}

	/**
	 * Debug check that retention is invisible. Every `verifyRetentionEvery` frames that did work, the view is built again from
	 * scratch, bypassing every retained cache, patch and in-place edit, and must give the same tree; see verifyRetention. 0 turns
	 * it off (`UiDiagnostics.verifyRetentionEvery`).
	 */
	public var verifyRetentionEvery:Int = 0 {
		get;
		set(value) {
			buildContext.verifyRetention = value > 0;
			return verifyRetentionEvery = value;
		}
	}

	/** Whether each retained layout solve is compared with a full one, also outside retention verification. */
	public var verifyLayout:Bool = false;

	/** Whether each layout submission prints a cost line (`UiDiagnostics.layoutCost`). */
	public var layoutCost:Bool = false;

	/** Turns on the checks and cost reports `diagnostics` asks for; it turns none off. */
	public function diagnose(diagnostics:UiDiagnostics):Void {
		verifyLayout = verifyLayout || diagnostics.verifyLayout;
		if (diagnostics.verifyRetentionEvery > 0)
			verifyRetentionEvery = diagnostics.verifyRetentionEvery;
		buildContext.checkComponentRoots = buildContext.checkComponentRoots || diagnostics.checkComponentRoots;
		buildContext.explainRebuilds = buildContext.explainRebuilds || diagnostics.explainRebuilds;
		layoutCost = layoutCost || diagnostics.layoutCost;
		RenderCost.enabled = RenderCost.enabled || diagnostics.renderCost;
	}

	/** Called with the difference when a check fails; by default the check throws it. */
	public var onRetentionMismatch:Null<(String) -> Void> = null;

	var framesSinceVerify:Int = 0;
	var verifying:Bool = false;

	function maybeVerifyRetention(frame:LayoutFrame, result:RenderNode):RenderNode {
		#if wasm
		return result;
		#else
		if (verifyRetentionEvery <= 0 || verifying) return result;
		if (pendingReusedMetrics) return result;
		var metrics = lastFrameMetrics;
		if (metrics != null && metrics.reusedSubmission) return result;
		framesSinceVerify++;
		if (framesSinceVerify < verifyRetentionEvery) return result;
		framesSinceVerify = 0;
		var difference = verifyRetention(frame);
		if (difference != null) {
			var report = onRetentionMismatch;
			if (report == null) throw Exception(difference);
			report(difference);
		}
		return cast root;
		#end
	}

	/**
	 * Builds the root last submitted again from scratch, with every retained cache, patch and in-place edit bypassed and no
	 * time passing, and compares the result with the tree that was live. Returns null when they match, or the first lines that differ. Hover and
	 * press flags are not compared: routing writes them onto live nodes that no widget built from them. The rebuilt tree stays
	 * live, which is harmless when they match.
	 */
	public function verifyRetention(frame:LayoutFrame):Null<String> {
		ensureLive();
		var live = root;
		if (live == null || submitted.view == null || frame == null) return null;
		submittingView = submitted.view;
		// When native layout was reused (e.g. a composite-only change), the node marks hold deferred
		// updates until the next publish; only compare the native scene when live was actually published.
		if (live.marks == 0) session.verifyTree(live);
		var liveDump = comparableDump();
		var savedForRoot = submitted.forRoot;
		var delta = frame.deltaSeconds;
		frame.deltaSeconds = 0.0;
		verifying = true;
		buildContext.bypassRetention = true;
		try {
			submitInternal(frame, false, false, 0);
		} catch (error:Exception) {
			buildContext.bypassRetention = false;
			verifying = false;
			frame.deltaSeconds = delta;
			throw error;
		}
		submittingView = null;
		buildContext.bypassRetention = false;
		verifying = false;
		frame.deltaSeconds = delta;
		// The tree is equivalent when the check passes, so the next frame may reuse it as before.
		submitted.forRoot = savedForRoot;
		var rebuilt = comparableDump();
		return liveDump == rebuilt ? null : describeDifference(liveDump, rebuilt);
	}

	/** Reports the nodes a geometry callback changed, as a retention mismatch: layout already placed them as they were. */
	function checkCallbackEdits():Void {
		var found:Array<String> = [];
		for (index in 0...submitted.callbackNodes.length) {
			var node = submitted.callbackNodes[index];
			if (node.fingerprint() != submitted.callbackFingerprints[index] && found.length < 5)
				found.push(stateStoreDescription(node));
		}
		if (found.length == 0) return;
		var difference = "Geometry callbacks edited nodes layout had already placed:\n  " + found.join("\n  ");
		var report = onRetentionMismatch;
		if (report == null) throw Exception(difference);
		report(difference);
	}

	function recordFingerprints(tree:RenderNode):Void {
		submitted.fingerprints.clear();
		tree.walk(node -> submitted.fingerprints.set(node.id.value, node.fingerprint()));
	}

	/**
	 * Finds nodes of the submitted tree that are still in the new one and were changed in between outside a build, without recordPrior
	 * or a patch: a frame cannot see such a change, so it is shown only by chance. Reported like a retention mismatch.
	 */
	function checkUnannouncedEdits(tree:RenderNode):Void {
		var patched = buildContext.patchedPriors();
		var found:Array<String> = [];
		tree.walk(node -> {
			var id = node.id.value;
			if (submitted.nodesById.get(id) != node
				|| !submitted.fingerprints.exists(id) || patched.exists(id) || buildContext.editAnnounced(node)) {
				return;
			}
			if (submitted.fingerprints.get(id) != node.submittedFingerprint()
				&& found.length < 5) {
				found.push(stateStoreDescription(node));
			}
		});
		if (found.length == 0) return;
		var difference = "Nodes of the submitted tree changed outside a build:\n  " + found.join("\n  ");
		var report = onRetentionMismatch;
		if (report == null) throw Exception(difference);
		report(difference);
	}

	/** Reports where what a comparison of touched nodes kept differs from the tree, as a retention mismatch (ADR 0011). */
	function reportKeptDifferences(found:Array<String>):Void {
		if (found.length == 0) return;
		var difference = "The kept index or tree shape differs from the tree:\n  " + found.join("\n  ");
		var report = onRetentionMismatch;
		if (report == null) throw Exception(difference);
		report(difference);
	}

	function stateStoreDescription(node:RenderNode):String return (node.styleType
		== null ? "" : node.styleType + " ") + stateStore.describe(node.id);

	function comparableDump():String return UiInspector.dump(root,
		focus.focusedId,
		haxeon.ui.style.StyleState.Hovered | haxeon.ui.style.StyleState.Pressed);

	static function describeDifference(live:String, rebuilt:String):String {
		var left = live.split("\n"), right = rebuilt.split("\n");
		var line = 0;
		while (line < left.length && line < right.length && left[line] == right[line]) line++;
		var from = line < 3 ? 0 : line - 3;
		var out = StringBuilder();
		out.append("Retained UI differs from a fresh build at line " + (line + 1) + ":\n");
		for (index in from...line) out.append("    " + left[index] + "\n");
		for (index in line...left.length.min(line + 4)) out.append("  - " + left[index] + "\n");
		for (index in line...right.length.min(line + 4)) out.append("  + " + right[index] + "\n");
		return out.toString();
	}

	// Every caller states whether it reconciles focus and which pass of the frame this is.
	function submitInternal(frame:LayoutFrame,
			rootUnchanged:Bool,
			reconcileNewFocus:Bool,
			buildFeedbackPass:Int):RenderNode {
		try {
			var result = submitFrame(frame, rootUnchanged, reconcileNewFocus, buildFeedbackPass);
			if (buildFeedbackPass == 0)
				stopRecordingFeedbackWrites();
			return result;
		} catch (error:Exception) {
			if (buildFeedbackPass == 0)
				stopRecordingFeedbackWrites();
			buildContext.retryBindings();
			throw error;
		}
	}

	/** The feedback pass from which writes are recorded, to name them if the frame does not settle (`unsettled`). */
	static inline final RECORD_WRITES_FROM_PASS = 4;

	/** The most distinct writers an unsettled frame's error names. */
	static inline final MAX_FEEDBACK_WRITERS = 6;

	/** What wrote to observed state during this frame's later feedback passes: a call chain each, without repeats. */
	final feedbackWriters:Array<String> = [];

	var recordingFeedbackWrites = false;

	function recordFeedbackWrites():Void {
		if (recordingFeedbackWrites)
			return;
		recordingFeedbackWrites = true;
		ReactiveRuntime.writeObserver = recordFeedbackWrite;
	}

	function stopRecordingFeedbackWrites():Void {
		if (!recordingFeedbackWrites)
			return;
		recordingFeedbackWrites = false;
		ReactiveRuntime.writeObserver = null;
		feedbackWriters.truncate(0);
	}

	/** Notes the code that made a write, by the first frames of its stack outside the reactive runtime and this context. */
	function recordFeedbackWrite(_:std.reactive.ReactiveSource):Void {
		if (feedbackWriters.length >= MAX_FEEDBACK_WRITERS)
			return;
		var frames:Array<String> = [];
		for (frame in StackTrace.callStack()) {
			var text = describeStackFrame(frame);
			if (text == null || text.startsWith("std.reactive.") || text.startsWith("std.StackTrace.")
				|| text.startsWith("haxe.")) {
				continue;
			}
			if (text.startsWith("haxeon.ui.core.UiContext.recordFeedbackWrite"))
				continue;
			frames.push(text);
			if (frames.length == 3)
				break;
		}
		var writer = frames.join(" < ");
		if (!writer.isEmpty() && !feedbackWriters.contains(writer))
			feedbackWriters.push(writer);
	}

	static function describeStackFrame(frame:StackFrame):Null<String> {
		if (frame.method != null) {
			var name = '${frame.className ?? ""}.${frame.method}';
			return frame.file != null && frame.line != null ? '$name (${frame.file}:${frame.line})' : name;
		}
		if (frame.file != null && frame.line != null)
			return '${frame.file}:${frame.line}';
		return null;
	}

	/** The error of a frame whose `kind` feedback did not settle: what wrote to observed state in its last passes. */
	function unsettled(kind:String):String {
		var message = 'UI $kind feedback did not converge after 8 passes';
		if (feedbackWriters.length == 0)
			return message;
		return message + "; written between passes by:\n  " + feedbackWriters.join("\n  ");
	}

	function submitFrame(frame:LayoutFrame,
			rootUnchanged:Bool,
			reconcileNewFocus:Bool,
			buildFeedbackPass:Int):RenderNode {
		// The submit's own durations are on std's clock, which the VM reads without a native call, so an unchanged frame
		// allocates nothing; the platform clock is read for the cost probes, whose records meet native ones.
		var submitStarted = Instant.now();
		var submitStartedAt = RenderCost.time();
		diagnosticStage = 1;
		ensureLive();
		if (frame == null) throw Exception("A UI frame requires a layout frame");
		buildContext.beginSubmitPass(buildFeedbackPass);
		if (buildFeedbackPass == 0) {
			frameLayoutSolves = 0;
			frameNodesLaidOut = 0;
		}
		// Consume the request before running user getters so a failed effect can schedule a later retry.
		var bindingAppliedRevision = buildContext.consumeBindingFrameRequest();
		ReactiveRuntime.flushEffects();
		var styleResolutionsBefore = buildContext.styleResolver.resolutions;
		var styleCacheHitsBefore = buildContext.styleResolver.cacheHits;
		var styleCacheMissesBefore = buildContext.styleResolver.cacheMisses;
		diagnosticStage = 2;
		if (reconcileNewFocus && buildFeedbackPass == 0) gestures.advance(frame.deltaSeconds);
		diagnosticStage = 3;
		if (reconcileNewFocus && buildFeedbackPass == 0) {
			animations.advance(frame.deltaSeconds);
			textInput.advanceCaretBlink(PlatformClock.now());
		}
		buildContext.setViewport(frame.width, frame.height);
		buildContext.setEnvironmentViewport(frame.width, frame.height);
		buildContext.environment.pixelDensity = frame.pixelScale;
		var hoverPaintNodes = -1;
		var reuse = buildFeedbackPass == 0
			&& reconcileNewFocus && rootUnchanged && canReuseSubmittedFrame(frame);
		if (!reuse && buildFeedbackPass == 0 && reconcileNewFocus && rootUnchanged) {
			hoverPaintNodes = reuseHoverPaint(frame);
			reuse = hoverPaintNodes >= 0;
		}
		// The root runs again, as any component whose reads changed does, when the frame's first build is of a new root
		// description, a new style or viewport, or interaction state that builds read without depending on it, or for a
		// reference build (updateInPlace off) or verification, which build the whole view; otherwise the frame runs just
		// the components whose reads changed.
		var rebuildRoot = buildFeedbackPass == 0
			&& (!rootUnchanged || !sameSubmittedInputs(frame) || buildContext.styleRevision != submitted.styleRevision
			|| interactionStates.revision != submitted.interactionRevision || !buildContext.updateInPlace || verifying);
		if (reuse) {
			if (hoverPaintNodes < 0) invalidateStalePaint();
			if (accessibilityDeferred) {
				var projection = submitted.accessibility;
				if (projection != null && !projection.canDefer(root, focus.focusedId, focus.trap))
					flushDeferredAccessibility(accessibilityFlushAt);
			}
			frameNumber++;
			lastFrameMetrics = null;
			pendingReusedMetrics = true;
			reusedMetricsSeconds = submitStarted.elapsed();
			reusedMetricsCachedStyles = buildContext.styleResolver.cachedStyleCount;
			reusedMetricsHoverNodes = hoverPaintNodes;
			renderPending = false;
			diagnosticStage = 0;
			return cast root;
		}
		var buildCostStartedAt = RenderCost.time();
		// Building reparents retained children out of the old tree. Preserve that frame's complete membership before it moves.
		// The kept index still holds the submitted tree's nodes; the comparison updates it.
		buildContext.beginLayoutSubmission(submitted.nodesById);
		if (buildFeedbackPass == 0 && !verifying) {
			var ax = submitted.accessibility;
			buildContext.drainQuarantine(submitted.nodesById, submitted.root, submitted.keptRoot,
				submitted.inspectionNode, ax?.currentRoot(), ax?.currentSemanticRoot());
		}
		// The frame runs the pending components, the root's among them when it must run (`rebuildRoot`); the tree is
		// the root component's body.
		buildContext.resetObserved();
		// Announced edits precede component runs: a rerun must not replace their original priors with edited children.
		buildContext.takeRetainedEdits(submitted.nodesById);
		diagnosticStage = 4;
		var recordTimings = measureFrameTimings || RenderCost.enabled;
		var viewStartedAt = recordTimings ? PlatformClock.now() : 0.0;
		var next = buildContext.frameRootNode(rootView, rebuildRoot);
		var viewBuiltAt = recordTimings ? PlatformClock.now() : 0.0;
		buildContext.settlingStructure = true;
		try next = settleStructure(next) catch (error:Exception) {
			buildContext.settlingStructure = false;
			throw error;
		}
		buildContext.settlingStructure = false;
		buildContext.flushBindings(next);
		var overlayHook = inspectionOverlayHook;
		if (overlayHook != null) overlayHook(next, frame);
		diagnosticStage = 5;
		// Nodes changed in place since the last frame are compared against how they were (the submitted node index is still that frame's).
		if (verifyRetentionEvery > 0 && !verifying) checkUnannouncedEdits(next);

		buildContext.takeRetainedEdits(submitted.nodesById);
		comparisonFrame.preserveRevisions = false;
		// A frame that kept its root compares what it touched (ADR 0011); one with a new root, or rebuilding everything
		// for verification, compares the whole tree.
		var touchedOnly = !verifying && root != null && next == root && submitted.keptRoot == root;
		var styleInvalidation = TreeDiff.compareFrame(next, submitted.nodesById, buildContext.patchedPriors(),
			comparisonFrame, !touchedOnly);
		submitted.keptRoot = next;
		buildContext.settleDetachedScopes(submitted.nodesById, comparisonFrame.removed,
			comparisonFrame.replaced);
		if (!buildContext.frameRootRan && (verifyRetentionEvery > 0 || buildContext.checkComponentRoots))
			buildContext.verifyComponentRoots();
		if (touchedOnly && verifyRetentionEvery > 0)
			reportKeptDifferences(comparisonFrame.differencesFromTree(next, submitted.nodesById));
		buildContext.endPatchFrame();
		// The comparison above resets paint revisions, so painters whose reads changed are invalidated after it. A node the
		// frame replaced paints anyway.
		invalidateStalePaint();
		if (submitted.accessibility == null
			&& verifyRetentionEvery > 0) {
			submitted.accessibility = AccessibilityProjection();
		}
		var projection = submitted.accessibility;
		if (projection != null) {
			// A node edited in place without a prior (a live text binding's) changes what it is projected from unseen by the
			// comparison, so a visited node with a record has it made again, which compares it with the copy the record
			// holds.
			for (node in comparisonFrame.visited) {
				if (node.invalidationFlags.contains(UiDirtyFlag.NeedsSemantics)) projection.noteChanged(node);
				else projection.noteVisited(node);
			}
			for (id in comparisonFrame.removed) projection.noteRemoved(id);
		}
		var nodesById = submitted.nodesById;
		// The native layout and geometry stay when nothing layout reads changed and the root was laid out; what the marks
		// hold meanwhile is published with the next layout.
		var nativeLayoutReused = !verifying && !styleInvalidation.nativeLayoutRequired
			&& buildContext.layoutRequestRevision == submitted.layoutRequestRevision
			&& submitted.frameWidth == frame.width && submitted.frameHeight == frame.height
			&& submitted.framePixelScale == frame.pixelScale && next.isLaidOut();
		var nativeLayoutStartedAt = recordTimings ? PlatformClock.now() : 0.0;
		var resolvedGeometryChangedNodes = 0;
		if (!nativeLayoutReused) {
			session.verifyLayout = verifyLayout || verifyRetentionEvery > 0;
			session.measureCost = layoutCost;
			// A fresh build for verification lays everything out, as a reference must.
			session.solve(next, frame, !verifying);
			unpublished = true;
			frameLayoutSolves++;
			frameNodesLaidOut += session.lastNodesLaidOut;
			resolvedGeometryChangedNodes = session.lastPlacementChanges;
		}
		diagnosticStage = 6;
		// Geometry is made when asked (ADR 0011, section 4): what runs per frame is the nodes that registered for it.
		var nodeCount = session.nodeCount();
		var resolvedGeometryReusedNodes = nodeCount - resolvedGeometryChangedNodes;
		diagnosticStage = 7;
		if (comparisonFrame.geometryOrderDirty || !nativeLayoutReused) {
			comparisonFrame.mountedInTreeOrder(comparisonFrame.geometryNodes, submitted.nodesById,
				submitted.geometryNodes);
			comparisonFrame.geometryOrderDirty = false;
		}
		if (comparisonFrame.paintOrderDirty || !nativeLayoutReused) {
			comparisonFrame.mountedInTreeOrder(comparisonFrame.paintNodes, submitted.nodesById, submitted.paintNodes);
			comparisonFrame.paintOrderDirty = false;
		}
		// Geometry callbacks read the settled layout and never edit the tree; verify mode checks they did not.
		var checkCallbacks = verifyRetentionEvery > 0;
		if (checkCallbacks) {
			submitted.callbackNodes.truncate(0);
			next.walk(node -> submitted.callbackNodes.push(node));
			submitted.callbackFingerprints.resize(submitted.callbackNodes.length);
			for (index in 0...submitted.callbackNodes.length) {
				submitted.callbackFingerprints[index] =
					submitted.callbackNodes[index].fingerprint();
			}
		}
		buildContext.inGeometryCallbacks = true;
		for (index in 0...submitted.geometryNodes.length)
			submitted.geometryNodes[submitted.geometryNodes.length - 1 - index].didResolve();
		buildContext.inGeometryCallbacks = false;
		if (checkCallbacks) {
			checkCallbackEdits();
			submitted.callbackNodes.truncate(0);
		}
		// Views then bring their state in line with what they built; a write rebuilds before publishing.
		buildContext.runAfterBuild();
		// Signal writes and explicit callback requests rebuild before another layout pass consumes stale view geometry; a
		// write a binding read is applied before publishing too.
		var resolvedBuildFeedback = buildContext.hasPendingComponentScopes()
			|| buildContext.hasPendingBindings(next) || buildContext.consumeBuildFeedbackBeforeLayout();
		var nativeLayoutEndedAt = recordTimings ? PlatformClock.now() : 0.0;
		// Geometry callbacks run after the tracked build. If one updates a signal read by that tree, rebuild before
		// returning so the first submitted frame reflects the synchronized value.
		var callbackBuildFeedback = buildContext.consumeBuildFeedback();
		var requestedBuildFeedback = resolvedBuildFeedback || callbackBuildFeedback;
		if (requestedBuildFeedback || buildContext.hasPendingComponentScopes()) {
			if (buildFeedbackPass >= 7) throw Exception(unsettled("build"));
			if (buildFeedbackPass + 1 >= RECORD_WRITES_FROM_PASS) recordFeedbackWrites();
			// Commit layout for the next comparison, but keep focus requests and widget resources until children settle.
			submitted.root = next;
			if (verifyRetentionEvery > 0) recordFingerprints(next);
			if (RenderCost.enabled) {
				RenderCost.submit(submitStartedAt,
					buildCostStartedAt,
					nativeLayoutStartedAt,
					nativeLayoutEndedAt,
					PlatformClock.now(),
					nodeCount, frameLayoutSolves, buildFeedbackPass);
			}
			if (!verifying) buildContext.deferSuperseded(comparisonFrame.replaced, comparisonFrame.removedNodes);
			return submitInternal(frame, rootUnchanged, reconcileNewFocus, buildFeedbackPass + 1);
		}
		var publishedThisFrame = false;
		if (unpublished) {
			session.verifyTransactions = verifyRetentionEvery > 0;
			// Accessibility follows what the marks hold, which the publish clears.
			projection?.noteMarks(next);
			session.publish(next, frame, !verifying);
			unpublished = false;
			publishedThisFrame = true;
		}
		#if !wasm
		syncWindowDecorations();
		#end
		diagnosticStage = 9;
		interactionStates.acknowledge();
		var routedInteractionRevision = interactionStates.revision;
		var routedBindingRequests = buildContext.bindingRequests;
		var previousFocus = focus.focusedId;
		focus.rebuild(next, submitted.nodesById, comparisonFrame.trapNodes);
		if (verifyRetentionEvery > 0) {
			var difference = focus.differenceFromWalk();
			if (difference != null) reportKeptDifferences([difference]);
		}
		var requestedFocus = pendingFocus, requestedLabel = pendingFocusLabel;
		pendingFocus = null;
		pendingFocusLabel = null;
		if (requestedFocus != null && !focus.focus(requestedFocus) && requestedLabel != null) {
			// A restored context keeps rows from an earlier build, so the id asked for may belong to a build that was discarded.
			var stand = focus.eligibleTreeItemByLabel(requestedLabel);
			if (stand != null) focus.focus(stand.id);
		}
		var nextFocus = focus.focusedId;
		var focusChanged = (previousFocus == null
			&& nextFocus != null) || (previousFocus != null && (nextFocus == null || !previousFocus.equals(nextFocus)));
		if (previousFocus != null
			&& (nextFocus == null || !previousFocus.equals(nextFocus))) {
			events.focusEvent(previousFocus,
				UiEventKind.Blur);
		}
		submitted.root = next;
		// Do not keep an old tree alive if a cached path's nodes were replaced while the pointer was absent.
		if (submitted.hitPath != null) {
			for (node in submitted.hitPath) {
				if (nodesById.get(node.id.value) != node) {
					submitted.hitPath = null;
					break;
				}
			}
		}
		events.setHitTestProvider(hitTestProvider);
		events.setRoot(next, nodesById);
		gestures.setRoot(next);
		updateCursor();
		if (nextFocus != null
			&& (previousFocus == null || !previousFocus.equals(nextFocus))) {
			events.focusEvent(nextFocus,
				UiEventKind.Focus);
		}
		// Reconcile focus before releasing resources owned by unmounted widgets.
		// Blur is the old tree's final lifecycle event, so its handlers must still
		// be able to access widget state while that event is being dispatched.
		// What a component's run dropped goes now, unless a mounted component still holds it.
		stateStore.beginDroppedSweep();
		buildContext.retainComponentScopeState(nodesById);
		stateStore.endFrame();
		buildContext.pruneRetainedEdits(nodesById);
		if (verifyRetentionEvery == 0) buildContext.pruneDisposedComponentScopes();
		else buildContext.pruneComponentScopes(nodesById);
		buildContext.pruneKeyCaches(nodesById);
		submitted.interactionRevision = interactionStates.revision;
		submitted.styleRevision = buildContext.styleRevision;
		submitted.retainedEditRevision = buildContext.retainedEditRevision;
		submitted.layoutRequestRevision = buildContext.layoutRequestRevision;
		submitted.bindingRequestRevision = bindingAppliedRevision;
		submitted.gestureRevision = gestures.revision;
		submitted.nodeCount = nodeCount;
		submitted.frameWidth = frame.width;
		submitted.frameHeight = frame.height;
		submitted.framePixelScale = frame.pixelScale;
		submitted.forRoot = true;
		submitted.theme = buildContext.theme;
		submitted.styleSheet = buildContext.styleSheet;
		var deferAx = false;
		if (projection != null) {
			var bridge = accessibilityBridge;
			var bridgeReady = bridge == null || bridge.isReadyForScale(platformCoordinateScale);
			deferAx = coalesceScrollAccessibility
				&& !rebuildRoot && verifyRetentionEvery == 0 && !focusChanged
				&& bridgeReady
				&& projection.canDefer(next, focus.focusedId, focus.trap);
			if (deferAx) {
				accessibilityDeferred = true;
				accessibilityFlushAt = PlatformClock.now() + 0.10;
			} else {
				// It holds what the frame changed, and does nothing when nothing did.
				projection.update(next, focus.focusedId, focus.trap, submitted.nodesById);
				if (bridge != null) {
					bridge.coordinateScale = platformCoordinateScale;
					bridge.send(projection);
				}
				accessibilityDeferred = false;
				accessibilityFlushAt = -1.0;
				if (verifyRetentionEvery > 0) {
					var difference = projection.differenceFromFull();
					if (difference == null)
						difference = projection.differenceFromLayout(submitted.nodesById, frame.width, frame.height);
					if (difference != null) reportKeptDifferences([difference]);
				}
			}
		}
		// Views composed before layout can observe the new focus on the next frame.
		if (focusChanged && !verifying && onAnimationFrameRequested != null) onAnimationFrameRequested();
		// Layout can move a different node under a stationary pointer, and a newly mounted focus trap chooses its target here.
		// Settle those routed states before painting, using the same bounded feedback as viewport-dependent builds, and so
		// what their handlers wrote for a binding or a component to read.
		// This pass is now committed, including fresh nodes. A focus pass must compare against these instances, not
		// fingerprints of the previous frame's different nodes with the same IDs.
		if (verifyRetentionEvery > 0) recordFingerprints(next);
		if ((interactionStates.revision != routedInteractionRevision && routedInteractionNeedsBuild())
			|| buildContext.bindingRequests != routedBindingRequests
			|| (reconcileNewFocus
			&& focusChanged && (nextFocus != null || (previousFocus != null && nodesById.exists(previousFocus.value)))))
			{
			if (buildFeedbackPass >= 7) throw Exception(unsettled("interaction"));
			if (buildFeedbackPass + 1 >= RECORD_WRITES_FROM_PASS) recordFeedbackWrites();
			if (RenderCost.enabled) {
				RenderCost.submit(submitStartedAt,
					buildCostStartedAt,
					nativeLayoutStartedAt,
					nativeLayoutEndedAt,
					PlatformClock.now(),
					nodeCount, frameLayoutSolves, buildFeedbackPass);
			}
			if (!verifying) buildContext.deferSuperseded(comparisonFrame.replaced, comparisonFrame.removedNodes);
			return submitInternal(frame, rootUnchanged, false, buildFeedbackPass + 1);
		}
		// Routing can add changes after the build. Keep them until the feedback pass has patched their owners.
		interactionStates.acknowledge();
		if (!verifying) {
			if (publishedThisFrame) {
				var ax = submitted.accessibility;
				buildContext.quarantineSuperseded(comparisonFrame.replaced, comparisonFrame.removedNodes,
					submitted.nodesById, submitted.root, submitted.keptRoot, submitted.inspectionNode,
					ax?.currentRoot(), ax?.currentSemanticRoot());
			} else {
				buildContext.deferSuperseded(comparisonFrame.replaced, comparisonFrame.removedNodes);
			}
			comparisonFrame.replaced.clear();
			comparisonFrame.removedNodes.truncate(0);
		}
		frameNumber++;
		var submitEndedAt = recordTimings ? PlatformClock.now() : 0.0;
		pendingReusedMetrics = false;
		var metrics = UiFrameMetrics(frameNumber,
			nodeCount,
			buildContext.styleResolver.resolutions - styleResolutionsBefore,
			buildContext.styleResolver.cacheHits - styleCacheHitsBefore,
			buildContext.styleResolver.cacheMisses - styleCacheMissesBefore,
			buildContext.styleResolver.cachedStyleCount,
			styleInvalidation.styleChangedNodes,
			styleInvalidation.styleUnchangedNodes,
			styleInvalidation.invalidationFlags,
			styleInvalidation.layoutInvalidatedNodes,
			styleInvalidation.textLayoutInvalidatedNodes,
			styleInvalidation.paintInvalidatedNodes,
			styleInvalidation.compositeInvalidatedNodes,
			styleInvalidation.semanticsInvalidatedNodes,
			styleInvalidation.hitGeometryInvalidatedNodes,
			submitStarted.elapsed(),
			!nativeLayoutReused,
			nativeLayoutReused,
			resolvedGeometryChangedNodes,
			resolvedGeometryReusedNodes,
			buildFeedbackPass + 1, frameLayoutSolves);
		lastFrameMetrics = metrics;
		metrics.setLayoutWork(frameNodesLaidOut);
		if (projection != null) {
			metrics.setAccessibilityWork(deferAx ? 0 : projection.changedCount(),
				deferAx ? 0 : projection.removed.length);
		}
		metrics.setSubmitPhases(viewBuiltAt - viewStartedAt,
			nativeLayoutStartedAt - viewBuiltAt,
			nativeLayoutEndedAt - nativeLayoutStartedAt,
			submitEndedAt - nativeLayoutEndedAt);
		if (RenderCost.enabled) {
			RenderCost.submit(submitStartedAt,
				buildCostStartedAt,
				nativeLayoutStartedAt,
				nativeLayoutEndedAt,
				submitEndedAt,
				nodeCount, frameLayoutSolves, buildFeedbackPass);
		}
		diagnosticStage = 0;
		return next;
	}

	/**
	 * Lets go of the retained render tree and everything that holds its nodes or their handler closures: what was kept
	 * for the submitted tree (`SubmittedTree`: the root and root view, the node maps, the hit path, the accessibility
	 * tree), hover paths, focus order, in-flight gestures, active animations and self-updating builders. Interaction
	 * state that holds no code stays: focus by ID, pointer presses and captures by ID, widget state, the key caches and the
	 * native paint lists (repainted, not reused, by the next frame). Application commands registered once at startup stay
	 * registered (call `commands.clear()` if the app re-registers them on rebuild). Until the next submit, input finds no
	 * target and the context must not be rendered; the next submit builds the whole tree afresh. A live host calls this
	 * before a patch so stored closures only the old tree held no longer reach dropped functions and custom painters draw
	 * with the new code.
	 */
	public function releaseRetained():Void {
		ensureLive();
		submitted = SubmittedTree();
		accessibilityDeferred = false;
		accessibilityFlushAt = -1.0;
		submittingView = null;
		stateStore.releaseBuildCallbacks();
		comparisonFrame.release();
		session.forgetTree();
		events.releaseTree();
		focus.releaseTree();
		gestures.setRoot(null);
		animations.cancelAll();
		buildContext.releaseRetained();
		// The painters may be new code: paint every node again.
		customPaint?.forgetLists();
	}

	/** How far the last frame submission got before it stopped, for a crash report: 0 when it completed. */
	@:allow(WindowChromeDemo)
	internal function getDiagnosticStage():Int return diagnosticStage;

	/** Connects this frame's semantic projection to a NativeKit platform surface. */
	var accessibilityDeferred:Bool = false;
	var accessibilityFlushAt:Float = -1.0;

	/** Monotonic timestamp when a deferred off-focus scroll accessibility update should flush, or < 0 if none. */
	public function nextAccessibilityFlushAt():Float
		return accessibilityDeferred ? accessibilityFlushAt : -1.0;

	/** Flushes a deferred off-focus accessibility update once scroll settles, without triggering a redraw. */
	public function flushDeferredAccessibility(now:Float):Void {
		if (!accessibilityDeferred || now < accessibilityFlushAt) return;
		accessibilityDeferred = false;
		accessibilityFlushAt = -1.0;
		var projection = submitted.accessibility;
		var bridge = accessibilityBridge;
		if (disposed || root == null || projection == null) return;
		projection.update(root, focus.focusedId, focus.trap, submitted.nodesById);
		if (bridge != null) {
			bridge.coordinateScale = platformCoordinateScale;
			bridge.send(projection);
		}
	}

	/** Publishes the submitted tree's accessibility projection to `surface`, deferring scroll churn when coalescing is enabled. */
	public function updateAccessibility(surface:Surface):Void {
		ensureLive();
		if (surface == null
			|| surface.isDisposed()) {
			throw Exception("Accessibility projection requires a live NativeKit surface");
		}
		var bridge = accessibilityBridge;
		if (accessibilitySurface != surface || bridge == null) {
			bridge?.dispose();
			accessibilitySurface = surface;
			bridge = AccessibilityBridge(surface);
			accessibilityBridge = bridge;
		}
		var projection = submitted.accessibility;
		if (projection == null) {
			projection = AccessibilityProjection();
			submitted.accessibility = projection;
		}
		projection.update(root, focus.focusedId, focus.trap, submitted.nodesById);
		bridge.coordinateScale = platformCoordinateScale;
		bridge.send(projection);
		accessibilityDeferred = false;
		accessibilityFlushAt = -1.0;
	}

	/** Builds, lays out and draws the UI into `surface` for `frame`. */
	public function render(renderer:Renderer, surface:Surface, frame:FrameInfo):Void {
		prepareRender(renderer, surface, null, frame, false);
	}

	/** Draws the last submitted UI into a headless offscreen renderer with no window surface. */
	public function renderHeadless(renderer:Renderer, frame:FrameInfo):Void {
		prepareRender(renderer, null, null, frame, true);
	}

	/** Seals the retained UI over earlier work in the same surface frame. */
	public function frameStep(renderer:Renderer, acquired:haxeon.platform.window.SurfaceFrame,
			frame:FrameInfo):haxeon.platform.window.SurfaceFrameStep {
		var step = prepareRender(renderer, null, acquired, frame, false);
		if (step == null) throw Exception("Surface frame step unavailable");
		return step;
	}

	/** Paints the submitted tree's custom painters whose lists are not kept, and returns their cache. */
	function paintCustomNodes():Null<CustomPaintCache> {
		var cache = customPaint;
		if (cache == null && submitted.paintNodes.length > 0 && CustomPaintCache.factory != null) {
			cache = CustomPaintCache.factory();
			cache.onStale = () -> {
				if (!disposed && onAnimationFrameRequested != null) onAnimationFrameRequested();
			};
			customPaint = cache;
		}
		if (cache != null) {
			cache.update(session, submitted.paintNodes, submitted.nodesById, onInspectionPaint,
				submitted.inspectionNode);
		}
		return cache;
	}

	function prepareRender(renderer:Renderer, surface:Null<Surface>, acquired:Null<haxeon.platform.window.SurfaceFrame>,
			frame:FrameInfo, headless:Bool):Null<haxeon.platform.window.SurfaceFrameStep> {
		RenderCost.begin();
		var recordTimings = measureFrameTimings || RenderCost.enabled;
		var renderStartedAt = recordTimings ? PlatformClock.now() : 0.0;
		diagnosticStage = 20;
		ensureLive();
		if (root == null) throw Exception("Submit a view before rendering the UI context");
		diagnosticStage = 21;
		diagnosticStage = 22;
		var paintedNodes = 0, paintSkippedNodes = 0, emptyPaintNodes = 0;
		var cache = paintCustomNodes();
		if (cache != null) {
			paintedNodes = cache.painted;
			paintSkippedNodes = cache.skipped;
			emptyPaintNodes = cache.empty;
		}
		diagnosticStage = 24;
		var nativeRenderStartedAt = recordTimings ? PlatformClock.now() : 0.0;
		var step = null;
		if (headless) {
			session.renderHeadless(renderer, frame, false);
		} else if (acquired == null) {
			if (surface == null) throw Exception("Render surface is required");
			session.render(renderer, surface, frame);
		} else {
			step = session.frameStep(renderer, acquired, frame);
		}
		var renderMetrics = lastFrameMetrics;
		if (pendingReusedMetrics || renderMetrics != null) {
			var renderEndedAt = recordTimings ? PlatformClock.now() : 0.0;
			renderSeconds = renderEndedAt - renderStartedAt;
			renderPaintedNodes = paintedNodes;
			renderPaintSkippedNodes = paintSkippedNodes;
			renderEmptyPaintNodes = emptyPaintNodes;
			renderCustomPaintSeconds = nativeRenderStartedAt - renderStartedAt;
			renderNativeSeconds = renderEndedAt - nativeRenderStartedAt;
			renderPending = true;
			if (!pendingReusedMetrics && renderMetrics != null) completeRenderMetrics(renderMetrics);
		}
		if (RenderCost.enabled) {
			RenderCost.render(renderStartedAt, nativeRenderStartedAt, PlatformClock.now(),
				submitted.nodeCount);
		}
		diagnosticStage = 0;
		return step;
	}

	/**
	 * Advances active animations and repaints the retained tree without relayout.
	 * Hosts should use this for animation-only frames instead of submit().
	 */
	public function renderAnimationFrame(renderer:Renderer, surface:Surface, frame:FrameInfo, deltaSeconds:Float):Void {
		ensureLive();
		animations.advance(deltaSeconds);
		render(renderer, surface, frame);
	}

	/**
	 * The state, of type `type`, of the stateful component whose root is the node `id` in the last frame (ADR 0044), for
	 * a test or tool that inspects it. Throws when there is no such node or no component rooted there has such a state.
	 */
	public function mountState<T>(id:NodeId, type:Class<T>):T {
		var root = this.root;
		var node = root?.find(id);
		if (node == null) throw Exception('No node $id in the last frame');
		var state = buildContext.mountStateOf(node, type);
		if (state == null) throw Exception('Node $id is not the root of a component with that state');
		return state;
	}

	/** Moves keyboard focus to the widget `id`, if it can take focus. Returns whether it did. */
	public function focusWidget(id:NodeId):Bool {
		ensureLive();
		var previous = focus.focusedId;
		if (!focus.focus(id)) return false;
		dispatchFocusChange(previous, focus.focusedId);
		return true;
	}

	/** Moves focus to the next focusable widget, as Tab does, and returns it; null when there is none. */
	public function focusNext():Null<NodeId> {
		ensureLive();
		var previous = focus.focusedId;
		var next = focus.focusNext();
		dispatchFocusChange(previous, next);
		return next;
	}

	/** Moves focus to the previous focusable widget, as Shift+Tab does, and returns it; null when there is none. */
	public function focusPrevious():Null<NodeId> {
		ensureLive();
		var previous = focus.focusedId;
		var next = focus.focusPrevious();
		dispatchFocusChange(previous, next);
		return next;
	}

	/** Leaves no widget focused. */
	public function clearFocus():Void {
		ensureLive();
		focusBeforeWindowBlur = null;
		var previous = focus.focusedId;
		focus.focus(null);
		dispatchFocusChange(previous, null);
	}

	/** Returns the eligible keyboard target retained across window deactivation. */
	public function keyboardFocusTarget():Null<NodeId> {
		var active = focus.focusedId;
		if (active != null) return active;
		var suspendedId = focusBeforeWindowBlur;
		var suspended = suspendedId == null ? null : focus.eligibleNode(suspendedId);
		return suspended?.id;
	}

	/** Routes a NativeKit platform accessibility action to the addressed semantic node. */
	public function accessibilityAction(id:Int,
			action:AccessibilityRequestAction,
			value:Null<String>,
			selectionStart:Int,
			selectionEnd:Int,
			granularity:Int):Bool {
		ensureLive();
		var currentRoot = root;
		if (currentRoot == null || id <= 0) return false;
		var nodeId = NodeId(id);
		var node = currentRoot.find(nodeId);
		if (node == null || !node.isDrawn()) return false;
		var semantics = node.semantics;
		if (semantics == null) return false;
		var request = AccessibilityRequest.create(action, value, selectionStart, selectionEnd, granularity);
		var enabled = enabledAlongPath(node);
		var actions = semantics.actions;
		if (node.focusable && enabled) actions |= haxeon.ui.semantics.Semantics.AccessibilityAction.Focus;
		if (!enabled) actions = haxeon.ui.semantics.Semantics.AccessibilityAction.empty();
		if (!actions.contains(request.capability)) return false;
		var geometry:ResolvedLayoutItem = cast node.resolved;
		if (action == AccessibilityRequestAction.Focus) return focusWidget(nodeId);
		if (action == AccessibilityRequestAction.ClearFocus) {
			if (focus.focusedId != null && focus.focusedId.equals(nodeId)) clearFocus();
			return true;
		}
		var deltaX = 0.0;
		var deltaY = 0.0;
		if (action == AccessibilityRequestAction.ScrollForward) deltaY = geometry.height;
		else if (action == AccessibilityRequestAction.ScrollBackward) deltaY = -geometry.height;
		if (action == AccessibilityRequestAction.ScrollForward
			|| action == AccessibilityRequestAction.ScrollBackward) {
			return events.targetEvent(UiEventKind.Scroll,
				nodeId,
				null,
				deltaX,
				deltaY,
				UiEventData.Accessibility(AccessibilityActionData(action, selectionStart, selectionEnd, granularity)));
		}
		var kind = request.kind;
		if (kind == null) return false;
		return events.targetEvent(kind,
			nodeId,
			request.value,
			0.0,
			0.0,
			UiEventData.Accessibility(AccessibilityActionData(action, selectionStart, selectionEnd, granularity)));
	}

	/** Clears transient pointer state and reports loss of platform window focus. */
	public function windowFocusLost():Void {
		ensureLive();
		if (windowFocused) focusBeforeWindowBlur = focus.focusedId;
		windowFocused = false;
		events.cancelPointers();
		updateCursor();
		gestures.cancelAll();
		var previous = focus.focusedId;
		if (previous != null) events.focusEvent(previous, UiEventKind.FocusLost);
		focus.focus(null);
		dispatchFocusChange(previous, null);
	}

	/** Restore keyboard ownership after activation, subject to current focus eligibility. */
	public function windowFocusGained():Void {
		ensureLive();
		if (windowFocused) return;
		windowFocused = true;
		var restore = focusBeforeWindowBlur;
		focusBeforeWindowBlur = null;
		// A background change may have selected another widget or opened a modal.
		// focusWidget also rejects removed, hidden, disabled and trapped-out nodes.
		// With the tree released, the next submit restores it.
		if (focus.focusedId == null && restore != null) {
			if (root == null) pendingFocus = restore;
			else focusWidget(restore);
		}
	}

	/**
	 * Reports the pointer at (`x`, `y`) in viewport coordinates; a host calls the pointer methods from platform input.
	 * Each takes the `timestamp` the platform reported, in seconds, and uses the time of the call without one.
	 */
	public function pointerMove(x:Float,
			y:Float,
			modifiers:UiModifier = UiModifier.empty(),
			pointerId:Int = 0,
			data:Null<UiEventData> = null,
			timestamp:Float = -1.0):Void {
		ensureLive();
		updateModifiers(modifiers);
		events.pointerMove(x, y, modifiers, pointerId, data, timestamp);
		updateCursor();
	}

	/** Reports `button` pressed at (`x`, `y`). */
	public function pointerDown(x:Float,
			y:Float,
			button:Int,
			modifiers:UiModifier = UiModifier.empty(),
			pointerId:Int = 0,
			data:Null<UiEventData> = null,
			timestamp:Float = -1.0):Void {
		ensureLive();
		updateModifiers(modifiers);
		events.pointerDown(x, y, button, modifiers, pointerId, data, timestamp);
		updateCursor();
	}

	/** Reports `button` released at (`x`, `y`): a release over the widget pressed also clicks it. */
	public function pointerUp(x:Float,
			y:Float,
			button:Int,
			modifiers:UiModifier = UiModifier.empty(),
			pointerId:Int = 0,
			data:Null<UiEventData> = null,
			timestamp:Float = -1.0):Void {
		ensureLive();
		updateModifiers(modifiers);
		events.pointerUp(x, y, button, modifiers, pointerId, data, timestamp);
		updateCursor();
	}

	/** Reports that the pointer `pointerId`'s sequence ended without a release. */
	public function pointerCancel(pointerId:Int,
			x:Float,
			y:Float,
			modifiers:UiModifier = UiModifier.empty(),
			data:Null<UiEventData> = null):Void {
		ensureLive();
		events.pointerCancel(pointerId, x, y, modifiers, data);
		updateCursor();
	}

	/** Reports that the pointer `pointerId` left the window: nothing is hovered by it any more. */
	public function pointerLeave(pointerId:Int = 0):Void {
		ensureLive();
		events.clearPointer(pointerId);
		updateCursor();
	}

	/** Ends a captured drag if the platform reports its button released on re-entry. */
	public function pointerReenter(buttonPressed:Bool, x:Float, y:Float, pointerId:Int = 0):Void {
		ensureLive();
		if (!buttonPressed && events.hasCapturedPointer(pointerId)) pointerCancel(pointerId, x, y);
	}

	/** Installs the platform bridge that applies the context's effective cursor. */
	public function setCursorHandler(handler:Null<(UiCursorShape) -> Void>):Void {
		ensureLive();
		cursorHandler = handler;
		if (handler != null) handler(currentCursor);
	}

	/** Installs the host bridge used for physical window/surface pointer capture. */
	public function setPointerCaptureHandler(handler:Null<(Bool) -> Void>):Void {
		ensureLive();
		events.setPointerCaptureHandler(handler);
	}

	/** Reports a scroll of (`deltaX`, `deltaY`) with the pointer at (`x`, `y`) by a device of kind `source`. */
	public function scroll(x:Float, y:Float, deltaX:Float, deltaY:Float,
			modifiers:UiModifier = UiModifier.empty(),
			source:NativeKitTypes.ScrollSource = NativeKitTypes.ScrollSource.Unknown):Void {
		ensureLive();
		updateModifiers(modifiers);
		events.scroll(x, y, deltaX, deltaY, modifiers, source);
	}

	/**
	 * Reports a key event (`UiEventKind.KeyDown`, `KeyUp` or `KeyRepeat`) for the focused widget. Returns whether the
	 * UI used it, so the host can pass on a key it did not.
	 */
	public function key(kind:UiEventKind, key:UiKey, modifiers:UiModifier = UiModifier.empty(), scancode:Int = 0):Bool {
		ensureLive();
		updateModifiers(modifiers);
		// NativeKit preserves the keypad key code; UI controls share Enter behavior.
		if (key == UiKey.KpEnter) key = UiKey.Enter;
		return events.key(kind, key, modifiers, scancode);
	}

	/**
	 * Reports typed text (`UiEventKind.TextInput`) or an input method's composition (`TextEdit`) for the focused
	 * widget.
	 */
	public function text(kind:UiEventKind, value:Null<String>, data:Null<UiEventData> = null):Void {
		ensureLive();
		events.text(kind, value, data);
	}

	/** True when nothing but pointer state moved since the submitted frame, so retained output may be updated instead of rebuilt. */
	function steadyForInteractionReuse(frame:LayoutFrame):Bool {
		return sameSubmittedInputs(frame) && submitted.styleRevision == buildContext.styleRevision;
	}

	/**
	 * Whether the submitted frame was built for the root being submitted again (the caller checked it is equal), at this
	 * size, with the same animations, gestures and styles.
	 */
	function sameSubmittedInputs(frame:LayoutFrame):Bool {
		return root != null && submitted.forRoot && submitted.frameWidth == frame.width
			&& submitted.frameHeight == frame.height && submitted.framePixelScale == frame.pixelScale
			&& gestures.revision == submitted.gestureRevision && buildContext.theme == submitted.theme
			&& buildContext.styleSheet == submitted.styleSheet;
	}

	/** Validate every changed widget before mutating retained paint; unknown behavior rebuilds. */
	function reuseHoverPaint(frame:LayoutFrame):Int {
		// A build or painter that read a changed state depends on it; a hover change nothing built from is kept as it is.
		if (!steadyForInteractionReuse(frame) || buildContext.hasRetainedEdits
			|| buildContext.hasPendingComponentScopes()
			|| buildContext.layoutRequestRevision != submitted.layoutRequestRevision
			|| buildContext.bindingRequestRevision != submitted.bindingRequestRevision) {
			return -1;
		}
		var changes = interactionStates.changes();
		for (change in changes) {
			if (!change.hoverOnly()) return -1;
			if (submitted.nodesById.get(change.id) == null) return -1;
		}
		submitted.interactionRevision = interactionStates.revision;
		interactionStates.acknowledge();
		// A painter that reads hover read it tracked, so it is among the stale ones.
		return invalidateStalePaint();
	}

	/** Whether routing changed a state after the build that a build read: a component or the root then runs again. */
	function routedInteractionNeedsBuild():Bool return buildContext.hasPendingComponentScopes();

	/** Runs the pending components, the root's among them; the scopes the others detach are settled after the comparison. */
	function settleStructure(next:RenderNode):RenderNode {
		buildContext.flushComponentScopes(next, true);
		next = buildContext.frameTree();
		// A run of the root may leave out any scope: settle them all, as the comparison names only what it met.
		buildContext.flushComponentScopes(next, !buildContext.frameRootRan);
		if (buildContext.frameRootRan && (verifyRetentionEvery > 0 || buildContext.checkComponentRoots))
			buildContext.verifyComponentRoots();
		return buildContext.frameTree();
	}

	/**
	 * Moves the paint revision of each submitted node whose painter read a value that changed, so its list is painted again
	 * and the layout session hears of it. Returns how many there were.
	 */
	function invalidateStalePaint():Int {
		var cache = customPaint;
		if (cache == null || !cache.hasStale()) return 0;
		var count = 0;
		cache.takeStale(nodeId -> {
			var node = submitted.nodesById.get(nodeId);
			if (node != null && node.hasPaintHandler()) {
				node.invalidatePaint();
				count++;
			}
		});
		return count;
	}

	function canReuseSubmittedFrame(frame:LayoutFrame):Bool {
		return sameSubmittedInputs(frame) && dirtyFlags == UiDirtyFlag.None;
	}

	/** Whether input or state changed something the next frame must show. */
	public function isDirty():Bool return dirtyFlags != UiDirtyFlag.None;

	/** Asks the host for a frame when input dirtied the submitted UI. */
	public function requestFrameIfDirty():Void {
		var request = onAnimationFrameRequested;
		if (request != null && isDirty())
			request();
	}

	/** Whether a running animation needs another frame. */
	public var needsAnimationFrame:Bool {
		inline get return animations.needsFrame;
	}

	/** Seconds until animations that are only waiting next need a frame, or -1 for none. */
	public function animationWaitSeconds():Float return animations.waitSeconds();

	/** Reports pending work categories without changing the current full-submit behavior. */
	public var dirtyFlags:UiDirtyFlag {
		get {
			var result = UiDirtyFlag.empty();
			if (buildContext.hasPendingComponentScopes()) {
				result |= UiDirtyFlag.NeedsBuild
					| UiDirtyFlag.NeedsLayout | UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsSemantics
					| UiDirtyFlag.NeedsHitGeometry;
			}
			if (interactionStates.revision != submitted.interactionRevision) {
				result |= UiDirtyFlag.NeedsStyle
					| UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
					| UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsSemantics
					| UiDirtyFlag.NeedsHitGeometry;
			}
			if (buildContext.styleRevision != submitted.styleRevision) {
				result |= UiDirtyFlag.NeedsStyle
					| UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
					| UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsSemantics
					| UiDirtyFlag.NeedsHitGeometry;
			}
			if (animations.needsFrame) result |= UiDirtyFlag.NeedsComposite;
			var cache = customPaint;
			if (cache != null && cache.hasStale()) result |= UiDirtyFlag.NeedsPaint;
			if (buildContext.layoutRequestRevision != submitted.layoutRequestRevision) {
				result |= UiDirtyFlag.NeedsLayout
					| UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsHitGeometry;
			}
			if (buildContext.retainedEditRevision != submitted.retainedEditRevision) {
				result |= UiDirtyFlag.NeedsStyle
					| UiDirtyFlag.NeedsLayout | UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsComposite
					| UiDirtyFlag.NeedsHitGeometry;
			}
			if (buildContext.bindingRequestRevision != submitted.bindingRequestRevision) {
				result |=
					UiDirtyFlag.NeedsTextLayout
					| UiDirtyFlag.NeedsLayout | UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsSemantics;
			}
			return result;
		}
	}

	/** A final retained paint plane shares the application's frame acquisition and presentation. */
	function appendInspectionOverlay(tree:RenderNode, frame:LayoutFrame):Void {
		if (submitted.inspectionNode != null && submitted.inspectionNode.parent == tree) return;
		var style = haxeon.ui.LayoutStyle {
			positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute,
			width = haxeon.ui.LayoutAxis.fixed(frame.width),
			height = haxeon.ui.LayoutAxis.fixed(frame.height),
			zIndex = 32767,
			clipToParent = false
		};
		var id = buildContext.withSlot(haxeon.ui.core.Key("__devtools_inspection"),
			() -> buildContext.id("overlay"));
		var node = RenderNode(id, haxeon.ui.core.RenderNode.LayoutVisualKind.Custom, style);
		node.setStyleIdentity(StyleIdentity(DevtoolsOverlayType));
		node.hitTestSelf = false;
		node.onPaint((canvas, geometry) -> {
			var currentRoot = root;
			if (inspectionHighlight <= 0 || currentRoot == null) return;
			var inspected = currentRoot.find(NodeId(inspectionHighlight));
			if (inspected == null || !inspected.isDrawn()) return;
			var bounds = inspected.clippedViewportBounds();
			var x = bounds.x - geometry.x, y = bounds.y - geometry.y;
			var color = haxeon.ui.Color.fromBytes(80, 180, 255, 220);
			canvas.fillRectIfPositive(Rect(x, y, bounds.width, 2), color);
			canvas.fillRectIfPositive(Rect(x, y + bounds.height - 2, bounds.width, 2), color);
			canvas.fillRectIfPositive(Rect(x, y, 2, bounds.height), color);
			canvas.fillRectIfPositive(Rect(x + bounds.width - 2, y, 2, bounds.height), color);
		});
		submitted.inspectionNode = node;
		tree.add(node);
	}

	/**
	 * A deterministic headless snapshot of the most recently submitted tree: each node's geometry, state and semantics.
	 * Its computed style entries and matching rules cost far more than the rest and are left empty, unless asked for
	 * with `styleDetails`; `inspectNode` gives them for one node.
	 */
	public function inspect(styleDetails:Bool = false):Array<UiNodeSnapshot> {
		ensureLive();
		return UiInspector.snapshot(root, focus.focusedId, events.hoveredId(), events.pressedId(), styleDetails);
	}

	/**
	 * The node `id` of the most recently submitted tree, as `inspect` records it, or null. Its style details are left
	 * empty unless asked for with `styleDetails`, as in `inspect`.
	 */
	public function inspectNode(id:NodeId, styleDetails:Bool = false):Null<UiNodeSnapshot> {
		ensureLive();
		var node = submitted.nodesById.get(id.value);
		var currentRoot = root;
		return node == null || currentRoot == null ? null : UiInspector.nodeSnapshot(currentRoot, node,
			focus.focusedId,
			events.hoveredId(), events.pressedId(), styleDetails);
	}

	/** Timing and style-cache counters captured during the latest submit/render. */
	public var frameMetrics:Null<UiFrameMetrics> {
		get {
			if (pendingReusedMetrics) {
				var reused = UiFrameMetrics(frameNumber,
					submitted.nodeCount,
					0,
					0,
					0,
					reusedMetricsCachedStyles,
					0,
					submitted.nodeCount,
					UiDirtyFlag.None,
					0,
					0,
					0,
					0,
					0,
					0,
					reusedMetricsSeconds,
					false,
					true,
					0,
					submitted.nodeCount, 1, 0);
				lastFrameMetrics = reused;
				reused.markReusedSubmission();
				if (reusedMetricsHoverNodes >= 0) reused.hoverPaintUpdatedNodes = reusedMetricsHoverNodes;
				pendingReusedMetrics = false;
				if (renderPending) completeRenderMetrics(reused);
			}
			return lastFrameMetrics;
		}
	}

	/** Puts what rendering the frame measured (kept by `prepareRender`) into its metrics. */
	function completeRenderMetrics(metrics:UiFrameMetrics):Void {
		renderPending = false;
		metrics.completeRender(renderSeconds, renderPaintedNodes, renderPaintSkippedNodes, renderEmptyPaintNodes);
		metrics.setRenderPhases(renderCustomPaintSeconds, renderNativeSeconds);
	}

	/** Formats the current render and semantic tree for logs or developer tools. */
	public function dumpTree():String {
		ensureLive();
		return UiInspector.dump(root, focus.focusedId);
	}

	/** Audits common accessibility naming and focus-geometry mistakes. */
	public function auditAccessibility():Array<AccessibilityIssue> {
		ensureLive();
		return AccessibilityAudit.inspect(root);
	}

	public function dispose():Void {
		if (disposed) return;
		pendingFocus = null;
		focusBeforeWindowBlur = null;
		customPaint?.dispose(session);
		events.setHitTestProvider(null);
		events.releaseTree();
		focus.releaseTree();
		submitted = SubmittedTree();
		session.dispose();
		clipboard.dispose();
		textInput.dispose();
		gestures.cancelAll();
		if (cursorHandler != null) cursorHandler(UiCursorShape.Arrow);
		cursorHandler = null;
		events.setPointerCaptureHandler(null);
		currentCursor = UiCursorShape.Arrow;
		animations.cancelAll();
		accessibilityBridge?.dispose();
		if (decorationWindow != null) clearWindowDecorations();
		decorationWindow = null;
		stateStore.dispose();
		buildContext.dispose();
		interactionStates.dispose();
		disposed = true;
		accessibilityDeferred = false;
		accessibilityFlushAt = -1.0;
		accessibilityBridge = null;
		accessibilitySurface = null;
	}

	function updateCursor():Void {
		var next = events.cursorShape();
		if (next == currentCursor) return;
		currentCursor = next;
		if (cursorHandler != null) cursorHandler(next);
	}

	/** Sends the window the regions this frame's decorated nodes cover, when they differ from those it has. */
	function syncWindowDecorations():Void {
		if (decorationWindow == null || !supportsWindowDecorations()) return;
		// The comparison keeps the decorated nodes; regions go in tree order, as the window resolves overlaps by it.
		decorationOrder.truncate(0);
		comparisonFrame.decorations.forEachValue(node -> decorationOrder.push(node));
		if (decorationOrder.length > 1) decorationOrder.sort(treeOrder);
		frameDecorations.truncate(0);
		for (node in decorationOrder) {
			if (!node.isDrawn()) continue;
			var bounds = node.clippedViewportBounds();
			var left = bounds.x.max(0.0);
			var top = bounds.y.max(0.0);
			var right = buildContext.viewportWidth.min(bounds.x + bounds.width);
			var bottom = buildContext.viewportHeight.min(bounds.y + bounds.height);
			if (right <= left || bottom <= top) continue;
			var kind:WindowDecorationRegionKind = cast node.windowDecoration;
			var cursor = node.windowDecorationCursor ?? NativeCursorShape.Arrow;
			frameDecorations.push(left * platformCoordinateScale);
			frameDecorations.push(top * platformCoordinateScale);
			frameDecorations.push((right - left) * platformCoordinateScale);
			frameDecorations.push((bottom - top) * platformCoordinateScale);
			frameDecorations.push((cast kind:Int));
			frameDecorations.push((cast cursor:Int));
		}
		decorationOrder.truncate(0);
		if (sameDecorations()) return;
		var regions = nativeDecorationRegions;
		var regionCount = Math.trunc(frameDecorations.length / 6);
		regions.resize(regionCount);
		defer regions.clear();
		var index = 0;
		var regionIndex = 0;
		while (index < frameDecorations.length) {
			regions.set_x(regionIndex, frameDecorations[index]);
			regions.set_y(regionIndex, frameDecorations[index + 1]);
			regions.set_width(regionIndex, frameDecorations[index + 2]);
			regions.set_height(regionIndex, frameDecorations[index + 3]);
			regions.set_kind(regionIndex, cast frameDecorations[index + 4].toInt());
			regions.set_cursor_shape(regionIndex, cast frameDecorations[index + 5].toInt());
			regionIndex++;
			index += 6;
		}
		var window:WindowHandle = cast decorationWindow;
		NativeKitWindow.nk_window_set_decoration_regions_packed_checked(window, regions);
		sentDecorations.truncate(0);
		for (value in frameDecorations) sentDecorations.push(value);
	}

	function sameDecorations():Bool {
		if (frameDecorations.length != sentDecorations.length) return false;
		for (index in 0...frameDecorations.length) {
			if (frameDecorations[index] != sentDecorations[index]) return false;
		}
		return true;
	}

	/** Orders two nodes of one tree as a depth-first walk meets them. */
	static function treeOrder(a:RenderNode, b:RenderNode):Int {
		if (a == b) return 0;
		var pathA = treeOrderPathA, pathB = treeOrderPathB;
		pathA.truncate(0);
		pathB.truncate(0);
		defer {
			pathA.truncate(0);
			pathB.truncate(0);
		}
		var at:Null<RenderNode> = a;
		while (at != null) {
			pathA.push(at);
			at = at.parent;
		}
		at = b;
		while (at != null) {
			pathB.push(at);
			at = at.parent;
		}
		var indexA = pathA.length - 1, indexB = pathB.length - 1;
		while (indexA > 0 && indexB > 0 && pathA[indexA - 1] == pathB[indexB - 1]) {
			indexA--;
			indexB--;
		}
		// An ancestor comes before its descendants.
		if (indexA == 0) return -1;
		if (indexB == 0) return 1;
		var parent = pathA[indexA];
		return parent.children.indexOf(pathA[indexA - 1]) - parent.children.indexOf(pathB[indexB - 1]);
	}

	function clearWindowDecorations():Void {
		if (decorationWindow == null || !supportsWindowDecorations()) return;
		try {
			var window:WindowHandle = cast decorationWindow;
			NativeKitWindow.nk_window_set_decoration_regions_packed_checked(window, EmptyDecorationRegions);
		} catch (_:Exception) {
			// Context disposal must remain best-effort if the host already destroyed the window.
		}
	}

	function supportsWindowDecorations():Bool {
		if (decorationCapabilityChecked) return decorationAvailable;
		decorationCapabilityChecked = true;
		decorationAvailable = NativeKit.nk_get_capabilities().contains(Capabilities.WindowCustomDecorations);
		return decorationAvailable;
	}

	function dispatchFocusChange(previous:Null<NodeId>, next:Null<NodeId>):Void {
		if (previous == null ? next == null : (next != null && previous.equals(next))) return;
		if (previous != null) events.focusEvent(previous, UiEventKind.Blur);
		if (next != null) events.focusEvent(next, UiEventKind.Focus);
		if (onAnimationFrameRequested != null) onAnimationFrameRequested();
	}

	function ensureLive():Void {
		if (disposed) throw Exception("UI context has been disposed");
	}

	static function enabledAlongPath(node:RenderNode):Bool {
		var current:Null<RenderNode> = node;
		while (current != null) {
			var present:RenderNode = cast current;
			if (!present.enabled) return false;
			current = present.parent;
		}
		return true;
	}
}

/**
 * The frame's root component: its body builds the view `submit` was given, so what that reads and builds are a
 * component's subscriptions and body, run again like any other.
 */
private struct RootView implements Component implements Equatable {
	final submitting:() -> View;

	public function new(escaping submitting:() -> View) this.submitting = submitting;

	public function kind():StyleType return ThemeRules.RootType;

	/** Always: a context has one, built again only when what its body read changes. */
	public function equals(other:RootView):Bool
		return true;

	public function body(context:BuildContext):ViewRoot return submitting().build(context);
}
