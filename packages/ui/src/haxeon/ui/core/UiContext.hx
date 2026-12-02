package haxeon.ui.core;
import haxeon.ui.style.StyleIdentity;

import haxeon.ui.style.Density;
import std.reactive.ReactiveRuntime;
import haxeon.platform.Surface;
import nativekit.ffi.NativeKitTypes.WindowDecorationRegion as NativeWindowDecorationRegion;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitTypes.NativeCursorShape;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.Canvas;
import haxeon.ui.Renderer;
import haxeon.ui.FrameInfo;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.FontCollection;
import nativekit.ffi.NativeKit;
import haxeon.ui.core.RenderNode.CursorShape as UiCursorShape;
import haxeon.ui.semantics.AccessibilityBridge;
import haxeon.ui.semantics.AccessibilityProjection;
import haxeon.ui.semantics.AccessibilityRequest;
import haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.theme.Theme;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.gestures.GestureArena;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.semantics.AccessibilityAudit;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.core.UiInspector;
import haxeon.ui.core.TreeDiff;
import haxeon.ui.core.TreeDiff.TreeDiffFrame;
import haxeon.platform.PlatformClock;
import haxeon.ui.core.Command;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;

/** Owns the frame-local render tree and the Haxe-side UI subsystems. */
class UiContext implements Disposable {
	final session:LayoutSession;
	/** Native layout solves of the frame being submitted, over its build passes (`UiFrameMetrics.layoutSolves`). */
	var frameLayoutSolves:Int = 0;
	var frameNodesLaidOut:Int = 0;
	/** Whether the tree laid out last differs from the one NativeKit has: passes lay out in Haxe, and a frame publishes once. */
	var unpublished:Bool = false;
	final comparisonFrame:TreeDiffFrame;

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
	public var density:Density = Density.Pointer;

	/** Application commands and shortcut scopes owned by this UI context. */
	public final commands:CommandRegistry;

	/** Current document/selection context used by command-bound UI. */
	public var commandContext(default, null):CommandContext;

	/** The render tree of the last frame built, or null before the first. */
	public var root(default, null):Null<RenderNode>;

	/** Opt-in developer selection. Drawn after application paint and excluded from hit testing. */
	public var inspectionHighlight(default, set):Int = 0;

	/** Optional detailed paint probe. Disabled unless an inspector explicitly subscribes. */
	public var onInspectionPaint:Null<Int->Float->Void>;

	var inspectionEnabled = false;
	var inspectionNode:Null<RenderNode>;
	var pendingFocus:Null<WidgetId> = null;
	var pendingFocusLabel:Null<String> = null;
	var windowFocused:Bool = true;
	var focusBeforeWindowBlur:Null<WidgetId> = null;

	/** Called when an active animation needs another host frame. */
	public var onAnimationFrameRequested:Null<Void->Void>;

	/** Modifier observation independent of keyboard focus (for pointer affordances). */
	public var onModifiersChanged:Null<UiModifier->Void>;

	/** The modifier keys held now, as the last input reported them. */
	public var modifiers(default, null):UiModifier = UiModifier.empty();

	function updateModifiers(value:UiModifier):Void {
		if (modifiers == value) return;
		modifiers = value;
		var handler = onModifiersChanged;
		if (handler != null) handler(value);
	}

	var submittedInteractionRevision:Int;
	var submittedRetainedEditRevision:Int = 0;
	var submittedLayoutRequestRevision:Int = 0;
	var submittedBindingRequestRevision:Int = 0;
	var submittedStyleRevision:Int;
	var submittedGestureRevision:Int;
	var submittedNodeCount:Int;
	var submittedFrameWidth:Float;
	var submittedFrameHeight:Float;
	/**
	 * Whether the submitted frame is what `submit` built for `submittedRootView`, so a component root equal to it may reuse
	 * or patch that frame. Anything else that replaces or forgets the tree clears it.
	 */
	var submittedForRoot:Bool = false;

	/** The root `submit` was last given, which the next one is compared with when it is a component. */
	var submittedRootView:Null<View>;

	/**
	 * The root `submit` is building, set only while it builds, and the factory that gives it, made once so an idle frame
	 * allocates nothing.
	 */
	var submittingView:Null<View>;

	final submittingRoot:Void->View;
	var submittedTheme:Null<Theme>;
	var submittedStyleSheet:Null<StyleSheet>;
	final hitTestIds:Array<Int>;

	/** Reused until releaseRetained, so a frame need not allocate another picker closure. */
	var retainedHitTestProvider:Null<Float->Float->Array<RenderNode>> = null;

	/** The dispatcher treats paths as immutable; reuse one while all of its node identities still match. */
	var retainedHitPath:Null<Array<RenderNode>> = null;

	var disposed:Bool;
	final customPaint = new CustomPaintCache();
	final currentNodesById:Map<Int, RenderNode>;
	/** The mounted nodes with geometry callbacks, and those painted by Haxe, in tree order, for this frame. */
	final submittedNodes:Array<RenderNode> = [];
	final submittedPaintNodes:Array<RenderNode> = [];
	/** Moved whenever a comparison finds the tree's shape changed: what was mounted may differ. */
	var mountRevision:Int = 0;
	/** The root whose shape and index the comparison keeps; a frame that kept it compares what it touched. */
	var keptRoot:Null<RenderNode> = null;


	var accessibilityBridge:Null<AccessibilityBridge>;
	/**
	 * The accessibility tree, kept while a surface shows it or retention verification checks it (ADR 0011, section 5),
	 * and changed where frames change it.
	 */
	var accessibility:Null<AccessibilityProjection> = null;
	var accessibilitySurface:Null<Surface>;
	var decorationWindow:Null<WindowHandle>;
	var decorationCapabilityChecked:Bool;
	var decorationAvailable:Bool;
	var cursorHandler:Null<UiCursorShape->Void>;
	var currentCursor:UiCursorShape;
	var lastFrameMetrics:Null<UiFrameMetrics>;
	var pendingReusedMetrics:Bool = false;
	var reusedMetricsSeconds:Float = 0.0;
	var reusedMetricsCachedStyles:Int = 0;
	var reusedMetricsHoverNodes:Int = -1;
	var frameNumber:Int;
	var diagnosticStage:Int = 0;

	/** The platform's text input: the on-screen keyboard, and input method composition. */
	public final textInput:TextInputBridge;

	/** Application layout to window logical coordinates for platform geometry. */
	public var platformCoordinateScale:Float = 1.0;

	/**
	 * A UI context with its own state, focus and input routing. A host makes one per window; `session`, `fonts` and
	 * `theme` default to fresh ones.
	 */
	public function new(?session:LayoutSession, ?fonts:FontCollection, ?theme:Theme) {
		this.session = session == null ? LayoutSession.create() : session;
		submittingRoot = () -> submittingView;
		stateStore = new StateStore();
		clipboard = new ClipboardService();
		textInput = new TextInputBridge();
		gestures = new GestureArena();
		animations = new AnimationScheduler();
		interactionStates = new InteractionStateStore();
		commands = new CommandRegistry();
		commandContext = new CommandContext();
		buildContext = new BuildContext(stateStore,
			fonts,
			textInput,
			clipboard,
			theme,
			gestures,
			animations,
			null,
			interactionStates,
			commands);
		comparisonFrame = new TreeDiffFrame(buildContext);
		buildContext.setCommandContext(commandContext);
		if (fonts != null) this.session.setFonts(fonts);
		focus = new FocusManager();
		events = new EventDispatcher(focus, interactionStates, commands, commandContext);
		root = null;
		onAnimationFrameRequested = null;
		submittedInteractionRevision = -1;
		submittedStyleRevision = -1;
		submittedGestureRevision = -1;
		submittedNodeCount = 0;
		submittedFrameWidth = -1.0;
		submittedFrameHeight = -1.0;
		submittedForRoot = false;
		submittedRootView = null;
		submittingView = null;
		submittedTheme = null;
		submittedStyleSheet = null;
		hitTestIds = [];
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
		currentNodesById = new Map();
		accessibilityBridge = null;
		accessibility = null;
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
		commandContext = context == null ? new CommandContext() : context;
		buildContext.setCommandContext(commandContext);
		events.setCommandContext(commandContext);
	}

	/** Sets fonts for text-aware widgets and the native layout session. */
	public function setFonts(fonts:FontCollection):Void {
		ensureLive();
		if (fonts == null || fonts.isDisposed()) throw "UI context requires a live font collection";
		session.setFonts(fonts);
		buildContext.setFonts(fonts);
		submittedStyleRevision = -1;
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
		if (surface == null || surface.isDisposed()) throw "UI context requires a live NativeKit surface";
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
		if (window == null || !window.isValid()) throw "UI context requires a live NativeKit window";
		if (decorationWindow != null) clearWindowDecorations();
		decorationWindow = window;
		decorationCapabilityChecked = false;
		decorationAvailable = false;
		if (root != null) syncWindowDecorations();
	}

	/** Detaches the window and clears any regions previously projected by this context. */
	public function detachPlatformWindow():Void {
		ensureLive();
		if (decorationWindow != null) clearWindowDecorations();
		decorationWindow = null;
	}

	/**
	 * Builds `view` as the frame's root, resolves native layout, and reconnects geometry by stable ID. A root that is a
	 * component equal to the last one submitted (`View.inputsEqual`) is submitted as unchanged: when nothing it read has
	 * changed since, the submitted frame is reused, and only components that did are built again. An application's root
	 * is such a component over observed state (`UiApplication`); a plain view is built whole every time.
	 */
	public function submit(view:View, frame:LayoutFrame):RenderNode {
		submittingView = view;
		var focusBefore = focus.focusedId;
		var previous = submittedRootView;
		var unchanged = view != null && view.scopeKey() != null && previous != null && view.inputsEqual(previous);
		var result = submitInternal(frame, unchanged, submittingRoot, true, 0);
		submittingView = null;
		submittedRootView = view;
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
	public var verifyRetentionEvery:Int = 0;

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
		layoutCost = layoutCost || diagnostics.layoutCost;
		RenderCost.enabled = RenderCost.enabled || diagnostics.renderCost;
	}

	/** Called with the difference when a check fails; by default the check throws it. */
	public var onRetentionMismatch:Null<String->Void> = null;

	var framesSinceVerify:Int = 0;
	var verifying:Bool = false;

	function maybeVerifyRetention(frame:LayoutFrame, result:RenderNode):RenderNode {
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
			if (report == null) throw difference;
			report(difference);
		}
		return cast root;
	}

	/**
	 * Builds the root last submitted again from scratch, with every retained cache, patch and in-place edit bypassed and no
	 * time passing, and compares the result with the tree that was live. Returns null when they match, or the first lines that differ. Hover and
	 * press flags are not compared: routing writes them onto live nodes that no widget built from them. The rebuilt tree stays
	 * live, which is harmless when they match.
	 */
	public function verifyRetention(frame:LayoutFrame):Null<String> {
		ensureLive();
		if (root == null || submittedRootView == null || frame == null) return null;
		submittingView = submittedRootView;
		session.verifyTree(root.layout);
		var live = comparableDump();
		var savedForRoot = submittedForRoot;
		var delta = frame.deltaSeconds;
		frame.deltaSeconds = 0.0;
		verifying = true;
		buildContext.bypassRetention = true;
		try {
			submitInternal(frame, false, submittingRoot, false, 0);
		} catch (error:Dynamic) {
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
		submittedForRoot = savedForRoot;
		var rebuilt = comparableDump();
		return live == rebuilt ? null : describeDifference(live, rebuilt);
	}

	/** Fingerprints of the submitted tree's nodes, by widget ID, while verification is on. */
	final submittedFingerprints:Map<Int, Int> = new Map();

	/** Every submitted node and its fingerprint, while verify mode checks geometry callbacks. */
	final callbackNodes:Array<RenderNode> = [];
	final callbackFingerprints:Array<Int> = [];

	/** Reports the nodes a geometry callback changed, as a retention mismatch: layout already placed them as they were. */
	function checkCallbackEdits():Void {
		var found:Array<String> = [];
		for (index in 0...callbackNodes.length) {
			var node = callbackNodes[index];
			if (node.fingerprint() != callbackFingerprints[index] && found.length < 5)
				found.push(stateStoreDescription(node));
		}
		if (found.length == 0) return;
		var difference = "Geometry callbacks edited nodes layout had already placed:\n  " + found.join("\n  ");
		var report = onRetentionMismatch;
		if (report == null) throw difference;
		report(difference);
	}

	function recordFingerprints(tree:RenderNode):Void {
		submittedFingerprints.clear();
		tree.walk(node -> submittedFingerprints.set(node.id.value, node.fingerprint()));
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
			if (currentNodesById.get(id) != node
				|| !submittedFingerprints.exists(id) || patched.exists(id) || buildContext.editAnnounced(node)) return;
			if (submittedFingerprints.get(id) != node.submittedFingerprint()
				&& found.length < 5) found.push(stateStoreDescription(node));
		});
		if (found.length == 0) return;
		var difference = "Nodes of the submitted tree changed outside a build:\n  " + found.join("\n  ");
		var report = onRetentionMismatch;
		if (report == null) throw difference;
		report(difference);
	}

	/** Reports where what a comparison of touched nodes kept differs from the tree, as a retention mismatch (ADR 0011). */
	function reportKeptDifferences(found:Array<String>):Void {
		if (found.length == 0) return;
		var difference = "The kept index or tree shape differs from the tree:\n  " + found.join("\n  ");
		var report = onRetentionMismatch;
		if (report == null) throw difference;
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
		var out = new StringBuf();
		out.add("Retained UI differs from a fresh build at line " + (line + 1) + ":\n");
		for (index in from...line) out.add("    " + left[index] + "\n");
		for (index in line...left.length.min(line + 4)) out.add("  - " + left[index] + "\n");
		for (index in line...right.length.min(line + 4)) out.add("  + " + right[index] + "\n");
		return out.toString();
	}

	// Every caller states whether it reconciles focus and which pass of the frame this is.
	function submitInternal(frame:LayoutFrame,
			rootUnchanged:Bool,
			build:Void->View,
			reconcileNewFocus:Bool,
			buildFeedbackPass:Int):RenderNode {
		try {
			var result = submitFrame(frame, rootUnchanged, build, reconcileNewFocus, buildFeedbackPass);
			if (buildFeedbackPass == 0)
				stopRecordingFeedbackWrites();
			return result;
		} catch (error:Dynamic) {
			if (buildFeedbackPass == 0)
				stopRecordingFeedbackWrites();
			buildContext.retryTextBindings();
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
		feedbackWriters.resize(0);
	}

	/** Notes the code that made a write, by the first frames of its stack outside the reactive runtime and this context. */
	function recordFeedbackWrite(_:std.reactive.ReactiveSource):Void {
		if (feedbackWriters.length >= MAX_FEEDBACK_WRITERS)
			return;
		var frames:Array<String> = [];
		for (item in haxe.CallStack.callStack()) {
			var text = describeStackItem(item);
			if (text == null || text.startsWith("std.reactive.") || text.startsWith("haxe."))
				continue;
			if (text.startsWith("haxeon.ui.core.UiContext.recordFeedbackWrite"))
				continue;
			frames.push(text);
			if (frames.length == 3)
				break;
		}
		var writer = frames.join(" < ");
		if (!writer.isEmpty() && feedbackWriters.indexOf(writer) < 0)
			feedbackWriters.push(writer);
	}

	static function describeStackItem(item:haxe.CallStack.StackItem):Null<String> {
		return switch item {
			case FilePos(Method(owner, method), file, line, _): '${owner ?? ""}.$method ($file:$line)';
			case FilePos(_, file, line, _): '$file:$line';
			case Method(owner, method): '${owner ?? ""}.$method';
			default: null;
		};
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
			build:Void->View,
			reconcileNewFocus:Bool,
			buildFeedbackPass:Int):RenderNode {
		var submitStartedAt = PlatformClock.now();
		diagnosticStage = 1;
		ensureLive();
		if (frame == null || build == null) throw "A UI frame requires a view and layout frame";
		@:privateAccess buildContext.buildFeedbackPass = buildFeedbackPass;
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
		if (reconcileNewFocus && buildFeedbackPass == 0) animations.advance(frame.deltaSeconds);
		buildContext.setViewport(frame.width, frame.height);
		buildContext.setEnvironmentViewport(frame.width, frame.height);
		var hoverPaintNodes = -1;
		var rootReactiveDirty = buildContext.rootDependenciesDirty();
		var reuse = buildFeedbackPass == 0
			&& reconcileNewFocus && rootUnchanged && !rootReactiveDirty && canReuseSubmittedFrame(frame);
		if (!reuse && buildFeedbackPass == 0 && reconcileNewFocus && rootUnchanged) {
			hoverPaintNodes = reuseHoverPaint(frame);
			reuse = hoverPaintNodes >= 0;
		}
		var localPatchPending = buildContext.hasPendingRenderScopes() && !rootReactiveDirty;
		var bindingOnly = rootUnchanged && sameSubmittedInputs(frame) && !rootReactiveDirty
			&& buildContext.bindingRequestRevision != submittedBindingRequestRevision
			&& interactionStates.revision == submittedInteractionRevision
			&& buildContext.styleRevision == submittedStyleRevision;
		// A reference build (updateInPlace off) rebuilds the whole view on every submit, so it never runs only components.
		var patchOnly = buildContext.updateInPlace && !reuse && (localPatchPending || bindingOnly)
			&& (!reconcileNewFocus || rootUnchanged);
		if (reuse) {
			frameNumber++;
			lastFrameMetrics = null;
			pendingReusedMetrics = true;
			reusedMetricsSeconds = PlatformClock.now() - submitStartedAt;
			reusedMetricsCachedStyles = buildContext.styleResolver.cachedStyleCount;
			reusedMetricsHoverNodes = hoverPaintNodes;
			diagnosticStage = 0;
			return cast root;
		}
		var buildCostStartedAt = RenderCost.time();
		// Building reparents retained children out of the old tree. Preserve that frame's complete membership before it moves.
		// The kept index still holds the submitted tree's nodes; the comparison updates it.
		buildContext.beginLayoutSubmission(currentNodesById);
		// A patch-only frame keeps the submitted tree and runs just the pending components. Internal feedback can use that
		// path without a cache key because its outer build already ran; a new uncached submission still builds its root.
		buildContext.resetObserved();
		if (!patchOnly) buildContext.beginFrame();
		if (patchOnly || interactionStates.revision != submittedInteractionRevision) queueInteractionPaint();
		// Announced edits precede component runs: a rerun must not replace their original priors with edited children.
		buildContext.takeRetainedEdits(currentNodesById);
		diagnosticStage = 4;
		var viewStartedAt = PlatformClock.now();
		var viewAllocatedAt = AllocationProbe.now();
		var view = patchOnly ? null : buildContext.trackReads(build);
		var viewBuiltAt = PlatformClock.now();
		var viewBuiltAllocatedAt = AllocationProbe.now();
		var next = patchOnly ? (root == null
			? null : buildContext.currentRoot(root))
			: buildContext.trackReads(() -> buildContext.withScope(new haxeon.ui.core.Key("root"),
			() -> view == null ? null : view.build(buildContext).node()));
		if (!patchOnly) buildContext.captureRootDependencies();
		if (next == null
			|| (!patchOnly && next.parent != null)) throw "A view must produce one unparented render tree root";
		next = settleStructure(next);
		buildContext.flushTextBindings(next);
		if (inspectionEnabled) appendInspectionOverlay(next, frame);
		diagnosticStage = 5;
		var treeBuiltAllocatedAt = AllocationProbe.now();
		// Nodes changed in place since the last frame are compared against how they were (currentNodesById is still that frame's).
		if (verifyRetentionEvery > 0 && !verifying) checkUnannouncedEdits(next);

		buildContext.takeRetainedEdits(currentNodesById);
		comparisonFrame.preserveRevisions = false;
		// A frame that kept its root compares what it touched (ADR 0011); one with a new root, or rebuilding everything
		// for verification, compares the whole tree.
		var touchedOnly = !verifying && root != null && next == root && keptRoot == root;
		var styleInvalidation = TreeDiff.compareFrame(next, currentNodesById, buildContext.patchedPriors(),
			comparisonFrame, !touchedOnly);
		keptRoot = next;
		if (touchedOnly && verifyRetentionEvery > 0)
			reportKeptDifferences(comparisonFrame.differencesFromTree(next, currentNodesById));
		buildContext.endPatchFrame();
		// The comparison above resets paint revisions, so custom paint that only reacts to hover is invalidated after it. On a
		// full rebuild a node may have been replaced by a fresh one, which paints anyway; invalidating the old one is harmless.
		for (node in patchFramePaintNodes) node.invalidatePaint();
		patchFramePaintNodes.resize(0);
		var compareAllocatedAt = AllocationProbe.now();
		if (accessibility == null && verifyRetentionEvery > 0) accessibility = new AccessibilityProjection();
		var projection = accessibility;
		if (projection != null) {
			// A node edited in place shares its semantics with the prior it is compared with, so a visited node with a
			// record has it made again, which compares it with the copy the record holds.
			for (node in comparisonFrame.visited)
				if (node.invalidationFlags.contains(UiDirtyFlag.NeedsSemantics)) projection.noteChanged(node);
			else projection.noteVisited(node);
			for (id in comparisonFrame.removed) projection.noteRemoved(id);
		}
		var syncAllocatedAt = AllocationProbe.now();
		var nodesById = currentNodesById;
		if (styleInvalidation.treeChanged) mountRevision++;
		// The native layout and geometry stay when nothing layout reads changed and the root was laid out; what the marks
		// hold meanwhile is published with the next layout.
		var nativeLayoutReused = !verifying && !styleInvalidation.nativeLayoutRequired
			&& buildContext.layoutRequestRevision == submittedLayoutRequestRevision
			&& submittedFrameWidth == frame.width && submittedFrameHeight == frame.height
			&& next.layout.isLaidOut();
		var nativeLayoutStartedAt = PlatformClock.now();
		var nativeLayoutStartAllocatedAt = AllocationProbe.now();
		var resolvedGeometryChangedNodes = 0;
		if (!nativeLayoutReused) {
			session.verifyLayout = verifyLayout || verifyRetentionEvery > 0;
			session.measureCost = layoutCost;
			// A fresh build for verification lays everything out, as a reference must.
			session.solve(next.layout, frame, !verifying);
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
		comparisonFrame.mountedInTreeOrder(comparisonFrame.geometryNodes, currentNodesById, submittedNodes);
		comparisonFrame.mountedInTreeOrder(comparisonFrame.paintNodes, currentNodesById, submittedPaintNodes);
		// Geometry callbacks read the settled layout and never edit the tree; verify mode checks they did not.
		var checkCallbacks = verifyRetentionEvery > 0;
		if (checkCallbacks) {
			callbackNodes.resize(0);
			next.walk(node -> callbackNodes.push(node));
			callbackFingerprints.resize(callbackNodes.length);
			for (index in 0...callbackNodes.length) callbackFingerprints[index] = callbackNodes[index].fingerprint();
		}
		buildContext.inGeometryCallbacks = true;
		for (index in 0...submittedNodes.length) submittedNodes[submittedNodes.length - 1 - index].didResolve();
		buildContext.inGeometryCallbacks = false;
		if (checkCallbacks) checkCallbackEdits();
		// Views then bring their state in line with what they built; a write rebuilds before publishing.
		buildContext.runAfterBuild();
		// Signal writes and explicit callback requests rebuild before another layout pass consumes stale view geometry.
		var resolvedBuildFeedback = buildContext.rootDependenciesDirty() || buildContext.hasPendingRenderScopes()
			|| buildContext.consumeBuildFeedbackBeforeLayout();
		var nativeLayoutEndedAt = PlatformClock.now();
		var nativeLayoutEndAllocatedAt = AllocationProbe.now();
		// Geometry callbacks run after the tracked build. If one updates a signal read by that tree, rebuild before
		// returning so the first submitted frame reflects the synchronized value.
		var callbackBuildFeedback = buildContext.consumeBuildFeedback();
		var requestedBuildFeedback = resolvedBuildFeedback || callbackBuildFeedback;
		if (requestedBuildFeedback || buildContext.rootDependenciesDirty() || buildContext.hasPendingRenderScopes()) {
			if (buildFeedbackPass >= 7) throw unsettled("build");
			if (buildFeedbackPass + 1 >= RECORD_WRITES_FROM_PASS) recordFeedbackWrites();
			// Commit layout for the next comparison, but keep focus requests and widget resources until children settle.
			root = next;
			if (verifyRetentionEvery > 0) recordFingerprints(next);
			if (RenderCost.enabled) RenderCost.submit(submitStartedAt,
				buildCostStartedAt,
				nativeLayoutStartedAt,
				nativeLayoutEndedAt,
				PlatformClock.now(),
				nodeCount, frameLayoutSolves, buildFeedbackPass);
			return submitInternal(frame, rootUnchanged, build, reconcileNewFocus, buildFeedbackPass + 1);
		}
		if (unpublished) {
			session.verifyTransactions = verifyRetentionEvery > 0;
			// Accessibility follows what the marks hold, which the publish clears.
			if (accessibility != null) accessibility.noteMarks(next.layout);
			session.publish(next.layout, frame, !verifying);
			unpublished = false;
		}
		syncWindowDecorations();
		diagnosticStage = 9;
		interactionStates.acknowledge();
		var routedInteractionRevision = interactionStates.revision;
		var previousFocus = focus.focusedId;
		focus.rebuild(next, currentNodesById, comparisonFrame.trapNodes);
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
			&& (nextFocus == null || !previousFocus.equals(nextFocus))) events.focusEvent(previousFocus,
			UiEventKind.Blur);
		root = next;
		// Do not keep an old tree alive if a cached path's nodes were replaced while the pointer was absent.
		if (retainedHitPath != null) for (node in retainedHitPath) if (nodesById.get(node.id.value) != node) {
			retainedHitPath = null;
			break;
		}
		var picker = retainedHitTestProvider;
		if (picker == null) {
			picker = (x:Float, y:Float) -> {
				session.hitTestInto(x, y, hitTestIds);
				var cached = retainedHitPath;
				if (cached != null && cached.length == hitTestIds.length) {
					var same = true;
					for (index in 0...hitTestIds.length) if (currentNodesById.get(hitTestIds[index]) != cached[index]) {
						same = false;
						break;
					}
					if (same) return cached;
				}
				var path:Array<RenderNode> = [];
				path.resize(hitTestIds.length);
				for (index in 0...hitTestIds.length) {
					var node = currentNodesById.get(hitTestIds[index]);
					if (node == null) {
						retainedHitPath = null;
						return [];
					}
					path[index] = node;
				}
				retainedHitPath = path;
				return path;
			};
			retainedHitTestProvider = picker;
		}
		events.setHitTestProvider(picker);
		events.setRoot(next, nodesById);
		gestures.setRoot(next);
		updateCursor();
		if (nextFocus != null
			&& (previousFocus == null || !previousFocus.equals(nextFocus))) events.focusEvent(nextFocus,
			UiEventKind.Focus);
		// Reconcile focus before releasing resources owned by unmounted widgets.
		// Blur is the old tree's final lifecycle event, so its handlers must still
		// be able to access widget state while that event is being dispatched.
		stateStore.beginDroppedSweep();
		buildContext.retainRenderScopeState(nodesById);
		stateStore.endFrame();
		buildContext.pruneRetainedEdits(nodesById);
		buildContext.pruneRenderScopes(nodesById);
		buildContext.pruneKeyCaches(nodesById, mountRevision);
		buildContext.stateStore.prunePaths(nodesById);
		submittedInteractionRevision = interactionStates.revision;
		submittedStyleRevision = buildContext.styleRevision;
		submittedRetainedEditRevision = buildContext.retainedEditRevision;
		submittedLayoutRequestRevision = buildContext.layoutRequestRevision;
		submittedBindingRequestRevision = bindingAppliedRevision;
		submittedGestureRevision = gestures.revision;
		submittedNodeCount = nodeCount;
		submittedFrameWidth = frame.width;
		submittedFrameHeight = frame.height;
		submittedForRoot = true;
		submittedTheme = buildContext.theme;
		submittedStyleSheet = buildContext.styleSheet;
		if (projection != null) {
			// It holds what the frame changed, and does nothing when nothing did.
			projection.update(next, focus.focusedId, focus.trap, currentNodesById);
			var bridge = accessibilityBridge;
			if (bridge != null) {
				bridge.coordinateScale = platformCoordinateScale;
				bridge.send(projection);
			}
			if (verifyRetentionEvery > 0) {
				var difference = projection.differenceFromFull();
				if (difference == null)
					difference = projection.differenceFromLayout(currentNodesById, frame.width, frame.height);
				if (difference != null) reportKeptDifferences([difference]);
			}
		}
		// Views composed before layout can observe the new focus on the next frame.
		if (focusChanged && !verifying && onAnimationFrameRequested != null) onAnimationFrameRequested();
		// Layout can move a different node under a stationary pointer, and a newly mounted focus trap chooses its target here.
		// Settle those routed states before painting, using the same bounded feedback as viewport-dependent builds.
		// This pass is now committed, including fresh nodes. A focus pass must compare against these instances, not
		// fingerprints of the previous frame's different nodes with the same IDs.
		if (verifyRetentionEvery > 0) recordFingerprints(next);
		if ((interactionStates.revision != routedInteractionRevision && routedInteractionNeedsBuild())
			|| (reconcileNewFocus
			&& focusChanged && (nextFocus != null || (previousFocus != null && nodesById.exists(previousFocus.value)))))
			{
			if (buildFeedbackPass >= 7) throw unsettled("interaction");
			if (buildFeedbackPass + 1 >= RECORD_WRITES_FROM_PASS) recordFeedbackWrites();
			if (RenderCost.enabled) RenderCost.submit(submitStartedAt,
				buildCostStartedAt,
				nativeLayoutStartedAt,
				nativeLayoutEndedAt,
				PlatformClock.now(),
				nodeCount, frameLayoutSolves, buildFeedbackPass);
			// Re-run the original factory: its conditional reads decide which views exist.
			// A constant view here would replace root subscriptions with only View.build's
			// reads, leaving later model changes unable to invalidate the cached tree.
			return submitInternal(frame, rootUnchanged, build, false, buildFeedbackPass + 1);
		}
		// Routing can add changes after the build. Keep them until the feedback pass has patched their owners.
		interactionStates.acknowledge();
		frameNumber++;
		var submitEndedAt = PlatformClock.now();
		var submitEndAllocatedAt = AllocationProbe.now();
		pendingReusedMetrics = false;
		lastFrameMetrics = new UiFrameMetrics(frameNumber,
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
			submitEndedAt - submitStartedAt,
			!nativeLayoutReused,
			nativeLayoutReused,
			resolvedGeometryChangedNodes,
			resolvedGeometryReusedNodes,
			buildFeedbackPass + 1, frameLayoutSolves);
		lastFrameMetrics.setLayoutWork(frameNodesLaidOut);
		if (projection != null) lastFrameMetrics.setAccessibilityWork(projection.changedCount(),
			projection.removed.length);
		lastFrameMetrics.setSubmitPhases(viewBuiltAt - viewStartedAt,
			nativeLayoutStartedAt - viewBuiltAt,
			nativeLayoutEndedAt - nativeLayoutStartedAt,
			submitEndedAt - nativeLayoutEndedAt);
		lastFrameMetrics.setTreeAllocations(treeBuiltAllocatedAt - viewBuiltAllocatedAt,
			compareAllocatedAt - treeBuiltAllocatedAt,
			syncAllocatedAt - compareAllocatedAt,
			nativeLayoutStartAllocatedAt - syncAllocatedAt);
		lastFrameMetrics.setSubmitAllocations(viewBuiltAllocatedAt - viewAllocatedAt,
			nativeLayoutStartAllocatedAt - viewBuiltAllocatedAt,
			nativeLayoutEndAllocatedAt - nativeLayoutStartAllocatedAt,
			submitEndAllocatedAt - nativeLayoutEndAllocatedAt);
		if (RenderCost.enabled) RenderCost.submit(submitStartedAt,
			buildCostStartedAt,
			nativeLayoutStartedAt,
			nativeLayoutEndedAt,
			submitEndedAt,
			nodeCount, frameLayoutSolves, buildFeedbackPass);
		diagnosticStage = 0;
		return next;
	}

	/**
	 * Lets go of the retained render tree and everything that holds its nodes or their handler closures: the root, the
	 * node maps, the hit-test picker, hover paths, focus order, in-flight gestures and self-updating builders. Interaction
	 * state that holds no code stays: focus by ID, pointer presses and captures by ID, widget state, the key caches and the
	 * native paint lists (repainted, not reused, by the next frame). Until the next submit, input finds no target and the
	 * context must not be rendered; the next submit builds the whole tree afresh. A live host calls this before a patch that
	 * drops functions, so stored closures only the old tree held no longer reach them.
	 */
	public function releaseRetained():Void {
		ensureLive();
		root = null;
		submittedNodes.resize(0);
		submittedPaintNodes.resize(0);
		keptRoot = null;
		comparisonFrame.release();
		session.forgetTree();
		inspectionNode = null;
		submittedForRoot = false;
		// The root view holds the handlers its widgets were given, which may be the code a patch removes.
		submittedRootView = null;
		submittingView = null;
		currentNodesById.clear();
		events.releaseTree();
		retainedHitTestProvider = null;
		retainedHitPath = null;
		focus.releaseTree();
		gestures.setRoot(null);
		buildContext.releaseRetained();
		// The painters may be new code: paint every node again instead of reusing its list by key.
		customPaint.forgetKeys();
	}

	/** How far the last frame submission got before it stopped, for a crash report: 0 when it completed. */
	internal function getDiagnosticStage():Int return diagnosticStage;

	/** Connects this frame's semantic projection to a NativeKit platform surface. */
	public function updateAccessibility(surface:Surface):Void {
		ensureLive();
		if (surface == null || surface.isDisposed()) throw "Accessibility projection requires a live NativeKit surface";
		var bridge = accessibilityBridge;
		if (accessibilitySurface != surface || bridge == null) {
			if (bridge != null) bridge.dispose();
			accessibilitySurface = surface;
			bridge = new AccessibilityBridge(surface);
			accessibilityBridge = bridge;
		}
		var projection = accessibility;
		if (projection == null) {
			projection = new AccessibilityProjection();
			accessibility = projection;
		}
		projection.update(root, focus.focusedId, focus.trap, currentNodesById);
		bridge.coordinateScale = platformCoordinateScale;
		bridge.send(projection);
	}

	/** Builds, lays out and draws the UI into `surface` for `frame`. */
	public function render(renderer:Renderer, surface:Surface, frame:FrameInfo):Void {
		prepareRender(renderer, surface, null, frame);
	}

	/** Seals the retained UI over earlier work in the same surface frame. */
	public function frameStep(renderer:Renderer, acquired:haxeon.platform.SurfaceFrame,
			frame:FrameInfo):haxeon.platform.SurfaceFrameStep {
		return prepareRender(renderer, null, acquired, frame);
	}

	function prepareRender(renderer:Renderer, surface:Null<Surface>, acquired:Null<haxeon.platform.SurfaceFrame>,
			frame:FrameInfo):Null<haxeon.platform.SurfaceFrameStep> {
		RenderCost.begin();
		var renderStartedAt = PlatformClock.now();
		var renderStartAllocatedAt = AllocationProbe.now();
		diagnosticStage = 20;
		ensureLive();
		if (root == null) throw "Submit a view before rendering the UI context";
		diagnosticStage = 21;
		diagnosticStage = 22;
		customPaint.update(session, submittedPaintNodes, currentNodesById, onInspectionPaint, inspectionNode);
		var paintedNodes = customPaint.painted;
		var paintSkippedNodes = customPaint.skipped;
		var emptyPaintNodes = customPaint.empty;
		diagnosticStage = 24;
		var nativeRenderStartedAt = PlatformClock.now();
		var nativeRenderStartAllocatedAt = AllocationProbe.now();
		var step = null;
		if (acquired == null)
			session.render(renderer, surface, frame);
		else
			step = session.frameStep(renderer, acquired, frame);
		var renderMetrics = frameMetrics;
		if (renderMetrics != null) {
			var renderEndedAt = PlatformClock.now();
			renderMetrics.completeRender(renderEndedAt - renderStartedAt, paintedNodes, paintSkippedNodes,
				emptyPaintNodes);
			renderMetrics.setRenderPhases(nativeRenderStartedAt - renderStartedAt,
				renderEndedAt - nativeRenderStartedAt);
			var renderEndAllocatedAt = AllocationProbe.now();
			renderMetrics.setRenderAllocations(nativeRenderStartAllocatedAt - renderStartAllocatedAt,
				renderEndAllocatedAt - nativeRenderStartAllocatedAt);
		}
		if (RenderCost.enabled) RenderCost.render(renderStartedAt, nativeRenderStartedAt, PlatformClock.now(),
			submittedNodeCount);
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

	/** Moves keyboard focus to the widget `id`, if it can take focus. Returns whether it did. */
	public function focusWidget(id:WidgetId):Bool {
		ensureLive();
		var previous = focus.focusedId;
		if (!focus.focus(id)) return false;
		dispatchFocusChange(previous, focus.focusedId);
		return true;
	}

	/** Moves focus to the next focusable widget, as Tab does, and returns it; null when there is none. */
	public function focusNext():Null<WidgetId> {
		ensureLive();
		var previous = focus.focusedId;
		var next = focus.focusNext();
		dispatchFocusChange(previous, next);
		return next;
	}

	/** Moves focus to the previous focusable widget, as Shift+Tab does, and returns it; null when there is none. */
	public function focusPrevious():Null<WidgetId> {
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
	public function keyboardFocusTarget():Null<WidgetId> {
		var active = focus.focusedId;
		if (active != null) return active;
		var suspended = focus.eligibleNode(focusBeforeWindowBlur);
		return suspended == null ? null : suspended.id;
	}

	/** Routes a NativeKit platform accessibility action to the addressed semantic node. */
	public function accessibilityAction(id:Int,
			action:AccessibilityRequestAction,
			value:Null<String>,
			selectionStart:Int,
			selectionEnd:Int,
			granularity:Int):Bool {
		ensureLive();
		if (root == null || id <= 0) return false;
		var widgetId = new WidgetId(id);
		var node = root.find(widgetId);
		if (node == null || node.semantics == null || !node.isDrawn()) return false;
		var semantics:Semantics = cast node.semantics;
		var request = AccessibilityRequest.create(action, value, selectionStart, selectionEnd, granularity);
		var enabled = enabledAlongPath(node);
		var actions = semantics.actions;
		if (node.focusable && enabled) actions |= haxeon.ui.semantics.Semantics.AccessibilityAction.Focus;
		if (!enabled) actions = haxeon.ui.semantics.Semantics.AccessibilityAction.empty();
		if (!actions.contains(request.capability)) return false;
		var geometry:ResolvedLayoutItem = cast node.resolved;
		if (action == AccessibilityRequestAction.Focus) return focusWidget(widgetId);
		if (action == AccessibilityRequestAction.ClearFocus) {
			if (focus.focusedId != null && focus.focusedId.equals(widgetId)) clearFocus();
			return true;
		}
		var deltaX = 0.0;
		var deltaY = 0.0;
		if (action == AccessibilityRequestAction.ScrollForward) deltaY = geometry.height;
		else if (action == AccessibilityRequestAction.ScrollBackward) deltaY = -geometry.height;
		if (action == AccessibilityRequestAction.ScrollForward
			|| action == AccessibilityRequestAction.ScrollBackward) return events.targetEvent(UiEventKind.Scroll,
			widgetId,
			null,
			deltaX,
			deltaY,
			new AccessibilityActionData(action, selectionStart, selectionEnd, granularity));
		return events.targetEvent(request.kind,
			widgetId,
			request.value,
			0.0,
			0.0,
			new AccessibilityActionData(action, selectionStart, selectionEnd, granularity));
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
	 */
	public function pointerMove(x:Float,
			y:Float,
			modifiers:UiModifier = UiModifier.empty(),
			pointerId:Int = 0,
			data:Dynamic = null):Void {
		ensureLive();
		updateModifiers(modifiers);
		events.pointerMove(x, y, modifiers, pointerId, data);
		updateCursor();
	}

	/** Reports `button` pressed at (`x`, `y`). */
	public function pointerDown(x:Float,
			y:Float,
			button:Int,
			modifiers:UiModifier = UiModifier.empty(),
			pointerId:Int = 0,
			data:Dynamic = null,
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
			data:Dynamic = null):Void {
		ensureLive();
		updateModifiers(modifiers);
		events.pointerUp(x, y, button, modifiers, pointerId, data);
		updateCursor();
	}

	/** Reports that the pointer `pointerId`'s sequence ended without a release. */
	public function pointerCancel(pointerId:Int,
			x:Float,
			y:Float,
			modifiers:UiModifier = UiModifier.empty(),
			data:Dynamic = null):Void {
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
	public function setCursorHandler(handler:Null<UiCursorShape->Void>):Void {
		ensureLive();
		cursorHandler = handler;
		if (handler != null) handler(currentCursor);
	}

	/** Installs the host bridge used for physical window/surface pointer capture. */
	public function setPointerCaptureHandler(handler:Null<Bool->Void>):Void {
		ensureLive();
		events.setPointerCaptureHandler(handler);
	}

	/** Reports a scroll of (`deltaX`, `deltaY`) with the pointer at (`x`, `y`). */
	public function scroll(x:Float, y:Float, deltaX:Float, deltaY:Float,
			modifiers:UiModifier = UiModifier.empty()):Void {
		ensureLive();
		updateModifiers(modifiers);
		events.scroll(x, y, deltaX, deltaY, modifiers);
	}

	/**
	 * Reports a key event (`UiEventKind.KeyDown`, `KeyUp` or `KeyRepeat`) for the focused widget. Returns whether the
	 * UI used it, so the host can pass on a key it did not.
	 */
	public function key(kind:String, key:UiKey, modifiers:UiModifier = UiModifier.empty(), scancode:Int = 0):Bool {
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
	public function text(kind:String, value:Null<String>, data:Dynamic = null):Void {
		ensureLive();
		events.text(kind, value, data);
	}

	/** True when nothing but pointer state moved since the submitted frame, so retained output may be updated instead of rebuilt. */
	function steadyForInteractionReuse(frame:LayoutFrame):Bool {
		return sameSubmittedInputs(frame) && !buildContext.rootDependenciesDirty()
			&& submittedStyleRevision == buildContext.styleRevision;
	}

	/**
	 * Whether the submitted frame was built for the root being submitted again (the caller checked it is equal), at this
	 * size, with the same animations, gestures and styles.
	 */
	function sameSubmittedInputs(frame:LayoutFrame):Bool {
		return root != null && submittedForRoot && submittedFrameWidth == frame.width
			&& submittedFrameHeight == frame.height
			&& gestures.revision == submittedGestureRevision && buildContext.theme == submittedTheme
			&& buildContext.styleSheet == submittedStyleSheet;
	}

	/** Validate every changed widget before mutating retained paint; unknown behavior rebuilds. */
	function reuseHoverPaint(frame:LayoutFrame):Int {
		// A build that read a changed state depends on it, so it is dirty; what is left is custom paint reading hover.
		if (!steadyForInteractionReuse(frame) || buildContext.hasRetainedEdits || buildContext.hasPendingRenderScopes()
			|| buildContext.layoutRequestRevision != submittedLayoutRequestRevision
			|| buildContext.bindingRequestRevision != submittedBindingRequestRevision) return -1;
		var changes = interactionStates.changes();
		for (change in changes) {
			if (!change.hoverOnly()) return -1;
			if (currentNodesById.get(change.id) == null) return -1;
		}
		var painted = 0;
		for (change in changes) {
			var node:RenderNode = cast currentNodesById.get(change.id);
			if (node.hasPaintHandler()) {
				node.invalidatePaint();
				painted++;
			}
		}
		submittedInteractionRevision = interactionStates.revision;
		interactionStates.acknowledge();
		return painted;
	}

	/** Nodes whose custom paint reads a changed state, repainted after the frame comparison; see queueInteractionPaint. */
	final patchFramePaintNodes:Array<RenderNode> = [];

	/** Whether routing changed a state after the build that a build read: a component or the root then runs again. */
	function routedInteractionNeedsBuild():Bool {
		for (change in interactionStates.changes()) {
			var node = currentNodesById.get(change.id);
			// Layout is already submitted; only the custom paint list depends on a state its painter reads.
			if (node != null && node.hasPaintHandler()) customPaint.invalidate(node.id.value);
		}
		return buildContext.hasPendingRenderScopes() || buildContext.rootDependenciesDirty();
	}

	function settleStructure(next:RenderNode):RenderNode {
		buildContext.flushRenderScopes(next, true);
		next = buildContext.currentRoot(next);
		buildContext.flushRenderScopes(next);
		if (verifyRetentionEvery > 0 || buildContext.checkComponentRoots) buildContext.verifyComponentRoots();
		return next;
	}

	/** Builds depend on the states they read; custom paint reads them as it paints, so a changed node with a painter repaints. */
	function queueInteractionPaint():Void {
		patchFramePaintNodes.resize(0);
		for (change in interactionStates.changes()) {
			var node = currentNodesById.get(change.id);
			if (node != null && node.hasPaintHandler()) patchFramePaintNodes.push(node);
		}
	}

	function canReuseSubmittedFrame(frame:LayoutFrame):Bool {
		return sameSubmittedInputs(frame) && dirtyFlagsWithoutRootReads() == UiDirtyFlag.None
			&& !buildContext.rootDependenciesDirty();
	}

	static function sameGeometry(left:ResolvedLayoutItem, right:ResolvedLayoutItem):Bool {
		// Everything but the id, which names the node rather than where it is. The rectangles and the transform are compared by
		// the generated equality of their structural classes.
		return left == right || left.flags == right.flags && left.x == right.x && left.y == right.y && left.width
			== right.width && left.height == right.height && left.baseline == right.baseline
			&& left.shownText == right.shownText
			&& haxeon.Equality.equals(left.clipBounds,
			right.clipBounds) && haxeon.Equality.equals(left.contentBounds,
			right.contentBounds) && haxeon.Equality.equals(left.transform,
			right.transform);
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
	public var needsAnimationFrame(get, never):Bool;

	inline function get_needsAnimationFrame():Bool return animations.needsFrame;

	/** Seconds until animations that are only waiting next need a frame, or -1 for none. */
	public function animationWaitSeconds():Float return animations.waitSeconds();

	/** Reports pending work categories without changing the current full-submit behavior. */
	public var dirtyFlags(get, never):UiDirtyFlag;

	function get_dirtyFlags():UiDirtyFlag {
		var result = dirtyFlagsWithoutRootReads();
		// Retained dependencies are validated against their tracked source versions.
		if (buildContext.rootDependenciesDirty()) result |= UiDirtyFlag.NeedsBuild
			| UiDirtyFlag.NeedsStyle | UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
			| UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsSemantics
			| UiDirtyFlag.NeedsHitGeometry;
		return result;
	}

	/** Dirty categories other than dependency validation, which can run model getters. */
	function dirtyFlagsWithoutRootReads():UiDirtyFlag {
		var result = UiDirtyFlag.empty();
		if (buildContext.hasPendingRenderScopes()) result |= UiDirtyFlag.NeedsBuild
			| UiDirtyFlag.NeedsLayout | UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsSemantics
			| UiDirtyFlag.NeedsHitGeometry;
		if (interactionStates.revision != submittedInteractionRevision) result |= UiDirtyFlag.NeedsStyle
			| UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
			| UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsSemantics
			| UiDirtyFlag.NeedsHitGeometry;
		if (buildContext.styleRevision != submittedStyleRevision) result |= UiDirtyFlag.NeedsStyle
			| UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
			| UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsSemantics
			| UiDirtyFlag.NeedsHitGeometry;
		if (animations.needsFrame) result |= UiDirtyFlag.NeedsComposite;
		if (buildContext.layoutRequestRevision != submittedLayoutRequestRevision) result |= UiDirtyFlag.NeedsLayout
			| UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsHitGeometry;
		if (buildContext.retainedEditRevision != submittedRetainedEditRevision) result |= UiDirtyFlag.NeedsStyle
			| UiDirtyFlag.NeedsLayout | UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsComposite
			| UiDirtyFlag.NeedsHitGeometry;
		if (buildContext.bindingRequestRevision != submittedBindingRequestRevision) result |=
			UiDirtyFlag.NeedsTextLayout
			| UiDirtyFlag.NeedsLayout | UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsSemantics;
		return result;
	}

	function set_inspectionHighlight(value:Int):Int {
		if (value != inspectionHighlight) submittedForRoot = false;
		if (value > 0) inspectionEnabled = true;
		return inspectionHighlight = value;
	}

	/** A final retained paint plane shares the application's frame acquisition and presentation. */
	function appendInspectionOverlay(tree:RenderNode, frame:LayoutFrame):Void {
		if (inspectionNode != null && inspectionNode.parent == tree) return;
		var style = new haxeon.ui.LayoutStyle();
		style.positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute;
		style.width = haxeon.ui.LayoutAxis.fixed(frame.width);
		style.height = haxeon.ui.LayoutAxis.fixed(frame.height);
		style.zIndex = 32767;
		style.clipToParent = false;
		var id = buildContext.withScope(new haxeon.ui.core.Key("__devtools_inspection"),
			() -> buildContext.id("overlay"));
		var node = new RenderNode(id, haxeon.ui.LayoutNode.LayoutVisualKind.Custom, style);
		node.setStyleIdentity(new StyleIdentity("devtools-overlay", null, null));
		node.hitTestSelf = false;
		node.onPaint((canvas, geometry) -> {
			if (inspectionHighlight <= 0 || root == null) return;
			var inspected = root.find(new WidgetId(inspectionHighlight));
			if (inspected == null || !inspected.isDrawn()) return;
			var bounds = (cast inspected.resolved:ResolvedLayoutItem).clippedViewportBounds();
			var x = bounds.x - geometry.x, y = bounds.y - geometry.y;
			var color = haxeon.ui.Color.fromBytes(80, 180, 255, 220);
			canvas.fillRectIfPositive(new Rect(x, y, bounds.width, 2), color);
			canvas.fillRectIfPositive(new Rect(x, y + bounds.height - 2, bounds.width, 2), color);
			canvas.fillRectIfPositive(new Rect(x, y, 2, bounds.height), color);
			canvas.fillRectIfPositive(new Rect(x + bounds.width - 2, y, 2, bounds.height), color);
		});
		inspectionNode = node;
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

	/** The node `id` of the most recently submitted tree with its style details, as `inspect` records it, or null. */
	public function inspectNode(id:WidgetId):Null<UiNodeSnapshot> {
		ensureLive();
		var node = currentNodesById.get(id.value);
		return node == null || root == null ? null : UiInspector.nodeSnapshot(root, node, focus.focusedId,
			events.hoveredId(), events.pressedId());
	}

	/** Timing and style-cache counters captured during the latest submit/render. */
	public var frameMetrics(get, never):Null<UiFrameMetrics>;

	function get_frameMetrics():Null<UiFrameMetrics> {
		if (pendingReusedMetrics) {
			var reused = new UiFrameMetrics(frameNumber,
				submittedNodeCount,
				0,
				0,
				0,
				reusedMetricsCachedStyles,
				0,
				submittedNodeCount,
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
				submittedNodeCount, 1, 0);
			lastFrameMetrics = reused;
			reused.markReusedSubmission();
			if (reusedMetricsHoverNodes >= 0) reused.hoverPaintUpdatedNodes = reusedMetricsHoverNodes;
			pendingReusedMetrics = false;
		}
		return lastFrameMetrics;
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
		customPaint.dispose(session);
		events.setHitTestProvider(null);
		retainedHitTestProvider = null;
		retainedHitPath = null;
		session.dispose();
		clipboard.dispose();
		textInput.dispose();
		gestures.cancelAll();
		if (cursorHandler != null) cursorHandler(UiCursorShape.Arrow);
		cursorHandler = null;
		events.setPointerCaptureHandler(null);
		currentCursor = UiCursorShape.Arrow;
		animations.cancelAll();
		if (accessibilityBridge != null) accessibilityBridge.dispose();
		if (decorationWindow != null) clearWindowDecorations();
		decorationWindow = null;
		stateStore.dispose();
		buildContext.dispose();
		interactionStates.dispose();
		disposed = true;
		root = null;
		accessibilityBridge = null;
		accessibilitySurface = null;
		accessibility = null;
	}

	function updateCursor():Void {
		var next = events.cursorShape();
		if (next == currentCursor) return;
		currentCursor = next;
		if (cursorHandler != null) cursorHandler(next);
	}

	function syncWindowDecorations():Void {
		if (decorationWindow == null || !supportsWindowDecorations()) return;
		var regions:Array<NativeWindowDecorationRegion> = [];
		// The comparison keeps the decorated nodes; regions go in tree order, as the window resolves overlaps by it.
		var decorated = [for (node in comparisonFrame.decorations) node];
		decorated.sort(treeOrder);
		for (node in decorated) {
			if (!node.isDrawn()) continue;
			var bounds = (cast node.resolved:ResolvedLayoutItem).clippedViewportBounds();
			var left = bounds.x.max(0.0);
			var top = bounds.y.max(0.0);
			var right = buildContext.viewportWidth.min(bounds.x + bounds.width);
			var bottom = buildContext.viewportHeight.min(bounds.y + bounds.height);
			if (right <= left || bottom <= top) continue;
			var region = new NativeWindowDecorationRegion();
			region.set_x(left * platformCoordinateScale);
			region.set_y(top * platformCoordinateScale);
			region.set_width((right - left) * platformCoordinateScale);
			region.set_height((bottom - top) * platformCoordinateScale);
			var kind:WindowDecorationRegionKind = cast node.windowDecoration;
			region.set_kind(kind);
			region.set_cursor_shape(node.windowDecorationCursor == null
				? NativeCursorShape.Arrow : node.windowDecorationCursor);
			regions.push(region);
		}
		var window:WindowHandle = cast decorationWindow;
		NativeKit.nk_window_set_decoration_regions_checked(window, regions);
	}

	/** Orders two nodes of one tree as a depth-first walk meets them. */
	static function treeOrder(a:RenderNode, b:RenderNode):Int {
		if (a == b) return 0;
		var pathA:Array<RenderNode> = [], pathB:Array<RenderNode> = [];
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
			NativeKit.nk_window_set_decoration_regions_checked(window, []);
		} catch (_:Dynamic) {
			// Context disposal must remain best-effort if the host already destroyed the window.
		}
	}

	function supportsWindowDecorations():Bool {
		if (decorationCapabilityChecked) return decorationAvailable;
		decorationCapabilityChecked = true;
		var capabilities = NativeKit.nk_get_capabilities();
		decorationAvailable = haxe.Int64.compare(haxe.Int64.and(capabilities, Capabilities.windowCustomDecorations()),
			haxe.Int64.ofInt(0)) != 0;
		return decorationAvailable;
	}

	function dispatchFocusChange(previous:Null<WidgetId>, next:Null<WidgetId>):Void {
		if (previous == null ? next == null : previous.equals(next)) return;
		if (previous != null) events.focusEvent(previous, UiEventKind.Blur);
		if (next != null) events.focusEvent(next, UiEventKind.Focus);
		if (onAnimationFrameRequested != null) onAnimationFrameRequested();
	}

	function ensureLive():Void {
		if (disposed) throw "UI context has been disposed";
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
