package haxeon.ui.core;

import haxeon.ui.Length;
import haxeon.ui.LengthInsets;
import haxeon.ui.LengthUnit;
import haxeon.ui.core.Handler.HandlerPairs;

import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleType;
import haxeon.ui.style.StyleScope;
import haxeon.platform.window.Surface;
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
import std.io.Stdio;
import std.reactive.Derived;
import std.reactive.ReactiveRuntime;
import haxeon.ui.core.Command;
import haxeon.ui.core.Key;
import haxeon.ui.core.LiveTextBinding.LiveTextNode;
import haxeon.ui.core.NodeBinding;
import haxeon.ui.core.NodeBinding.BoundStyle;
import haxeon.ui.core.NodeBinding.SemanticsLabelBinding;
import haxeon.ui.core.NodeBinding.StyleBinding;
import haxeon.ui.core.ComponentScope;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.UiFrameMetrics.RenderCost;

/** Frame-local identity scopes backed by a persistent UiContext state store. */
class BuildContext {
	/** The state widgets keep between builds; `state` reads it for the widget being built. */
	internal final stateStore:StateStore;

	/** The fonts text is shaped with, or null before the host gives them. */
	public private(set) var fonts:Null<FontCollection>;
	internal private(set) var platformSurface:Null<Surface>;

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
	internal var onCommandsCreated:Null<(CommandRegistry) -> Void> = null;

	/** Application commands available to command-bound widgets. */
	public var commands:CommandRegistry {
		get {
			var registry = _commands;
			if (registry == null) {
				registry = CommandRegistry();
				_commands = registry;
				if (onCommandsCreated != null) onCommandsCreated(registry);
			}
			return registry;
		}
	}

	internal function attachCommands(registry:CommandRegistry):Void
		_commands = registry;

	/** Invocation context shared by command-bound widgets in this frame. */
	var _commandContextState:Null<CommandContextState> = null;

	var commandFlagEntries:Null<Array<{registry:CommandRegistry, id:String, value:Derived<Int>}>> = null;

	function ensureCommandContextState():CommandContextState {
		var state = _commandContextState;
		if (state == null) {
			state = CommandContextState();
			state.value = CommandContext();
			_commandContextState = state;
		}
		return state;
	}

	/** What commands act on now: the current document and selection. */
	public var commandContext:CommandContext {
		get return ensureCommandContextState().value;
	}

	/**
	 * Resolves a widget's computed style from the theme, the style sheet and its own style; a widget calls it while it
	 * builds.
	 */
	internal final styleResolver:StyleResolver;

	/** What styles can depend on: the viewport's size, the pointer in use, reduced motion and the like. */
	public final environment:StyleEnvironment;

	/** Control sizing for the active input mode, synced from `UiContext.density`. */
	public private(set) var density:Density = Density.Pointer;

	/** Optional diagnostic sink for named view builds: name, preparation, build, nodes. */
	public var buildProbe:Null<(String, Float, Float, Int) -> Void> = null;

	/** The theme widgets draw with: its colors, type scale and generated style rules. */
	public private(set) var theme:Theme;

	/** The application's style rules, applied over the theme's. */
	public private(set) var styleSheet:StyleSheet;

	/** Logical viewport dimensions for frame-local placement decisions. */
	public private(set) var viewportWidth:Float;

	/** The height of the viewport the UI is built for, in logical pixels. */
	public private(set) var viewportHeight:Float;

	internal var styleParent:Null<ComputedStyle>;

	/** The sheets scoped to what is being built, nearest first; null outside every scope. */
	var scopedSheets:Null<StyleScope> = null;

	/** The enclosing selection area scope, if any; null outside every `SelectionArea`. */
	internal var selectionScope:Null<SelectionScope> = null;

	/** Bumped when the theme, application sheet, or density changes, so swaps never reuse a fingerprint. */
	var styleEpoch:Int = 0;

	/* Reads the theme tokens the active sheets' rules refer to; it runs again, moving `tokenRuns`, when one changes. */
	var tokenWatch:Null<Derived<Int>> = null;
	var tokenWatchKey:Int = 0;
	var tokenRuns:Int = 0;

	var focusRequester:(NodeId) -> Bool;
	var deferredFocusRequester:(NodeId) -> Void;
	final claimed:IdSet;
	/* What a key-cache prune keeps, reused so a prune allocates nothing. */
	final idKeep:KeptNodeIds = KeptNodeIds();

	static inline final SCOPE_GROWTH_PRUNE = 256;
	/** How many IDs the key caches gain before a prune walks them, at least: a quarter of what the last prune kept. */
	internal static inline final ID_GROWTH_PRUNE = 256;

	// What pruneKeyCaches last kept, which growth is measured from.
	var prunedIdCount:Int;
	var prunedScopeEntries:Int;

	/** How many times pruneKeyCaches walked the caches, rather than finding nothing changed. */
	internal private(set) var keyCachePrunes:Int;

	var rootSlot:Slot;
	internal var slot:Slot;

	/**
	 * When false, every submit rebuilds the whole view instead of running only what changed. Tests turn it off to build a
	 * reference tree to compare the updated one against.
	 */
	internal var updateInPlace:Bool = true;

	/** While set, retained caches build their subtree afresh instead of reusing it; UiContext.verifyRetention sets it. */
	internal var bypassRetention:Bool = false;

	final patchPriors:IntNodeMap<RenderNode> = IntNodeMap(32);

	/** Borrowed for this submission; cached instances with equal IDs are not previous-frame nodes. */
	var submittedInstances:Null<IntNodeMap<RenderNode>>;

	final componentScopes:Array<ComponentScope> = [];
	final componentScopeIndex:IntIndex = IntIndex(64);
	final disposedScopeQueue:Array<ComponentScope> = [];
	final frameMountedScopes:Array<ComponentScope> = [];
	final mountedScopeRoots:IntNodeMap<RenderNode> = IntNodeMap(128);
	final detachedScopeScratch:Array<ComponentScope> = [];
	final pendingScopes:Array<ComponentScope> = [];
	var bindings:Null<Array<NodeBinding>>;
	var pendingBindings:Null<Array<NodeBinding>>;
	var reapplyBindings:Null<Array<NodeBinding>>;
	var buildingComponentScope:Bool = false;
	var activeComponentScope:Null<ComponentScope>;
	var pendingScopeRootId:Null<NodeId>;
	var activeBuildRootId:Null<NodeId>;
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
		if (stateStore == null) throw Exception("Build context requires a state store");
		this.stateStore = stateStore;
		activeObserved = observed;
		this.fonts = fonts;
		platformSurface = null;
		this.textInput = textInput ?? TextInputBridge();
		this.clipboard = clipboard ?? ClipboardService();
		this.gestures = gestures ?? GestureArena();
		this.animations = animations ?? AnimationScheduler();
		this.interactionStates = interactionStates ?? InteractionStateStore();
		this._commands = commands;
		this.styleResolver = StyleResolver(this.animations);
		this.environment = StyleEnvironment();
		this.theme = theme ?? Theme();
		this.styleSheet = styleSheet ?? StyleSheet("Application");
		styleParent = null;
		viewportWidth = 0.0;
		viewportHeight = 0.0;
		focusRequester = _ -> {
			return false;
		};
		deferredFocusRequester = _ -> {};
		claimed = IdSet();
		prunedIdCount = 0;
		prunedScopeEntries = 0;
		keyCachePrunes = 0;
		rootSlot = Slot.root();
		slot = rootSlot;
	}

	/** Updates the context passed to command-bound widgets. */
	internal function setCommandContext(context:Null<CommandContext>):Void ensureCommandContextState().value = context
		?? CommandContext();

	/** Command presentation changes only when its enabled or checked result changes. */
	public function commandFlags(registry:CommandRegistry, id:String):Int {
		var entries = commandFlagEntries;
		if (entries == null) {
			entries = [];
			commandFlagEntries = entries;
		}
		for (entry in entries) {
			if (entry.registry == registry && entry.id == id) return entry.value.value;
		}
		var contextState = ensureCommandContextState();
		var value = Derived(() -> {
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
	internal function setTheme(theme:Theme):Void {
		if (theme == null) throw Exception("Build context requires a theme");
		this.theme = theme;
		styleEpoch++;
	}

	/** Replaces the application stylesheet layered above the active theme. */
	internal function setStyleSheet(styleSheet:StyleSheet):Void {
		if (styleSheet == null) throw Exception("Build context requires a stylesheet");
		this.styleSheet = styleSheet;
		styleEpoch++;
	}

	/** Replaces the input density used by subsequently built widgets. */
	internal function setDensity(value:Density):Void {
		if (density == value) return;
		density = value;
		styleEpoch++;
	}

	/** Updates viewport-derived environment values for conditional style rules. */
	internal function setEnvironmentViewport(width:Float, height:Float):Void environment.setViewport(width, height);

	/** Computed inherited style supplied by the nearest composing parent. */
	public var inheritedStyle:Null<ComputedStyle> {
		get return styleParent;
	}

	/** Builds descendants with the given computed style as their inheritance source. */
	public function withStyleParent<T>(parent:Null<ComputedStyle>, build:() -> T):T {
		if (parent == null || build == null) throw Exception("A style parent and build callback are required");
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
	public function withStyleSheet<T>(sheet:StyleSheet, build:() -> T):T {
		if (sheet == null || build == null) throw Exception("A style sheet and build callback are required");
		var previous = scopedSheets;
		scopedSheets = StyleScope(sheet, previous, theme.tokens);
		defer scopedSheets = previous;
		return build();
	}

	/** Builds descendants under `scope` as their active selection area scope (or null to opt out). */
	internal function withSelectionScope<T>(scope:Null<SelectionScope>, build:() -> T):T {
		if (build == null) throw Exception("A build callback is required");
		var previous = selectionScope;
		selectionScope = scope;
		defer selectionScope = previous;
		return build();
	}

	/** Resolves one node against the current layers, under `parent` or else the inherited style. */
	public function resolveStyle(target:StyleTarget, local:Null<LayoutStyle>, ?localTextColor:haxeon.ui.Color,
			?parent:ComputedStyle):ComputedStyle {
		tokensRevision();
		return styleResolver.resolve(target, parent ?? inheritedOrRoot(), theme.styles, styleSheet,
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
			watch?.dispose();
			watch = Derived(readStyleTokens);
			tokenWatch = watch;
			tokenWatchKey = key;
		}
		watch.ensureCurrent();
		styleResolver.useTokens(theme.tokens, tokenRuns);
		return tokenRuns;
	}

	/** The size of a rem, in logical pixels: the theme's root size at the user's text size. */
	public function rootSize():Float
		return theme.tokens.rootFontSize * environment.textScale;

	/** `amount` rems in logical pixels, for a size that follows the user's text size. */
	public function rem(amount:Float):Float
		return amount * rootSize();

	/** `amount` ems in logical pixels: times the font size the widget being built inherits. */
	public function em(amount:Float):Float
		return amount * inheritedOrRoot().getNumber(StyleProperty.FontSize);

	/** `insets` in logical pixels, their ems counting the font size the widget being built inherits. */
	public function insets(insets:LengthInsets):Insets
		return insets.unit == LengthUnit.Px ? insets.insets : insets.pixels(em(1.0), rootSize());

	/** `length` in logical pixels, its ems counting the font size the widget being built inherits. */
	public function pixels(length:Length):Float
		return switch length.unit {
			case Px: length.amount;
			case Em: em(length.amount);
			case Rem: rem(length.amount);
		};

	function readStyleTokens():Int {
		var tokens = theme.tokens;
		// Every length in rems counts the root size, whether or not a rule names its token.
		var _ = tokens.rootFontSize;
		theme.styles.readTokens(tokens);
		styleSheet.readTokens(tokens);
		return ++tokenRuns;
	}

	/**
	 * A node of `kind` styled as `identity`: the one way a widget makes a styled node. Resolves its style
	 * (`resolveStyled`) and records the identity, the computed style and the states on it (`applyStyled`).
	 */
	public function styled(id:NodeId, kind:haxeon.ui.core.RenderNode.LayoutVisualKind, identity:StyleIdentity,
			?local:LayoutStyle, ?authored:StyleState, ?localTextColor:haxeon.ui.Color, inherit:Bool = true):RenderNode {
		var computed = resolveStyled(id, identity, local, authored, localTextColor, inherit);
		var node = createResolvedNodeFromBox(id, kind, computed.toNodeStyleBox());
		applyStyled(node, identity, computed, authored);
		return node;
	}

	/** Non-boxing internal equivalent of `styled` when the widget already holds a `LayoutStyle` by value. */
	internal function styledLocal(id:NodeId, kind:haxeon.ui.core.RenderNode.LayoutVisualKind, identity:StyleIdentity,
			local:LayoutStyle, authored:StyleState = StyleState.empty(), ?localTextColor:haxeon.ui.Color,
			inherit:Bool = true):RenderNode {
		// A box no rule styles takes its parent's computed style as is, or the root's; one not inheriting is resolved, so
		// its children still have a style parent.
		var parent = inherit ? inheritedOrRoot() : null;
		if (parent != null && kind == haxeon.ui.core.RenderNode.LayoutVisualKind.Box && localTextColor == null
			&& parent.getNumber(StyleProperty.BorderWidth) == 0.0
			&& parent.getColor(StyleProperty.ShadowColor).alpha == 0.0
			&& parent.getDecorationsReadOnly() == null
			&& !theme.styles.hasRulesForType(identity.type) && !styleSheet.hasRulesForType(identity.type)
			&& (scopedSheets == null || !scopedSheets.hasRulesForType(identity.type))) {
			var node = createResolvedNode(id, kind, haxeon.ui.NodeStyle.of(local));
			node.setStyleIdentity(identity);
			node.states = interactionStates.peek(id) | authored;
			node.computedStyle = parent;
			return node;
		}
		var computed = resolveStyledLocal(id, identity, local, authored, localTextColor, inherit);
		var node = createResolvedNodeFromBox(id, kind, computed.toNodeStyleBox());
		applyStyledFlags(node, identity, computed, authored);
		return node;
	}

	/**
	 * The style of the widget `id` as `identity`, with `local` over the rules. A local background takes precedence
	 * over background-only state rules, so changes to those states alone need no rebuild. `inherit` false resolves
	 * without the inherited style, as an indicator inside a control does.
	 */
	public function resolveStyled(id:NodeId, identity:StyleIdentity, ?local:LayoutStyle, ?authored:StyleState,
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
	public function resolveStyledUnder(parent:ComputedStyle, id:NodeId, identity:StyleIdentity, ?local:LayoutStyle,
			?authored:StyleState, ?localTextColor:haxeon.ui.Color):ComputedStyle {
		tokensRevision();
		return styleResolver.resolveIdentity(identity, styleStates(id, identity, authored, local), parent, theme.styles,
			styleSheet, local, environment, localTextColor, scopedSheets);
	}

	/**
	 * The style of a span of text that `identity` names, under its paragraph's style `parent` (ADR 0048), in `states`. A
	 * span has no local style, and no interaction states but those of a link's node (`spanStates`).
	 */
	internal function resolveSpan(parent:ComputedStyle, identity:StyleIdentity,
			states:StyleState = StyleState.empty()):ComputedStyle {
		tokensRevision();
		return styleResolver.resolveIdentity(identity, states, parent, theme.styles, styleSheet, null, environment,
			null,
			scopedSheets);
	}

	/**
	 * The states of the node `id` that rules for spans of `identity` select on, read tracked: a link's span takes its
	 * node's, and the paragraph is built again when they change, which changes only how the span paints.
	 */
	internal function spanStates(id:NodeId, identity:StyleIdentity):StyleState
		return selectedStates(id, identity, false);

	/** Non-boxing internal equivalent of `resolveStyled` when `local` and `authored` are known non-null. */
	internal function resolveStyledLocal(id:NodeId, identity:StyleIdentity, local:LayoutStyle,
			authored:StyleState = StyleState.empty(), ?localTextColor:haxeon.ui.Color,
			inherit:Bool = true):ComputedStyle {
		tokensRevision();
		return styleResolver.resolveIdentityLocal(identity, styleStatesLocal(id, identity, authored, local),
			inherit ? inheritedOrRoot() : null, theme.styles, styleSheet, local, environment, localTextColor,
			scopedSheets);
	}

	/** Non-boxing internal equivalent of `resolveStyled` when there is no local `LayoutStyle` or authored state. */
	internal function resolveStyledNoLocal(id:NodeId, identity:StyleIdentity,
			?localTextColor:haxeon.ui.Color):ComputedStyle {
		tokensRevision();
		return styleResolver.resolveIdentity(identity, selectedStates(id, identity, false),
			inheritedOrRoot(), theme.styles, styleSheet, null, environment, localTextColor, scopedSheets);
	}

	/** The states rules select on for the widget `id` as `identity`, plus its `authored` states. */
	function styleStates(id:NodeId, identity:StyleIdentity, ?authored:StyleState, ?local:LayoutStyle):StyleState {
		var states = selectedStates(id, identity, StyleRule.assignsBackground(local));
		return authored == null ? states : states | authored;
	}

	/** Non-boxing equivalent of `styleStates` when `local` and `authored` are known non-null. */
	internal function styleStatesLocal(id:NodeId, identity:StyleIdentity, authored:StyleState,
			local:LayoutStyle):StyleState {
		var ownsBackground = (local.assigned & std.Diff.bit(\LayoutStyle.background)) != 0;
		return selectedStates(id, identity, ownsBackground) | authored;
	}

	/** The states of `id` that rules for `identity` select on, in the theme's and application's sheets and the scoped ones. */
	function selectedStates(id:NodeId, identity:StyleIdentity, ownsBackground:Bool):StyleState {
		var dependencies = stateRules.dependencies(theme.styles, styleSheet, styleRevision, identity.type,
			identity.id, identity.classes, ownsBackground);
		var selected = stateRules.selected;
		var sheetScope = scopedSheets;
		while (sheetScope != null) {
			var index = sheetScope.sheet.stateIndex();
			dependencies |= index.dependencies(sheetScope.sheet, null, sheetScope.sheet.revision, identity.type,
				identity.id, identity.classes, ownsBackground);
			selected |= index.selected;
			sheetScope = sheetScope.outer;
		}
		return interactionStates.read(id, dependencies) & selected;
	}

	/**
	 * Records `identity`, `computed` and its states on `node`, a node the widget made itself: routing keeps the routed
	 * states (hovered, pressed, focused) current on it afterwards, and the `authored` ones are the widget's. A part of the
	 * control `statesOf` takes that control's states instead, as its rules select them (`statesFor`).
	 */
	public function applyStyled(node:RenderNode, identity:StyleIdentity, computed:ComputedStyle, ?authored:StyleState,
			?statesOf:NodeId):Void {
		node.setStyleIdentity(identity);
		var states = statesFor(node, identity, statesOf);
		node.states = authored == null ? states : states | authored;
		node.computedStyle = computed;
	}

	/** Non-boxing internal equivalent of `applyStyled` when `authored` is passed as a non-null `StyleState`. */
	internal function applyStyledFlags(node:RenderNode, identity:StyleIdentity, computed:ComputedStyle,
			authored:StyleState = StyleState.empty(), ?statesOf:NodeId):Void {
		node.setStyleIdentity(identity);
		node.states = statesFor(node, identity, statesOf) | authored;
		node.computedStyle = computed;
	}

	/**
	 * The interaction states `node` records. Its own are routed to it as they change, so they are read untracked. A
	 * part of a control (a check box's indicator) has none routed: it takes those of the control it belongs to that its
	 * rules select on, read tracked, so the part is built again when they change and never records one stale.
	 */
	function statesFor(node:RenderNode, identity:StyleIdentity, statesOf:Null<NodeId>):StyleState
		return statesOf == null ? interactionStates.peek(node.id) : selectedStates(statesOf, identity, false);

	final stateRules = StateRuleIndex();

	/** Revision fingerprint used to classify style work before the next submission. */
	public var styleRevision:Int {
		get {
			// Swapping the theme or application sheet bumps the epoch, so the fingerprint changes even when
			// the replacement has taken the same number of edits (light to dark) as the sheet it replaced.
			var result = styleEpoch * 1000003 + theme.styles.revision;
			result = result * 1000003 + styleSheet.revision * 1009 + environment.revision;
			return result * 1000003 + tokensRevision();
		}
	}

	/** Installs the UiContext focus route used by composite keyboard widgets. */
	internal function setFocusRequester(escaping requester:(NodeId) -> Bool):Void {
		if (requester == null) throw Exception("Build context requires a focus request route");
		focusRequester = requester;
	}

	/** Asks for keyboard focus to move to the widget `id`. Returns whether it did. */
	public function requestFocus(id:NodeId):Bool return id != null && focusRequester(id);

	/** Installs the focus route for targets revealed by the next layout. */
	internal function setDeferredFocusRequester(escaping requester:(NodeId) -> Void):Void {
		if (requester == null) throw Exception("Build context requires a deferred focus route");
		deferredFocusRequester = requester;
	}

	/** Focus a newly built or scrolled-into-view widget after geometry is resolved. */
	public function requestFocusAfterLayout(id:NodeId, ?label:String):Void {
		deferredFocusLabel = label;
		if (id != null) deferredFocusRequester(id);
	}

	/** The accessibility label given with the latest deferred focus request: a stand-in when the widget's id does not survive. */
	internal private(set) var deferredFocusLabel:Null<String>;

	/** Provides the font collection used by text-layout-backed widgets. */
	internal function setFonts(fonts:FontCollection):Void {
		if (fonts == null || fonts.isDisposed()) throw Exception("Build context requires a live font collection");
		this.fonts = fonts;
	}

	/** Provides the NativeKit surface used for IME and other platform services. */
	internal function setPlatformSurface(surface:Surface):Void {
		if (surface == null
			|| surface.isDisposed()) {
			throw Exception("Build context requires a live NativeKit surface");
		}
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
	internal function setViewport(width:Float, height:Float):Void {
		if (width <= 0.0 || height <= 0.0
			|| !finite(width)
			|| !finite(height)) {
			throw Exception("Build viewport dimensions must be positive and finite");
		}
		viewportWidth = width;
		viewportHeight = height;
	}

	/**
	 * Starts building a tree by hand, outside a `UiContext` frame: IDs are claimed afresh, and the store records the
	 * states the build uses, so `StateStore.endFrame` releases the others.
	 */
	@:allow(ComponentScopeTests)
	internal function beginFrame():Void {
		claimed.clear();
		slot = rootSlot;
		// What a frame builds outside any component body is one run of its own.
		bodyRun = ++bodyRuns;
		frameSerial++;
		stateStore.beginFrame();
	}

	/** The scope of the frame's root component (`frameRootNode`): null before the first frame and after a release. */
	var frameRoot:Null<ComponentScope> = null;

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
		var node = owner?.root;
		if (node == null) throw Exception("The frame's root component has no root");
		return node;
	}

	/** Whether the root ran in this frame (`frameRootNode`): every scope it left out is then settled, not only those the comparison names. */
	internal var frameRootRan:Bool = false;

	/** Set while `frameRootNode` mounts the root: the scope made next is the frame root's. */
	var mountingFrameRoot:Bool = false;

	@:allow(haxeon.ui.core.ComponentScope) inline function isFrameRoot(owner:ComponentScope):Bool return owner
		== frameRoot;

	/**
	 * The frame's tree, built from `root`, the root component: mounted on the first frame, then run again like any
	 * component, when what it read changed, or with `force`, as a new description of the root, a new style or viewport,
	 * or a reference build asks. That run is the frame's flush of its pending scopes.
	 */
	internal function frameRootNode(root:ScopedView, force:Bool):RenderNode {
		frameRootRan = false;
		buildSerial++;
		var owner = frameRoot;
		if (owner != null && !owner.disposed) {
			if (force) {
				// The slots and the IDs they cache are bounded together: each cached ID has its path in its slot.
				if (rootSlot.cachedEntries() >= 8192) {
					rootSlot = Slot.root();
					owner.keep(rootSlot.child(Key(root.kind().name)), null, null, null);
				}
				owner.forceRun();
			}
			var node = owner.root;
			if (node == null) throw Exception("The frame's root component has no root");
			return node;
		}
		claimed.clear();
		frameRootRan = true;
		if (rootSlot.cachedEntries() >= 8192) rootSlot = Slot.root();
		slot = rootSlot;
		mountingFrameRoot = true;
		defer mountingFrameRoot = false;
		return mountComponent(root);
	}

	var buildFeedbackRequested = false;
	var buildBeforeLayoutFeedbackRequested = false;
	final afterBuildCallbacks:Array<() -> Void> = [];

	/**
	 * Runs `callback` once this build is laid out, before the frame is published, outside any tracked read: for a view
	 * that brings its own state in line with what it just built, as a disabled control closes its stored popup. A write
	 * there rebuilds before publishing. Geometry callbacks (`RenderNode.onResolved`) only read.
	 */
	public function afterBuild(escaping callback:() -> Void):Void afterBuildCallbacks.push(callback);

	internal function runAfterBuild():Void {
		if (afterBuildCallbacks.length == 0) return;
		var callbacks = afterBuildCallbacks.copy();
		afterBuildCallbacks.truncate(0);
		for (callback in callbacks) ReactiveRuntime.withoutTracking(callback);
	}

	/**
	 * Which build of the current submit this is: 0 for the frame's first build, then one more for every feedback
	 * rebuild. Views that request feedback from geometry use it to settle within a bounded number of passes.
	 */
	internal private(set) var buildFeedbackPass:Int = 0;

	/**
	 * The number of the frame being built, one more each frame; its feedback passes share it. What a build attaches to
	 * a shared controller can tell by it a second mount in the same frame from a mount left from an earlier one.
	 */
	internal private(set) var frameSerial:Int = 0;

	/** Advances frame state at the start of one submit pass (`pass == 0` starts a new frame). */
	internal inline function beginSubmitPass(pass:Int):Void {
		buildFeedbackPass = pass;
		if (pass == 0) frameSerial++;
	}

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
	@:allow(SlotTests)
	internal function diagnosticKeyCounts():{ids:Int, paths:Int} return {
		ids: rootSlot.cachedIds(),
		paths: rootSlot.cachedEntries()
	};

	/** Bounded-run diagnostics for the style resolver's retained styles, targets and animations. */
	public function diagnosticStyleCounts():{styles:Int, targets:Int,
		animations:Int} return styleResolver.diagnosticCounts();

	/** Reports a measured subtree only when a diagnostic sink is installed. */
	public function reportBuild(name:String, preparationSeconds:Float, buildSeconds:Float, root:ViewRoot):Void {
		var probe = buildProbe;
		if (probe == null) return;
		var nodes = 0;
		root.node().walk(_ -> nodes++);
		probe(name, preparationSeconds, buildSeconds, nodes);
	}

	static final RootTarget = StyleTarget(ThemeRules.RootType);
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
		return parent ?? rootStyle();
	}

	/** Reserve the body's identity before any child builds or interaction/style reads. */
	public function rootId(localKey:String):NodeId {
		var reserved = pendingScopeRootId;
		if (reserved == null) return id(localKey);
		pendingScopeRootId = null;
		claimId(reserved, localKey);
		return reserved;
	}

	/** Interns a resolved `NodeStyle` into a shared immutable box (2-way set-associative) shared with `styleResolver`. */
	@:allow(haxeon.ui.core.RenderNode)
	inline function internNodeStyle(style:NodeStyle):haxeon.ui.core.RenderNode.NodeStyleBox
		return styleResolver.internNodeBox(style);

	inline function clearNodeStyleCache():Void {}

	static inline final MAX_SPARE_NODES = 1024;
	static inline final MAX_SPARE_SCOPE_ROOTS = 512;
	static inline final MAX_QUARANTINE_NODES = MAX_SPARE_NODES + MAX_SPARE_SCOPE_ROOTS;
	static inline final MAX_SPARE_TEXT_DATA = 512;
	static inline final MAX_SPARE_EXTRAS = 256;
	static inline final MAX_SPARE_CHILDREN = 512;
	static inline final MAX_SPARE_HANDLERS = 256;
	static inline final MAX_SPARE_HANDLER_ENTRIES = 512;

	final pendingSuperseded:Array<RenderNode> = [];
	final quarantineNodes:Array<RenderNode> = [];
	final spareNodes:Array<RenderNode> = [];
	final spareTextData:Array<haxeon.ui.core.RenderNode.RenderNodeTextData> = [];
	final spareExtras:Array<haxeon.ui.core.RenderNode.RenderNodeExtras> = [];
	final spareChildren:Array<Array<RenderNode>> = [];
	final spareHandlers:Array<Array<haxeon.ui.core.RenderNode.HandlerEntry>> = [];
	final spareHandlerEntries:Array<haxeon.ui.core.RenderNode.HandlerEntry> = [];
	var reclaimStamp:Int = 0;

	@:allow(haxeon.ui.core.RenderNode)
	function acquireTextData():haxeon.ui.core.RenderNode.RenderNodeTextData {
		if (!bypassRetention) {
			var reused = spareTextData.pop();
			if (reused != null) return reused;
		}
		return haxeon.ui.core.RenderNode.RenderNodeTextData();
	}

	@:allow(haxeon.ui.core.RenderNode)
	function releaseTextData(td:haxeon.ui.core.RenderNode.RenderNodeTextData):Void {
		td.reset();
		if (spareTextData.length < MAX_SPARE_TEXT_DATA) spareTextData.push(td);
	}

	@:allow(haxeon.ui.core.RenderNode)
	function acquireExtras():haxeon.ui.core.RenderNode.RenderNodeExtras {
		if (!bypassRetention) {
			var reused = spareExtras.pop();
			if (reused != null) return reused;
		}
		return haxeon.ui.core.RenderNode.RenderNodeExtras();
	}

	@:allow(haxeon.ui.core.RenderNode)
	function releaseExtras(ex:haxeon.ui.core.RenderNode.RenderNodeExtras):Void {
		ex.reset();
		if (spareExtras.length < MAX_SPARE_EXTRAS) spareExtras.push(ex);
	}

	@:allow(haxeon.ui.core.RenderNode)
	function acquireChildren():Array<RenderNode> {
		if (!bypassRetention) {
			var reused = spareChildren.pop();
			if (reused != null) return reused;
		}
		return [];
	}

	@:allow(haxeon.ui.core.RenderNode)
	function releaseChildren(list:Array<RenderNode>):Void {
		var len = list.length;
		list.truncate(0);
		if (len <= 64 && spareChildren.length < MAX_SPARE_CHILDREN) spareChildren.push(list);
	}

	@:allow(haxeon.ui.core.RenderNode)
	function acquireHandlers():Array<haxeon.ui.core.RenderNode.HandlerEntry> {
		if (!bypassRetention) {
			var reused = spareHandlers.pop();
			if (reused != null) return reused;
		}
		return [];
	}

	@:allow(haxeon.ui.core.RenderNode)
	function releaseHandlers(list:Array<haxeon.ui.core.RenderNode.HandlerEntry>):Void {
		var len = list.length;
		for (index in 0...len) {
			var entry = list[index];
			entry.clear();
			if (spareHandlerEntries.length < MAX_SPARE_HANDLER_ENTRIES) spareHandlerEntries.push(entry);
		}
		list.truncate(0);
		if (len <= 16 && spareHandlers.length < MAX_SPARE_HANDLERS) spareHandlers.push(list);
	}

	@:allow(haxeon.ui.core.RenderNode)
	function acquireHandlerEntry(kind:haxeon.ui.core.UiEvent.UiEventKind, phase:haxeon.ui.core.RenderNode.HandlerPhase,
			escaping handler:(haxeon.ui.core.UiEvent) -> Void,
			primaryClickAlso:Bool):haxeon.ui.core.RenderNode.HandlerEntry {
		if (!bypassRetention) {
			var reused = spareHandlerEntries.pop();
			if (reused != null) {
				reused.rebind(kind, phase, handler, primaryClickAlso);
				return reused;
			}
		}
		return haxeon.ui.core.RenderNode.HandlerEntry(kind, phase, handler, primaryClickAlso);
	}

	function clearNodePools():Void {
		pendingSuperseded.truncate(0);
		quarantineNodes.truncate(0);
		spareNodes.truncate(0);
		spareTextData.truncate(0);
		spareExtras.truncate(0);
		spareChildren.truncate(0);
		spareHandlers.truncate(0);
		spareHandlerEntries.truncate(0);
	}

	/** Stashes superseded nodes from an intermediate feedback or unpublished pass until the next commit. */
	@:allow(haxeon.ui.core.UiContext)
	function deferSuperseded(replaced:IntNodeMap<RenderNode>, removedNodes:Array<RenderNode>):Void {
		if (replaced.size() > 0) {
			replaced.forEach((_, node) -> {
				if (pendingSuperseded.length < MAX_QUARANTINE_NODES) pendingSuperseded.push(node);
			});
		}
		for (node in removedNodes) {
			if (pendingSuperseded.length >= MAX_QUARANTINE_NODES) break;
			pendingSuperseded.push(node);
		}
	}

	function stampProtectedSubtree(node:RenderNode, stamp:Int):Void {
		if (node.reclaimStamp == stamp) return;
		node.reclaimStamp = stamp;
		for (child in node.children) stampProtectedSubtree(child, stamp);
	}

	function stampLiveReferences(mounted:IntNodeMap<RenderNode>, root:Null<RenderNode>, keptRoot:Null<RenderNode>,
			inspectionNode:Null<RenderNode>, projectionRoot:Null<RenderNode>,
			projectionSemanticRoot:Null<RenderNode>):Int {
		var stamp = ++reclaimStamp;
		if (root != null) root.reclaimStamp = stamp;
		if (keptRoot != null) keptRoot.reclaimStamp = stamp;
		if (inspectionNode != null) inspectionNode.reclaimStamp = stamp;
		if (projectionRoot != null) projectionRoot.reclaimStamp = stamp;
		if (projectionSemanticRoot != null) projectionSemanticRoot.reclaimStamp = stamp;
		for (owner in componentScopes) {
			var ownerRoot = owner.root;
			if (!owner.disposed && ownerRoot != null
				&& (!owner.mounted || mounted.get(ownerRoot.nodeId) != ownerRoot)) {
				stampProtectedSubtree(ownerRoot, stamp);
			}
		}
		return stamp;
	}

	/**
	 * Records provably superseded nodes from a committed frame into a 1-frame quarantine without mutating them yet,
	 * so callers inspecting the prior frame's returned nodes immediately after `submit` still see them intact.
	 */
	@:allow(haxeon.ui.core.UiContext)
	function quarantineSuperseded(replaced:IntNodeMap<RenderNode>, removedNodes:Array<RenderNode>,
			mounted:IntNodeMap<RenderNode>, root:Null<RenderNode>, keptRoot:Null<RenderNode>,
			inspectionNode:Null<RenderNode>, projectionRoot:Null<RenderNode>,
			projectionSemanticRoot:Null<RenderNode>):Void {
		if (replaced.size() == 0 && removedNodes.length == 0 && pendingSuperseded.length == 0) return;
		var stamp = stampLiveReferences(mounted, root, keptRoot, inspectionNode, projectionRoot,
			projectionSemanticRoot);
		if (pendingSuperseded.length > 0) {
			for (node in pendingSuperseded) {
				if (quarantineNodes.length >= MAX_QUARANTINE_NODES) break;
				if (node.reclaimStamp != stamp && mounted.get(node.nodeId) != node && node.canRecycle()) {
					var kind = node.reuseKind();
					if (kind == 1 || kind == 2) {
						node.reclaimStamp = stamp;
						quarantineNodes.push(node);
					}
				}
			}
			pendingSuperseded.truncate(0);
		}
		if (replaced.size() > 0) {
			replaced.forEach((_, node) -> {
				if (quarantineNodes.length >= MAX_QUARANTINE_NODES) return;
				if (node.reclaimStamp != stamp && mounted.get(node.nodeId) != node && node.canRecycle()) {
					var kind = node.reuseKind();
					if (kind == 1 || kind == 2) {
						node.reclaimStamp = stamp;
						quarantineNodes.push(node);
					}
				}
			});
		}
		for (node in removedNodes) {
			if (quarantineNodes.length >= MAX_QUARANTINE_NODES) break;
			if (node.reclaimStamp != stamp && mounted.get(node.nodeId) != node && node.canRecycle()) {
				var kind = node.reuseKind();
				if (kind == 1 || kind == 2) {
					node.reclaimStamp = stamp;
					quarantineNodes.push(node);
				}
			}
		}
	}

	/**
	 * Wipes quarantined nodes from the preceding committed frame and moves them into the spare node pools before the
	 * next frame builds, dropping every child/handler/style reference cleanly.
	 */
	@:allow(haxeon.ui.core.UiContext)
	function drainQuarantine(mounted:IntNodeMap<RenderNode>, root:Null<RenderNode>, keptRoot:Null<RenderNode>,
			inspectionNode:Null<RenderNode>, projectionRoot:Null<RenderNode>,
			projectionSemanticRoot:Null<RenderNode>):Void {
		if (quarantineNodes.length == 0) return;
		var stamp = stampLiveReferences(mounted, root, keptRoot, inspectionNode, projectionRoot,
			projectionSemanticRoot);
		for (node in quarantineNodes) {
			if (node.reclaimStamp == stamp || mounted.get(node.nodeId) == node || !node.canRecycle()) continue;
			var kind = node.reuseKind();
			if (kind == 1) {
				if (spareNodes.length < MAX_SPARE_NODES) {
					node.resetForPool(this);
					spareNodes.push(node);
				}
			} else if (kind == 2) {
				var scopeRoot:ScopeRootNode = cast node;
				var owner = scopeRoot.scopeOwner();
				if (owner != null && !owner.disposed && owner.root != scopeRoot && owner.spareRoot == null) {
					scopeRoot.resetForPool(this);
					owner.spareRoot = scopeRoot;
				}
			}
		}
		quarantineNodes.truncate(0);
	}

	function acquireNode(id:NodeId, kind:haxeon.ui.core.RenderNode.LayoutVisualKind,
			box:haxeon.ui.NodeStyle.NodeStyleBox, owner:Null<ComponentScope>):RenderNode {
		if (owner != null) {
			if (!bypassRetention) {
				var reused = owner.spareRoot;
				if (reused != null && reused.nodeId == id.value) {
					owner.spareRoot = null;
					reused.reuseAsScopeRoot(id, kind, box, owner);
					return reused;
				}
			}
			var made = ScopeRootNode(id, kind, null, owner);
			made.setInitialStyleBox(box);
			made.markPoolable();
			return made;
		}
		if (!bypassRetention) {
			var reused = spareNodes.pop();
			if (reused != null) {
				reused.reuse(id, kind, box);
				return reused;
			}
		}
		var made = RenderNode(id, kind);
		made.setInitialStyleBox(box);
		made.markPoolable();
		return made;
	}

	/** Scope ownership is stored only on actual body roots, without an additional render/layout node. */
	public function createNode(id:NodeId,
			kind:haxeon.ui.core.RenderNode.LayoutVisualKind = haxeon.ui.core.RenderNode.LayoutVisualKind.Box,
			?style:LayoutStyle):RenderNode {
		var owner = rootOwner(id);
		var box = style != null ? internNodeStyle(haxeon.ui.NodeStyle.of(style))
			: haxeon.ui.NodeStyle.NodeStyleBox.Default;
		var node = acquireNode(id, kind, box, owner);
		created(node, owner);
		return node;
	}

	/** `createNode` with a style already resolved (`ComputedStyle.toNodeStyle`), which the node takes as it is. */
	public function createResolvedNode(id:NodeId, kind:haxeon.ui.core.RenderNode.LayoutVisualKind,
			style:NodeStyle):RenderNode {
		var owner = rootOwner(id);
		var node = acquireNode(id, kind, internNodeStyle(style), owner);
		created(node, owner);
		return node;
	}

	/** `createResolvedNode` reusing an already-interned `NodeStyleBox` (e.g. from `ComputedStyle.toNodeStyleBox`). */
	internal function createResolvedNodeFromBox(id:NodeId, kind:haxeon.ui.core.RenderNode.LayoutVisualKind,
			box:haxeon.ui.NodeStyle.NodeStyleBox):RenderNode {
		var owner = rootOwner(id);
		var node = acquireNode(id, kind, box, owner);
		created(node, owner);
		return node;
	}

	/** Live text roots keep the same ownership protocol without adding a field to ordinary text leaves. */
	internal function createLiveTextNodeFromBox(id:NodeId, box:haxeon.ui.NodeStyle.NodeStyleBox,
			value:String):LiveTextNode {
		var owner = rootOwner(id);
		var node:LiveTextNode = owner == null ? LiveTextNode(id, box, value) : ScopeTextRootNode(id, box,
			value,
			owner);
		created(node, owner);
		return node;
	}

	/**
	 * Records a node this build made. Routing keeps a node's routed states (hovered, pressed, focused) current, styled or
	 * not, so one built anew starts from them, as the one it replaces had them.
	 */
	function created(node:RenderNode, owner:Null<ComponentScope>):Void {
		nodesCreated++;
		if (owner != null) buildingRoot = node;
		node.builtBy = this;
		node.states = interactionStates.peek(node.id) & InteractionStateStore.Routed;
	}

	function rootOwner(id:NodeId):Null<ComponentScope> return (activeComponentScope != null
		&& activeBuildRootId != null && activeBuildRootId.equals(id)) ? activeComponentScope : null;

	@:allow(haxeon.ui.core.ComponentScope) function isBuildingRoot(node:RenderNode):Bool return buildingRoot == node;

	/**
	 * The id of the widget `localKey` names within the current slot, claimed for this build: two widgets of one slot
	 * cannot share a key.
	 */
	public function id(localKey:String):NodeId {
		var result = resolveId(localKey);
		claimId(result, localKey);
		return result;
	}

	function claimId(id:NodeId, localKey:String):Void {
		if (!buildingComponentScope && !claimed.add(id.value))
			throw Exception('Duplicate widget ID ${id.value}; existing=${stateStore.describe(id)} current=${slot.nodePath(localKey).toString()}');
	}

	/** Logical owner/resource identities need not introduce a render node or claim a retained body's root twice. */
	function resolveId(localKey:String):NodeId {
		// The slot keeps the ID its local key resolved to: a widget built again finds it by that key.
		var path = slot.nodePath(localKey);
		var id = path.id;
		if (id != null) {
			if (!stateStore.knowsPath(id)) stateStore.rememberPath(id, path);
			return id;
		}
		var resolved = stateStore.resolveNodeId(slot.localHash(localKey), path);
		slot.cacheNodeId(path, resolved);
		return resolved;
	}

	/** Pending run-once binding work asks the host for a frame without rebuilding its owner. */
	internal private(set) var bindingRequestRevision:Int = 0;

	internal var onBindingFrameRequested:Null<() -> Void>;

	var bindingFrameRequested:Bool = false;

	/** Every request for binding or component work, also those a frame already asked the host for. */
	internal private(set) var bindingRequests:Int = 0;

	internal var settlingStructure:Bool = false;

	/** Asks the host for a frame because bound state changed outside any build, as a `LiveText` does. */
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
	internal function componentScopeAt(node:RenderNode):Null<ComponentScope> {
		var owner = node.scopeOwner();
		return owner != null && owner.root == node && !owner.disposed ? owner : null;
	}

	/**
	 * Called with the root of each component body that ran again on its own, once it is in the tree. It builds outside the
	 * view, so a view wrapper that moves nodes after building (TooltipOverlayHost lifts tooltips) uses this to do the same for
	 * what it made.
	 */
	public var onPatched:Null<(RenderNode) -> Void> = null;

	@:allow(haxeon.ui.core.ComponentScope) function componentScopeRebuilt(root:RenderNode):Void {
		mountedScopeRoots.set(root.id.value, root);
		var owner = root.scopeOwner();
		while (owner != null && owner.root == root) {
			frameMountedScopes.push(owner);
			owner = owner.parentScope;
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

	@:allow(haxeon.ui.core.ComponentScope) @:allow(haxeon.ui.core.NodeBinding) @:allow(haxeon.ui
		.core.LiveTextBinding) @:allow(haxeon.ui.core.StyleBinding) @:allow(haxeon.ui
		.core.SemanticsLabelBinding) function attachedToRoot(node:RenderNode,
			submittedRoot:Null<RenderNode>):Bool {
		if (node == null || submittedRoot == null) return false;
		while (node.parent != null) node = node.parent;
		return node == currentRoot(submittedRoot);
	}

	@:allow(haxeon.ui.core.NodeBinding) @:allow(haxeon.ui.core.LiveTextBinding) @:allow(haxeon.ui
		.core.StyleBinding) @:allow(haxeon.ui
		.core.SemanticsLabelBinding) function registerBinding(binding:NodeBinding):Void {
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

	@:allow(haxeon.ui.core.NodeBinding) @:allow(haxeon.ui.core.LiveTextBinding) @:allow(haxeon.ui
		.core.StyleBinding) @:allow(haxeon.ui
		.core.SemanticsLabelBinding) function unregisterBinding(binding:NodeBinding):Void {
		var list = bindings;
		var index = binding.bindingSlot;
		if (list != null && index >= 0 && index < list.length && list[index] == binding) {
			var lastIndex = list.length - 1;
			if (index != lastIndex) {
				var moved = list[lastIndex];
				list[index] = moved;
				moved.bindingSlot = index;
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
	internal function flushBindings(root:RenderNode):Void {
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
		if (queue != null) {
			for (binding in queue) binding.retryAfterFailedFrame();
		}
	}

	/** Keeps the nodes of `node`'s subtree as priors for the frame comparison, except `root` itself when `skipRoot`. */
	@:allow(haxeon.ui.core.ComponentScope)
	inline function wasSubmitted(node:RenderNode):Bool return submittedInstances != null
		&& submittedInstances.get(node.id.value) == node;

	function recordPriors(node:RenderNode, root:RenderNode, skipRoot:Bool):Void {
		// A component's body inside answers for itself: kept, it is the same nodes; built again, new nodes the comparison
		// meets as new; changed by what it read, it records its own priors when it runs.
		if (node != root && componentScopeAt(node) != null) return;
		if ((node != root || !skipRoot) && wasSubmitted(node)
			&& !patchPriors.exists(node.id.value)) {
			patchPriors.set(node.id.value,
				node);
		}
		for (child in node.children) recordPriors(child, root, skipRoot);
	}

	/** Nodes of the submitted tree changed directly since it was submitted, with how each looked before; see recordPrior. */
	final retainedEdits:Array<RenderNode> = [];

	var retainedEditEpoch:Int = 0;
	var editAnnounceEpoch:Int = 0;
	final retainedEditCaches:IntNodeMap<RetainedEditCache> = IntNodeMap(32);
	final retainedEditCacheIds:Array<Int> = [];

	/** Start the lifetime of geometry feedback priors after event edits for this submission have been captured. */
	internal function beginLayoutSubmission(previousInstances:IntNodeMap<RenderNode>):Void {
		if (previousInstances == null)
			throw Exception("A layout submission requires its previous physical instances");
		submittedInstances = previousInstances;
		retainedEditEpoch++;
	}

	final retainedEditPriors:Array<RenderNode> = [];

	/** Bumped by each first edit of a node between frames; a different value from the submitted one means a frame is due. */
	internal private(set) var retainedEditRevision:Int = 0;

	/** Bumped by each request for a layout; a different value from the submitted one means a frame is due. */
	internal private(set) var layoutRequestRevision:Int = 0;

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
	@:allow(haxeon.ui.core.NodeBinding) @:allow(haxeon.ui.core.LiveTextBinding) @:allow(haxeon.ui
		.core.StyleBinding) @:allow(haxeon.ui.core.SemanticsLabelBinding) @:allow(haxeon.ui
		.core.ComponentScope) function recordPrior(node:RenderNode):Void {
		if (inGeometryCallbacks)
			throw Exception("A geometry callback changed a render node; change it while building, or in afterBuild");
		if (node.editRecordedEpoch == editAnnounceEpoch) return;
		node.editRecordedEpoch = editAnnounceEpoch;
		if (RenderCost.enabled) RenderCost.edits.push(node.styleType ?? "node");
		retainedEdits.push(node);
		retainedEditPriors.push(captureEditPrior(node, retainedEditEpoch));
		retainedEditRevision++;
	}

	/** Input normalization runs after fingerprint checks, but its prior still belongs to the pre-feedback phase. */
	internal function comparisonPrior(node:RenderNode):RenderNode return captureEditPrior(node, retainedEditEpoch - 1);

	function captureEditPrior(node:RenderNode, epoch:Int):RenderNode {
		var cache = retainedEditCaches.get(node.id.value);
		if (cache == null) {
			cache = RetainedEditCache();
			retainedEditCaches.set(node.id.value, cache);
			retainedEditCacheIds.push(node.id.value);
		}
		return cache.capture(node, epoch);
	}

	/** Whether the framework recorded `node`'s prior since the last frame (recordPrior). */
	@:allow(haxeon.ui.core.UiContext) function editAnnounced(node:RenderNode):Bool return node.editRecordedEpoch
		== editAnnounceEpoch;

	internal var hasRetainedEdits:Bool {
		inline get return retainedEdits.length > 0;
	}

	/** Hands the frame comparison the prior state of edited nodes still in the submitted tree, and forgets the rest. */
	internal function takeRetainedEdits(mounted:IntNodeMap<RenderNode>):Void {
		for (index in 0...retainedEdits.length) {
			var node = retainedEdits[index];
			if (mounted.get(node.id.value) == node && !patchPriors.exists(node.id.value)) {
				patchPriors.set(node.id.value,
					retainedEditPriors[index]);
			}
		}
		retainedEdits.truncate(0);
		retainedEditPriors.truncate(0);
		editAnnounceEpoch++;
	}

	/** The nodes component reruns and announced edits replaced this frame, by ID, so the frame comparison can see what changed. */
	internal function patchedPriors():IntNodeMap<RenderNode> return patchPriors;

	/**
	 * The nodes this frame touched besides the priors: those whose children changed, and live text a binding set. With
	 * the priors' IDs they are everything that can differ from the submitted tree (ADR 0011): a node that is new or
	 * moved entered through a parent whose children changed, and a node none of them reaches is as it was submitted.
	 */
	final frameTouched:Array<RenderNode> = [];

	var touchEpoch:Int = 0;

	internal function touch(node:RenderNode):Void {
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
	internal function pruneRetainedEdits(mounted:IntNodeMap<RenderNode>):Void {
		var cacheIndex = 0;
		while (cacheIndex < retainedEditCacheIds.length) {
			var id = retainedEditCacheIds[cacheIndex];
			var live = mounted.get(id);
			if (live != null) {
				retainedEditCaches.get(id)?.clearStaleOwner(live);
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
	internal function pruneKeyCaches(mounted:IntNodeMap<RenderNode>, force:Bool = false):Void {
		// Entries counted since the last prune of the tree: dropping paths lowers what that is measured from.
		var ids = rootSlot.cachedIds();
		var scopes = rootSlot.cachedEntries() - ids;
		if (scopes < prunedScopeEntries) prunedScopeEntries = scopes;
		if (ids < prunedIdCount) prunedIdCount = ids;
		var quarter = Math.trunc(prunedIdCount / 4);
		var allowance = quarter > ID_GROWTH_PRUNE ? quarter : ID_GROWTH_PRUNE;
		var scopeQuarter = Math.trunc(prunedScopeEntries / 4);
		var scopeAllowance = scopeQuarter > SCOPE_GROWTH_PRUNE ? scopeQuarter : SCOPE_GROWTH_PRUNE;
		var grown = ids - prunedIdCount;
		var scopesGrown = scopes - prunedScopeEntries;
		if (!force && grown < allowance && scopesGrown < scopeAllowance) return;
		keyCachePrunes++;
		var retained = idKeep.mountedOrHeld(mounted, stateStore);
		rootSlot.pruneIds(idKeep);
		idKeep.clear();
		stateStore.prunePathsWithRetained(mounted, retained);
		if (releasedKept.size() > 0) {
			var stale:Array<Int> = [];
			releasedKept.forEach((identity, held) -> {
				if (!stateStore.holdsAny(held)) stale.push(identity);
			});
			for (identity in stale) releasedKept.remove(identity);
		}
		prunedIdCount = rootSlot.cachedIds();
		prunedScopeEntries = rootSlot.cachedEntries() - prunedIdCount;
	}

	/** Drops the component bodies, which hold the build closures of the retained tree; the next frame builds afresh. */
	public function releaseRetained():Void {
		mountedScopes.forEach((identity, owner) -> {
			if (!owner.disposed && !owner.mounted) releasedKept.set(identity, stateStore.heldStates(owner.resourceId));
		});
		clearComponentScopes();
		clearCommandFlags();
		styleResolver.finishTransitions();
		styleResolver.clearInternCaches();
		retainedEditCaches.clear();
		retainedEditCacheIds.truncate(0);
		retainedEdits.truncate(0);
		retainedEditPriors.truncate(0);
		editAnnounceEpoch++;
		patchPriors.clear();
		clearNodeStyleCache();
		clearNodePools();
	}

	/** Releases the component bodies and edit priors when the owning UI context is disposed. */
	internal function dispose():Void {
		releasedKept.clear();
		clearComponentScopes();
		clearCommandFlags();
		styleResolver.finishTransitions();
		styleResolver.clearInternCaches();
		retainedEditCaches.clear();
		retainedEditCacheIds.truncate(0);
		patchPriors.clear();
		clearNodeStyleCache();
		clearNodePools();
	}

	/** A retained subtree whose root was rebuilt in place since the cache saw it must return the replacement, not the old node. */
	public function currentRoot(root:RenderNode):RenderNode {
		var owner = root.scopeOwner();
		return owner == null ? RenderNode.latest(root) : owner.currentRoot(root);
	}

	/** Runs `build` in the slot `key` of the slot building now: how a widget gives one of its parts ids of its own. */
	internal function withSlot<T>(key:Key, build:() -> T):T return withSlotAt(slot.child(key), build);

	/** Claim a widget root inside its key, restoring the parent slot even if ID validation fails. */
	internal function keyedRootId(key:Key, localKey:String):NodeId {
		var previous = slot;
		slot = previous.child(key);
		defer slot = previous;
		return rootId(localKey);
	}

	/** Build a keyed child inheriting its container's style. */
	internal function buildStyledChild(key:Key, parent:ComputedStyle, view:View):ViewRoot {
		var previous = styleParent;
		styleParent = parent;
		defer styleParent = previous;
		return buildKeyed(key, view);
	}

	/**
	 * Builds `view` in the slot `key` of the slot building now, with `modifier` added to its root as `build` adds it:
	 * how a body places two components of one kind, or two nodes of one local key, side by side.
	 */
	public function buildKeyed(key:Key, view:View, ?modifier:RootModifier):ViewRoot {
		var previous = slot;
		slot = previous.child(key);
		defer slot = previous;
		return build(view, modifier);
	}

	/** The slot building now: what views built now are placed under. */
	public function currentSlot():Slot return slot;

	/**
	 * Builds `view` with `modifier` added to its root. A component's root belongs to its body, so callers place, flag or
	 * decorate it this way instead of editing what `build` returned: the modifier is applied after each body run.
	 */
	public function build(view:View, ?modifier:RootModifier):ViewRoot {
		if (view == null) throw Exception("A view is required");
		if (view is ScopedView) {
			// A component is mounted from the view given: its own `build` would pass a struct description on in a new box.
			pendingModifier = modifier;
			return mountComponent(cast view);
		}
		if (modifier == null) return view.build(this);
		var node = view.build(this).node();
		// A plain view that returned a component's root unchanged, such as a wrapper: the outermost component it is the
		// root of below this body applies the modifier after each body run, with its direct caller's, as if it had been
		// given the modifier itself. An inner one would lose it when the outer one runs again and keeps it.
		var owner = componentScopeAt(node);
		while (owner != null) {
			var outer = owner.parentScope;
			if (outer == null || outer == activeComponentScope || outer.root != node || outer.disposed) break;
			owner = outer;
		}
		if (owner != null) {
			if (wasSubmitted(node)) recordPrior(node);
			owner.addModifier(modifier);
		} else {
			modifier.apply(node);
		}
		return node;
	}

	var pendingModifier:Null<RootModifier> = null;

	/**
	 * Debug check that every caller left component roots to their bodies, passing a modifier instead of editing one. It runs
	 * with retention verification, or always when this is set (`UiDiagnostics.checkComponentRoots`).
	 */
	internal var checkComponentRoots:Bool = false;
	internal var verifyRetention:Bool = false;

	@:allow(haxeon.ui.core.ComponentScope)
	internal var tracksScopeBoundaries:Bool {
		inline get return checkComponentRoots || verifyRetention;
	}

	@:allow(haxeon.ui.core.ComponentScope)
	function forgetMountedScopeRoot(node:RenderNode):Void {
		if (mountedScopeRoots.get(node.id.value) == node) mountedScopeRoots.remove(node.id.value);
	}

	@:allow(haxeon.ui.core.UiContext) function verifyComponentRoots():Void {
		for (owner in componentScopes) {
			if (owner.disposed || !owner.mounted) continue;
			var change = owner.callerChanges();
			var ownerRoot = owner.root;
			if (change != null && ownerRoot != null)
				throw Exception('A caller changed the ${change} of component root ${stateStore.describe(ownerRoot.id)}; pass a RootModifier to BuildContext.build instead');
		}
	}

	/** Capture inherited values on the native owner, with no mount-path build closures or layout wrapper. */
	public function mountComponent(component:ScopedView):RenderNode {
		var key = component.kind().name;
		var modifier = pendingModifier;
		pendingModifier = null;
		var previousScope = slot;
		slot = slot.child(Key(key));
		defer slot = previousScope;
		// Widget IDs occupy the positive 31-bit namespace. Native owners use the
		// negative half, so a stateful body can use its own root ID independently.
		var identity = resolveId("slot");
		var rootId = pendingScopeRootId ?? identity;
		pendingScopeRootId = null;
		var previous = mountedScopes.get(identity.value);
		if (previous != null && previous.placedRun == bodyRun)
			throw Exception('Two components of kind $key placed at ${stateStore.describe(identity)} in one build: give each a slot of its own');
		var blocker = previous == null ? null : keepBlocker(previous, component, rootId);
		if (previous != null && blocker == null) {
			if (explainRebuilds) explainKept(key, previous.component, component);
			previous.placedRun = bodyRun;
			scopeBodiesKept++;
			// Equal inputs under an equal context build the same body: keep it, its subscriptions and the instance they
			// observe, and the description that built it, whose handlers take the new description's callbacks (`Handler`).
			// The caller's modifier is swapped.
			stateStore.touchScope(previous.resourceId);
			handlerPairs.adopt(buildSerial, previous.identityId);
			previous.keep(slot, styleParent, scopedSheets, selectionScope);
			// The body's subtree keeps its IDs; the new modifier's children were claimed as the caller built them.
			var root = previous.root;
			if (root == null) throw Exception("Reused render slot has no root");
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
			if (explainRebuilds) explainRebuild(key, blocker ?? "inputs", previous.component, component);
		}
		if (previous != null && !previous.disposed && !previous.refreshing && !mountingFrameRoot) {
			stateStore.markScopeUsed(previous.resourceId);
			var remountedRoot:RenderNode;
			try {
				remountedRoot = previous.remount(rootId, component, slot, styleParent, scopedSheets,
					selectionScope, activeComponentScope, bodyRun, modifier);
			} catch (error:Exception) {
				stateStore.touchScope(previous.resourceId);
				throw error;
			}
			if (releasedKept.size() > 0) releasedKept.remove(identity.value);
			mountedScopeRoots.set(remountedRoot.id.value, remountedRoot);
			frameMountedScopes.push(previous);
			return remountedRoot;
		}
		var resourceId = stateStore.beginScope();
		var owner = ComponentScope(resourceId, identity.value, this, component, slot, styleParent, scopedSheets,
			selectionScope);
		owner.parentScope = activeComponentScope;
		owner.placedRun = bodyRun;
		if (mountingFrameRoot) {
			mountingFrameRoot = false;
			frameRoot = owner;
		}
		addComponentScope(owner);
		try {
			owner.mount(rootId);
			stateStore.installScope(owner);
			mountedScopes.set(identity.value, owner);
			if (releasedKept.size() > 0) releasedKept.remove(identity.value);
			if (modifier != null) owner.setModifier(modifier);
		} catch (error:Exception) {
			owner.dispose();
			removeComponentScope(owner);
			// A failed description did not replace the mounted instance. Its distinct
			// lifetime ticket must still be touched before the frame's resource sweep.
			for (scope in componentScopes) {
				if (!scope.disposed
					&& scope.mounted && scope.sameSlot(owner)) {
					stateStore.touchScope(scope.resourceId);
				}
			}
			throw error;
		}
		var mountedRoot = owner.root;
		if (mountedRoot == null) throw Exception("Mounted render slot has no root");
		mountedScopeRoots.set(mountedRoot.id.value, mountedRoot);
		frameMountedScopes.push(owner);
		return mountedRoot;
	}

	/** The latest mounted scope of each component identity, for keeping a body whose inputs are equal. */
	final mountedScopes:IntNodeMap<ComponentScope> = IntNodeMap(128);

	/**
	 * Since this context was made: the component bodies kept because their description equalled the last one, and those
	 * built again although a body was mounted (inputs or context differed). Their ratio is the retention value
	 * descriptions are measured by (ARCHITECTURE_NOTES.md, converting to value descriptions).
	 */
	public private(set) var scopeBodiesKept:Int = 0;

	/** Since this context was made: the component bodies built again although a body was mounted (see `scopeBodiesKept`). */
	public private(set) var scopeBodiesRebuilt:Int = 0;

	/** Bodies built again because something they read changed (the scope was pending): no description could keep them. */
	public private(set) var scopeBodiesStale:Int = 0;

	/** `scopeBodiesRebuilt` by component kind: which ones to convert to value descriptions next. */
	public final rebuiltByComponent:Map<String, Int> = [];

	/** The body run building now, and how many have started: a mount records the run that placed it. */
	var bodyRun = 0;

	var bodyRuns = 0;

	/** Since this context was made: mounted component bodies run again on their own, because something they read changed. */
	public private(set) var scopeBodiesRerun:Int = 0;

	/** `scopeBodiesRerun` by component kind. */
	public final rerunByComponent:Map<String, Int> = [];

	/** Since this context was made: the render nodes built. Every body run builds its nodes afresh; a kept body builds none. */
	public private(set) var nodesCreated:Int = 0;

	/** `nodesCreated` by the kind of the component whose body built them, with the components it mounted. */
	public final nodesByComponent:Map<String, Int> = [];

	/**
	 * Why `previous` cannot keep its body for `component`, or null when it can: the body is gone or stale, it was built
	 * under another context (theme, viewport, inherited style, scoped sheets), or the description differs (`inputs`).
	 */
	function keepBlocker(previous:ComponentScope, component:ScopedView, rootId:NodeId):Null<String> {
		var root = previous.root;
		if (bypassRetention) return "retention-off";
		if (previous.disposed || root == null) return "released";
		if (previous.pending) return "stale";
		if (!root.id.equals(rootId)) return "root-id";
		// A root this build already claimed is a second mount of one identity, which must be rejected, not kept.
		if (!buildingComponentScope && claimed.has(root.id.value)) return "claimed";
		if (previous.builtStyleRevision != styleRevision) return "style";
		if (previous.builtWidth != viewportWidth || previous.builtHeight != viewportHeight) return "viewport";
		if (StyleDiff.compare(previous.capturedParent, styleParent).changed) return "inherited-style";
		if (previous.capturedSheets != scopedSheets && !StyleScope.same(previous.capturedSheets, scopedSheets))
			return "style-sheets";
		if (previous.capturedSelectionScope != selectionScope) return "selection-scope";
		// The comparison pairs the handlers of the two descriptions; the caller has a kept body adopt them.
		if (!pairedInputs(previous.component, component)) return "inputs";
		if (!handlerPairs.consistent(buildSerial, previous.identityId)) {
			handlerPairs.clear();
			return "shared-handler";
		}
		return null;
	}

	/** The handler pairs the last keep comparison met (`keepBlocker`). */
	final handlerPairs = HandlerPairs();

	/** One more for each build of the tree, a frame's feedback builds included: the builds handlers are adopted in. */
	var buildSerial:Int = 0;

	/**
	 * Under it, each body built again although one was mounted says why (`unequalByComponent`), and each answer a
	 * description's equality gives is checked against its fields (`inputDisagreements`): `UiDiagnostics.explainRebuilds`.
	 */
	internal var explainRebuilds:Bool = false;

	/**
	 * Under `explainRebuilds`, `scopeBodiesRebuilt` by why: `kind.field`, the first field in which the description differs
	 * from the one that built the body; `kind:not-equatable` for a description with no equality; `kind:equal` when every
	 * field is equal although the description's equality said otherwise; `kind:cause` when the body could not be kept
	 * whatever its description (`keepBlocker`).
	 */
	public final unequalByComponent:Map<String, Int> = [];

	/**
	 * Under `explainRebuilds`, where a description's equality and its fields disagree: `kind.field`, a body kept although
	 * that field differs; `kind:equal`, a body built again although every field is equal. Each is printed when first seen.
	 * One is a field the equality forgot, or one it leaves out on purpose (ADR 0046, decision 1).
	 */
	public final inputDisagreements:Map<String, Int> = [];

	function explainRebuild(kind:String, blocker:String, before:View, after:ScopedView):Void {
		var comparable = before is Equatable && after is Equatable;
		var cause = if (blocker != "inputs") ':$blocker' else if (!comparable) ":not-equatable" else {
			#if haxeon_ui_explain_rebuilds
			var field = DescriptionFields.firstUnequal(before, after);
			if (field == null) {
				disagree('$kind:equal', '$kind built its body again although every field of its description is equal');
				":equal";
			} else {
				'.$field';
			}
			#else
			":inputs";
			#end
		}
		var key = kind + cause;
		unequalByComponent.set(key, (unequalByComponent.get(key) ?? 0) + 1);
	}

	function explainKept(kind:String, before:View, after:ScopedView):Void {
		#if haxeon_ui_explain_rebuilds
		var field = DescriptionFields.firstUnequal(before, after);
		if (field != null) {
			disagree('$kind.$field',
				'$kind kept its body although field $field of its description differs');
		}
		#end
	}

	#if haxeon_ui_explain_rebuilds
	function disagree(key:String, message:String):Void {
		var seen = inputDisagreements.get(key) ?? 0;
		inputDisagreements.set(key, seen + 1);
		if (seen == 0) _ = Stdio.stderr().writeText('explain-rebuilds: $message\n');
	}
	#end

	/** Whether `next` equals `previous`, recording the handlers the comparison pairs (`handlerPairs`); unequal, none. */
	function pairedInputs(previous:View, next:View):Bool {
		var outer = HandlerPairs.recording;
		handlerPairs.clear();
		HandlerPairs.recording = handlerPairs;
		try {
			var same = sameInputs(previous, next);
			HandlerPairs.recording = outer;
			if (!same) handlerPairs.clear();
			return same;
		} catch (error:Exception) {
			HandlerPairs.recording = outer;
			throw error;
		}
	}

	/**
	 * Whether `next`, a root submitted again, equals `previous`, the description that built the submitted tree. Equal,
	 * each handler of `previous` takes `next`'s callback, as a kept body's do (`keepBlocker`), and `previous` stays the
	 * root's description. The adoption is in no build (`HandlerCell.adoptedBuild` -1), so no build finds it inconsistent.
	 */
	internal function keepsRoot(previous:View, next:View):Bool {
		// The same description, an idle application's, has no other callbacks to take. A plain view that cannot be
		// compared may have been edited since.
		if (previous == next) return next is ScopedView || next is Equatable;
		if (!pairedInputs(previous, next)) return false;
		handlerPairs.adopt(-1, 0);
		return true;
	}

	internal static function sameInputs(previous:View, next:View):Bool {
		if (!(previous is Equatable) || !(next is Equatable))
			return false;
		var before:Equatable = cast previous, after:Equatable = cast next;
		return before == after;
	}

	function addComponentScope(owner:ComponentScope):Void {
		componentScopeIndex.set(owner.resourceId.rawValue, componentScopes.length);
		componentScopes.push(owner);
	}

	function removeComponentScope(owner:ComponentScope):Void {
		var id = owner.resourceId.rawValue;
		var index = componentScopeIndex.get(id);
		if (index < 0) return;
		componentScopeIndex.remove(id);
		var lastIndex = componentScopes.length - 1;
		if (index != lastIndex) {
			var moved = componentScopes[lastIndex];
			componentScopes[index] = moved;
			componentScopeIndex.set(moved.resourceId.rawValue, index);
		}
		componentScopes.pop();
	}

	@:allow(haxeon.ui.core.ComponentScope) function forgetScope(owner:ComponentScope):Void {
		if (mountedScopes.get(owner.identityId) == owner) mountedScopes.remove(owner.identityId);
		if (componentScopeIndex.get(owner.resourceId.rawValue) >= 0) disposedScopeQueue.push(owner);
	}

	/** The scope of the component whose body is running; for a component's body. */
	internal function runningScope():ComponentScope {
		var current = activeComponentScope;
		if (current == null)
			throw Exception("runningScope is for a component's body");
		return current;
	}

	internal function deferRootIdentity():Null<NodeId> {
		var reserved = pendingScopeRootId;
		pendingScopeRootId = null;
		return reserved;
	}

	internal function restoreRootIdentity(id:Null<NodeId>):Void pendingScopeRootId =
		id;

	/**
	 * Keeps what `owner`'s body built as priors before it runs again. A root `owner` forwards from a component inside it is
	 * that component's body, which answers for itself, so only the root is kept.
	 */
	@:allow(haxeon.ui.core.ComponentScope) function beforeComponentScopeChange(owner:ComponentScope,
			root:RenderNode):Void {
		var inner = componentScopeAt(root);
		if (inner == null || inner == owner) recordPriors(root, root, false);
		else if (wasSubmitted(root) && !patchPriors.exists(root.id.value)) patchPriors.set(root.id.value, root);
	}

	@:allow(haxeon.ui.core.ComponentScope) function buildComponentScope(owner:ComponentScope,
			rootId:NodeId, isMount:Bool = false):RenderNode {
		var previousBuilding = buildingComponentScope;
		// A direct owner.refresh is an independent update too; its mounted IDs are claimed by
		// the enclosing retained tree, while an initial mount or remount must still enforce duplicate IDs.
		if (owner == frameRoot) {
			// The root's run builds the whole tree, whose IDs it claims afresh.
			buildingComponentScope = false;
			claimed.clear();
			frameRootRan = true;
		} else if (!isMount && owner.root != null) {
			buildingComponentScope = true;
			scopeBodiesRerun++;
			var key = owner.component.kind().name;
			rerunByComponent.set(key, (rerunByComponent.get(key) ?? 0) + 1);
		}
		var previousRun = bodyRun;
		bodyRun = ++bodyRuns;
		var marker = stateStore.beginUsage();
		var previous = activeComponentScope;
		var previousObserved = activeObserved;
		var previousScope = slot, previousParent = styleParent, previousSheets = scopedSheets;
		var previousSelection = selectionScope;
		var previousRoot = pendingScopeRootId;
		var previousBuildId = activeBuildRootId, previousBuildingRoot = buildingRoot;
		// The frame's root reserves no ID: the view builds its root as it would anywhere.
		var reserved = owner == frameRoot ? null : rootId;
		pendingScopeRootId = reserved;
		activeBuildRootId = reserved;
		buildingRoot = null;
		var capture = previousObserved;
		var dependencyMark = capture.dependencyMarker();
		slot = owner.capturedSlot;
		styleParent = owner.capturedParent;
		scopedSheets = owner.capturedSheets;
		selectionScope = owner.capturedSelectionScope;
		activeObserved = capture;
		activeComponentScope = owner;
		var completed = false;
		defer {
			if (!completed) {
				// Failed bodies must keep the reads that can make the next attempt succeed.
				for (index in dependencyMark...capture.pendingCount()) {
					owner.trackField(capture.pendingSourceAt(index),
						capture.pendingFieldBitAt(index));
				}
				stateStore.finishUsage(marker);
			}
			capture.truncate(dependencyMark);
			activeObserved = previousObserved;
			activeComponentScope = previous;
			slot = previousScope;
			styleParent = previousParent;
			scopedSheets = previousSheets;
			selectionScope = previousSelection;
			pendingScopeRootId = previousRoot;
			activeBuildRootId = previousBuildId;
			buildingRoot = previousBuildingRoot;
			buildingComponentScope = previousBuilding;
			bodyRun = previousRun;
		}
		var nodesBefore = nodesCreated;
		var result = readComponentBody(owner, capture, isMount);
		var key = owner.component.kind().name;
		nodesByComponent.set(key, (nodesByComponent.get(key) ?? 0) + nodesCreated - nodesBefore);
		owner.builtStyleRevision = styleRevision;
		owner.builtWidth = viewportWidth;
		owner.builtHeight = viewportHeight;
		for (index in dependencyMark...capture.pendingCount()) {
			owner.trackField(capture.pendingSourceAt(index),
				capture.pendingFieldBitAt(index));
		}
		var ownedIds = stateStore.usageMarker() == marker ? null : stateStore.usedIdsSince(marker,
			stateStore.ownedStateIds(ResourceId.scope(owner.resourceId)));
		stateStore.setOwnedStates(ResourceId.scope(owner.resourceId), ownedIds);
		stateStore.finishUsage(marker);
		completed = true;
		if (ownedIds != null) stateStore.retain(ownedIds, false);
		return result;
	}

	/** Keep tracking cleanup local to the direct call, including a throwing body. */
	function readComponentBody(owner:ComponentScope, capture:Dependencies, isMount:Bool):RenderNode {
		var component = owner.component;
		if (isStateful(component)) {
			var stateful:Stateful<Any> = cast component;
			var state = mountState(owner, stateful, isMount);
			var frame = ReactiveRuntime.enterTracking(capture);
			defer ReactiveRuntime.leaveTracking(frame);
			return stateful.body(this, state).node();
		}
		var frame = ReactiveRuntime.enterTracking(capture);
		defer ReactiveRuntime.leaveTracking(frame);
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
	function mountState(owner:ComponentScope, component:Stateful<Any>, isMount:Bool):Any {
		var id = resolveId(MountStateKey);
		if (!stateStore.contains(id)) {
			var created:Any = ReactiveRuntime.withoutTracking(() -> component.createState(this));
			if (created == null) throw Exception('${component.kind().name} created no state');
			stateStore.initialize(id, created);
			if (created is Disposable) {
				var disposable:Disposable = cast created;
				stateStore.onUnmount(id, disposable.dispose);
			} else {
				stateStore.trackUnmount(id);
			}
			return created;
		}
		stateStore.touch(id);
		var state = stateStore.value(id);
		if (state == null) throw Exception('${component.kind().name} has no state');
		if (isMount || owner.root == null) {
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
				var keys = owner.capturedSlot, path = keys.nodePath(MountStateKey);
				var id = path.id ?? stateStore.resolveNodeId(keys.localHash(MountStateKey), path);
				if (stateStore.contains(id)) {
					var state = stateStore.value(id);
					if (state != null && type.isInstance(state)) return cast state;
				}
			}
			owner = owner.parentScope;
		}
		return null;
	}

	/** Resource liveness follows the current mounted tree, including bodies rerun outside a full build. */
	internal function retainComponentScopeState(mounted:IntNodeMap<RenderNode>):Void {
		if (!stateStore.frameActive) return;
		for (owner in componentScopes) {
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
		if (queue != null) {
			for (binding in queue) {
				if (binding.isPendingUnder(root)) return true;
			}
		}
		var reapply = reapplyBindings;
		if (reapply != null) {
			for (binding in reapply) {
				if (!binding.disposed && binding.needsReapply()) {
					var node = binding.boundNode();
					if (node != null && attachedToRoot(node, root)) return true;
				}
			}
		}
		return false;
	}

	@:allow(haxeon.ui.core.ComponentScope)
	function scheduleScope(owner:ComponentScope):Void {
		queueScope(owner);
		requestBindingFrame();
	}

	/** Queues `owner` to run at this frame's flush, without asking for another frame. */
	@:allow(haxeon.ui.core.ComponentScope) function queueScope(owner:ComponentScope):Void {
		if (!owner.queued) {
			owner.queued = true;
			pendingScopes.push(owner);
		}
	}

	/** A pending cached body waits for remount without requesting work while hidden. */
	internal function hasPendingComponentScopes():Bool {
		for (owner in pendingScopes) {
			if (owner.mounted && owner.pending) return true;
		}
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

	internal function flushComponentScopes(submittedRoot:Null<RenderNode>, deferUnmount:Bool = false):Void {
		var previous = buildingComponentScope;
		buildingComponentScope = true;
		defer buildingComponentScope = previous;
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
		for (owner in componentScopes) {
			var ownerRoot = owner.root;
			if (!owner.disposed && owner.mounted
				&& (ownerRoot == null || !attachedToResolvedRoot(ownerRoot, resolvedRoot))) {
				candidates.push(owner);
			}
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

	function settleDetachedCandidates(candidates:Array<ComponentScope>):Void {
		if (candidates.length == 0) return;
		// Pending ancestors can adopt cached children; sweep only after structure settles.
		if (stateStore.frameActive || buildFeedbackRequested) {
			for (owner in candidates) {
				if (!owner.disposed && owner.mounted) owner.mounted = false;
			}
			candidates.truncate(0);
			return;
		}
		// A detached scope a detached parent still owns goes once that parent is disposed, whatever their storage order.
		var disposed = true;
		while (disposed) {
			disposed = false;
			var detached = false;
			for (owner in candidates) {
				if (!owner.disposed && owner.mounted) {
					detached = true;
					if (owner.retainedByParent()) continue;
					owner.dispose();
					disposed = true;
				}
			}
			// Only detached scopes kept by a parent still need the unmount pass.
			if (!detached) {
				candidates.truncate(0);
				return;
			}
		}
		for (owner in candidates) {
			if (!owner.disposed && owner.mounted) owner.mounted = false;
		}
		candidates.truncate(0);
	}

	function collectDetachedFromNode(node:RenderNode, out:Array<ComponentScope>):Void {
		var owner = node.scopeOwner();
		while (owner != null && owner.root == node) {
			if (!owner.disposed && owner.mounted) out.push(owner);
			owner = owner.parentScope;
		}
	}

	/** Remounting a scope can put a retained child earlier in storage; ancestors still run first. */
	function hasPendingScopeAncestor(owner:ComponentScope):Bool {
		var ancestor = owner.parentScope;
		while (ancestor != null) {
			if (!ancestor.disposed && ancestor.mounted && ancestor.pending) return true;
			ancestor = ancestor.parentScope;
		}
		return false;
	}

	/** Removes already-disposed scopes from storage in O(disposed) without rescanning mounted scopes. */
	internal function pruneDisposedComponentScopes():Void {
		if (disposedScopeQueue.length > 0) {
			for (owner in disposedScopeQueue) removeComponentScope(owner);
			disposedScopeQueue.truncate(0);
		}
		if (pendingScopes.length > 0) compactPendingScopes();
	}

	/** Releases subscriptions when the owning state is no longer retained by mounted or cached bodies. */
	internal function pruneComponentScopes(mounted:IntNodeMap<RenderNode>):Void {
		if (disposedScopeQueue.length > 0) disposedScopeQueue.truncate(0);
		var index = 0;
		while (index < componentScopes.length) {
			var owner = componentScopes[index];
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
			removeComponentScope(owner);
		}
		if (disposedScopeQueue.length > 0) disposedScopeQueue.truncate(0);
		if (pendingScopes.length > 0) compactPendingScopes();
	}

	// These are private snapshots. Public child lists stay with their original render nodes.
	final spareScopeChildren:Array<Array<RenderNode>> = [];

	@:allow(haxeon.ui.core.ComponentScope)
	function acquireScopeChildren():Array<RenderNode> {
		var buffer = spareScopeChildren.pop();
		return buffer ?? [];
	}

	@:allow(haxeon.ui.core.ComponentScope)
	function releaseScopeChildren(buffer:Array<RenderNode>):Void {
		if (spareScopeChildren.length >= 64 || buffer.length > 64) return;
		buffer.truncate(0);
		spareScopeChildren.push(buffer);
	}

	function clearComponentScopes():Void {
		frameRoot = null;
		for (owner in componentScopes) owner.dispose();
		componentScopes.truncate(0);
		componentScopeIndex.clear();
		disposedScopeQueue.truncate(0);
		frameMountedScopes.truncate(0);
		mountedScopeRoots.clear();
		detachedScopeScratch.truncate(0);
		pendingScopes.truncate(0);
		spareScopeChildren.truncate(0);
		mountedScopes.clear();
	}

	function adoptComponentScopes(node:RenderNode, parent:Null<ComponentScope>):Void {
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
		for (child in node.children) {
			if (child.mayContainScope) adoptComponentScopes(child, parent);
		}
	}

	/**
	 * Runs `build` in `target`, taken from `currentSlot` by a body that built earlier, rather than in the slot building
	 * now: a subtree placed anywhere below that body keeps one identity, and its state, wherever it moves.
	 */
	internal function withSlotAt<T>(target:Slot, build:() -> T):T {
		var previous = slot;
		slot = target;
		defer slot = previous;
		return build();
	}

	/** The read log of component bodies, the root's included: each takes its slice as its subscriptions. */
	final observed:Dependencies = Dependencies(true);

	var activeObserved:Dependencies;

	/** Runs a build or getter as a read-only reactive tracking scope. */
	public function trackReads<T>(run:() -> T):T return ReactiveRuntime.withTracking(activeObserved, run);

	/** Marks the current dependency log for a retained subtree. */
	public function dependencyMarker():Int return activeObserved.dependencyMarker();

	/** Captures tracked reads since the marker into a reusable retained dependency record. */
	public function dependenciesSince(marker:Int, ?target:Dependencies):Dependencies {
		var result = target ?? Dependencies();
		result.replaceSlice(activeObserved, marker);
		return result;
	}

	/** Records a reused subtree's reads again, so an enclosing cache depends on them too. */
	public function retainDependencies(dependencies:Dependencies):Void activeObserved.addAll(dependencies);

	/** Called as a frame starts: the log only links reads to the subtrees built in one frame. */
	internal function resetObserved():Void observed.clear();

	/**
	 * Keeps the component of kind `kind`, built in this slot in an earlier frame but not in this one, as a resource of
	 * the body building now: its state, and its body for when it is built here again with equal inputs. A view that shows
	 * one of several components keeps the others this way, and the body keeping one becomes its parent. After a live-edit
	 * release, which drops every scope, it keeps the state the component held. Returns the kept body's root, or null when
	 * there is none.
	 */
	public function keepAlive(kind:StyleType):Null<RenderNode> {
		var previousScope = slot;
		slot = slot.child(Key(kind.name));
		defer slot = previousScope;
		var identity = resolveId("slot").value;
		var owner = mountedScopes.get(identity);
		if (owner == null || owner.disposed) {
			var held = releasedKept.get(identity);
			if (held != null) {
				for (id in held) stateStore.retainResource(id);
			}
			return null;
		}
		stateStore.retainResource(ResourceId.scope(owner.resourceId));
		// The body keeping it is now its parent: the scope it was built in may be replaced by a new description.
		var keeper = activeComponentScope;
		if (keeper != null && keeper != owner) owner.parentScope = keeper;
		return owner.root;
	}

	/** `keepAlive(kind)` in the key `key` of the key building now. */
	internal function keepAliveAt(key:Key, kind:StyleType):Null<RenderNode> {
		var previous = slot;
		slot = previous.child(key);
		defer slot = previous;
		return keepAlive(kind);
	}

	/**
	 * What each component kept alive and not shown held as a live-edit release dropped its scope, by the component's
	 * identity: `keepAlive` keeps these states until the component is mounted again, which builds it afresh with them.
	 */
	final releasedKept:IntNodeMap<Array<ResourceId>> = IntNodeMap(16);

	/** Claims the IDs of a kept render subtree, which was not built again. */
	function claimRetainedTree(root:RenderNode):Void {
		if (root == null) throw Exception("A retained render subtree is required");
		if (root.mayContainScope) adoptComponentScopes(root, activeComponentScope);
		// Independent builds claim their completed tree when it returns to the enclosing build.
		if (buildingComponentScope) return;
		claimRetainedIds(root);
	}

	function claimRetainedIds(node:RenderNode):Void {
		if (!claimed.add(node.id.value)) throw Exception('Duplicate retained widget ID ${node.id.value}');
		for (child in node.children) claimRetainedIds(child);
	}

	/**
	 * Binds the style of `root`, which the body building now made, to `write` (ADR 0027): `write` gets the style the body
	 * gave it, writes the fields that follow live state (`style.value.background = ...`), and what it reads is its own. A
	 * change runs it alone, after the frame's structure settles, editing only `root`; the body is not run again. Each run
	 * starts again from the body's style. Structure, handlers, semantics and hit testing stay with the body.
	 */
	public function bindStyle(root:ViewRoot, escaping write:(BoundStyle) -> Void):Void {
		var node = root.node();
		if (node == null || write == null) throw Exception("A style binding needs a node and a function");
		node.clearPoolable();
		var binding:StyleBinding = cast nodeBinding(id("style-binding:" + node.id.value),
			() -> StyleBinding(this));
		binding.bind(node, write);
	}

	/** Binds the accessibility label of `root` to `read`, updating it in place without rebuilding the component body. */
	public function bindSemanticsLabel(root:ViewRoot, escaping read:() -> String):Void {
		var node = root.node();
		if (node == null || read == null) throw Exception("A semantics label binding needs a node and a getter");
		node.clearPoolable();
		var binding:SemanticsLabelBinding = cast nodeBinding(id("label-binding:" + node.id.value),
			() -> SemanticsLabelBinding(this));
		binding.bind(node, read);
	}

	/**
	 * The live text binding of the text keyed `key` in the current slot, made by its first build with `read` and released
	 * with its node: a per-node binding, which is not component state (ADR 0044).
	 */
	internal function liveTextBinding(key:String, escaping read:() -> haxeon.ui.StyledText):LiveTextBinding {
		return cast nodeBinding(id("bound-text:" + key), () -> LiveTextBinding(read, this));
	}

	/**
	 * The per-node binding stored under `id`, made by `create` on its first build and disposed when no build touches it:
	 * the one primitive behind style, label and live-text bindings (ADR 0044).
	 */
	function nodeBinding(id:NodeId, create:() -> NodeBinding):NodeBinding {
		if (!stateStore.contains(id)) {
			var value = create();
			stateStore.initialize(id, value);
			stateStore.onUnmount(id, value.dispose);
		} else {
			stateStore.touch(id);
		}
		var stored = stateStore.value(id);
		if (stored == null) throw Exception('Node binding has not been initialized for ${stateStore.describe(id)}');
		return cast stored;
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

	public function clearStaleOwner(live:RenderNode):Void {
		if (owner != null && owner != live) owner = null;
	}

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
private class KeptNodeIds implements haxeon.ui.core.Key.NodeIdKeep {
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
		var ids = states.retainedNodeIds(mounted);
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

/** Opaque marker for an enclosing selection area scope propagated through `BuildContext` and `ComponentScope`. */
internal interface SelectionScope {}
