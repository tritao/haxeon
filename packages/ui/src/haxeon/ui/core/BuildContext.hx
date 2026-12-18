package haxeon.ui.core;

import haxeon.ui.style.StyleScope;
import haxeon.platform.Surface;
import haxeon.ui.FontCollection;
import haxeon.ui.IntIndex;
import haxeon.ui.IntNodeMap;
import haxeon.ui.LayoutStyle;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.gestures.GestureArena;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.Density;
import haxeon.ui.style.StyleEnvironment;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleResolver;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.theme.TextRole;
import haxeon.ui.theme.Theme;
import haxeon.ui.theme.ThemeRules;
import std.reactive.Derived;
import std.reactive.ReactiveRuntime;
import haxeon.ui.core.Command;
import haxeon.ui.core.Key;
import haxeon.ui.core.LiveTextBinding.LiveTextNode;
import haxeon.ui.core.NodeBinding;
import haxeon.ui.core.NodeBinding.BoundStyle;
import haxeon.ui.core.NodeBinding.SemanticsLabelBinding;
import haxeon.ui.core.NodeBinding.StyleBinding;
import haxeon.ui.core.RenderScope;
import haxeon.ui.core.WidgetId;
import haxeon.ui.core.UiFrameMetrics.RenderCost;

/** Frame-local identity scopes backed by a persistent UiContext state store. */
class BuildContext implements Disposable {
	/** The state widgets keep between builds; `state` reads it for the widget being built. */
	public final stateStore:StateStore;

	/** The fonts text is shaped with, or null before the host gives them. */
	public var fonts(default, null):Null<FontCollection>;
	internal var platformSurface(default, null):Null<Surface>;

	/** The platform's text input: the on-screen keyboard and input method composition, for text fields. */
	public final textInput:TextInputBridge;

	/** The clipboard text fields copy to and paste from. */
	public final clipboard:ClipboardService;

	/** Where a widget's gesture recognizers compete for a pointer sequence. */
	public final gestures:GestureArena;

	/** Runs the animations widgets start, and asks for frames while they run. */
	public final animations:AnimationScheduler;

	/** Each widget's hovered, pressed and focused states, which its style selects on. */
	public final interactionStates:InteractionStateStore;

	var _commands:Null<CommandRegistry>;
	internal var onCommandsCreated:Null<CommandRegistry->Void> = null;

	/** Application commands available to command-bound widgets. */
	public var commands(get, never):CommandRegistry;

	function get_commands():CommandRegistry {
		var registry = _commands;
		if (registry == null) {
			registry = new CommandRegistry();
			_commands = registry;
			if (onCommandsCreated != null) onCommandsCreated(registry);
		}
		return registry;
	}

	internal function attachCommands(registry:CommandRegistry):Void
		_commands = registry;

	/** Invocation context shared by command-bound widgets in this frame. */
	var _commandContextState:Null<CommandContextState> = null;

	var commandFlagEntries:Null<Array<{registry:CommandRegistry, id:String, value:Derived<Int>}>> = null;

	function ensureCommandContextState():CommandContextState {
		var state = _commandContextState;
		if (state == null) {
			state = new CommandContextState();
			state.value = new CommandContext();
			_commandContextState = state;
		}
		return state;
	}

	/** What commands act on now: the current document and selection. */
	public var commandContext(get, never):CommandContext;

	function get_commandContext():CommandContext return ensureCommandContextState().value;

	/**
	 * Resolves a widget's computed style from the theme, the style sheet and its own style; a widget calls it while it
	 * builds.
	 */
	internal final styleResolver:StyleResolver;

	/** What styles can depend on: the viewport's size, the pointer in use, reduced motion and the like. */
	public final environment:StyleEnvironment;

	/** Control sizing for the active input mode, synced from `UiContext.density`. */
	public var density(default, null):Density = Density.Pointer;

	/** Optional diagnostic sink for named view builds: name, preparation, build, nodes. */
	public var buildProbe:Null<String->Float->Float->Int->Void> = null;

	/** The theme widgets draw with: its colors, type scale and generated style rules. */
	public var theme(default, null):Theme;

	/** The application's style rules, applied over the theme's. */
	public var styleSheet(default, null):StyleSheet;

	/** Logical viewport dimensions for frame-local placement decisions. */
	public var viewportWidth(default, null):Float;

	/** The height of the viewport the UI is built for, in logical pixels. */
	public var viewportHeight(default, null):Float;

	@:allow(haxeon.ui.widgets.layout.LinearLayout) @:allow(haxeon.ui.widgets.collections
		.VirtualWindow) var styleParent:Null<ComputedStyle>;

	/** The sheets scoped to what is being built, nearest first; null outside every scope. */
	var scopedSheets:Null<StyleScope> = null;

	/** Bumped when the theme, application sheet, or density changes, so swaps never reuse a fingerprint. */
	var styleEpoch:Int = 0;

	/* Reads the theme tokens the active sheets' rules refer to; it runs again, moving `tokenRuns`, when one changes. */
	var tokenWatch:Null<Derived<Int>> = null;
	var tokenWatchKey:Int = 0;
	var tokenRuns:Int = 0;

	var focusRequester:WidgetId->Bool;
	var deferredFocusRequester:WidgetId->Void;
	final claimed:IdSet;
	/* What a key-cache prune keeps, reused so a prune allocates nothing. */
	final idKeep:KeptWidgetIds = new KeptWidgetIds();

	static inline var SCOPE_GROWTH_PRUNE = 256;
	/** How many IDs the key caches gain before a prune walks them, at least: a quarter of what the last prune kept. */
	public static inline var ID_GROWTH_PRUNE = 256;

	// What pruneKeyCaches last kept, which growth is measured from.
	var prunedIdCount:Int;
	var prunedScopeEntries:Int;

	/** How many times pruneKeyCaches walked the caches, rather than finding nothing changed. */
	public var keyCachePrunes(default, null):Int;

	var rootScope:KeyScope;
	@:allow(haxeon.ui.widgets.layout.LinearLayout) @:allow(haxeon.ui.widgets.layout.Spacer) @:allow(haxeon.ui.widgets
		.controls.Button) @:allow(haxeon.ui.widgets.collections.VirtualList) @:allow(haxeon.ui.widgets.collections
		.VirtualWindow) var scope:KeyScope;

	/**
	 * When false, every submit rebuilds the whole view instead of running only what changed. Tests turn it off to build a
	 * reference tree to compare the updated one against.
	 */
	public var updateInPlace:Bool = true;

	/** While set, retained caches build their subtree afresh instead of reusing it; UiContext.verifyRetention sets it. */
	public var bypassRetention:Bool = false;

	final patchPriors:IntNodeMap<RenderNode> = new IntNodeMap(32);

	/** Borrowed for this submission; cached instances with equal IDs are not previous-frame nodes. */
	var submittedInstances:Null<IntNodeMap<RenderNode>>;

	final renderScopes:Array<RenderScope> = [];
	final renderScopeIndex:IntIndex = new IntIndex(64);
	final disposedScopeQueue:Array<RenderScope> = [];
	final frameMountedScopes:Array<RenderScope> = [];
	final mountedScopeRoots:IntNodeMap<RenderNode> = new IntNodeMap(128);
	final detachedScopeScratch:Array<RenderScope> = [];
	final pendingScopes:Array<RenderScope> = [];
	var bindings:Null<Array<NodeBinding>>;
	var pendingBindings:Null<Array<NodeBinding>>;
	var reapplyBindings:Null<Array<NodeBinding>>;
	var buildingRenderScope:Bool = false;
	var activeRenderScope:Null<RenderScope>;
	var pendingScopeRootId:Null<WidgetId>;
	var activeBuildRootId:Null<WidgetId>;
	var buildingRoot:Null<RenderNode>;

	/** The build context of a UI; `UiContext` makes it, so an application rarely does. */
	public function new(stateStore:StateStore,
			?fonts:FontCollection,
			?textInput:TextInputBridge,
			?clipboard:ClipboardService,
			?theme:Theme,
			?gestures:GestureArena,
			?animations:AnimationScheduler,
			?styleSheet:StyleSheet,
			?interactionStates:InteractionStateStore,
			?commands:CommandRegistry) {
		if (stateStore == null) throw new Exception("Build context requires a state store");
		this.stateStore = stateStore;
		activeObserved = observed;
		this.fonts = fonts;
		platformSurface = null;
		this.textInput = textInput == null ? new TextInputBridge() : textInput;
		this.clipboard = clipboard == null ? new ClipboardService() : clipboard;
		this.gestures = gestures == null ? new GestureArena() : gestures;
		this.animations = animations == null ? new AnimationScheduler() : animations;
		this.interactionStates = interactionStates == null ? new InteractionStateStore() : interactionStates;
		this._commands = commands;
		this.styleResolver = new StyleResolver(this.animations);
		this.environment = new StyleEnvironment();
		this.theme = theme == null ? new Theme() : theme;
		this.styleSheet = styleSheet == null ? new StyleSheet("Application") : styleSheet;
		styleParent = null;
		viewportWidth = 0.0;
		viewportHeight = 0.0;
		focusRequester = _ -> {
			return false;
		};
		deferredFocusRequester = _ -> {};
		claimed = new IdSet();
		prunedIdCount = 0;
		prunedScopeEntries = 0;
		keyCachePrunes = 0;
		rootScope = KeyScope.root();
		scope = rootScope;
	}

	/** Updates the context passed to command-bound widgets. */
	public function setCommandContext(context:Null<CommandContext>):Void ensureCommandContextState().value = context
		== null
		? new CommandContext() : context;

	/** Command presentation changes only when its enabled or checked result changes. */
	public function commandFlags(registry:CommandRegistry, id:String):Int {
		var entries = commandFlagEntries;
		if (entries == null) {
			entries = [];
			commandFlagEntries = entries;
		}
		for (entry in entries) if (entry.registry == registry && entry.id == id) return entry.value.value;
		var contextState = ensureCommandContextState();
		var value = new Derived(() -> {
			var command = registry.get(id);
			if (command == null) return -1;
			var invocation = contextState.value;
			return (command.isEnabled(invocation) ? 1 : 0) | (command.isChecked(invocation) ? 2 : 0);
		});
		entries.push({registry: registry, id: id, value: value});
		return value.value;
	}

	function clearCommandFlags():Void {
		var entries = commandFlagEntries;
		if (entries == null) return;
		for (entry in entries) entry.value.dispose();
		entries.truncate(0);
	}

	/** Replaces the palette used by subsequently built widgets. */
	public function setTheme(theme:Theme):Void {
		if (theme == null) throw new Exception("Build context requires a theme");
		this.theme = theme;
		styleEpoch++;
	}

	/** Replaces the application stylesheet layered above the active theme. */
	public function setStyleSheet(styleSheet:StyleSheet):Void {
		if (styleSheet == null) throw new Exception("Build context requires a stylesheet");
		this.styleSheet = styleSheet;
		styleEpoch++;
	}

	/** Replaces the input density used by subsequently built widgets. */
	public function setDensity(value:Density):Void {
		if (density == value) return;
		density = value;
		styleEpoch++;
	}

	/** Updates viewport-derived environment values for conditional style rules. */
	public function setEnvironmentViewport(width:Float, height:Float):Void environment.setViewport(width, height);

	/** Computed inherited style supplied by the nearest composing parent. */
	public var inheritedStyle(get, never):Null<ComputedStyle>;

	function get_inheritedStyle():Null<ComputedStyle> return styleParent;

	/** Builds descendants with the given computed style as their inheritance source. */
	public function withStyleParent<T>(parent:Null<ComputedStyle>, build:Void->T):T {
		if (parent == null || build == null) throw new Exception("A style parent and build callback are required");
		var previous = styleParent;
		styleParent = parent;
		defer styleParent = previous;
		return build();
	}

	/**
	 * Builds descendants with `sheet`'s rules over the theme's and the application's, and over those of the scopes
	 * around this one. The sheet, and the tokens its rules name, are read now: what reads them builds again when a token
	 * changes, and a change to the sheet itself shows when the subtree next builds.
	 */
	public function withStyleSheet<T>(sheet:StyleSheet, build:Void->T):T {
		if (sheet == null || build == null) throw new Exception("A style sheet and build callback are required");
		var previous = scopedSheets;
		scopedSheets = new StyleScope(sheet, previous, theme.tokens);
		defer scopedSheets = previous;
		return build();
	}

	/** Resolves one node against the current layers, under `parent` or else the inherited style. */
	public function resolveStyle(target:StyleTarget, local:Null<LayoutStyle>, ?localTextColor:haxeon.ui.Color,
			?parent:ComputedStyle):ComputedStyle {
		tokensRevision();
		return styleResolver.resolve(target, parent != null ? parent : inheritedOrRoot(), theme.styles, styleSheet,
			local, environment, localTextColor, scopedSheets);
	}

	/*
	 * The revision of the theme tokens the active sheets refer to, which moves when one of them changes; it also hands
	 * the active tokens to the resolver. The watch is made again when the sheets or the theme change.
	 */
	function tokensRevision():Int {
		var key = (styleEpoch * 1000003 + theme.styles.revision) * 1009 + styleSheet.revision;
		var watch = tokenWatch;
		if (watch == null || key != tokenWatchKey) {
			if (watch != null) watch.dispose();
			watch = new Derived(readStyleTokens);
			tokenWatch = watch;
			tokenWatchKey = key;
		}
		watch.ensureCurrent();
		styleResolver.useTokens(theme.tokens, tokenRuns);
		return tokenRuns;
	}

	function readStyleTokens():Int {
		var tokens = theme.tokens;
		theme.styles.readTokens(tokens);
		styleSheet.readTokens(tokens);
		return ++tokenRuns;
	}

	/**
	 * A node of `kind` styled as `identity`: the one way a widget makes a styled node. Resolves its style
	 * (`resolveStyled`) and records the identity, the computed style and the states on it (`applyStyled`).
	 */
	public function styled(id:WidgetId, kind:haxeon.ui.core.RenderNode.LayoutVisualKind, identity:StyleIdentity,
			?local:LayoutStyle, ?authored:StyleState, ?localTextColor:haxeon.ui.Color, inherit:Bool = true):RenderNode {
		var computed = resolveStyled(id, identity, local, authored, localTextColor, inherit);
		var node = createResolvedNode(id, kind, computed.toNodeStyle());
		applyStyled(node, identity, computed, authored);
		return node;
	}

	/** Non-boxing internal equivalent of `styled` when the widget already holds a `LayoutStyle` by value. */
	internal function styledLocal(id:WidgetId, kind:haxeon.ui.core.RenderNode.LayoutVisualKind, identity:StyleIdentity,
			local:LayoutStyle, authored:StyleState = StyleState.empty(), ?localTextColor:haxeon.ui.Color,
			inherit:Bool = true):RenderNode {
		// A box no rule styles takes its parent's computed style as is, or the root's; one not inheriting is resolved, so
		// its children still have a style parent.
		var parent = inherit ? inheritedOrRoot() : null;
		if (parent != null && kind == haxeon.ui.core.RenderNode.LayoutVisualKind.Box && localTextColor == null
			&& !theme.styles.hasRulesForType(identity.type) && !styleSheet.hasRulesForType(identity.type)
			&& (scopedSheets == null || !scopedSheets.hasRulesForType(identity.type))) {
			var node = createResolvedNode(id, kind, haxeon.ui.NodeStyle.of(local));
			node.setStyleIdentity(identity);
			node.states = interactionStates.peek(id) | authored;
			node.computedStyle = parent;
			return node;
		}
		var computed = resolveStyledLocal(id, identity, local, authored, localTextColor, inherit);
		var node = createResolvedNode(id, kind, computed.toNodeStyle());
		applyStyledFlags(node, identity, computed, authored);
		return node;
	}

	/**
	 * The style of the widget `id` as `identity`, with `local` over the rules. A local background takes precedence
	 * over background-only state rules, so changes to those states alone need no rebuild. `inherit` false resolves
	 * without the inherited style, as an indicator inside a control does.
	 */
	public function resolveStyled(id:WidgetId, identity:StyleIdentity, ?local:LayoutStyle, ?authored:StyleState,
			?localTextColor:haxeon.ui.Color, inherit:Bool = true):ComputedStyle {
		tokensRevision();
		return styleResolver.resolveIdentity(identity, styleStates(id, identity, authored, local),
			inherit ? inheritedOrRoot() : null, theme.styles, styleSheet, local, environment, localTextColor,
			scopedSheets);
	}

	/**
	 * `resolveStyled` under `parent` in place of the inherited style: for a part a widget styles from its own box, as a
	 * control's label inherits the control's text style.
	 */
	public function resolveStyledUnder(parent:ComputedStyle, id:WidgetId, identity:StyleIdentity, ?local:LayoutStyle,
			?authored:StyleState, ?localTextColor:haxeon.ui.Color):ComputedStyle {
		tokensRevision();
		return styleResolver.resolveIdentity(identity, styleStates(id, identity, authored, local), parent, theme.styles,
			styleSheet, local, environment, localTextColor, scopedSheets);
	}

	/** Non-boxing internal equivalent of `resolveStyled` when `local` and `authored` are known non-null. */
	internal function resolveStyledLocal(id:WidgetId, identity:StyleIdentity, local:LayoutStyle,
			authored:StyleState = StyleState.empty(), ?localTextColor:haxeon.ui.Color,
			inherit:Bool = true):ComputedStyle {
		tokensRevision();
		return styleResolver.resolveIdentityLocal(identity, styleStatesLocal(id, identity, authored, local),
			inherit ? inheritedOrRoot() : null, theme.styles, styleSheet, local, environment, localTextColor,
			scopedSheets);
	}

	/**
	 * The states selected by rules for this widget, plus the widget's `authored` states. Pass the same `local`
	 * style as to the resolver so the build can skip dependencies on overridden backgrounds.
	 */
	public function styleStates(id:WidgetId, identity:StyleIdentity, ?authored:StyleState,
			?local:LayoutStyle):StyleState {
		var states = selectedStates(id, identity, StyleRule.assignsBackground(local));
		return authored == null ? states : states | authored;
	}

	/** Non-boxing internal equivalent of `styleStates` when `local` and `authored` are known non-null. */
	internal function styleStatesLocal(id:WidgetId, identity:StyleIdentity, authored:StyleState,
			local:LayoutStyle):StyleState {
		var ownsBackground = (local.assigned & haxeon.Diff.bit(\LayoutStyle.background)) != 0;
		return selectedStates(id, identity, ownsBackground) | authored;
	}

	/** The states of `id` that rules for `identity` select on, in the theme's and application's sheets and the scoped ones. */
	function selectedStates(id:WidgetId, identity:StyleIdentity, ownsBackground:Bool):StyleState {
		var dependencies = stateRules.dependencies(theme.styles, styleSheet, styleRevision, identity.type,
			identity.key, identity.id, identity.classes, ownsBackground);
		var selected = stateRules.selected;
		var scope = scopedSheets;
		while (scope != null) {
			var index = scope.sheet.stateIndex();
			dependencies |= index.dependencies(scope.sheet, null, scope.sheet.revision, identity.type, identity.key,
				identity.id, identity.classes, ownsBackground);
			selected |= index.selected;
			scope = scope.outer;
		}
		return interactionStates.read(id, dependencies) & selected;
	}

	/**
	 * Records `identity`, `computed` and its states on `node`, a node the widget made itself: routing keeps the routed
	 * states (hovered, pressed, focused) current on it afterwards, and the `authored` ones are the widget's. A part of the
	 * control `statesOf` takes that control's states instead, as its rules select them (`statesFor`).
	 */
	public function applyStyled(node:RenderNode, identity:StyleIdentity, computed:ComputedStyle, ?authored:StyleState,
			?statesOf:WidgetId):Void {
		node.setStyleIdentity(identity);
		var states = statesFor(node, identity, statesOf);
		node.states = authored == null ? states : states | authored;
		node.computedStyle = computed;
	}

	/** Non-boxing internal equivalent of `applyStyled` when `authored` is passed as a non-null `StyleState`. */
	internal function applyStyledFlags(node:RenderNode, identity:StyleIdentity, computed:ComputedStyle,
			authored:StyleState = StyleState.empty(), ?statesOf:WidgetId):Void {
		node.setStyleIdentity(identity);
		node.states = statesFor(node, identity, statesOf) | authored;
		node.computedStyle = computed;
	}

	/**
	 * The interaction states `node` records. Its own are routed to it as they change, so they are read untracked. A
	 * part of a control (a check box's indicator) has none routed: it takes those of the control it belongs to that its
	 * rules select on, read tracked, so the part is built again when they change and never records one stale.
	 */
	function statesFor(node:RenderNode, identity:StyleIdentity, statesOf:Null<WidgetId>):StyleState
		return statesOf == null ? interactionStates.peek(node.id) : selectedStates(statesOf, identity, false);

	final stateRules = new StateRuleIndex();

	/** Revision fingerprint used to classify style work before the next submission. */
	public var styleRevision(get, never):Int;

	function get_styleRevision():Int {
		// Swapping the theme or application sheet bumps the epoch, so the fingerprint changes even when
		// the replacement has taken the same number of edits (light to dark) as the sheet it replaced.
		var result = styleEpoch * 1000003 + theme.styles.revision;
		result = result * 1000003 + styleSheet.revision * 1009 + environment.revision;
		return result * 1000003 + tokensRevision();
	}

	/** Installs the UiContext focus route used by composite keyboard widgets. */
	public function setFocusRequester(@:escaping requester:WidgetId->Bool):Void {
		if (requester == null) throw new Exception("Build context requires a focus request route");
		focusRequester = requester;
	}

	/** Asks for keyboard focus to move to the widget `id`. Returns whether it did. */
	public function requestFocus(id:WidgetId):Bool return id != null && focusRequester(id);

	/** Installs the focus route for targets revealed by the next layout. */
	public function setDeferredFocusRequester(@:escaping requester:WidgetId->Void):Void {
		if (requester == null) throw new Exception("Build context requires a deferred focus route");
		deferredFocusRequester = requester;
	}

	/** Focus a newly built or scrolled-into-view widget after geometry is resolved. */
	public function requestFocusAfterLayout(id:WidgetId, ?label:String):Void {
		deferredFocusLabel = label;
		if (id != null) deferredFocusRequester(id);
	}

	/** The accessibility label given with the latest deferred focus request: a stand-in when the widget's id does not survive. */
	public var deferredFocusLabel(default, null):Null<String>;

	/** Provides the font collection used by text-layout-backed widgets. */
	public function setFonts(fonts:FontCollection):Void {
		if (fonts == null || fonts.isDisposed()) throw new Exception("Build context requires a live font collection");
		this.fonts = fonts;
	}

	/** Provides the NativeKit surface used for IME and other platform services. */
	public function setPlatformSurface(surface:Surface):Void {
		if (surface == null
			|| surface.isDisposed()) throw new Exception("Build context requires a live NativeKit surface");
		platformSurface = surface;
		textInput.attach(surface);
	}

	internal function clearPlatformSurface(surface:Surface):Void {
		if (platformSurface == surface) {
			textInput.detach();
			platformSurface = null;
		}
	}

	/** Installs the logical viewport used while building the current frame. */
	public function setViewport(width:Float, height:Float):Void {
		if (width <= 0.0 || height <= 0.0
			|| !finite(width)
			|| !finite(height)) throw new Exception("Build viewport dimensions must be positive and finite");
		viewportWidth = width;
		viewportHeight = height;
	}

	/**
	 * Starts building a tree by hand, outside a `UiContext` frame: IDs are claimed afresh, and the store records the
	 * states the build uses, so `StateStore.endFrame` releases the others.
	 */
	internal function beginFrame():Void {
		claimed.clear();
		scope = rootScope;
		stateStore.beginFrame();
	}

	/** The scope of the frame's root component (`frameRootNode`): null before the first frame and after a release. */
	var frameRoot:Null<RenderScope> = null;

	/**
	 * The tree `submitted` stands for, as it is now: the frame root's run in a flush replaces the whole tree, so later
	 * checks in that flush must not see the one it was given.
	 */
	inline function liveTree(submitted:Null<RenderNode>):Null<RenderNode> {
		var owner = frameRoot;
		return owner == null || owner.disposed || owner.root == null ? submitted : owner.root;
	}

	/** The frame's tree as its root component last built it. */
	internal function frameTree():RenderNode {
		var owner = frameRoot;
		var node = owner == null ? null : owner.root;
		if (node == null) throw new Exception("The frame's root component has no root");
		return node;
	}

	/** Whether the root ran in this frame (`frameRootNode`): every scope it left out is then settled, not only those the comparison names. */
	internal var frameRootRan:Bool = false;

	/** Set while `frameRootNode` mounts the root: the scope made next is the frame root's. */
	var mountingFrameRoot:Bool = false;

	@:allow(haxeon.ui.core.RenderScope) inline function isFrameRoot(owner:RenderScope):Bool return owner == frameRoot;

	/**
	 * The frame's tree, built from `root`, the root component: mounted on the first frame, then run again like any
	 * component, when what it read changed, or with `force`, as a new description of the root, a new style or viewport,
	 * or a reference build asks. That run is the frame's flush of its pending scopes.
	 */
	internal function frameRootNode(root:ScopedView, force:Bool):RenderNode {
		frameRootRan = false;
		var owner = frameRoot;
		if (owner != null && !owner.disposed) {
			if (force) {
				// The scopes and the IDs they cache are bounded together: each cached ID has its path in its scope.
				if (rootScope.cachedEntries() >= 8192) {
					rootScope = KeyScope.root();
					owner.keep(root, rootScope.child(new Key(root.scopeKey())), null, null);
				}
				owner.forceRun();
			}
			var node = owner.root;
			if (node == null) throw new Exception("The frame's root component has no root");
			return node;
		}
		claimed.clear();
		frameRootRan = true;
		if (rootScope.cachedEntries() >= 8192) rootScope = KeyScope.root();
		scope = rootScope;
		mountingFrameRoot = true;
		defer mountingFrameRoot = false;
		return mountComponent(root);
	}

	var buildFeedbackRequested = false;
	var buildBeforeLayoutFeedbackRequested = false;
	final afterBuildCallbacks:Array<Void->Void> = [];

	/**
	 * Runs `callback` once this build is laid out, before the frame is published, outside any tracked read: for a view
	 * that brings its own state in line with what it just built, as a disabled control closes its stored popup. A write
	 * there rebuilds before publishing. Geometry callbacks (`RenderNode.onResolved`) only read.
	 */
	public function afterBuild(@:escaping callback:Void->Void):Void afterBuildCallbacks.push(callback);

	internal function runAfterBuild():Void {
		if (afterBuildCallbacks.length == 0) return;
		var callbacks = afterBuildCallbacks.copy();
		afterBuildCallbacks.truncate(0);
		for (callback in callbacks) std.reactive.ReactiveRuntime.withoutTracking(callback);
	}

	/**
	 * Which build of the current submit this is: 0 for the frame's first build, then one more for every feedback
	 * rebuild. Views that request feedback from geometry use it to settle within a bounded number of passes.
	 */
	public var buildFeedbackPass(default, null):Int = 0;

	/** Requests a rebuild before another layout pass can consume geometry from a view the callback just changed. */
	public function requestBuildFeedbackBeforeLayout():Void {
		buildFeedbackRequested = true;
		buildBeforeLayoutFeedbackRequested = true;
	}

	internal function consumeBuildFeedbackBeforeLayout():Bool {
		var requested = buildBeforeLayoutFeedbackRequested;
		buildBeforeLayoutFeedbackRequested = false;
		return requested;
	}

	internal function consumeBuildFeedback():Bool {
		var requested = buildFeedbackRequested;
		buildFeedbackRequested = false;
		return requested;
	}

	/** Bounded-run diagnostics for retained key path caches. */
	public function diagnosticKeyCounts():{ids:Int, paths:Int} return {
		ids: rootScope.cachedIds(),
		paths: rootScope.cachedEntries()
	};

	/** Reports a measured subtree only when a diagnostic sink is installed. */
	public function reportBuild(name:String, preparationSeconds:Float, buildSeconds:Float, root:ViewRoot):Void {
		var probe = buildProbe;
		if (probe == null) return;
		var nodes = 0;
		root.node().walk(_ -> nodes++);
		probe(name, preparationSeconds, buildSeconds, nodes);
	}

	static final RootTarget = new StyleTarget(ThemeRules.RootType);
	var rootStyleCache:Null<ComputedStyle> = null;
	var rootStyleRevision:Int = 0;

	/**
	 * The style widgets inherit from where no container passes them one: the theme's rules for the root, which give
	 * running text its look.
	 */
	public function rootStyle():ComputedStyle {
		var revision = styleRevision;
		var cached = rootStyleCache;
		if (cached != null && rootStyleRevision == revision) return cached;
		var made = styleResolver.resolve(RootTarget, null, theme.styles, styleSheet, null, environment, null);
		rootStyleCache = made;
		rootStyleRevision = revision;
		return made;
	}

	/** The style the widget being built inherits: its container's, or the root's. */
	public function inheritedOrRoot():ComputedStyle {
		var parent = styleParent;
		return parent != null ? parent : rootStyle();
	}

	/** Reserve the body's identity before any child builds or interaction/style reads. */
	public function rootId(localKey:String):WidgetId {
		var reserved = pendingScopeRootId;
		if (reserved == null) return id(localKey);
		pendingScopeRootId = null;
		claimId(reserved, localKey);
		return reserved;
	}

	/** Scope ownership is stored only on actual body roots, without an additional render/layout node. */
	public function createNode(id:WidgetId,
			kind:haxeon.ui.core.RenderNode.LayoutVisualKind = haxeon.ui.core.RenderNode.LayoutVisualKind.Box,
			?style:LayoutStyle):RenderNode {
		var owner = rootOwner(id);
		var node = owner != null ? new ScopeRootNode(id, kind, style, owner) : new RenderNode(id, kind, style);
		created(node, owner);
		return node;
	}

	/** `createNode` with a style already resolved (`ComputedStyle.toNodeStyle`), which the node takes as it is. */
	public function createResolvedNode(id:WidgetId, kind:haxeon.ui.core.RenderNode.LayoutVisualKind,
			style:NodeStyle):RenderNode {
		var owner = rootOwner(id);
		var node = owner != null ? new ScopeRootNode(id, kind, null, owner)
			: new RenderNode(id, kind);
		node.setInitialStyle(style);
		created(node, owner);
		return node;
	}

	/** Live text roots keep the same ownership protocol without adding a field to ordinary text leaves. */
	internal function createLiveTextNode(id:WidgetId, style:NodeStyle, value:String):LiveTextNode {
		var owner = rootOwner(id);
		var node:LiveTextNode = owner == null ? new LiveTextNode(id, style, value) : new ScopeTextRootNode(id, style,
			value,
			owner);
		created(node, owner);
		return node;
	}

	/**
	 * Records a node this build made. Routing keeps a node's routed states (hovered, pressed, focused) current, styled or
	 * not, so one built anew starts from them, as the one it replaces had them.
	 */
	function created(node:RenderNode, owner:Null<RenderScope>):Void {
		nodesCreated++;
		if (owner != null) buildingRoot = node;
		node.builtBy = this;
		node.states = interactionStates.peek(node.id) & InteractionStateStore.Routed;
	}

	function rootOwner(id:WidgetId):Null<RenderScope> return activeRenderScope != null
		&& activeBuildRootId != null && activeBuildRootId.equals(id) ? activeRenderScope : null;

	@:allow(haxeon.ui.core.RenderScope) function isBuildingRoot(node:RenderNode):Bool return buildingRoot == node;

	/**
	 * The id of the widget `localKey` names within the current scope, claimed for this build: two widgets of one scope
	 * cannot share a key.
	 */
	public function id(localKey:String):WidgetId {
		var result = resolveId(localKey);
		claimId(result, localKey);
		return result;
	}

	function claimId(id:WidgetId, localKey:String):Void {
		if (!buildingRenderScope && !claimed.add(id.value))
			throw new Exception('Duplicate widget ID ${id.value}; existing=${stateStore.describe(id)} current=${scope.widgetPath(localKey).toString()}');
	}

	/** Logical owner/resource identities need not introduce a render node or claim a retained body's root twice. */
	function resolveId(localKey:String):WidgetId {
		// The scope keeps the ID its local key resolved to: a widget built again finds it by that key.
		var path = scope.widgetPath(localKey);
		var id = path.id;
		if (id != null) {
			if (!stateStore.knowsPath(id)) stateStore.rememberPath(id, path);
			return id;
		}
		var resolved = stateStore.resolveWidgetId(scope.localHash(localKey), path);
		scope.cacheWidgetId(path, resolved);
		return resolved;
	}

	/** Pending run-once binding work asks the host for a frame without rebuilding its owner. */
	public var bindingRequestRevision(default, null):Int = 0;

	internal var onBindingFrameRequested:Null<Void->Void>;

	var bindingFrameRequested:Bool = false;

	/** Every request for binding or component work, also those a frame already asked the host for. */
	internal var bindingRequests(default, null):Int = 0;

	internal var settlingStructure:Bool = false;

	/** Asks the host for a frame because bound state changed outside any build, as a `BoundText` does. */
	public function requestBindingFrame():Void {
		bindingRequests++;
		if (settlingStructure || bindingFrameRequested) return;
		bindingFrameRequested = true;
		bindingRequestRevision++;
		if (onBindingFrameRequested != null) onBindingFrameRequested();
	}

	internal function consumeBindingFrameRequest():Int {
		bindingFrameRequested = false;
		return bindingRequestRevision;
	}

	/** The native owner is carried by the actual component body root. */
	internal function renderScopeAt(node:RenderNode):Null<RenderScope> {
		var owner = node.scopeOwner();
		return owner != null && owner.root == node && !owner.disposed ? owner : null;
	}

	/**
	 * Called with the root of each component body that ran again on its own, once it is in the tree. It builds outside the
	 * view, so a view wrapper that moves nodes after building (TooltipOverlayHost lifts tooltips) uses this to do the same for
	 * what it made.
	 */
	public var onPatched:Null<RenderNode->Void> = null;

	@:allow(haxeon.ui.core.RenderScope) function renderScopeRebuilt(root:RenderNode):Void {
		mountedScopeRoots.set(root.id.value, root);
		var scope = root.scopeOwner();
		while (scope != null && scope.root == root) {
			frameMountedScopes.push(scope);
			scope = scope.parentScope;
		}
		var patched = onPatched;
		if (patched != null) patched(root);
	}

	static function attachedToResolvedRoot(node:RenderNode, resolvedRoot:Null<RenderNode>):Bool {
		if (resolvedRoot == null) return false;
		var current = node;
		while (current.parent != null) current = current.parent;
		return current == resolvedRoot;
	}

	@:allow(haxeon.ui.core.RenderScope) @:allow(haxeon.ui.core.NodeBinding) @:allow(haxeon.ui.core
		.LiveTextBinding) @:allow(haxeon.ui.core.StyleBinding) @:allow(haxeon.ui.core
		.SemanticsLabelBinding) function attachedToRoot(node:RenderNode,
			submittedRoot:Null<RenderNode>):Bool {
		if (node == null || submittedRoot == null) return false;
		while (node.parent != null) node = node.parent;
		return node == currentRoot(submittedRoot);
	}

	@:allow(haxeon.ui.core.NodeBinding) @:allow(haxeon.ui.core.LiveTextBinding) @:allow(haxeon.ui.core
		.StyleBinding) @:allow(haxeon.ui.core
		.SemanticsLabelBinding) function registerBinding(binding:NodeBinding):Void {
		var list = bindings;
		if (list == null) bindings = list = [];
		binding.bindingSlot = list.length;
		list.push(binding);
		if (binding.canReapply()) {
			var reapply = reapplyBindings;
			if (reapply == null) reapplyBindings = reapply = [];
			reapply.push(binding);
		}
	}

	@:allow(haxeon.ui.core.NodeBinding) @:allow(haxeon.ui.core.LiveTextBinding) @:allow(haxeon.ui.core
		.StyleBinding) @:allow(haxeon.ui.core
		.SemanticsLabelBinding) function unregisterBinding(binding:NodeBinding):Void {
		var list = bindings;
		var slot = binding.bindingSlot;
		if (list != null && slot >= 0 && slot < list.length && list[slot] == binding) {
			var lastIndex = list.length - 1;
			if (slot != lastIndex) {
				var moved = list[lastIndex];
				list[slot] = moved;
				moved.bindingSlot = slot;
			}
			list.pop();
		}
		binding.bindingSlot = -1;
		if (binding.canReapply() && reapplyBindings != null) reapplyBindings.remove(binding);
	}

	@:allow(haxeon.ui.core.NodeBinding) function scheduleBinding(binding:NodeBinding):Void {
		if (!binding.pendingQueued) {
			var queue = pendingBindings;
			if (queue == null) pendingBindings = queue = [];
			binding.pendingQueued = true;
			queue.push(binding);
		}
		requestBindingFrame();
	}

	/**
	 * Brings the text and style bindings of the nodes under `root` up to date; hidden retained bindings keep dirty
	 * dependencies until their nodes are mounted again.
	 */
	public function flushBindings(root:RenderNode):Void {
		var queue = pendingBindings;
		var reapply = reapplyBindings;
		if ((queue == null || queue.length == 0) && (reapply == null || reapply.length == 0)) return;
		var firstError:Null<Exception> = null;
		if (queue != null && queue.length > 0) {
			var index = 0;
			while (index < queue.length) {
				var binding = queue[index++];
				if (binding.disposed) continue;
				try binding.flush(root) catch (error:Exception) {
					if (firstError == null) firstError = error;
				}
			}
			var kept = 0;
			for (binding in queue) {
				if (!binding.disposed && binding.pending) queue[kept++] = binding;
				else binding.pendingQueued = false;
			}
			queue.truncate(kept);
		}
		if (reapply != null && reapply.length > 0) {
			var index = 0;
			while (index < reapply.length) {
				var binding = reapply[index];
				try binding.flush(root) catch (error:Exception) {
					if (firstError == null) firstError = error;
				}
				if (index < reapply.length && reapply[index] == binding) index++;
			}
		}
		if (firstError != null) throw firstError;
	}

	@:allow(haxeon.ui.core.UiContext) function retryBindings():Void {
		var queue = pendingBindings;
		if (queue != null) for (binding in queue) binding.retryAfterFailedFrame();
	}

	/** Keeps the nodes of `node`'s subtree as priors for the frame comparison, except `root` itself when `skipRoot`. */
	inline function wasSubmitted(node:RenderNode):Bool return submittedInstances != null
		&& submittedInstances.get(node.id.value) == node;

	function recordPriors(node:RenderNode, root:RenderNode, skipRoot:Bool):Void {
		// A component's body inside answers for itself: kept, it is the same nodes; built again, new nodes the comparison
		// meets as new; changed by what it read, it records its own priors when it runs.
		if (node != root && renderScopeAt(node) != null) return;
		if ((node != root || !skipRoot) && wasSubmitted(node)
			&& !patchPriors.exists(node.id.value)) patchPriors.set(node.id.value,
			node);
		for (child in node.children) recordPriors(child, root, skipRoot);
	}

	/** Nodes of the submitted tree changed directly since it was submitted, with how each looked before; see recordPrior. */
	final retainedEdits:Array<RenderNode> = [];

	var retainedEditEpoch:Int = 0;
	var editAnnounceEpoch:Int = 0;
	final retainedEditCaches:IntNodeMap<RetainedEditCache> = new IntNodeMap(32);
	final retainedEditCacheIds:Array<Int> = [];

	/** Start the lifetime of geometry feedback priors after event edits for this submission have been captured. */
	public function beginLayoutSubmission(previousInstances:IntNodeMap<RenderNode>):Void {
		if (previousInstances == null)
			throw new Exception("A layout submission requires its previous physical instances");
		submittedInstances = previousInstances;
		retainedEditEpoch++;
	}

	final retainedEditPriors:Array<RenderNode> = [];

	/** Bumped by each first edit of a node between frames; a different value from the submitted one means a frame is due. */
	public var retainedEditRevision(default, null):Int = 0;

	/** Bumped by each request for a layout; a different value from the submitted one means a frame is due. */
	public var layoutRequestRevision(default, null):Int = 0;

	/**
	 * Asks for the tree to be laid out again without changing it, because something layout reads outside it changed, such
	 * as a scroll offset (`LayoutScroll`).
	 */
	public function requestLayout():Void {
		layoutRequestRevision++;
	}

	/** Set while geometry callbacks run, which may not edit the tree. */
	@:allow(haxeon.ui.core.UiContext) var inGeometryCallbacks:Bool = false;

	/**
	 * Keeps how a node of the submitted tree looks before the framework changes it in place, as when a kept component's
	 * root takes its caller's new modifier, so the next frame compares the change. Views never change submitted nodes:
	 * they build them again, a scope at a time. Repeated calls before that frame keep the first state.
	 */
	@:allow(haxeon.ui.core.NodeBinding) @:allow(haxeon.ui.core.LiveTextBinding) @:allow(haxeon.ui.core
		.StyleBinding) @:allow(haxeon.ui.core.SemanticsLabelBinding) function recordPrior(node:RenderNode):Void {
		if (inGeometryCallbacks)
			throw new Exception("A geometry callback changed a render node; change it while building, or in afterBuild");
		if (node.editRecordedEpoch == editAnnounceEpoch) return;
		node.editRecordedEpoch = editAnnounceEpoch;
		if (RenderCost.enabled) RenderCost.edits.push(node.styleType == null ? "node" : node.styleType);
		retainedEdits.push(node);
		retainedEditPriors.push(captureEditPrior(node, retainedEditEpoch));
		retainedEditRevision++;
	}

	/** Input normalization runs after fingerprint checks, but its prior still belongs to the pre-feedback phase. */
	public function comparisonPrior(node:RenderNode):RenderNode return captureEditPrior(node, retainedEditEpoch - 1);

	function captureEditPrior(node:RenderNode, epoch:Int):RenderNode {
		var cache = retainedEditCaches.get(node.id.value);
		if (cache == null) {
			cache = new RetainedEditCache();
			retainedEditCaches.set(node.id.value, cache);
			retainedEditCacheIds.push(node.id.value);
		}
		return cache.capture(node, epoch);
	}

	/** Whether the framework recorded `node`'s prior since the last frame (recordPrior). */
	@:allow(haxeon.ui.core.UiContext) function editAnnounced(node:RenderNode):Bool return node.editRecordedEpoch
		== editAnnounceEpoch;

	internal var hasRetainedEdits(get, never):Bool;

	inline function get_hasRetainedEdits():Bool return retainedEdits.length > 0;

	/** Hands the frame comparison the prior state of edited nodes still in the submitted tree, and forgets the rest. */
	public function takeRetainedEdits(mounted:IntNodeMap<RenderNode>):Void {
		for (index in 0...retainedEdits.length) {
			var node = retainedEdits[index];
			if (mounted.get(node.id.value) == node && !patchPriors.exists(node.id.value)) patchPriors.set(node.id.value,
				retainedEditPriors[index]);
		}
		retainedEdits.truncate(0);
		retainedEditPriors.truncate(0);
		editAnnounceEpoch++;
	}

	/** The nodes component reruns and announced edits replaced this frame, by ID, so the frame comparison can see what changed. */
	public function patchedPriors():IntNodeMap<RenderNode> return patchPriors;

	/**
	 * The nodes this frame touched besides the priors: those whose children changed, and live text a binding set. With
	 * the priors' IDs they are everything that can differ from the submitted tree (ADR 0011): a node that is new or
	 * moved entered through a parent whose children changed, and a node none of them reaches is as it was submitted.
	 */
	final frameTouched:Array<RenderNode> = [];

	var touchEpoch:Int = 0;

	@:allow(haxeon.ui.core.NodeBinding) @:allow(haxeon.ui.core.LiveTextBinding) @:allow(haxeon.ui.core
		.StyleBinding) @:allow(haxeon.ui.core.SemanticsLabelBinding) @:allow(haxeon.ui.core
		.RenderNode) @:allow(haxeon.ui.widgets.collections.VirtualList) @:allow(haxeon.ui.widgets.collections
		.VirtualWindow) function touch(node:RenderNode):Void {
		if (node.touchedEpoch == touchEpoch) return;
		node.touchedEpoch = touchEpoch;
		frameTouched.push(node);
	}

	internal function touchedNodes():Array<RenderNode> return frameTouched;

	internal function endPatchFrame():Void {
		frameTouched.truncate(0);
		frameMountedScopes.truncate(0);
		touchEpoch++;
		patchPriors.clear();
		submittedInstances = null;
	}

	/** Forgets the edit priors of nodes absent from the committed render tree. */
	public function pruneRetainedEdits(mounted:IntNodeMap<RenderNode>):Void {
		var cacheIndex = 0;
		while (cacheIndex < retainedEditCacheIds.length) {
			var id = retainedEditCacheIds[cacheIndex];
			if (mounted.exists(id)) {
				cacheIndex++;
				continue;
			}
			retainedEditCaches.remove(id);
			retainedEditCacheIds[cacheIndex] = retainedEditCacheIds[retainedEditCacheIds.length - 1];
			retainedEditCacheIds.pop();
		}
	}

	/**
	 * Drops the cached IDs and key paths of widgets that are no longer mounted, and the scopes no kept path is in, with
	 * the state store's paths of the same widgets, so an ID the store could give another path is never still cached for
	 * the old one. The caches only hold memory: an ID is the same whenever its key path is built. So a walk waits until
	 * they have grown by `ID_GROWTH_PRUNE` IDs, or a quarter of what the last walk kept, which bounds what they hold
	 * beyond the mounted widgets at a constant cost per ID cached; `force` walks now. Scopes that hold no widget are
	 * made by a build, a few every frame, and wait until `SCOPE_GROWTH_PRUNE` of them have collected.
	 */
	public function pruneKeyCaches(mounted:IntNodeMap<RenderNode>, force:Bool = false):Void {
		// Entries counted since the last prune of the tree: dropping paths lowers what that is measured from.
		var ids = rootScope.cachedIds();
		var scopes = rootScope.cachedEntries() - ids;
		if (scopes < prunedScopeEntries) prunedScopeEntries = scopes;
		if (ids < prunedIdCount) prunedIdCount = ids;
		var quarter = Std.int(prunedIdCount / 4);
		var allowance = quarter > ID_GROWTH_PRUNE ? quarter : ID_GROWTH_PRUNE;
		var scopeQuarter = Std.int(prunedScopeEntries / 4);
		var scopeAllowance = scopeQuarter > SCOPE_GROWTH_PRUNE ? scopeQuarter : SCOPE_GROWTH_PRUNE;
		var grown = ids - prunedIdCount;
		var scopesGrown = scopes - prunedScopeEntries;
		if (!force && grown < allowance && scopesGrown < scopeAllowance) return;
		keyCachePrunes++;
		var retained = idKeep.mountedOrHeld(mounted, stateStore);
		rootScope.pruneIds(idKeep);
		idKeep.clear();
		stateStore.prunePathsWithRetained(mounted, retained);
		if (releasedKept.size() > 0) for (identity in releasedKept.keys()) {
			var held = releasedKept.get(identity);
			if (held == null || !stateStore.holdsAny(held)) releasedKept.remove(identity);
		}
		prunedIdCount = rootScope.cachedIds();
		prunedScopeEntries = rootScope.cachedEntries() - prunedIdCount;
	}

	/** Drops the component bodies, which hold the build closures of the retained tree; the next frame builds afresh. */
	public function releaseRetained():Void {
		mountedScopes.forEach((identity, owner) -> {
			if (!owner.disposed && !owner.mounted) releasedKept.set(identity, stateStore.heldStates(owner.resourceId));
		});
		clearRenderScopes();
		clearCommandFlags();
		styleResolver.finishTransitions();
		retainedEditCaches.clear();
		retainedEditCacheIds.truncate(0);
		retainedEdits.truncate(0);
		retainedEditPriors.truncate(0);
		editAnnounceEpoch++;
		patchPriors.clear();
	}

	/** Releases the component bodies and edit priors when the owning UI context is disposed. */
	public function dispose():Void {
		releasedKept.clear();
		clearRenderScopes();
		clearCommandFlags();
		styleResolver.finishTransitions();
		retainedEditCaches.clear();
		retainedEditCacheIds.truncate(0);
		patchPriors.clear();
	}

	/** A retained subtree whose root was rebuilt in place since the cache saw it must return the replacement, not the old node. */
	public function currentRoot(root:RenderNode):RenderNode {
		var owner = root.scopeOwner();
		return owner == null ? RenderNode.latest(root) : owner.currentRoot(root);
	}

	/**
	 * Builds `build` in the scope `key` names within the current one, so the ids and state of what it builds are its
	 * own.
	 */
	public function withScope<T>(key:Key, build:Void->T):T return withScopeUnder(scope, key, build);

	/** Claim a widget root inside its key, restoring the parent scope even if ID validation fails. */
	internal function keyedRootId(key:Key, localKey:String):WidgetId {
		var previous = scope;
		scope = previous.child(key);
		defer scope = previous;
		return rootId(localKey);
	}

	/** Build a keyed child inheriting its container's style. */
	internal function buildStyledChild(key:Key, parent:ComputedStyle, view:View):ViewRoot {
		var previous = styleParent;
		styleParent = parent;
		defer styleParent = previous;
		return buildKeyed(key, view);
	}

	/** Build a keyed child without allocating a closure to enter its scope. */
	internal function buildKeyed(key:Key, view:View):ViewRoot {
		var previous = scope;
		scope = previous.child(key);
		defer scope = previous;
		return view.build(this);
	}

	/** The scope widgets built now are keyed under; withScopeUnder keys a deeper subtree by it. */
	public function currentScope():KeyScope return scope;

	/**
	 * Builds `view` with `modifier` added to its root. A component's root belongs to its body, so callers place, flag or
	 * decorate it this way instead of editing what `build` returned: the modifier is applied after each body run.
	 */
	public function build(view:View, ?modifier:RootModifier):ViewRoot {
		if (view == null) throw new Exception("A view is required");
		if (modifier == null) return view.build(this);
		if (!(view is ScopedView)) {
			var node = view.build(this).node();
			// A plain view that returned a component's root unchanged, such as a wrapper: the component applies the
			// modifier after each body run, with its direct caller's.
			var owner = renderScopeAt(node);
			if (owner != null) {
				if (wasSubmitted(node)) recordPrior(node);
				owner.addModifier(modifier);
			} else modifier.apply(node);
			return node;
		}
		// A component's build mounts it before building anything else, which takes the modifier.
		pendingModifier = modifier;
		var node = view.build(this);
		if (pendingModifier != null) {
			pendingModifier = null;
			throw new Exception("A component's build must mount it with mountComponent");
		}
		return node;
	}

	var pendingModifier:Null<RootModifier> = null;

	/**
	 * Debug check that every caller left component roots to their bodies, passing a modifier instead of editing one. It runs
	 * with retention verification, or always when this is set (`UiDiagnostics.checkComponentRoots`).
	 */
	public var checkComponentRoots:Bool = false;

	@:allow(haxeon.ui.core.UiContext) function verifyComponentRoots():Void {
		for (owner in renderScopes) {
			if (owner.disposed || !owner.mounted) continue;
			var change = owner.callerChanges();
			var ownerRoot = owner.root;
			if (change != null && ownerRoot != null)
				throw new Exception('A caller changed the ${change} of component root ${stateStore.describe(ownerRoot.id)}; pass a RootModifier to BuildContext.build instead');
		}
	}

	/** Capture inherited values on the native owner, with no mount-path build closures or layout wrapper. */
	public function mountComponent(component:ScopedView):RenderNode {
		var key = component.scopeKey();
		var modifier = pendingModifier;
		pendingModifier = null;
		var previousScope = scope;
		scope = scope.child(new Key(key));
		defer scope = previousScope;
		// Widget IDs occupy the positive 31-bit namespace. Native owners use the
		// negative half, so a stateful body can use its own root ID independently.
		var identity = resolveId("scope");
		var rootId = pendingScopeRootId == null ? identity : pendingScopeRootId;
		pendingScopeRootId = null;
		var previous = mountedScopes.get(identity.value);
		if (previous != null && canReuseScope(previous, component, rootId)) {
			scopeBodiesKept++;
			// Equal inputs under an equal context build the same body: keep it, its subscriptions and the instance they
			// observe. Its handlers call the new description's callbacks through latestOf; the caller's modifier is swapped.
			stateStore.touchScope(previous.resourceId);
			previous.keep(component, scope, styleParent, scopedSheets);
			// The body's subtree keeps its IDs; the new modifier's children were claimed as the caller built them.
			var root = previous.root;
			if (root == null) throw new Exception("Reused render scope has no root");
			// Swapping the modifier edits a submitted root: announce it so the frame compares it with what was shown.
			if (previous.hasModifier() || modifier != null) recordPrior(root);
			previous.setModifier(null);
			root.detach();
			claimRetainedTree(root);
			previous.setModifier(modifier);
			return root;
		}
		if (previous != null && previous.pending)
			scopeBodiesStale++;
		else if (previous != null) {
			scopeBodiesRebuilt++;
			rebuiltByComponent.set(key, (rebuiltByComponent.get(key) ?? 0) + 1);
		}
		var resourceId = stateStore.beginScope();
		var owner = new RenderScope(resourceId, identity.value, this, component, scope, styleParent, scopedSheets);
		owner.parentScope = activeRenderScope;
		if (mountingFrameRoot) {
			mountingFrameRoot = false;
			frameRoot = owner;
		}
		addRenderScope(owner);
		try {
			owner.mount(rootId);
			stateStore.installScope(owner);
			mountedScopes.set(identity.value, owner);
			if (releasedKept.size() > 0) releasedKept.remove(identity.value);
			if (modifier != null) owner.setModifier(modifier);
		} catch (error:Exception) {
			owner.dispose();
			removeRenderScope(owner);
			// A failed description did not replace the mounted instance. Its distinct
			// lifetime ticket must still be touched before the frame's resource sweep.
			for (previous in renderScopes) if (!previous.disposed
				&& previous.mounted && previous.sameSlot(owner)) stateStore.touchScope(previous.resourceId);
			throw error;
		}
		var mountedRoot = owner.root;
		if (mountedRoot == null) throw new Exception("Mounted render scope has no root");
		mountedScopeRoots.set(mountedRoot.id.value, mountedRoot);
		frameMountedScopes.push(owner);
		return mountedRoot;
	}

	/** The latest mounted scope of each component identity, for keeping a body whose inputs are equal. */
	final mountedScopes:IntNodeMap<RenderScope> = new IntNodeMap(128);

	/**
	 * Since this context was made: the component bodies kept because their description equalled the last one, and those
	 * built again although a body was mounted (inputs or context differed). Their ratio is the retention value
	 * descriptions are measured by (ARCHITECTURE_NOTES.md, converting to value descriptions).
	 */
	public var scopeBodiesKept(default, null):Int = 0;

	/** Since this context was made: the component bodies built again although a body was mounted (see `scopeBodiesKept`). */
	public var scopeBodiesRebuilt(default, null):Int = 0;

	/** Bodies built again because something they read changed (the scope was pending): no description could keep them. */
	public var scopeBodiesStale(default, null):Int = 0;

	/** `scopeBodiesRebuilt` by scope key, which names a component's kind: which ones to convert to value descriptions next. */
	public final rebuiltByComponent:Map<String, Int> = [];

	/** Since this context was made: mounted component bodies run again on their own, because something they read changed. */
	public var scopeBodiesRerun(default, null):Int = 0;

	/** `scopeBodiesRerun` by scope key. */
	public final rerunByComponent:Map<String, Int> = [];

	/** Since this context was made: the render nodes built. Every body run builds its nodes afresh; a kept body builds none. */
	public var nodesCreated(default, null):Int = 0;

	/** `nodesCreated` by the scope key of the component whose body built them, with the components it mounted. */
	public final nodesByComponent:Map<String, Int> = [];

	function canReuseScope(previous:RenderScope, component:ScopedView, rootId:WidgetId):Bool {
		var root = previous.root;
		// A root this build already claimed is a second mount of one identity, which must be rejected, not kept.
		return !bypassRetention && !previous.disposed && !previous.pending && root != null && root.id.equals(rootId)
			&& (buildingRenderScope || !claimed.has(root.id.value))
			&& previous.builtStyleRevision == styleRevision && previous.builtWidth == viewportWidth
			&& previous.builtHeight == viewportHeight
			&& !StyleDiff.compare(previous.capturedParent, styleParent).changed
			&& (previous.capturedSheets == scopedSheets || StyleScope.same(previous.capturedSheets, scopedSheets))
			&& sameInputs(previous.latest, component);
	}

	/**
	 * Whether `next` describes what `previous` did: by value when both are `Equatable` (structs, whose `==` the compiler
	 * writes), else by the class component's `inputsEqual`.
	 */
	internal static function sameInputs(previous:View, next:ScopedView):Bool {
		if (isEquatable(previous) && isEquatable(next)) {
			var before:Equatable = cast previous, after:Equatable = cast next;
			return before == after;
		}
		return next.inputsEqual(previous);
	}

	static inline function isEquatable(view:View):Bool
		return view is Equatable;

	function addRenderScope(owner:RenderScope):Void {
		renderScopeIndex.set(owner.resourceId.rawValue, renderScopes.length);
		renderScopes.push(owner);
	}

	function removeRenderScope(owner:RenderScope):Void {
		var id = owner.resourceId.rawValue;
		var slot = renderScopeIndex.get(id);
		if (slot < 0) return;
		renderScopeIndex.remove(id);
		var lastIndex = renderScopes.length - 1;
		if (slot != lastIndex) {
			var moved = renderScopes[lastIndex];
			renderScopes[slot] = moved;
			renderScopeIndex.set(moved.resourceId.rawValue, slot);
		}
		renderScopes.pop();
	}

	@:allow(haxeon.ui.core.RenderScope) function forgetScope(owner:RenderScope):Void {
		if (mountedScopes.get(owner.identityId) == owner) mountedScopes.remove(owner.identityId);
		if (renderScopeIndex.get(owner.resourceId.rawValue) >= 0) disposedScopeQueue.push(owner);
	}

	/** The instance mounted for a root `mountComponent` returned: an equal description keeps the earlier one. */
	public function mountedComponent(root:RenderNode):Null<ScopedView> {
		var owner = root.scopeOwner();
		return owner == null ? null : owner.component;
	}

	/**
	 * For a struct component's body: the newest description of the component whose body is running, as handlers
	 * that outlive this run must read callbacks. A struct description is a new box each time it is a `View`, so it is found by
	 * the running scope, not by identity as `latestOf` finds a class instance.
	 */
	public function latestDescription<T:View>():Void->T {
		var current = activeRenderScope;
		if (current == null)
			throw new Exception("latestDescription is for a component's body");
		final owner:RenderScope = current;
		return () -> cast owner.latest;
	}

	/**
	 * For a component's body: the newest description of `component`, as handlers that outlive this run must read callbacks.
	 * A parent run with equal inputs keeps the body and only records its new description.
	 */
	public function latestOf<T:ScopedView>(component:T):Void->T {
		var current = activeRenderScope;
		if (current == null || current.component != component) return () -> component;
		final owner:RenderScope = current;
		return () -> cast owner.latest;
	}

	/** The active scope owning `component`, or null outside its component scope; lets internal widgets read `owner.latest` without an extra closure. */
	internal function activeScopeFor(component:ScopedView):Null<RenderScope> {
		var current = activeRenderScope;
		return current != null && current.component == component ? current : null;
	}

	@:allow(haxeon.ui.component.TrackedScope) function deferRootIdentity():Null<WidgetId> {
		var reserved = pendingScopeRootId;
		pendingScopeRootId = null;
		return reserved;
	}

	@:allow(haxeon.ui.component.TrackedScope) function restoreRootIdentity(id:Null<WidgetId>):Void pendingScopeRootId =
		id;

	/**
	 * Keeps what `owner`'s body built as priors before it runs again. A root `owner` forwards from a component inside it is
	 * that component's body, which answers for itself, so only the root is kept.
	 */
	@:allow(haxeon.ui.core.RenderScope) function beforeRenderScopeChange(owner:RenderScope, root:RenderNode):Void {
		var inner = renderScopeAt(root);
		if (inner == null || inner == owner) recordPriors(root, root, false);
		else if (wasSubmitted(root) && !patchPriors.exists(root.id.value)) patchPriors.set(root.id.value, root);
	}

	@:allow(haxeon.ui.core.RenderScope) function buildRenderScope(owner:RenderScope, rootId:WidgetId):RenderNode {
		var previousBuilding = buildingRenderScope;
		// A direct owner.refresh is an independent update too; its mounted IDs are claimed by
		// the enclosing retained tree, while an initial mount must still enforce duplicate IDs.
		if (owner == frameRoot) {
			// The root's run builds the whole tree, whose IDs it claims afresh.
			buildingRenderScope = false;
			claimed.clear();
			frameRootRan = true;
		} else if (owner.root != null) {
			buildingRenderScope = true;
			scopeBodiesRerun++;
			var key = owner.component.scopeKey();
			rerunByComponent.set(key, (rerunByComponent.get(key) ?? 0) + 1);
		}
		var marker = stateStore.beginUsage();
		var previous = activeRenderScope;
		var previousObserved = activeObserved;
		var previousScope = scope, previousParent = styleParent, previousSheets = scopedSheets;
		var previousRoot = pendingScopeRootId;
		var previousBuildId = activeBuildRootId, previousBuildingRoot = buildingRoot;
		// The frame's root reserves no ID: the view builds its root as it would anywhere.
		var reserved = owner == frameRoot ? null : rootId;
		pendingScopeRootId = reserved;
		activeBuildRootId = reserved;
		buildingRoot = null;
		var capture = previousObserved;
		var dependencyMark = capture.dependencyMarker();
		scope = owner.capturedScope;
		styleParent = owner.capturedParent;
		scopedSheets = owner.capturedSheets;
		activeObserved = capture;
		activeRenderScope = owner;
		var completed = false;
		defer {
			if (!completed) {
				// Failed bodies must keep the reads that can make the next attempt succeed.
				for (index in dependencyMark...capture.pendingCount()) owner.trackField(capture.pendingSourceAt(index),
					capture.pendingFieldBitAt(index));
				stateStore.finishUsage(marker);
			}
			capture.truncate(dependencyMark);
			activeObserved = previousObserved;
			activeRenderScope = previous;
			scope = previousScope;
			styleParent = previousParent;
			scopedSheets = previousSheets;
			pendingScopeRootId = previousRoot;
			activeBuildRootId = previousBuildId;
			buildingRoot = previousBuildingRoot;
			buildingRenderScope = previousBuilding;
		}
		var nodesBefore = nodesCreated;
		var result = readComponentBody(owner, capture);
		var key = owner.component.scopeKey();
		nodesByComponent.set(key, (nodesByComponent.get(key) ?? 0) + nodesCreated - nodesBefore);
		owner.builtStyleRevision = styleRevision;
		owner.builtWidth = viewportWidth;
		owner.builtHeight = viewportHeight;
		for (index in dependencyMark...capture.pendingCount()) owner.trackField(capture.pendingSourceAt(index),
			capture.pendingFieldBitAt(index));
		var ownedIds = stateStore.usageMarker() == marker ? null : stateStore.usedIdsSince(marker,
			stateStore.ownedStateIds(ResourceId.scope(owner.resourceId)));
		stateStore.setOwnedStates(ResourceId.scope(owner.resourceId), ownedIds);
		stateStore.finishUsage(marker);
		completed = true;
		if (ownedIds != null) stateStore.retain(ownedIds, false);
		return result;
	}

	/** Keep tracking cleanup local to the direct call, including a throwing body. */
	function readComponentBody(owner:RenderScope, capture:Dependencies):RenderNode {
		var component = owner.component;
		var state:Dynamic = isStateful(component) ? mountState(owner, cast component) : null;
		var frame = ReactiveRuntime.enterTracking(capture);
		defer ReactiveRuntime.leaveTracking(frame);
		if (state != null) {
			var stateful:Stateful<Dynamic> = cast component;
			return stateful.body(this, state).node();
		}
		var stateless:Component = cast component;
		return stateless.body(this).node();
	}

	static inline function isStateful(component:ScopedView):Bool
		return component is Stateful;

	/**
	 * The state of `owner`'s mount, for a `Stateful` component (ADR 0044): kept under the component's path, so a new render
	 * scope of the same mount finds it, and released by the sweep when the component is no longer placed. The first run of
	 * a mount creates it; the first run of each later scope brings it up to the new description.
	 */
	function mountState(owner:RenderScope, component:Stateful<Dynamic>):Dynamic {
		var id = resolveId(MountStateKey);
		if (!stateStore.contains(id)) {
			var created:Dynamic = ReactiveRuntime.withoutTracking(() -> component.createState(this));
			if (created == null) throw new Exception('${component.scopeKey()} created no state');
			stateStore.initialize(id, created);
			if (created is Disposable) {
				var disposable:Disposable = cast created;
				stateStore.onUnmount(id, disposable.dispose);
			} else
				stateStore.trackUnmount(id);
			return created;
		}
		stateStore.touch(id);
		var handle:State<Dynamic> = stateStore.handle(id);
		var state:Dynamic = handle.peek();
		if (owner.root == null) {
			// Untracked, but a write may only go to the state itself: it counts as made by this computation.
			var frame = ReactiveRuntime.enterTracking(DiscardedReads.instance);
			defer ReactiveRuntime.leaveTracking(frame);
			ReactiveRuntime.recordObservableCreation(state);
			component.updateState(state);
		}
		return state;
	}

	static inline final MountStateKey = "$mount-state";

	/**
	 * The state of type `type` of a mount whose root is `root`: components nested by returning each other's body share
	 * that root, and the innermost one whose state has the type answers. Null when there is none.
	 */
	internal function mountStateOf<T>(root:RenderNode, type:Class<T>):Null<T> {
		var owner = root.scopeOwner();
		while (owner != null && owner.root == root) {
			if (isStateful(owner.component)) {
				var keys = owner.capturedScope, path = keys.widgetPath(MountStateKey);
				var id = path.id ?? stateStore.resolveWidgetId(keys.localHash(MountStateKey), path);
				if (stateStore.contains(id)) {
					var handle:State<Dynamic> = stateStore.handle(id);
					var state:Dynamic = handle.peek();
					if (Std.isOfType(state, type)) return cast state;
				}
			}
			owner = owner.parentScope;
		}
		return null;
	}

	/** Resource liveness follows the current mounted tree, including bodies rerun outside a full build. */
	public function retainRenderScopeState(mounted:IntNodeMap<RenderNode>):Void {
		if (!stateStore.frameActive) return;
		for (owner in renderScopes) {
			var ownerRoot = owner.root;
			if (!owner.disposed && ownerRoot != null && mounted.get(ownerRoot.id.value) == ownerRoot)
				stateStore.touchScope(owner.resourceId);
		}
	}

	/**
	 * Whether a binding of a node in the tree under `root` has a changed read not yet applied: the frame settles it before
	 * publishing. A hidden node's binding waits for it to come back, so it does not count.
	 */
	internal function hasPendingBindings(root:RenderNode):Bool {
		var queue = pendingBindings;
		if (queue != null) for (binding in queue) if (binding.isPendingUnder(root)) return true;
		var reapply = reapplyBindings;
		if (reapply != null) for (binding in reapply) if (!binding.disposed && binding.needsReapply()) {
			var node = binding.boundNode();
			if (node != null && attachedToRoot(node, root)) return true;
		}
		return false;
	}

	@:allow(haxeon.ui.core.RenderScope)
	function scheduleScope(owner:RenderScope):Void {
		queueScope(owner);
		requestBindingFrame();
	}

	/** Queues `owner` to run at this frame's flush, without asking for another frame. */
	@:allow(haxeon.ui.core.RenderScope) function queueScope(owner:RenderScope):Void {
		if (!owner.queued) {
			owner.queued = true;
			pendingScopes.push(owner);
		}
	}

	/** A pending cached body waits for remount without requesting work while hidden. */
	public function hasPendingRenderScopes():Bool {
		for (owner in pendingScopes) if (owner.mounted && owner.pending) return true;
		return false;
	}

	// A refresh can invalidate itself or another queued owner. Keep its slot until
	// the entire pass settles, including when a body throws or is refreshed directly.
	function compactPendingScopes():Void {
		var kept = 0;
		for (owner in pendingScopes) {
			if (owner.pending) pendingScopes[kept++] = owner;
			else owner.queued = false;
		}
		pendingScopes.truncate(kept);
	}

	internal function flushRenderScopes(submittedRoot:Null<RenderNode>, deferUnmount:Bool = false):Void {
		var previous = buildingRenderScope;
		buildingRenderScope = true;
		defer buildingRenderScope = previous;
		if (pendingScopes.length > 0) {
			defer compactPendingScopes();
			var progressed = true;
			while (progressed) {
				progressed = false;
				var index = 0;
				while (index < pendingScopes.length) {
					var owner = pendingScopes[index++];
					if (!owner.pending || !owner.mounted) continue;
					if (stateStore.scopeOwner(owner.resourceId) != owner) {
						owner.dispose();
						progressed = true;
					} else if (owner.attached(liveTree(submittedRoot)) && !hasPendingScopeAncestor(owner)) {
						owner.refresh();
						progressed = true;
					}
				}
			}
		}
		if (deferUnmount) return;
		var top = liveTree(submittedRoot);
		var resolvedRoot = top == null ? null : currentRoot(top);
		var candidates = detachedScopeScratch;
		candidates.truncate(0);
		for (owner in renderScopes) {
			var ownerRoot = owner.root;
			if (!owner.disposed && owner.mounted
				&& (ownerRoot == null || !attachedToResolvedRoot(ownerRoot, resolvedRoot)))
				candidates.push(owner);
		}
		settleDetachedCandidates(candidates);
	}

	/**
	 * Settles render scopes detached by a patch-only frame using TreeDiff's removed and replaced nodes,
	 * avoiding an O(all mounted scopes) parent-pointer walk when only a small part of the tree changed.
	 */
	internal function settleDetachedScopes(mounted:IntNodeMap<RenderNode>, removed:Array<Int>,
			replaced:IntNodeMap<RenderNode>):Void {
		var candidates = detachedScopeScratch;
		candidates.truncate(0);
		if (removed.length > 0 && mountedScopeRoots.size() > 0) {
			for (id in removed) {
				var oldNode = mountedScopeRoots.get(id);
				if (oldNode != null && mounted.get(id) != oldNode) {
					mountedScopeRoots.remove(id);
					collectDetachedFromNode(oldNode, candidates);
				}
			}
		}
		if (replaced.size() > 0) {
			replaced.forEach((id, oldNode) -> {
				if (mounted.get(id) != oldNode) {
					if (mountedScopeRoots.get(id) == oldNode) mountedScopeRoots.remove(id);
					if (oldNode.scopeOwner() != null) collectDetachedFromNode(oldNode, candidates);
				}
			});
		}
		if (frameMountedScopes.length > 0) {
			for (owner in frameMountedScopes) {
				var ownerRoot = owner.root;
				if (!owner.disposed && owner.mounted
					&& (ownerRoot == null || mounted.get(ownerRoot.id.value) != ownerRoot)) {
					if (ownerRoot != null && mountedScopeRoots.get(ownerRoot.id.value) == ownerRoot)
						mountedScopeRoots.remove(ownerRoot.id.value);
					candidates.push(owner);
				}
			}
			frameMountedScopes.truncate(0);
		}
		settleDetachedCandidates(candidates);
	}

	function settleDetachedCandidates(candidates:Array<RenderScope>):Void {
		if (candidates.length == 0) return;
		// Pending ancestors can adopt cached children; sweep only after structure settles.
		if (stateStore.frameActive || buildFeedbackRequested) {
			for (owner in candidates) if (!owner.disposed && owner.mounted) owner.mounted = false;
			candidates.truncate(0);
			return;
		}
		// A detached scope a detached parent still owns goes once that parent is disposed, whatever their storage order.
		var disposed = true;
		while (disposed) {
			disposed = false;
			var detached = false;
			for (owner in candidates) if (!owner.disposed && owner.mounted) {
				detached = true;
				if (owner.retainedByParent()) continue;
				owner.dispose();
				disposed = true;
			}
			// Only detached scopes kept by a parent still need the unmount pass.
			if (!detached) {
				candidates.truncate(0);
				return;
			}
		}
		for (owner in candidates) if (!owner.disposed && owner.mounted) owner.mounted = false;
		candidates.truncate(0);
	}

	function collectDetachedFromNode(node:RenderNode, out:Array<RenderScope>):Void {
		var owner = node.scopeOwner();
		while (owner != null && owner.root == node) {
			if (!owner.disposed && owner.mounted) out.push(owner);
			owner = owner.parentScope;
		}
	}

	/** Remounting a scope can put a retained child earlier in storage; ancestors still run first. */
	function hasPendingScopeAncestor(owner:RenderScope):Bool {
		var ancestor = owner.parentScope;
		while (ancestor != null) {
			if (!ancestor.disposed && ancestor.mounted && ancestor.pending) return true;
			ancestor = ancestor.parentScope;
		}
		return false;
	}

	/** Removes already-disposed scopes from storage in O(disposed) without rescanning mounted scopes. */
	internal function pruneDisposedRenderScopes():Void {
		if (disposedScopeQueue.length > 0) {
			for (owner in disposedScopeQueue) removeRenderScope(owner);
			disposedScopeQueue.truncate(0);
		}
		if (pendingScopes.length > 0) compactPendingScopes();
	}

	/** Releases subscriptions when the owning state is no longer retained by mounted or cached bodies. */
	public function pruneRenderScopes(mounted:IntNodeMap<RenderNode>):Void {
		if (disposedScopeQueue.length > 0) disposedScopeQueue.truncate(0);
		var index = 0;
		while (index < renderScopes.length) {
			var owner = renderScopes[index];
			var ownerRoot = owner.root;
			var isMounted = ownerRoot != null && mounted.get(ownerRoot.id.value) == ownerRoot;
			owner.mounted = isMounted;
			if (ownerRoot != null) {
				if (isMounted) mountedScopeRoots.set(ownerRoot.id.value, ownerRoot);
				else if (mountedScopeRoots.get(ownerRoot.id.value) == ownerRoot)
					mountedScopeRoots.remove(ownerRoot.id.value);
			}
			if (!owner.disposed && stateStore.scopeOwner(owner.resourceId) == owner) {
				index++;
				continue;
			}
			owner.dispose();
			removeRenderScope(owner);
		}
		if (disposedScopeQueue.length > 0) disposedScopeQueue.truncate(0);
		if (pendingScopes.length > 0) compactPendingScopes();
	}

	// These are private snapshots. Public child lists stay with their original render nodes.
	final spareScopeChildren:Array<Array<RenderNode>> = [];

	@:allow(haxeon.ui.core.RenderScope)
	function acquireScopeChildren():Array<RenderNode> {
		var buffer = spareScopeChildren.pop();
		return buffer == null ? [] : buffer;
	}

	@:allow(haxeon.ui.core.RenderScope)
	function releaseScopeChildren(buffer:Array<RenderNode>):Void {
		if (spareScopeChildren.length >= 64 || buffer.length > 64) return;
		buffer.truncate(0);
		spareScopeChildren.push(buffer);
	}

	function clearRenderScopes():Void {
		frameRoot = null;
		for (owner in renderScopes) owner.dispose();
		renderScopes.truncate(0);
		renderScopeIndex.clear();
		disposedScopeQueue.truncate(0);
		frameMountedScopes.truncate(0);
		mountedScopeRoots.clear();
		detachedScopeScratch.truncate(0);
		pendingScopes.truncate(0);
		spareScopeChildren.truncate(0);
		mountedScopes.clear();
	}

	function adoptRenderScopes(node:RenderNode, parent:Null<RenderScope>):Void {
		var owner = node.scopeOwner();
		var replaced = false;
		if (owner != null && parent != null && (owner.disposed || owner.sameSlot(parent))) {
			node.setScopeOwner(parent);
			owner = parent;
			replaced = true;
		}
		if (owner != null && !owner.disposed && (owner.root == node || owner == parent)) {
			var outer = owner;
			var intact = !replaced && outer.mounted && outer.root == node && outer != parent;
			if (!outer.mounted) {
				outer.mounted = true;
				frameMountedScopes.push(outer);
			}
			if (owner == parent) {
				// The node is the adopting scope's own root: the scopes forwarding it are that scope's ancestors already.
				intact = false;
			} else {
				// Climb the scopes inside the adopting one that forward the node: the climb ends at the adopting scope, or at
				// the earlier scope of its slot, which it replaces; the scopes above either are outside it.
				while (outer.parentScope != null && outer.parentScope != parent && outer.parentScope.root == node) {
					var ancestor = outer.parentScope;
					if (parent != null && ancestor.sameSlot(parent)) {
						outer.parentScope = ancestor.parentScope;
						intact = false;
						break;
					}
					if (ancestor.disposed) {
						outer.parentScope = ancestor.parentScope;
						intact = false;
						continue;
					}
					outer = ancestor;
					if (!outer.mounted) {
						outer.mounted = true;
						frameMountedScopes.push(outer);
						intact = false;
					}
				}
				if (outer != parent) {
					if (outer.parentScope != parent) intact = false;
					outer.parentScope = parent;
				} else {
					intact = false;
				}
			}
			if (intact) return;
			if (owner.root == node) mountedScopeRoots.set(node.id.value, node);
			parent = owner;
		}
		for (child in node.children) if (child.mayContainScope) adoptRenderScopes(child, parent);
	}

	/**
		Builds under `base`'s child `key` rather than the current scope's, so a subtree placed anywhere below `base`
		keeps one identity, and its state, wherever it moves. Keys must be unique among the subtrees built under `base`.
	**/
	public function withScopeUnder<T>(base:KeyScope, key:Key, build:Void->T):T {
		if (base == null || key == null
			|| build == null) throw new Exception("A scoped build requires a scope, a key and a callback");
		var previous = scope;
		scope = base.child(key);
		defer scope = previous;
		return build();
	}

	/** The state the widget `id` keeps across builds, made with `initial` on its first build. */
	public function state<T>(id:WidgetId, initial:T):State<T> {
		stateStore.initialize(id, initial);
		return stateStore.handle(id);
	}

	/**
	 * The value a control shows under `key` of a value its caller gives as `given` and its user changes: the user's last
	 * choice, until the caller gives a different value (`AdoptedValue`). Reading it makes the build depend on its changes.
	 */
	public function adopted<T>(key:String, given:T):AdoptedValue<T> {
		var revision:State<Int> = state(id(key + ":revision"), 0);
		var held:AdoptedValue<T> = lazyState(id(key), () -> new AdoptedValue(given, revision)).value;
		held.adopt(given);
		return held;
	}

	/** Like `state`, but calls `create` only when the state is first initialized, so later builds allocate no discarded value. */
	public function lazyState<T>(id:WidgetId, create:Void->T):State<T> {
		if (stateStore.contains(id)) stateStore.touch(id);
		else stateStore.initialize(id, create());
		return stateStore.handle(id);
	}

	/** The read log of component bodies, the root's included: each takes its slice as its subscriptions. */
	final observed:Dependencies = new Dependencies(true);

	var activeObserved:Dependencies;

	/** Runs a build or getter as a read-only reactive tracking scope. */
	public function trackReads<T>(run:Void->T):T return ReactiveRuntime.withTracking(activeObserved, run);

	/** Marks the current dependency log for a retained subtree. */
	public function dependencyMarker():Int return activeObserved.dependencyMarker();

	/** Captures tracked reads since the marker into a reusable retained dependency record. */
	public function dependenciesSince(marker:Int, ?target:Dependencies):Dependencies {
		var result = target == null ? new Dependencies() : target;
		result.replaceSlice(activeObserved, marker);
		return result;
	}

	/** Records a reused subtree's reads again, so an enclosing cache depends on them too. */
	public function retainDependencies(dependencies:Dependencies):Void activeObserved.addAll(dependencies);

	/** Called as a frame starts: the log only links reads to the subtrees built in one frame. */
	public function resetObserved():Void observed.clear();

	/**
	 * Keeps the component whose scope key is `key`, built here in an earlier frame but not in this one, as a resource of
	 * the body building now: its state, and its body for when it is built here again with equal inputs. A view that shows
	 * one of several components keeps the others this way, and the body keeping one becomes its parent. After a live-edit
	 * release, which drops every scope, it keeps the state the component held. Returns the kept body's root, or null when
	 * there is none.
	 */
	public function keepAlive(key:String):Null<RenderNode> {
		var previousScope = scope;
		scope = scope.child(new Key(key));
		defer scope = previousScope;
		var identity = resolveId("scope").value;
		var owner = mountedScopes.get(identity);
		if (owner == null || owner.disposed) {
			var held = releasedKept.get(identity);
			if (held != null) for (id in held) stateStore.retainResource(id);
			return null;
		}
		stateStore.retainResource(ResourceId.scope(owner.resourceId));
		// The body keeping it is now its parent: the scope it was built in may be replaced by a new description.
		var keeper = activeRenderScope;
		if (keeper != null && keeper != owner) owner.parentScope = keeper;
		return owner.root;
	}

	/**
	 * What each component kept alive and not shown held as a live-edit release dropped its scope, by the component's
	 * identity: `keepAlive` keeps these states until the component is mounted again, which builds it afresh with them.
	 */
	final releasedKept:IntNodeMap<Array<ResourceId>> = new IntNodeMap(16);

	/** Claims the IDs of a kept render subtree, which was not built again. */
	function claimRetainedTree(root:RenderNode):Void {
		if (root == null) throw new Exception("A retained render subtree is required");
		if (root.mayContainScope) adoptRenderScopes(root, activeRenderScope);
		// Independent builds claim their completed tree when it returns to the enclosing build.
		if (buildingRenderScope) return;
		claimRetainedIds(root);
	}

	function claimRetainedIds(node:RenderNode):Void {
		if (!claimed.add(node.id.value)) throw new Exception('Duplicate retained widget ID ${node.id.value}');
		for (child in node.children) claimRetainedIds(child);
	}

	/** Opens an already initialized value without supplying an unused placeholder. */
	public function existingState<T>(id:WidgetId):State<T> {
		if (!stateStore.contains(id))
			throw new Exception('Widget state has not been initialized for ${stateStore.describe(id)}');
		stateStore.touch(id);
		return stateStore.handle(id);
	}

	/**
	 * Binds the style of `node`, which the body building now made, to `write` (ADR 0027): `write` gets the style the body
	 * gave it, writes the fields that follow live state (`style.value.background = ...`), and what it reads is its own. A
	 * change runs it alone, after the frame's structure settles, editing only `node`; the body is not run again. Each run
	 * starts again from the body's style. Structure, handlers, semantics and hit testing stay with the body.
	 */
	public function bindStyle(node:RenderNode, @:escaping write:BoundStyle->Void):Void {
		if (node == null || write == null) throw new Exception("A style binding needs a node and a function");
		var state:State<StyleBinding> = cast resourceStateRaw(id("style-binding:" + node.id.value),
			() -> (new StyleBinding(this):Dynamic),
			binding -> (cast binding:StyleBinding).dispose());
		state.value.bind(node, write);
	}

	/** Binds the accessibility label of `node` to `read`, updating it in place without rebuilding the component body. */
	public function bindSemanticsLabel(node:RenderNode, @:escaping read:Void->String):Void {
		if (node == null || read == null) throw new Exception("A semantics label binding needs a node and a getter");
		var state:State<SemanticsLabelBinding> = cast resourceStateRaw(id("label-binding:" + node.id.value),
			() -> (new SemanticsLabelBinding(this):Dynamic),
			binding -> (cast binding:SemanticsLabelBinding).dispose());
		state.value.bind(node, read);
	}

	/**
	 * The live text binding of the text keyed `key` in the current scope, made by its first build with `read` and released
	 * with its node: a per-node binding, which is not component state (ADR 0044).
	 */
	internal function liveTextBinding(key:String, @:escaping read:Void->String):LiveTextBinding {
		var state:State<LiveTextBinding> = cast resourceStateRaw(id("bound-text:" + key),
			() -> (new LiveTextBinding(read, this):Dynamic),
			binding -> (cast binding:LiveTextBinding).dispose());
		return state.value;
	}

	/** Lazily creates widget state that is released automatically when its widget unmounts (no disposer needed). */
	public function scopedState<T>(id:WidgetId, create:Void->T):State<T> {
		if (id == null || create == null) throw new Exception("Scoped state requires an ID and factory");
		if (!stateStore.contains(id)) {
			stateStore.initialize(id, create());
			stateStore.trackUnmount(id);
		} else stateStore.touch(id);
		return stateStore.handle(id);
	}

	/** Lazily creates resource-backed state and releases it when its widget unmounts. */
	public function resourceState<T>(id:WidgetId, create:Void->T, @:escaping dispose:T->Void):State<T> {
		if (id == null || create == null
			|| dispose == null) throw new Exception("Resource state requires an ID, factory, and disposer");
		return cast resourceStateRaw(id, () -> (create():Dynamic), value -> dispose(cast value));
	}

	function resourceStateRaw(id:WidgetId, create:Void->Dynamic, @:escaping dispose:Dynamic->Void):State<Dynamic> {
		if (!stateStore.contains(id)) {
			var value = create();
			stateStore.initialize(id, value);
			stateStore.onUnmount(id, () -> {
				dispose(value);
			});
		} else stateStore.touch(id);
		return stateStore.handle(id);
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/** Only announced editors need priors. A frame's input prior and its later geometry-feedback prior have separate lifetimes. */
private class RetainedEditCache {
	var prior:Null<RenderNode> = null;
	var spare:Null<RenderNode> = null;
	var owner:Null<RenderNode> = null;
	var epoch:Int = -1;

	public function new() {}

	public function capture(node:RenderNode, epoch:Int):RenderNode {
		if (this.epoch != epoch) {
			var previous = prior;
			prior = spare;
			spare = previous;
			this.epoch = epoch;
		} else if (owner != node && owner != null) {
			// Two instances with the same ID can be edited while a build replaces one; the first prior must stay intact.
			return node.snapshotForCompare();
		}
		owner = node;
		var result = node.snapshotForCompare(prior);
		prior = result;
		return result;
	}
}

/** The IDs a key-cache prune keeps: those mounted, with state, or held by a retained body. */
private class KeptWidgetIds implements haxeon.ui.core.Key.WidgetIdKeep {
	var mounted:Null<IntNodeMap<RenderNode>> = null;
	var states:Null<StateStore> = null;
	var retained:Null<IdSet> = null;

	public function new() {}

	/** Lets go of what the last prune read: the mounted nodes it was given are the tree a release lets go of. */
	public function clear():Void {
		mounted = null;
		states = null;
		retained = null;
	}

	public function mountedOrHeld(mounted:IntNodeMap<RenderNode>, states:StateStore):IdSet {
		this.mounted = mounted;
		this.states = states;
		var ids = @:privateAccess states.retainedWidgetIds(mounted);
		retained = ids;
		return ids;
	}

	public function keeps(id:Int):Bool {
		var mounted = this.mounted, states = this.states, retained = this.retained;
		return mounted != null
			&& (mounted.exists(id) || (states != null && states.containsValue(id))
			|| (retained != null && retained.has(id)));
	}
}
