package haxeon.ui.core;

import nativekit.ffi.NativeKitUI;
import haxeon.ui.style.StyleState;
import std.reactive.ReactiveRuntime;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.Color;
import haxeon.ui.Paint;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle;
import nativekit.ffi.NativeKitTypes.WindowDecorationRegionKind;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.NodeStyle;
import haxeon.ui.Canvas;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.Point;
import haxeon.ui.Rect;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.semantics.Semantics;
import haxeon.platform.PlatformClock;
import haxeon.ui.core.Key;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.TreeDiff;
import haxeon.ui.core.UiEvent;

/** One Haxe-owned node joins visual layout, interaction, focus, and state identity. */
class RenderNode {
	// Conservative subtree hint. Detaching a scope can leave an extra branch to visit,
	// but attaching one must mark every ancestor, even on an already mounted tree.
	internal var mayContainScope:Bool = false;

	function includeScopesOf(child:RenderNode):Void {
		if (!child.mayContainScope) return;
		var node:Null<RenderNode> = this;
		while (node != null && !node.mayContainScope) {
			node.mayContainScope = true;
			node = node.parent;
		}
	}

	/** Ordinary nodes carry no owner field; only component body roots override this method. */
	internal function scopeOwner():Null<RenderScope> return null;
	/** A retained body root can acquire a new logical owner without allocating a replacement node. */
	internal function setScopeOwner(owner:RenderScope):Void throw "Only a reserved component root can own a render scope";

	/** The widget this node renders, which events and focus name it by. */
	public final id:WidgetId;

	/** The node in the layout tree: its size, position and children as layout sees them. */
	public final layout:LayoutNode;
	/** Shared and empty until the first `add`, so leaves allocate no array; change it only through `add`, `remove` and `replaceWith`. */
	public var children(default, null):Array<RenderNode>;
	static final NoChildren:Array<RenderNode> = [];

	/** The node this one is a child of; null for a root. */
	public var parent(default, null):Null<RenderNode>;

	/**
	 * Where layout placed the node in the last frame, or null before it has been laid out: its layout node's geometry,
	 * made when asked (ADR 0011, section 4). Assigning it pins a value instead, as a comparison prior keeps how its node
	 * was, or a test stands in for layout.
	 */
	public var resolved(get, set):Null<ResolvedLayoutItem>;
	var pinnedResolved:Null<ResolvedLayoutItem> = null;
	var resolvedPinned:Bool = false;

	function get_resolved():Null<ResolvedLayoutItem> return resolvedPinned ? pinnedResolved : layout.resolved;

	/** Whether layout placed the node and draws it. */
	public function isDrawn():Bool {
		if (!resolvedPinned) return layout.isDrawn();
		var geometry = pinnedResolved;
		return geometry != null && geometry.visible;
	}

	/** Its bounds in viewport coordinates under its transform, unclipped, read without making its resolved item. */
	public function viewportBounds():Rect {
		if (!resolvedPinned) return layout.viewportBounds();
		var geometry = pinnedResolved;
		return geometry == null ? new Rect(0.0, 0.0, 0.0, 0.0) : geometry.viewportBounds();
	}

	/** Its bounds in viewport coordinates within its clip, as laid out; empty when it is not. */
	public function clippedViewportBounds():Rect {
		if (!resolvedPinned) return layout.clippedViewportBounds();
		var geometry = pinnedResolved;
		return geometry == null ? new Rect(0.0, 0.0, 0.0, 0.0) : geometry.clippedViewportBounds();
	}

	function set_resolved(value:Null<ResolvedLayoutItem>):Null<ResolvedLayoutItem> {
		resolvedPinned = true;
		pinnedResolved = value;
		return value;
	}

	/** Whether the node can take keyboard focus. */
	public var focusable:Bool;

	/** Whether focus stays within the node's subtree, as in a modal dialog: Tab cycles inside it. */
	public var focusTrap:Bool;

	/** Whether the node's own bounds take pointer input, when `hitTestBehavior` is `Auto`; true by default. */
	public var hitTestSelf(default, set):Bool = true;

	/** Whether the node, its children, both or neither take pointer input. */
	public var hitTestBehavior(default, set):HitTestBehavior = HitTestBehavior.Auto;
	/** Controls GPU raster reuse for this node's custom paint. */
	public var cachePolicy:CachePolicy;
	/** Set by TreeDiffFrame.mark to the active mark stamp so touched-path checks avoid hash lookups. */
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var diffMarkedStamp:Int = 0;
	/** Committed tree topology recorded by TreeDiffFrame, avoiding a separate topology hash table. */
	static final NoChildIds:Array<Int> = [];
	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var topologyStamp:Int = 0;
	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var topologyParentId:Int = 0;
	@:allow(haxeon.ui.core.TreeDiff)
	@:allow(haxeon.ui.core.TreeDiffFrame)
	var topologyChildren:Array<Int> = NoChildIds;

	/** Whether the node takes input; a disabled node is skipped by focus and its styles select `Disabled`. */
	public var enabled:Bool;
	/** Generic pseudo-state flags maintained by the routed interaction system. */
	/** Interaction state (hover, press, focus) the widget saw when it built this node. */
	public var states(default, set):StyleState = StyleState.empty();
	/**
	 * Whether a widget recorded interaction state on this node: only then does its paint key take its hover, which custom
	 * paint reads as it paints.
	 */
	public var recordsInteraction(default, null):Bool = false;

	/** Invalidate a retained custom display list without changing geometry or text. */
	public function invalidatePaint():Void {
		paintKeyResolved = false;
		paintRevision++;
		invalidationFlags = UiDirtyFlag.NeedsPaint;
	}

	inline function set_states(value:StyleState):StyleState {
		if (states != value || !recordsInteraction) paintKeyResolved = false;
		recordsInteraction = true;
		return states = value;
	}

	/** Keeps the routed state on the node without claiming that a widget built from it: that is what `recordsInteraction` says. */
	@:allow(haxeon.ui.core.EventDispatcher) function routeStates(value:StyleState):Void {
		var recorded = recordsInteraction;
		states = value;
		recordsInteraction = recorded;
	}

	/** The widget type its style rules select on, such as "button"; set with `setStyleIdentity`. */
	public var styleType:Null<String>;

	/** The widget's key, which a style rule can select on. */
	public var styleKey:Null<String>;

	/** The widget's style id, which a style rule can select on with `#id`. */
	public var styleId:Null<String>;

	/** The style classes it carries, which rules select on with `.class`. */
	public var styleClasses:Array<String>;

	/** Further tags a style rule can select on. */
	public var styleTags:Array<String>;
	/** Optional command scope contributed by this node and its focused subtree. */
	public var commandScope:Null<String>;
	/** Focused input widgets may route selected commands before consuming their keys.
	 * The predicate receives the winning command ID, after scope and binding resolution.
	 * Other keys still reach the widget; modal focus traps suppress this routing.
	 */
	public var commandShortcutFilter:Null<String->Bool> = null;

	/** The style resolved for the node in this build, or null for an unstyled node. */
	public var computedStyle:Null<ComputedStyle>;

	/**
	 * Its place in the Tab order: 0 follows the tree order, a positive value comes first, in increasing order, and a
	 * negative one is left out.
	 */
	public var tabIndex:Int;
	/** Cursor intent used while this node is hovered or holds pointer capture. */
	public var cursor:Null<CursorShape>;
	/** Native hit-test behavior assigned to this node's resolved bounds. */
	public var windowDecoration:Null<WindowDecorationRegionKind>;
	/** Optional native cursor override for this node's window-chrome region. */
	public var windowDecorationCursor:Null<CursorShape>;

	/** What assistive technology is told about the node; null for a node with nothing to say. */
	public var semantics:Null<Semantics>;
	/** Revision of paint/text content consumed by retained scene caches; kept on the layout node, which publishes it. */
	public var contentRevision(get, set):Int;
	/** Display-list invalidation independent of native layout content. */
	public var paintRevision(default, null):Int;
	/** Revision of resolved bounds, transforms, clips, and paint order; kept on the layout node. */
	public var geometryRevision(get, set):Int;
	/** Revision of opacity/effects and other compositing inputs; kept on the layout node. */
	public var compositeRevision(get, set):Int;
	/** Categories raised while this node was compared with its prior frame. */
	public var invalidationFlags(default, null):UiDirtyFlag;
	/** Most nodes never take handlers, custom paint or decorations, so these are allocated on first use. */
	var handlers:Null<Array<HandlerEntry>>;
	var outsidePointerDownHandlers:Null<Array<UiEvent->Void>>;
	var resolvedHandlers:Null<Array<ResolvedLayoutItem->Void>>;
	var paintHandlers:Null<Array<Canvas->ResolvedLayoutItem->Void>>;
	var paintCacheKeys:Null<Array<Null<String>>>;
	var paintKey:Null<String>;
	var paintKeyResolved:Bool = false;
	var decorations:Null<Array<Decoration>>;
	var decorationCacheKeys:Null<Array<Null<String>>>;
	/** Shared by every node without classes or tags; never mutated. */
	static final NoStrings:Array<String> = [];

	/** A node for the widget `id`, drawn as `kind`, with `style` or the default layout style. */
	public function new(id:WidgetId,
			kind:LayoutVisualKind = LayoutVisualKind.Box,
			?style:LayoutStyle,
			?resolved:NodeStyle) {
		if (id == null) throw "Render nodes require a stable widget ID";
		this.id = id;
		layout = new LayoutNode(id.value, kind, style, resolved);
		children = NoChildren;
		parent = null;
		focusable = false;
		focusTrap = false;
		cachePolicy = CachePolicy.None;
		enabled = true;
		recordsInteraction = false;
		styleType = null;
		styleKey = null;
		styleId = null;
		styleClasses = NoStrings;
		styleTags = NoStrings;
		commandScope = null;
		computedStyle = null;
		tabIndex = 0;
		cursor = null;
		windowDecoration = null;
		windowDecorationCursor = null;
		semantics = null;
		paintRevision = 1;
		invalidationFlags = UiDirtyFlag.NeedsBuild
			| UiDirtyFlag.NeedsStyle | UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
			| UiDirtyFlag.NeedsPaint | UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsSemantics
			| UiDirtyFlag.NeedsHitGeometry;
		handlers = null;
		outsidePointerDownHandlers = null;
		resolvedHandlers = null;
		paintHandlers = null;
		paintCacheKeys = null;
		decorations = null;
		contentRevision = 1;
		geometryRevision = 1;
		compositeRevision = 1;
		decorationCacheKeys = null;
	}

	/** Records what its style rules select on; `BuildContext.styled` does this for a styled node. */
	public function setStyleIdentity(identity:haxeon.ui.style.StyleIdentity):RenderNode {
		styleType = identity.type;
		styleKey = identity.key;
		styleId = identity.id;
		styleClasses = identity.classes;
		styleTags = identity.tags;
		return this;
	}

	/**
	 * The build context that made this node, or that the frame comparison adopted it into; told when its children
	 * change, so a frame knows what it touched.
	 */
	@:allow(haxeon.ui.core.BuildContext) @:allow(haxeon.ui.core.TreeDiff) var builtBy:Null<BuildContext> = null;
	@:allow(haxeon.ui.core.BuildContext) var touchedEpoch:Int = -1;

	inline function childrenChanged():Void {
		var context = builtBy;
		if (context != null) context.touch(this);
	}

	/**
	 * Adds `root`, a node made here or the root a view's build returned, as the node's last child, and returns it. Throws
	 * when it already has a parent or contains this node.
	 */
	public function add(root:ViewRoot):RenderNode {
		var child = root.node();
		if (child == null
			|| child == this
			|| child.parent != null) throw "A render node must have one parent and cannot contain itself";
		var ancestor:Null<RenderNode> = this;
		while (ancestor != null) {
			if (ancestor == child) throw "Render tree contains a cycle";
			ancestor = ancestor.parent;
		}
		includeScopesOf(child);
		child.parent = this;
		if (children == NoChildren) children = [];
		children.push(child);
		layout.add(child.layout);
		childrenChanged();
		return child;
	}

	/** Inserts an unparented child at a stable slot in both render and layout trees. */
	public function insertChild(index:Int, child:RenderNode):RenderNode {
		if (index < 0 || index > children.length) throw "A child insertion requires a valid slot";
		if (child == null
			|| child == this
			|| child.parent != null) throw "A render node must have one parent and cannot contain itself";
		var ancestor:Null<RenderNode> = this;
		while (ancestor != null) {
			if (ancestor == child) throw "Render tree contains a cycle";
			ancestor = ancestor.parent;
		}
		if (children == NoChildren) children = [];
		children.insert(index, child);
		layout.insertChild(index, child.layout);
		includeScopesOf(child);
		child.parent = this;
		childrenChanged();
		return child;
	}

	/** Detaches this node from its current parent so a retained subtree can move. */
	public function detach():RenderNode {
		if (parent == null) return this;
		var previous = parent;
		if (previous.children != NoChildren) previous.children.remove(this);
		previous.layout.remove(layout);
		parent = null;
		previous.childrenChanged();
		return this;
	}

	/** The canonical instance for this identity, after replacement or reconciliation; caches and callbacks follow it. */
	public var replacedBy:Null<RenderNode> = null;

	/** This node's live instance. A callback may capture a build root and resolve it here when it runs. */
	public static function latest(node:RenderNode):RenderNode {
		var current = node;
		var next = current.replacedBy;
		while (next != null) {
			current = next;
			next = current.replacedBy;
		}
		return current;
	}

	/** Puts `next` where this node is in its parent, in the render tree and the layout tree, and detaches this node. */
	public function replaceWith(next:RenderNode):RenderNode {
		var owner = parent;
		if (owner == null) throw "Only a node with a parent can be replaced in place";
		owner.replaceChild(this, next);
		replacedBy = next;
		return next;
	}

	/** Replaces one child without redirecting references to the removed node. */
	public function replaceChild(previous:RenderNode, next:RenderNode):RenderNode {
		if (previous == null || previous.parent != this) throw "A replaced child must belong to this render node";
		if (next == null
			|| next == this || next.parent != null) throw "A replacement render node must be a fresh, unparented node";
		var ancestor:Null<RenderNode> = this;
		while (ancestor != null) {
			if (ancestor == next) throw "Render tree contains a cycle";
			ancestor = ancestor.parent;
		}
		var index = children.indexOf(previous);
		if (index < 0) throw "Render tree is inconsistent: node is missing from its parent";
		children[index] = next;
		layout.replaceChild(previous.layout, next.layout);
		includeScopesOf(next);
		next.parent = this;
		childrenChanged();
		previous.parent = null;
		return next;
	}

	static final fingerprintHash:KeyHash = new KeyHash();

	/**
	 * A hash of what this node shows and how it lays out, from what the frame comparison reads. A debug check compares it
	 * across frames to find changes to the submitted tree that nobody announced (UiContext.verifyRetentionEvery).
	 */
	public function fingerprint():Int {
		return fingerprintText(layout.text, semantics == null ? null : semantics.label);
	}

	/** Inputs before a leaf's explicitly owned live updates; other inputs remain fully checked. */
	public function submittedFingerprint():Int return fingerprint();

	function fingerprintText(text:Null<String>, label:Null<String>):Int {
		var hash = fingerprintHash.reset();
		hash.addInt(haxeon.Diff.fingerprint(layout.style)).addInt(layout.visualKind.rawValue).addString(text)
			.addInt(layout.measureVersion).addBool(hitTestSelf).addBool(focusable).addBool(enabled).addString(label);
		var color = layout.textColor;
		if (color != null) hash.addInt(haxeon.Hashing.hash(color));
		hash.addInt(children.length);
		return hash.a ^ (hash.b * 31);
	}

	/**
	 * A detached copy of what the frame comparison reads from this node (style, layout inputs, hit testing, semantics, revisions,
	 * parent and child order), taken before the node is changed in place so the change is still seen as one.
	 */
	public function snapshotForCompare(?reuse:RenderNode):RenderNode {
		var prior:RenderNode = reuse != null && reuse.layout != layout ? reuse : new RenderNode(id, layout.visualKind);
		prior.layout.style = layout.storedStyle;
		prior.layout.visualKind = layout.visualKind;
		prior.computedStyle = computedStyle;
		prior.states = states;
		prior.layout.text = layout.text;
		prior.layout.truncation = layout.truncation;
		prior.layout.textColor = layout.textColor;
		prior.layout.measureVersion = layout.measureVersion;
		prior.layout.intrinsicContent = layout.intrinsicContent;
		prior.layout.anchor = layout.anchor;
		prior.layout.scroll = layout.scroll;
		prior.layout.placer = layout.placer;
		layout.copyTextStylesTo(prior.layout);
		prior.parent = parent;
		if (children.length == 0) {
			if (prior.children != NoChildren) prior.children.truncate(0);
		} else {
			if (prior.children == NoChildren) prior.children = [];
			var kept = prior.children;
			kept.truncate(children.length);
			for (index in 0...children.length)
				if (index < kept.length) kept[index] = children[index];
			else kept.push(children[index]);
		}
		prior.contentRevision = contentRevision;
		prior.paintRevision = paintRevision;
		prior.geometryRevision = geometryRevision;
		prior.compositeRevision = compositeRevision;
		prior.hitTestSelf = hitTestSelf;
		prior.hitTestBehavior = hitTestBehavior;
		prior.semantics = semantics;
		prior.enabled = enabled;
		prior.focusable = focusable;
		prior.focusTrap = focusTrap;
		prior.tabIndex = tabIndex;
		prior.resolved = resolved;
		return prior;
	}

	/** Converts a point in this node's local space into viewport/global space. */
	public function localToGlobal(point:Point):Point return requireResolved().localToViewport(point);

	/** Converts a viewport/global point into this node's local space. */
	public function globalToLocal(point:Point):Point return requireResolved().viewportToLocal(point);

	/** Converts a point from this node's local space into another node's local space. */
	public function localToNode(point:Point, other:RenderNode):Point {
		if (other == null) throw "Coordinate conversion requires another render node";
		return other.globalToLocal(localToGlobal(point));
	}

	/** The node's bounds in its own coordinates. Throws before layout. */
	public function localBounds():Rect return requireResolved().localBounds();

	/** The node's bounds in viewport coordinates. Throws before layout. */
	public function globalBounds():Rect return requireResolved().viewportBounds();

	/**
	 * Whether `point`, in viewport coordinates, falls on the node, its clipping and shape included. Throws before
	 * layout.
	 */
	public function containsGlobalPoint(point:Point):Bool {
		if (point == null) throw "Global points cannot be null";
		return requireResolved().hitTest(point.x, point.y);
	}

	/** Copies resolved typography onto this node's concrete layout payload. */
	public function applyTextStyle(style:ResolvedTextStyle):RenderNode {
		if (style == null) throw "Render text styles cannot be null";
		return applyTextComponents(style.textStyle, style.paragraphStyle, style.textColor);
	}

	/** Copy complete typography without constructing a temporary ResolvedTextStyle. */
	@:allow(haxeon.ui.widgets.text.Text) @:allow(haxeon.ui.widgets.text
		.TextField) function applyTextComponents(text:TextStyle,
			paragraph:ParagraphStyle,
			color:Color):RenderNode {
		layout.textColor = color;
		layout.textStyle = text;
		layout.paragraphStyle = paragraph;
		return this;
	}

	/** Capture listeners run before target delivery. Non-bubbling focus events still capture root to target;
	 * a target's default listener runs once, and an ancestor's default listener does not run for them. */
	public function on(kind:String, @:escaping handler:UiEvent->Void,
			phase:UiEventPhase = UiEventPhase.Bubble):RenderNode {
		return addHandler(kind, handler, deliveryPhase(phase));
	}

	/** A target-only bubble listener keeps its normal order after target-phase listeners. */
	@:allow(haxeon.ui.widgets.scroll.ScrollView) @:allow(haxeon.ui.widgets.controls
		.Tabs) function onTargetBubble(kind:String,
			@:escaping handler:UiEvent->Void):RenderNode {
		return addHandler(kind, handler, TargetBubbleHandler);
	}

	static inline function deliveryPhase(phase:UiEventPhase):HandlerPhase {
		return switch phase {
			case Capture:
				CaptureHandler;
			case Target:
				TargetHandler;
			case Bubble:
				BubbleHandler;
		};
	}

	function addHandler(kind:String, @:escaping handler:UiEvent->Void, phase:HandlerPhase,
			primaryClickAlso:Bool = false):RenderNode {
		if (kind == null || kind.isEmpty() || handler == null) throw "Event handlers require a kind and callback";
		if (handlers == null) handlers = [];
		handlers.push(new HandlerEntry(kind, phase, handler, primaryClickAlso));
		return this;
	}

	/** Primary pointer clicks and semantic activation (keyboard/accessibility).
	 * Other mouse buttons remain available to raw Click/context-menu handlers.
	 */
	public function onActivate(@:escaping handler:UiEvent->Void, phase:UiEventPhase = UiEventPhase.Bubble):RenderNode {
		if (handler == null) throw "Activation handlers require a callback";
		return addHandler(UiEventKind.Activate, handler, deliveryPhase(phase), true);
	}

	/** Runs when a pointer press targets a node outside this node's subtree. */
	public function onPointerDownOutside(@:escaping handler:UiEvent->Void):RenderNode {
		if (handler == null) throw "Outside pointer handlers require a callback";
		if (outsidePointerDownHandlers == null) outsidePointerDownHandlers = [];
		outsidePointerDownHandlers.push(handler);
		return this;
	}

	@:allow(haxeon.ui.core.RootModifier) function handlerCount():Int return handlers == null ? 0 : handlers.length;

	@:allow(haxeon.ui.core.RootModifier) @:allow(haxeon.ui.core.TreeDiffFrame)
	function resolvedHandlerCount():Int return resolvedHandlers == null ? 0
		: resolvedHandlers.length;

	/** Removes the `count` listeners a modifier added from `start`. */
	@:allow(haxeon.ui.core.AppliedModifier) function removeHandlers(start:Int, count:Int):Void {
		if (count > 0 && handlers != null) handlers.splice(start, count);
	}

	@:allow(haxeon.ui.core.AppliedModifier) function removeResolvedHandlers(start:Int, count:Int):Void {
		if (count > 0 && resolvedHandlers != null) resolvedHandlers.splice(start, count);
	}

	/**
	 * Calls `handler` each time layout places the node, with where it went; for a widget that positions something by
	 * its geometry. Returns the node.
	 */
	public function onResolved(@:escaping handler:ResolvedLayoutItem->Void):RenderNode {
		if (handler == null) throw "Resolved geometry handlers cannot be null";
		if (resolvedHandlers == null) resolvedHandlers = [];
		resolvedHandlers.push(handler);
		return this;
	}

	/** Assigns this node's bounds to the native window-chrome hit-test map. */
	public function setWindowDecoration(kind:WindowDecorationRegionKind, ?decorationCursor:CursorShape):RenderNode {
		if (kind == null) throw "Window decoration regions require a kind";
		windowDecoration = kind;
		windowDecorationCursor = decorationCursor;
		if (decorationCursor != null) cursor = decorationCursor;
		if (cursor == null) cursor = cursorForWindowDecoration(kind);
		return this;
	}

	static function cursorForWindowDecoration(kind:WindowDecorationRegionKind):CursorShape {
		return switch kind {
			// A drag region behaves like a native title bar: the platform owns
			// the move cursor during the active drag, not while hovering.
			case WindowDecorationRegionKind.Drag:
				CursorShape.Arrow;
			case WindowDecorationRegionKind.ResizeNorth | WindowDecorationRegionKind.ResizeSouth:
				CursorShape.VerticalResize;
			case WindowDecorationRegionKind.ResizeWest | WindowDecorationRegionKind.ResizeEast:
				CursorShape.HorizontalResize;
			case WindowDecorationRegionKind.ResizeNorthwest | WindowDecorationRegionKind.ResizeSoutheast:
				CursorShape.NwseResize;
			case WindowDecorationRegionKind.ResizeNortheast | WindowDecorationRegionKind.ResizeSouthwest:
				CursorShape.NeswResize;
			case WindowDecorationRegionKind.Client:
				CursorShape.Arrow;
			case _:
				CursorShape.Arrow;
		};
	}

	/**
	 * Adds a custom paint callback. The callback draws in node-local coordinates
	 * with (0, 0) at the node's top-left corner; native layout owns placement,
	 * transforms, and ancestor clipping. A cache key opts the callback into
	 * retained display-list reuse and must change whenever its local output can
	 * change for reasons other than size or computed style.
	 */
	public function onPaint(@:escaping handler:Canvas->ResolvedLayoutItem->Void, ?cacheKey:String):RenderNode {
		if (layout.visualKind != LayoutVisualKind.Custom) throw "Custom paint handlers require a Custom render node";
		if (handler == null) throw "Render paint handlers cannot be null";
		if (cacheKey != null && cacheKey.isEmpty()) throw "Render paint cache keys cannot be empty";
		var handlersList = paintHandlers;
		var keysList = paintCacheKeys;
		if (handlersList == null || keysList == null) {
			handlersList = [];
			keysList = [];
			paintHandlers = handlersList;
			paintCacheKeys = keysList;
		}
		handlersList.push(handler);
		keysList.push(cacheKey);
		paintKeyResolved = false;
		return this;
	}

	/**
	 * Adds a decoration. Supplying a cache key opts it into retained display
	 * list reuse; the key must include any external inputs read by the
	 * decoration that are not represented by computed style or geometry.
	 */
	public function addDecoration(decoration:Decoration, ?cacheKey:String):RenderNode {
		if (layout.visualKind != LayoutVisualKind.Custom) throw "Render decorations require a Custom render node";
		if (decoration == null) throw "Render decorations cannot be null";
		if (cacheKey != null && cacheKey.isEmpty()) throw "Render decoration cache keys cannot be empty";
		var decoList = decorations;
		var keysList = decorationCacheKeys;
		if (decoList == null || keysList == null) {
			decoList = [];
			keysList = [];
			decorations = decoList;
			decorationCacheKeys = keysList;
		}
		decoList.push(decoration);
		keysList.push(cacheKey);
		paintKeyResolved = false;
		return this;
	}

	@:allow(haxeon.ui.core.UiContext) @:allow(haxeon.ui.core
		.CustomPaintCache) function hasPaintHandler():Bool return paintHandlers != null
		|| decorations != null || hasStyleDecorations();

	/** Normalize styled boxes before comparing or submitting native layout. */
	@:allow(haxeon.ui.core.TreeDiff) function syncPaintKind():Void {
		if (!hasPaintHandler() || layout.visualKind == LayoutVisualKind.Custom) return;
		if (layout.visualKind
			!= LayoutVisualKind.Box) throw "Custom decorations require a Box or Custom render node (" + styleKey + ")";
		layout.visualKind = LayoutVisualKind.Custom;
	}

	function set_hitTestSelf(value:Bool):Bool {
		hitTestSelf = value;
		applyHitTestPolicy();
		return value;
	}

	function set_hitTestBehavior(value:HitTestBehavior):HitTestBehavior {
		hitTestBehavior = value;
		applyHitTestPolicy();
		return value;
	}

	inline function get_contentRevision():Int return layout.contentRevision;

	function set_contentRevision(value:Int):Int {
		layout.contentRevision = value;
		return value;
	}

	inline function get_geometryRevision():Int return layout.geometryRevision;

	function set_geometryRevision(value:Int):Int {
		layout.geometryRevision = value;
		return value;
	}

	inline function get_compositeRevision():Int return layout.compositeRevision;

	function set_compositeRevision(value:Int):Int {
		layout.compositeRevision = value;
		return value;
	}

	/** The hit policy as the layout node publishes it: whether the node's bounds, and its children, take pointers. */
	function applyHitTestPolicy():Void {
		switch hitTestBehavior {
			case HitTestBehavior.None:
				layout.hitSelf = false;
				layout.hitChildren = false;
			case HitTestBehavior.SelfOnly:
				layout.hitSelf = hitTestSelf;
				layout.hitChildren = false;
			case HitTestBehavior.ChildrenOnly:
				layout.hitSelf = false;
				layout.hitChildren = true;
			case HitTestBehavior.Auto:
				layout.hitSelf = hitTestSelf;
				layout.hitChildren = true;
		}
	}

	/** Returns the complete opt-in fingerprint for safe retained paint reuse. */
	@:allow(haxeon.ui.core.CustomPaintCache) function retainedPaintKey():Null<String> {
		if (paintKeyResolved) return paintKey;
		paintKeyResolved = true;
		paintKey = null;
		if (!hasPaintHandler()) return null;
		var base = buildBasePaintKey();
		if (base == null) return null;
		var style = computedStyle == null ? null : computedStyle.getDecorationsReadOnly();
		var result = style != null && style.decorations.length > 0 ? base + "|style-decorations:" + style.key() : base;
		if (hasStyleBorder()) {
			var computed:ComputedStyle = cast computedStyle;
			var color = computed.getColor(StyleProperty.BorderColor);
			result += '|style-border:${color.red},${color.green},${color.blue},${color.alpha}:'
				+ computed.getNumber(StyleProperty.BorderWidth) + ":" + computed.getNumber(StyleProperty.RadiusTopLeft)
				+ ","
				+ computed.getNumber(StyleProperty.RadiusTopRight) + ","
				+ computed.getNumber(StyleProperty.RadiusBottomRight)
				+ "," + computed.getNumber(StyleProperty.RadiusBottomLeft);
		}
		// Existing content revisions and routed states invalidate the complete local fingerprint.
		paintKey = recordsInteraction
			? result + "|hover:" + (states & haxeon.ui.style.StyleState.Hovered).rawValue : result;
		return paintKey;
	}

	function buildBasePaintKey():Null<String> {
		var result = "paint";
		if (paintCacheKeys != null) for (key in paintCacheKeys) {
			if (key == null) return null;
			result += "|handler:" + key;
		}
		if (decorationCacheKeys != null) for (key in decorationCacheKeys) {
			if (key == null) return null;
			result += "|decoration:" + key;
		}
		return result;
	}

	/** Fingerprint for local compositor metadata; transforms are native placement. */
	@:allow(haxeon.ui.core.CustomPaintCache) function retainedCompositeKey():Null<String> {
		if (!hasCompositePaint()) return null;
		var style = computedStyle == null ? ComputedStyle.empty() : computedStyle;
		var effects = style.getEffectsReadOnly(StyleProperty.Effects);
		var backdropEffects = style.getEffectsReadOnly(StyleProperty.BackdropEffects);
		var mask = style.getMaskReadOnly();
		var maskKey = mask == null ? "" : mask.describe();
		if (mask != null && mask.image != null) maskKey += ":image=" + mask.image.identity;
		return "opacity:" + style.getNumber(StyleProperty.Opacity) + "|effects:" + (effects == null ? ""
			: effects.key()) + "|backdrop:" + (backdropEffects == null ? "" : backdropEffects.key()) + "|mask:"
			+ maskKey;
	}

	/** Runs after every node in the submitted tree has received this layout pass's geometry. */
	@:allow(haxeon.ui.core.UiContext) function didResolve():Void {
		var item = resolved;
		if (item != null
			&& resolvedHandlers != null) for (handler in resolvedHandlers) ReactiveRuntime.withoutTracking1(handler,
			item);
	}

	@:allow(haxeon.ui.core.CustomPaintCache) function paintContent(canvas:Canvas):Bool {
		var item = resolved;
		if (item == null || !isDrawn() || !hasPaintHandler()) return false;
		var started = RenderCost.time(), encodedBefore = RenderCost.encode;
		var style = computedStyle;
		var styleDecorations = style == null ? null : style.getDecorationsReadOnly();
		if (style != null
			&& styleDecorations != null) for (decoration in styleDecorations.decorations) decoration.paint(canvas,
			item,
			style);
		if (hasStyleBorder() && style != null) {
			BorderDecoration.paintBorder(canvas, item, style, style.getColor(StyleProperty.BorderColor),
				style.getNumber(StyleProperty.BorderWidth));
		}
		var decoList = decorations;
		if (decoList != null && decoList.length > 0) {
			var decorationStyle = style == null ? ComputedStyle.empty() : style;
			for (decoration in decoList) decoration.paint(canvas, item, decorationStyle);
		}
		var handlersList = paintHandlers;
		if (handlersList != null) for (handler in handlersList) handler(canvas, item);
		if (RenderCost.enabled) RenderCost.callbacks += PlatformClock.now() - started
			- (RenderCost.encode - encodedBefore);
		return true;
	}

	@:allow(haxeon.ui.core.CustomPaintCache) function hasCompositePaint():Bool {
		var style = computedStyle;
		if (style == null || !isDrawn() || !hasPaintHandler()) return false;
		var opacity = style.getNumber(StyleProperty.Opacity);
		var effects = style.getEffectsReadOnly(StyleProperty.Effects);
		var hasEffects = effects != null && effects.effects.length > 0;
		var backdropEffects = style.getEffectsReadOnly(StyleProperty.BackdropEffects);
		var hasBackdropEffects = backdropEffects != null && backdropEffects.effects.length > 0;
		var mask = style.getMaskReadOnly();
		return opacity < 1.0 || hasEffects || hasBackdropEffects || mask != null;
	}

	/** Emits only the framework-owned layer metadata; it has no draw commands. */
	@:allow(haxeon.ui.core.CustomPaintCache) function paintComposite(canvas:Canvas):Bool {
		var item = resolved;
		if (item == null || !hasCompositePaint()) return false;
		var style = computedStyle == null ? ComputedStyle.empty() : computedStyle;
		var opacity = style.getNumber(StyleProperty.Opacity);
		var effects = style.getEffects(StyleProperty.Effects);
		var hasEffects = effects != null && effects.effects.length > 0;
		var backdropEffects = style.getEffects(StyleProperty.BackdropEffects);
		var hasBackdropEffects = backdropEffects != null && backdropEffects.effects.length > 0;
		var mask = style.getMask();
		canvas.beginLayer(opacity,
			CompositeMode.SourceOver,
			item.localBounds(),
			hasEffects ? effects : null,
			mask,
			hasBackdropEffects ? backdropEffects : null);
		canvas.endLayer();
		return true;
	}

	@:allow(haxeon.ui.core.UiContext) function paint(canvas:Canvas):Bool {
		var item = resolved;
		if (item == null || !hasPaintHandler() || !isDrawn()) return false;
		if (hasCompositePaint()) {
			var content:Canvas->Void = (target:Canvas) -> {
				paintContent(target);
			};
			var style = computedStyle == null ? ComputedStyle.empty() : computedStyle;
			var effects = style.getEffects(StyleProperty.Effects);
			var backdropEffects = style.getEffects(StyleProperty.BackdropEffects);
			var mask = style.getMask();
			canvas.withLayer(style.getNumber(StyleProperty.Opacity),
				content,
				CompositeMode.SourceOver,
				item.bounds(),
				effects != null && effects.effects.length > 0 ? effects : null,
				mask,
				backdropEffects != null && backdropEffects.effects.length > 0 ? backdropEffects : null);
		} else {
			paintContent(canvas);
		}
		return true;
	}

	function hasStyleDecorations():Bool {
		if (computedStyle == null) return false;
		var value = computedStyle.getDecorationsReadOnly();
		return value != null && value.decorations.length > 0 || hasStyleBorder();
	}

	/**
	 * Whether the style's border properties draw a border of their own: a visible `borderWidth` and `borderColor`, and no
	 * explicit border decoration, which would draw it instead. Painted over the background and under the children.
	 */
	function hasStyleBorder():Bool {
		var style = computedStyle;
		if (style == null || style.getNumber(StyleProperty.BorderWidth) <= 0.0
			|| style.getColor(StyleProperty.BorderColor).alpha <= 0.0) return false;
		var chain = style.getDecorationsReadOnly();
		if (chain != null) for (decoration in chain.decorations) if (decoration.kind == DecorationKind.Border)
			return false;
		return true;
	}

	/**
	 * Carries retained-scene revisions across freshly built trees. The view
	 * layer still submits a complete layout transaction, but downstream work
	 * can now distinguish content, geometry, and composition changes.
	 */
	@:allow(haxeon.ui.core.TreeDiff) function syncRevisions(previous:Null<RenderNode>,
			diff:StyleDiff,
			accumulate:Bool):Void {
		var preserved = accumulate ? invalidationFlags : UiDirtyFlag.None;
		if (previous == null) {
			invalidationFlags = UiDirtyFlag.NeedsBuild
				| UiDirtyFlag.NeedsStyle | UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout
				| UiDirtyFlag.NeedsPaint
				| UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsSemantics | UiDirtyFlag.NeedsHitGeometry;
			return;
		}

		contentRevision = previous.contentRevision;
		paintRevision = previous.paintRevision;
		geometryRevision = previous.geometryRevision;
		compositeRevision = previous.compositeRevision;
		invalidationFlags = UiDirtyFlag.None;
		var contentChanged = false;
		var geometryChanged = false;
		var compositeChanged = false;
		if (diff.changed) {
			invalidationFlags = UiDirtyFlag.NeedsStyle | styleDirtyFlags(diff.impact);
			if (diff.impact.contains(StyleImpact.Paint)
				|| diff.impact.contains(StyleImpact.TextLayout)) contentChanged = true;
			if (diff.impact.contains(StyleImpact.Layout) || diff.impact.contains(StyleImpact.TextLayout)
				|| diff.impact.contains(StyleImpact.HitGeometry)) geometryChanged = true;
			if (diff.impact.contains(StyleImpact.Composite)) compositeChanged = true;
		}

		var rawFlags = layoutInputDiffFlags(previous);
		invalidationFlags |= rawFlags;
		if (rawFlags.contains(UiDirtyFlag.NeedsPaint)
			|| rawFlags.contains(UiDirtyFlag.NeedsTextLayout)) contentChanged = true;
		if (rawFlags.contains(UiDirtyFlag.NeedsLayout) || rawFlags.contains(UiDirtyFlag.NeedsTextLayout)
			|| rawFlags.contains(UiDirtyFlag.NeedsHitGeometry)) geometryChanged = true;
		if (rawFlags.contains(UiDirtyFlag.NeedsComposite)) compositeChanged = true;

		// Text and external intrinsic content are not represented by computed
		// style, so classify them explicitly as both content and geometry.
		if (layout.visualKind != previous.layout.visualKind || layout.text != previous.layout.text
			|| layout.truncation != previous.layout.truncation
			|| layout.measureVersion
			!= previous.layout.measureVersion || layout.intrinsicContent != previous.layout.intrinsicContent) {
			contentChanged = true;
			geometryChanged = true;
			invalidationFlags |= UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsLayout | UiDirtyFlag.NeedsPaint;
		}

		// Placement is a layout input that computed style does not hold either.
		if (layout.anchor != previous.layout.anchor) {
			geometryChanged = true;
			invalidationFlags |= UiDirtyFlag.NeedsLayout;
		}
		if (hitTestSelf != previous.hitTestSelf || hitTestBehavior != previous.hitTestBehavior) {
			geometryChanged = true;
			invalidationFlags |= UiDirtyFlag.NeedsHitGeometry;
		}
		if (!Semantics.same(semantics,
			previous.semantics) || enabled != previous.enabled || focusable != previous.focusable || focusTrap
			!= previous.focusTrap || tabIndex != previous.tabIndex) invalidationFlags |= UiDirtyFlag.NeedsSemantics;
		if (contentChanged) {
			paintKeyResolved = false;
			contentRevision++;
			paintRevision++;
		}
		if (geometryChanged) geometryRevision++;
		if (compositeChanged) compositeRevision++;
		invalidationFlags |= preserved;
	}

	/** LayoutStyle fields by what a change to them invalidates; every field is in at least one (styleFieldsClassified). */
	static final StyleLayoutFields:Int = haxeon.Diff.bit(\NodeStyle.width) | haxeon.Diff.bit(\NodeStyle.height)
		| haxeon.Diff.bit(\NodeStyle.aspectRatio) | haxeon.Diff.bit(\NodeStyle.direction)
		| haxeon.Diff.bit(\NodeStyle.childAlignX) | haxeon.Diff.bit(\NodeStyle.childAlignY)
		| haxeon.Diff.bit(\NodeStyle.childDistribution) | haxeon.Diff.bit(\NodeStyle.positioning)
		| haxeon.Diff.bit(\NodeStyle.wrapMode) | haxeon.Diff.bit(\NodeStyle.rowGap)
		| haxeon.Diff.bit(\NodeStyle.columnGap) | haxeon.Diff.bit(\NodeStyle.alignSelf)
		| haxeon.Diff.bit(\NodeStyle.positionX) | haxeon.Diff.bit(\NodeStyle.positionY)
		| haxeon.Diff.bit(\NodeStyle.padding) | haxeon.Diff.bit(\NodeStyle.childGap);
	static final StyleHitFields:Int = haxeon.Diff.bit(\NodeStyle.zIndex) | haxeon.Diff.bit(\NodeStyle.clipToParent)
		| haxeon.Diff.bit(\NodeStyle.overlay) | haxeon.Diff.bit(\NodeStyle.clipHorizontal)
		| haxeon.Diff.bit(\NodeStyle.clipVertical) | haxeon.Diff.bit(\NodeStyle.visible);
	static final StylePaintFields:Int = StyleHitFields | haxeon.Diff.bit(\NodeStyle.background)
		| haxeon.Diff.bit(\NodeStyle.radiusTopLeft) | haxeon.Diff.bit(\NodeStyle.radiusTopRight)
		| haxeon.Diff.bit(\NodeStyle.radiusBottomRight) | haxeon.Diff.bit(\NodeStyle.radiusBottomLeft);
	static final StyleTransformFields:Int = haxeon.Diff.bit(\NodeStyle.transform)
		| haxeon.Diff.bit(\NodeStyle.transformOriginX) | haxeon.Diff.bit(\NodeStyle.transformOriginY);

	/** Whether every NodeStyle field invalidates something when it changes: a new field must join a group above. */
	public static function styleFieldsClassified():Bool return (StyleLayoutFields
		| StylePaintFields | StyleHitFields | StyleTransformFields) == haxeon.Diff.all<NodeStyle>();

	/** Classifies concrete LayoutNode mutations that bypass computed styles. */
	function layoutInputDiffFlags(previous:RenderNode):UiDirtyFlag {
		var before = previous.layout;
		var after = layout;
		var flags = UiDirtyFlag.empty();
		var beforeStyle = before.style;
		var afterStyle = layout.style;
		// Generated from LayoutStyle's fields (haxeon.Diff); styleFieldsClassified checks each is in a group below.
		var changed = haxeon.Diff.mask(beforeStyle, afterStyle);
		if ((changed & StyleLayoutFields) != 0) flags |= UiDirtyFlag.NeedsLayout;
		if ((changed & StylePaintFields) != 0 || !haxeon.Equality.equals(before.textColor,
			after.textColor)) flags |= UiDirtyFlag.NeedsPaint;
		if ((changed & StyleHitFields) != 0) flags |= UiDirtyFlag.NeedsHitGeometry;
		if ((changed & StyleTransformFields) != 0) flags |= UiDirtyFlag.NeedsComposite | UiDirtyFlag.NeedsHitGeometry;
		if (!haxeon.Equality.equals(before.peekTextStyle(), after.peekTextStyle())
			|| !haxeon.Equality.equals(before.peekParagraphStyle(),
			after.peekParagraphStyle())) flags |= UiDirtyFlag.NeedsTextLayout | UiDirtyFlag.NeedsPaint
			| UiDirtyFlag.NeedsLayout;
		return flags;
	}

	@:allow(haxeon.ui.core.EventDispatcher) function invoke(event:UiEvent):Void {
		if (event.phase == UiEventPhase.Target) {
			invokePhase(event, UiEventPhase.Target);
			if (!event.immediatePropagationStopped) invokePhase(event, UiEventPhase.Bubble);
		} else invokePhase(event, event.phase);
	}

	/** Whether this node can observe the routed event in its position on the path. */
	@:allow(haxeon.ui.core.EventDispatcher) function hasEventHandler(kind:String, target:Bool):Bool {
		var entries = handlers;
		if (entries != null) for (entry in entries) if ((entry.kind == kind
			|| (entry.primaryClickAlso && kind == UiEventKind.Click)) && (target
			? entry.phase != CaptureHandler : (entry.phase == CaptureHandler || entry.phase == BubbleHandler)))
			return true;
		return false;
	}

	@:allow(haxeon.ui.core.EventDispatcher) function invokePointerDownOutside(event:UiEvent):Void {
		if (outsidePointerDownHandlers == null) return;
		for (handler in outsidePointerDownHandlers) {
			event.currentTarget = id;
			event.phase = UiEventPhase.Target;
			handler(event);
			if (event.propagationStopped) return;
		}
	}

	function invokePhase(event:UiEvent, phase:UiEventPhase):Void {
		var delivery = deliveryPhase(phase);
		var entries = handlers;
		if (entries == null) return;
		// Handlers registered while one runs are visited too, as when each kind and phase had its own list.
		var index = 0;
		while (index < entries.length) {
			var entry = entries[index++];
			if ((entry.kind != event.kind
				&& !(entry.primaryClickAlso && event.kind == UiEventKind.Click && event.button == 0))
				|| (entry.phase != delivery
				&& !(entry.phase == TargetBubbleHandler && phase == UiEventPhase.Bubble && event.target.equals(id))))
				continue;
			entry.handler(event);
			if (event.immediatePropagationStopped) return;
		}
	}

	/** The node of the widget `id` in this subtree, or null. */
	public function find(id:WidgetId):Null<RenderNode> {
		if (id == null) return null;
		return findFrom(this, id, ++findCounter);
	}

	/** Identifies one find() call, so a node reached twice (a cycle, or two parents) is searched once. */
	static var findCounter:Int = 0;
	var findStamp:Int = 0;

	/** Pre-order search that allocates nothing: each node carries the stamp of the last search that visited it. */
	static function findFrom(node:RenderNode, id:WidgetId, stamp:Int):Null<RenderNode> {
		if (node.findStamp == stamp) return null;
		node.findStamp = stamp;
		if (node.id.equals(id)) return node;
		var children = node.children;
		for (index in 0...children.length) {
			var child = children[index];
			if (child == null) continue;
			var found = findFrom(child, id, stamp);
			if (found != null) return found;
		}
		return null;
	}

	/** Calls `visit` on this node and every descendant, parents before children. */
	public function walk(visit:RenderNode->Void):Void {
		visit(this);
		for (child in children) child.walk(visit);
	}

	function requireResolved():ResolvedLayoutItem {
		if (resolved == null) throw "Render node has no resolved geometry; submit the UI first";
		return cast resolved;
	}
	static function styleDirtyFlags(impact:StyleImpact):UiDirtyFlag {
		var result = UiDirtyFlag.empty();
		if (impact.contains(StyleImpact.Layout)) result |= UiDirtyFlag.NeedsLayout;
		if (impact.contains(StyleImpact.TextLayout)) result |= UiDirtyFlag.NeedsTextLayout;
		if (impact.contains(StyleImpact.Paint)) result |= UiDirtyFlag.NeedsPaint;
		if (impact.contains(StyleImpact.Composite)) result |= UiDirtyFlag.NeedsComposite;
		if (impact.contains(StyleImpact.Semantics)) result |= UiDirtyFlag.NeedsSemantics;
		if (impact.contains(StyleImpact.HitGeometry)) result |= UiDirtyFlag.NeedsHitGeometry;
		return result;
	}

}

/** One event handler and the kind and phase it listens to; a node has few, so a flat list beats a map per node. */
private class HandlerEntry {
	public final kind:String;
	public final phase:HandlerPhase;
	public final handler:UiEvent->Void;
	public final primaryClickAlso:Bool;

	public function new(kind:String, phase:HandlerPhase, @:escaping handler:UiEvent->Void,
			primaryClickAlso:Bool = false) {
		this.kind = kind;
		this.phase = phase;
		this.handler = handler;
		this.primaryClickAlso = primaryClickAlso;
	}

}

/** Listener selection is distinct from the phase observed by an event handler. */
private enum HandlerPhase {
	CaptureHandler;
	TargetHandler;
	BubbleHandler;
	TargetBubbleHandler;
}

/** Rendering cache policy for a retained custom-paint plane. */
typedef CachePolicy = NativeKitUI.UiLayoutCachePolicy;

/** Platform-independent cursor intent for a render node. */
typedef CursorShape = nativekit.ffi.NativeKitTypes.NativeCursorShape;

/** Controls whether a render node contributes itself, its descendants, or neither to hit testing. */
enum HitTestBehavior {
	/** Use the node's legacy hitTestSelf flag and traverse children. */
	Auto;
	/** Exclude this node and its entire subtree from hit testing. */
	None;
	/** Hit-test this node but do not traverse its children. */
	SelfOnly;
	/** Traverse children but never hit-test this node's own bounds. */
	ChildrenOnly;
}

/** Work categories used by the style/layout invalidation boundary. */
enum abstract UiDirtyFlag(Int) implements Flags {
	/** No work is pending. */
	var None = 0;

	/** Views must be built again. */
	var NeedsBuild = 1 << 0;

	/** Computed styles must be resolved again. */
	var NeedsStyle = 1 << 1;

	/** Text must be shaped again. */
	var NeedsTextLayout = 1 << 2;

	/** Sizes and positions must be computed again. */
	var NeedsLayout = 1 << 3;

	/** The UI must be drawn again. */
	var NeedsPaint = 1 << 4;

	/** Layers must be composited again. */
	var NeedsComposite = 1 << 5;

	/** What assistive technology is told must be updated. */
	var NeedsSemantics = 1 << 6;
	/** Resolved transforms, clips, bounds, or paint order must be refreshed. */
	var NeedsHitGeometry = 1 << 7;
}
