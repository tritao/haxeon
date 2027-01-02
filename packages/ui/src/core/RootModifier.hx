package haxeon.ui.core;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.semantics.Semantics;

/**
 * What a caller adds to the root a view builds: layout placement, node flags, semantics, listeners and overlay children.
 * A caller never edits a component's root itself; it passes a modifier to `BuildContext.build`, and the framework applies
 * it after every run of the component's body, and takes it off again before the next one or when an equal description
 * keeps the body.
 */
class RootModifier {
	/** Replaces the root's width (`LayoutStyle.width`); null, like every field here, keeps what the body built. */
	public var width:Null<LayoutAxis> = null;

	/** Replaces the root's height (`LayoutStyle.height`). */
	public var height:Null<LayoutAxis> = null;

	/** Replaces how the root is placed: in its parent's flow or at an offset (`LayoutStyle.positioning`). */
	public var positioning:Null<LayoutPositioning> = null;

	/** Replaces the root's horizontal offset when it is positioned (`LayoutStyle.positionX`). */
	public var positionX:Null<Float> = null;

	/** Replaces the root's vertical offset when it is positioned (`LayoutStyle.positionY`). */
	public var positionY:Null<Float> = null;

	/** Replaces the root's stacking order among its siblings (`LayoutStyle.zIndex`). */
	public var zIndex:Null<Int> = null;

	/** Replaces whether the root is laid out and drawn (`LayoutStyle.visible`). */
	public var visible:Null<Bool> = null;

	/** Replaces whether the root's content is clipped to its parent (`LayoutStyle.clipToParent`). */
	public var clipToParent:Null<Bool> = null;

	/** Replaces the root's semantics. */
	public var semantics:Null<Semantics> = null;

	/** Replaces whether the root and its subtree take input (`RenderNode.enabled`). */
	public var enabled:Null<Bool> = null;

	/** Replaces whether the root can take keyboard focus (`RenderNode.focusable`). */
	public var focusable:Null<Bool> = null;

	/** Replaces whether the root traps modal keyboard focus (`RenderNode.focusTrap`). */
	public var focusTrap:Null<Bool> = null;

	/** Replaces whether the root itself is hit by pointer input, not only its children (`RenderNode.hitTestSelf`). */
	public var hitTestSelf:Null<Bool> = null;

	/** Replaces the root's place in keyboard focus order (`RenderNode.tabIndex`). */
	public var tabIndex:Null<Int> = null;

	/** Replaces the command scope the root's subtree resolves shortcuts in (`RenderNode.commandScope`). */
	public var commandScope:Null<String> = null;

	/** Replaces the pointer shape over the root (`RenderNode.cursor`). */
	public var cursor:Null<CursorShape> = null;

	/**
	 * Makes the root a window decoration region (`RenderNode.setWindowDecoration`), such as a title bar to drag the window
	 * by, with `windowDecorationCursor` as its pointer shape when set.
	 */
	public var windowDecoration:Null<nativekit.ffi.NativeKitWindowTypes.WindowDecorationRegionKind> = null;

	/** The pointer shape over a window decoration region; see `windowDecoration`. */
	public var windowDecorationCursor:Null<CursorShape> = null;

	var listeners:Null<Array<ModifierListener>> = null;
	var resolvedHandlers:Null<Array<(ResolvedLayoutItem) -> Void>> = null;
	var rootHandlers:Null<Array<(ViewRoot) -> Void>> = null;
	var overlays:Null<Array<RenderNode>> = null;

	/** A modifier that changes nothing until its fields are set or its methods called. */
	public function new() {}

	/** Adds a listener after the root's own, as `RenderNode.on` would. */
	public function on(kind:UiEventKind, escaping handler:(UiEvent) -> Void,
			phase:UiEventPhase = UiEventPhase.Bubble):RootModifier {
		if (kind == null || handler == null) throw Exception("Modifier listeners require a kind and callback");
		var list = listeners;
		if (list == null) listeners = list = [];
		list.push(ModifierListener(kind, handler, phase));
		return this;
	}

	/** Calls `handler` each time layout places the root. */
	public function onResolved(escaping handler:(ResolvedLayoutItem) -> Void):RootModifier {
		if (handler == null) throw Exception("Resolved geometry handlers cannot be null");
		var list = resolvedHandlers;
		if (list == null) resolvedHandlers = list = [];
		list.push(handler);
		return this;
	}

	/**
	 * Calls `handler` with the root each time this modifier is applied to it, after the body built it: how a caller learns
	 * the root's ID, to focus it or to recognize it as an event's target.
	 */
	public function onRoot(escaping handler:(ViewRoot) -> Void):RootModifier {
		if (handler == null) throw Exception("Root handlers cannot be null");
		var list = rootHandlers;
		if (list == null) rootHandlers = list = [];
		list.push(handler);
		return this;
	}

	/** A view that builds `view` with this modifier: for a view that something else builds, such as a popup's content. */
	public function modify(view:View):View {
		if (view == null) throw Exception("A view is required");
		return ModifiedView(view, this);
	}

	/** Adds `child`, built by the caller in this pass, after the root's own children. */
	public function add(child:RenderNode):RootModifier {
		if (child == null) throw Exception("A modifier child is required");
		var list = overlays;
		if (list == null) overlays = list = [];
		list.push(child);
		return this;
	}

	@:allow(haxeon.ui.core.AppliedModifier) function listenerCount():Int
		return listeners == null ? 0 : listeners.length;

	@:allow(haxeon.ui.core.AppliedModifier) function resolvedCount():Int
		return resolvedHandlers == null ? 0 : resolvedHandlers.length;

	@:allow(haxeon.ui.core.AppliedModifier) function overlayNodes():Null<Array<RenderNode>> return overlays;

	/** Applies this modifier to `root` and returns how to take it off again. */
	@:allow(haxeon.ui.core.BuildContext) @:allow(haxeon.ui
		.core.ComponentScope) function apply(root:RenderNode):AppliedModifier {
		var applied = AppliedModifier(this, root);
		if (width != null || height != null || positioning != null || positionX != null || positionY != null
			|| zIndex != null || visible != null || clipToParent != null) {
			var style = root.style;
			if (width != null) style.width = width;
			if (height != null) style.height = height;
			if (positioning != null) style.positioning = positioning;
			if (positionX != null) style.positionX = positionX;
			if (positionY != null) style.positionY = positionY;
			if (zIndex != null) style.zIndex = zIndex;
			if (visible != null) style.visible = visible;
			if (clipToParent != null) style.clipToParent = clipToParent;
			root.style = style;
		}
		if (semantics != null) root.semantics = semantics;
		if (enabled != null) root.enabled = enabled;
		if (focusable != null) root.focusable = focusable;
		if (focusTrap != null) root.focusTrap = focusTrap;
		if (hitTestSelf != null) root.hitTestSelf = hitTestSelf;
		if (tabIndex != null) root.tabIndex = tabIndex;
		if (commandScope != null) root.commandScope = commandScope;
		if (cursor != null) root.cursor = cursor;
		if (windowDecoration != null) root.setWindowDecoration(windowDecoration, windowDecorationCursor);
		applied.handlerStart = root.handlerCount();
		if (listeners != null) {
			for (listener in listeners) root.on(listener.kind, listener.handler, listener.phase);
		}
		applied.resolvedStart = root.resolvedHandlerCount();
		if (resolvedHandlers != null) {
			for (handler in resolvedHandlers) root.onResolved(handler);
		}
		if (overlays != null) {
			for (child in overlays) root.add(child);
		}
		if (rootHandlers != null) {
			for (handler in rootHandlers) handler(root);
		}
		return applied;
	}
}

/** What one application of a modifier changed on a root, and the values it replaced. */
class AppliedModifier {
	final width:LayoutAxis;
	final height:LayoutAxis;
	final positioning:LayoutPositioning;
	final positionX:Float;
	final positionY:Float;
	final zIndex:Int;
	final visible:Bool;
	final clipToParent:Bool;
	final semantics:Null<Semantics>;
	final enabled:Bool;
	final focusable:Bool;
	final focusTrap:Bool;
	final hitTestBehavior:HitTestBehavior;
	final tabIndex:Int;
	final commandScope:Null<String>;
	final cursor:Null<CursorShape>;
	final windowDecoration:Null<nativekit.ffi.NativeKitWindowTypes.WindowDecorationRegionKind>;
	final windowDecorationCursor:Null<CursorShape>;
	@:allow(haxeon.ui.core.RootModifier) var handlerStart = 0;
	@:allow(haxeon.ui.core.RootModifier) var resolvedStart = 0;

	@:allow(haxeon.ui.core.RootModifier) function new(final modifier:RootModifier, final root:RenderNode) {
		var style = root.style;
		width = style.width;
		height = style.height;
		positioning = style.positioning;
		positionX = style.positionX;
		positionY = style.positionY;
		zIndex = style.zIndex;
		visible = style.visible;
		clipToParent = style.clipToParent;
		semantics = root.semantics;
		enabled = root.enabled;
		focusable = root.focusable;
		focusTrap = root.focusTrap;
		hitTestBehavior = root.hitTestBehavior;
		tabIndex = root.tabIndex;
		commandScope = root.commandScope;
		cursor = root.cursor;
		windowDecoration = root.windowDecoration;
		windowDecorationCursor = root.windowDecorationCursor;
	}

	/** Restores what the root's body built: the replaced values, without the listeners and children the modifier added. */
	@:allow(haxeon.ui.core.ComponentScope) function remove():Void {
		if (modifier.width != null || modifier.height != null || modifier.positioning != null
			|| modifier.positionX != null || modifier.positionY != null || modifier.zIndex != null
			|| modifier.visible != null || modifier.clipToParent != null) {
			var style = root.style;
			if (modifier.width != null) style.width = width;
			if (modifier.height != null) style.height = height;
			if (modifier.positioning != null) style.positioning = positioning;
			if (modifier.positionX != null) style.positionX = positionX;
			if (modifier.positionY != null) style.positionY = positionY;
			if (modifier.zIndex != null) style.zIndex = zIndex;
			if (modifier.visible != null) style.visible = visible;
			if (modifier.clipToParent != null) style.clipToParent = clipToParent;
			root.style = style;
		}
		if (modifier.semantics != null) root.semantics = semantics;
		if (modifier.enabled != null) root.enabled = enabled;
		if (modifier.focusable != null) root.focusable = focusable;
		if (modifier.focusTrap != null) root.focusTrap = focusTrap;
		if (modifier.hitTestSelf != null) root.hitTestBehavior = hitTestBehavior;
		if (modifier.tabIndex != null) root.tabIndex = tabIndex;
		if (modifier.commandScope != null) root.commandScope = commandScope;
		// A window decoration region also sets the cursor.
		if (modifier.cursor != null || modifier.windowDecoration != null) root.cursor = cursor;
		if (modifier.windowDecoration != null) {
			root.windowDecoration = windowDecoration;
			root.windowDecorationCursor = windowDecorationCursor;
		}
		root.removeHandlers(handlerStart, modifier.listenerCount());
		root.removeResolvedHandlers(resolvedStart, modifier.resolvedCount());
		var overlays = modifier.overlayNodes();
		if (overlays != null) {
			for (child in overlays) {
				if (child.parent == root) child.detach();
			}
		}
	}
}

private struct ModifiedView implements View implements Equatable {
	final view:Child;

	/** A modifier is made for one build, so a view modified again is a change. */
	final modifier:Shared<RootModifier>;

	public function new(view:View, modifier:RootModifier) {
		this.view = Child(view);
		this.modifier = Shared(modifier);
	}

	public function build(context:BuildContext):ViewRoot return context.build(view.view, modifier.value);
}

private class ModifierListener {
	public final handler:(UiEvent) -> Void;

	public function new(public final kind:UiEventKind, escaping handler:(UiEvent) -> Void,
			public final phase:UiEventPhase) {
		this.handler = handler;
	}
}
