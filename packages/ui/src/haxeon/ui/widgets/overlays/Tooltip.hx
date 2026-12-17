package haxeon.ui.widgets.overlays;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutAnchor.AnchorSide;
import haxeon.ui.LayoutAnchor.AnchorBounds;
import haxeon.ui.LayoutAnchor.AnchorTarget;
import haxeon.ui.LayoutAnchor;
import haxeon.ui.Rect;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.State;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.theme.ThemeTokens;

/** Informational tooltip layered above its anchor. Content never participates in pointer hit testing. */
class Tooltip implements View {
	/** The style type of the tip, "tooltip". */
	public static final WidgetType = new StyleType("tooltip");

	/** The style type of the layer that holds the tip, "tooltip-layer". */
	public static final LayerType = new StyleType("tooltip-layer");

	/** The theme's rules for tooltips, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(WidgetType), [
			StyleValue.numberToken(StyleProperty.FontSize, \ThemeTokens.tooltipFontSize),
			StyleValue.padding(new Insets(10.0, 7.0, 10.0, 7.0)),
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceRaised),
			StyleValue.colorToken(StyleProperty.TextColor, \ThemeTokens.textPrimary),
			StyleValue.colorToken(StyleProperty.ShadowColor, \ThemeTokens.selectionPopupShadow),
			StyleValue.number(StyleProperty.ShadowOffsetY, 2.0),
			StyleValue.shadowBlur(3.0)
		].concat(StyleValue.radiusAllToken(\ThemeTokens.radiusSmall)))
	];

	/** Hosts without a hovering pointer (touch) turn this off; a tooltip then draws only its anchor. */
	public static var hoverEnabled:Bool = true;
	/** Preferred side. Null preserves explicit x/y positioning. */
	public final placement:Null<TooltipPlacement>;
	/** Initial hover delay for side-positioned tooltips. */
	public final delaySeconds:Float;

	/** A group shared by neighbouring tooltips, so moving between them shows each at once without the delay again. */
	public final hoverGroup:Null<TooltipHoverGroup>;

	/** Whether its group shows it now; the group sets it. */
	public final groupVisible:Bool;

	/** The area the tooltip must stay within; the viewport when null. */
	public final boundsProvider:Null<Void->Rect>;

	/** Whether a tooltip placed by `placement` starts at the anchor's horizontal middle rather than its left edge. */
	public final startAtAnchorMiddle:Bool;
	static inline final PADDING = 10.0;
	static inline final EDGE = 6.0;
	/** Private resolver inputs; resolved nodes own their own mutable styles (lazily created so unused tooltips stay tree-shakeable). */
	static var defaultHiddenStyleCache:Null<LayoutStyle> = null;
	static var defaultVisibleStyleCache:Null<LayoutStyle> = null;
	static var fitRootStyleCache:Null<LayoutStyle> = null;
	static var fillRootStyleCache:Null<LayoutStyle> = null;

	static function defaultHiddenStyle():LayoutStyle {
		var style = defaultHiddenStyleCache;
		if (style == null) {
			style = inlineTooltipStyle(0.0, -28.0, false);
			defaultHiddenStyleCache = style;
		}
		return style;
	}

	static function defaultVisibleStyle():LayoutStyle {
		var style = defaultVisibleStyleCache;
		if (style == null) {
			style = inlineTooltipStyle(0.0, -28.0, true);
			defaultVisibleStyleCache = style;
		}
		return style;
	}

	static function fitRootStyle():LayoutStyle {
		var style = fitRootStyleCache;
		if (style == null) {
			style = inlineRootStyle(false);
			fitRootStyleCache = style;
		}
		return style;
	}

	static function fillRootStyle():LayoutStyle {
		var style = fillRootStyleCache;
		if (style == null) {
			style = inlineRootStyle(true);
			fillRootStyleCache = style;
		}
		return style;
	}

	static function inlineTooltipStyle(x:Float, y:Float, visible:Bool):LayoutStyle {
		var result = new LayoutStyle {
			positioning = LayoutPositioning.Absolute,
			overlay = true,
			positionX = x,
			positionY = y,
			clipToParent = false,
			visible = visible
		};
		return result;
	}

	static function inlineRootStyle(fill:Bool):LayoutStyle {
		var result = new LayoutStyle {
			width = fill ? LayoutAxis.grow() : LayoutAxis.fit(),
			height = LayoutAxis.fit(),
			clipToParent = false
		};
		return result;
	}

	final key:Key;
	final anchor:View;
	final content:View;

	/** Its left edge, from the anchor's, when `placement` is null. */
	public final x:Float;

	/** Its top edge, from the anchor's, when `placement` is null. */
	public final y:Float;
	/** Fill the available row width when the anchor needs to clip long text. */
	public final fillAnchor:Bool;
	/** Optional condition checked when the pointer enters the anchor. */
	public final showWhen:Null<Void->Bool>;
	/** Require pointer motion over the anchor, rather than layout-induced hover. */
	public final requirePointerMovement:Bool;
	/** Change this value to dismiss a tooltip when its surrounding content moves. */
	public final dismissRevision:Int;

	/**
	 * A tooltip showing `content` over `anchor`, at (`x`, `y`) from it unless `placement` places it; the rest is given
	 * by name (`placement: Below, delaySeconds: 0.4`).
	 */
	public function new(key:String, anchor:View, content:View, x:Float = 0.0, y:Float = -28.0,
			?placement:TooltipPlacement, delaySeconds:Float = 0.8, ?hoverGroup:TooltipHoverGroup,
			groupVisible:Bool = false, ?boundsProvider:Void->Rect, startAtAnchorMiddle:Bool = false,
			fillAnchor:Bool = false, ?showWhen:Void->Bool, requirePointerMovement:Bool = false,
			dismissRevision:Int = 0) {
		if (anchor == null || content == null) throw new Exception("Tooltip requires an anchor and content view");
		this.key = new Key(key);
		this.anchor = anchor;
		this.content = content;
		this.x = x;
		this.y = y;
		this.placement = placement;
		this.delaySeconds = delaySeconds;
		this.hoverGroup = hoverGroup;
		this.groupVisible = groupVisible;
		this.boundsProvider = boundsProvider;
		this.startAtAnchorMiddle = startAtAnchorMiddle;
		this.fillAnchor = fillAnchor;
		this.showWhen = showWhen;
		this.requirePointerMovement = requirePointerMovement;
		this.dismissRevision = dismissRevision;
	}

	public function build(context:BuildContext):ViewRoot {
		if (!hoverEnabled) return context.withScope(key, () -> anchor.build(context));
		if (placement != null) return buildPositioned(context);
		return context.withScope(key, () -> {
			var state:State<Bool> = context.state(context.id("visible"), false);
			var focused = context.state(context.id("focused"), false);
			var pointer = context.scopedState(context.id("pointer-state"),
				() -> new TooltipPointerState()).value;
			if (pointer.dismissRevision != dismissRevision) {
				pointer.dismissRevision = dismissRevision;
				pointer.suppressed = true;
			}
			var visible = (state.value || focused.value) && !pointer.suppressed;
			// Preserve signed zero for explicit coordinates rather than treating -0 as the default +0.
			var defaultPosition = x == 0.0 && 1.0 / x > 0.0 && y == -28.0;
			var tooltipStyle = defaultPosition
				? (visible ? defaultVisibleStyle() : defaultHiddenStyle()) : inlineTooltipStyle(x,
				y,
				visible);
			var tooltip = new AnonymousTooltipContent(content, tooltipStyle, visible);
			var rootStyle = fillAnchor ? fillRootStyle() : fitRootStyle();
			var anchorModifier = new RootModifier();
			anchorModifier.on(UiEventKind.HoverEnter, _ -> {
				focused.update(false);
				pointer.suppressed = false;
				state.update(!requirePointerMovement && (showWhen == null || showWhen()));
			});
			if (requirePointerMovement) anchorModifier.on(UiEventKind.PointerMove, event -> {
				var moved = !pointer.known || pointer.x != event.x || pointer.y != event.y;
				pointer.x = event.x;
				pointer.y = event.y;
				pointer.known = true;
				if (moved && (!state.value || pointer.suppressed) && (showWhen == null || showWhen())) {
					pointer.suppressed = false;
					state.update(true);
				}
			});
			anchorModifier.on(UiEventKind.Focus, event -> {
				pointer.suppressed = false;
				focused.update(!context.interactionStates.peek(event.target).contains(StyleState.Hovered)
					&& (showWhen == null || showWhen()));
			}, UiEventPhase.Capture);
			anchorModifier.on(UiEventKind.Blur, _ -> {
				focused.update(false);
			}, UiEventPhase.Capture);
			anchorModifier.on(UiEventKind.FocusLost, _ -> {
				focused.update(false);
			}, UiEventPhase.Capture);
			anchorModifier.on(UiEventKind.HoverLeave, _ -> {
				state.update(false);
			});
			var root = context.withScope(new Key("layers"), () -> {
				var rootId = context.rootId("stack");
				var result = context.styled(rootId, LayoutVisualKind.Box,
					new StyleIdentity(LayerType, key.rawValue, key.rawValue), rootStyle);
				var rootComputed = result.computedStyle;
				var anchorNode = context.withStyleParent(rootComputed,
					() -> context.withScope(new Key("anchor"),
					() -> context.build(anchor, anchorModifier)));
				var tooltipNode = context.withStyleParent(rootComputed,
					() -> context.withScope(new Key("tooltip"), () -> tooltip.build(context)));
				result.add(anchorNode);
				result.add(tooltipNode);
				return result;
			});
			var tooltipNode = root.children[1];
			var tooltipNodeStyle = tooltipNode.style;
			tooltipNodeStyle.visible = visible;
			// At its offset from the anchor, kept inside the viewport and no wider than it allows.
			tooltipNodeStyle.width = LayoutAxis.fit(0, (context.viewportWidth - 2 * EDGE).max(1));
			tooltipNode.style = tooltipNodeStyle;
			tooltipNode.anchor = new LayoutAnchor(AnchorTarget.Node(root.id.value), margin: EDGE);
			tooltipNode.hitTestBehavior = HitTestBehavior.None;
			root.hitTestSelf = false;
			return root;
		});
	}
	function buildPositioned(context:BuildContext):RenderNode {
		return context.withScope(key, () -> {
			var state = context.scopedState(context.id("visible"), () -> false);
			var focused = context.state(context.id("focused"), false);
			var pointer = context.scopedState(context.id("pointer-state"),
				() -> new TooltipPointerState()).value;
			if (pointer.dismissRevision != dismissRevision) {
				pointer.dismissRevision = dismissRevision;
				pointer.suppressed = true;
			}
			var delay:Null<TooltipHoverDelay> = hoverGroup == null && delaySeconds > 0.0
				? context.resourceState(context.id("hover-delay"),
				() -> new TooltipHoverDelay(context.animations, value -> {
					state.update(value);
				}, delaySeconds), value -> value.dispose()).value
					: null;
			if (delay != null) delay.durationSeconds = delaySeconds;
			var style = new LayoutStyle();
			style.clipToParent = false;
			if (fillAnchor) style.width = LayoutAxis.grow();
			var root = context.createNode(context.rootId("layers"), LayoutVisualKind.Box, style);
			root.hitTestSelf = false;
			var headerModifier = new RootModifier();
			if (fillAnchor) headerModifier.width = LayoutAxis.stretch();
			headerModifier.on(UiEventKind.Focus, event -> {
				pointer.suppressed = false;
				focused.update(!context.interactionStates.peek(event.target).contains(StyleState.Hovered)
					&& (showWhen == null || showWhen()));
			}, UiEventPhase.Capture);
			headerModifier.on(UiEventKind.Blur, _ -> {
				focused.update(false);
			}, UiEventPhase.Capture);
			headerModifier.on(UiEventKind.FocusLost, _ -> {
				focused.update(false);
			}, UiEventPhase.Capture);
			headerModifier.on(UiEventKind.HoverEnter, _ -> {
				focused.update(false);
				pointer.suppressed = false;
				if (!requirePointerMovement && (showWhen == null || showWhen())) {
					var d = delay;
					if (hoverGroup != null) hoverGroup.enter(key.rawValue);
					else if (d != null) d.start();
					else state.update(true);
				}
			});
			if (requirePointerMovement) headerModifier.on(UiEventKind.PointerMove, event -> {
				var moved = !pointer.known || pointer.x != event.x || pointer.y != event.y;
				pointer.x = event.x;
				pointer.y = event.y;
				pointer.known = true;
				if (moved && (!state.value || pointer.suppressed) && (showWhen == null || showWhen())) {
					pointer.suppressed = false;
					var d = delay;
					if (hoverGroup != null) hoverGroup.enter(key.rawValue);
					else if (d != null) d.start();
					else state.update(true);
				}
			});
			headerModifier.on(UiEventKind.HoverLeave, _ -> {
				var d = delay;
				if (hoverGroup != null) hoverGroup.leave(key.rawValue);
				else if (d != null) d.cancel();
				else state.update(false);
			});
			headerModifier.on(UiEventKind.PointerDown, _ -> {
				var d = delay;
				if (hoverGroup != null) hoverGroup.cancel();
				else if (d != null) d.cancel();
				else state.update(false);
			}, UiEventPhase.Capture);
			var header = context.build(anchor, headerModifier);
			root.add(header);
			var tipStyle = new LayoutStyle {
				positioning = LayoutPositioning.Absolute,
				overlay = true,
				clipToParent = false,
				visible = (focused.value || (hoverGroup == null ? state.value : groupVisible)) && !pointer.suppressed,
				padding = new Insets(PADDING, 7, PADDING, 7)
			};
			var tipId = context.id("tooltip");
			var identity = new StyleIdentity(WidgetType, key.rawValue, key.rawValue);
			var computed = context.resolveStyled(tipId, identity, tipStyle);
			var tip = context.createResolvedNode(tipId, LayoutVisualKind.Custom, computed.toNodeStyle());
			context.applyStyled(tip, identity, computed);
			// A hidden tooltip builds no content: showing it rebuilds. The tooltip owns the box around its content, at most 300
			// wide and as the rail allows; the content's own root is the content view's.
			var rail = boundsProvider == null ? null : boundsProvider();
			var railWidth = rail == null ? context.viewportWidth : rail.width;
			if (tipStyle.visible) {
				var boxStyle = new LayoutStyle();
				boxStyle.width = LayoutAxis.fit(0, (railWidth - 2 * (EDGE + PADDING)).clamp(1, 300));
				var box = context.createNode(context.rootId("tooltip-content"), LayoutVisualKind.Box, boxStyle);
				box.hitTestSelf = false;
				box.add(context.withStyleParent(computed,
					() -> context.withScope(new Key("content"), () -> content.build(context))));
				tip.add(box);
			}
			// Below its header (from the header's middle with startAtAnchorMiddle), above it, or beside it centred and on
			// the other side when it does not fit; kept inside the rail.
			var beside = placement == Right;
			tip.anchor = new LayoutAnchor(AnchorTarget.Node(header.id.value),
				side: beside ? AnchorSide.After : placement == Above ? AnchorSide.Above : AnchorSide.Below,
				gap: beside ? 8.0 : 4.0, align: beside || startAtAnchorMiddle ? 0.5 : 0.0, boxAlign: beside ? 0.5 : 0.0,
				flip: beside, within: rail == null ? AnchorBounds.Viewport : AnchorBounds.Area(rail), margin: EDGE);
			// The overlay must never extend the tab's hover area into the editor.
			tip.hitTestBehavior = HitTestBehavior.None;
			root.add(tip);
			return root;
		});
	}
}

private class AnonymousTooltipContent implements View {
	final content:View;
	final style:LayoutStyle;
	/** A hidden tooltip keeps its node, so it can show and be positioned, but builds no content until it is shown. */
	final showContent:Bool;

	public function new(content:View, style:LayoutStyle, showContent:Bool) {
		this.content = content;
		this.style = style;
		this.showContent = showContent;
	}

	public function build(context:BuildContext):ViewRoot {
		var nodeId = context.rootId("tooltip");
		var node = context.styled(nodeId, LayoutVisualKind.Custom,
			new StyleIdentity(Tooltip.WidgetType, "tooltip", "tooltip"), style);
		var computed = node.computedStyle;
		if (showContent) {
			var child = context.withStyleParent(computed,
				() -> context.withScope(new Key("content"), () -> content.build(context)));
			node.add(child);
		}
		return node;
	}
}

private class TooltipPointerState {
	public var dismissRevision:Int = -1;
	public var suppressed:Bool = false;
	public var known:Bool = false;
	public var x:Float = 0;
	public var y:Float = 0;
	public function new() {}
}

/** Preferred side of a tooltip, independent of hover timing. */
enum TooltipPlacement {
	/** Under the anchor. */
	Below;
	/** Over the anchor. */
	Above;
	/** To the anchor's right. */
	Right;
}

/** The rest before a tooltip shows: started when the pointer comes over its anchor, cancelled when it leaves. */
class TooltipHoverDelay implements DelayedAnimation implements Disposable {
	final scheduler:AnimationScheduler;
	final changed:Bool->Void;
	var remaining:Float = 0;
	var pending:Bool = false;
	var disposed:Bool = false;

	/** How long the pointer must rest before the tooltip shows. */
	public var durationSeconds:Float;

	/** A delay that calls `changed` with true once `delaySeconds` pass after `start`, and with false when cancelled. */
	public function new(scheduler:AnimationScheduler, @:escaping changed:Bool->Void, delaySeconds:Float = 0.8) {
		this.durationSeconds = delaySeconds;
		this.scheduler = scheduler;
		this.changed = changed;
	}

	/** Starts the delay again. */
	public function start():Void {
		if (disposed)
			return;
		pending = true;
		remaining = durationSeconds;
		changed(false);
		scheduler.track(this);
	}

	/** Stops the delay and hides the tooltip. */
	public function cancel():Void {
		scheduler.remove(this);
		pending = false;
		remaining = 0;
		changed(false);
	}

	public function advance(deltaSeconds:Float):Bool {
		if (!pending || disposed)
			return false;
		remaining -= deltaSeconds;
		if (remaining > 1e-6)
			return true;
		remaining = 0;
		pending = false;
		changed(true);
		return false;
	}

	public function delaySeconds():Float
		return pending ? remaining.max(0) : 0;

	public function dispose():Void {
		scheduler.remove(this);
		disposed = true;
		pending = false;
	}
}

/**
 * Shared hover timing lets neighboring labels switch without restarting the delay. The scheduler tracks its `wait`, a
 * delayed animation, so the host sleeps until the delay ends instead of drawing a frame on every display refresh while
 * the pointer rests.
 */
class TooltipHoverGroup implements Animation implements Disposable {
	final scheduler:AnimationScheduler;
	final changed:Null<String>->Void;
	final wait:TooltipGroupWait;
	var hovered:Null<String>;
	var visible:Null<String>;
	var remaining:Float = 0;
	/** How long the pointer must rest before the group's first tooltip shows. */
	public var delaySeconds:Float;

	/** A group calling `changed` with the key of the tooltip to show, or null for none. */
	public function new(scheduler:AnimationScheduler, @:escaping changed:Null<String>->Void, delaySeconds:Float) {
		this.scheduler = scheduler;
		this.changed = changed;
		this.delaySeconds = delaySeconds;
		wait = new TooltipGroupWait(this);
	}

	/** Seconds until the group shows or hides a tooltip, while it waits to. */
	public function waitSeconds():Float
		return remaining > 0 ? remaining : 0;

	/**
	 * The pointer came over the tooltip `key`: shows it after the delay, or at once when another of the group is
	 * showing.
	 */
	public function enter(key:String):Void {
		hovered = key;
		if (visible != null || delaySeconds <= 0) {
			remaining = 0;
			scheduler.remove(wait);
			show(key);
		} else {
			remaining = delaySeconds;
			scheduler.track(wait);
		}
	}

	/** The pointer left the tooltip `key`. */
	public function leave(key:String):Void {
		if (hovered != key) return;
		hovered = null;
		if (visible == null) {
			remaining = 0;
			scheduler.remove(wait);
		} else {
			remaining = 0.4;
			scheduler.track(wait);
		}
	}

	/** Hides the group's tooltips and resets the delay. */
	public function cancel():Void {
		hovered = null;
		remaining = 0;
		scheduler.remove(wait);
		show(null);
	}

	function show(key:Null<String>):Void {
		visible = key;
		changed(key);
	}

	public function advance(deltaSeconds:Float):Bool {
		remaining -= deltaSeconds;
		if (remaining > 1e-6) return true;
		remaining = 0;
		show(hovered);
		return false;
	}

	public function dispose():Void scheduler.remove(wait);
}

/** What the scheduler tracks for a TooltipHoverGroup: it advances the group and reports the time left before it changes. */
private class TooltipGroupWait implements DelayedAnimation {
	final group:TooltipHoverGroup;

	/** The wait of `group`. */
	public function new(group:TooltipHoverGroup)
		this.group = group;

	/** Advances the group's delay. */
	public function advance(deltaSeconds:Float):Bool
		return group.advance(deltaSeconds);

	/** The group's remaining delay. */
	public function delaySeconds():Float
		return group.waitSeconds();
}

/** Lift tooltip surfaces out of clipped stacking contexts before layout. */
class TooltipOverlayHost implements View {
	final content:View;
	/** Hosts `content`, lifting its tooltips above it so a clipped container does not cut them off. */
	public function new(content:View) this.content = content;
	public function build(context:BuildContext):ViewRoot {
		var lifted = context.lazyState(context.id("lifted-tooltips"),
			() -> new haxeon.ui.IntNodeMap<{
				tip:RenderNode,
				anchor:RenderNode
			}>(16)).value;
		// Retained anchors must recover their tooltip before being reused.
		lifted.forEachValue(entry -> entry.anchor.add(entry.tip.detach()));
		lifted.clear();
		// Hosting lifts nodes out of its content's subtree, which only an overlay host may do.
		var root = content.build(context).node();
		var tooltips:Array<RenderNode> = [];
		root.walk(node -> {
			if (node.styleType == "tooltip") tooltips.push(node);
		});
		for (tip in tooltips) {
			var anchor = tip.parent;
			if (anchor == null) continue;
			lifted.set(tip.id.value, {tip: tip, anchor: anchor});
			root.add(tip.detach());
		}
		// A component that runs again alone rebuilds without the view, so what it made has tooltips still in their anchors
		// while the ones lifted by the build before stay in the overlay: both would carry one ID. Lift what it made in the place
		// of the tooltip it replaces. When the content is that component, its new root took the overlay's place (and the
		// lifted tooltips, which its boundary keeps as the caller's).
		context.onPatched = patched -> {
			var overlay = context.currentRoot(root);
			var made:Array<RenderNode> = [];
			patched.walk(node -> {
				if (node.styleType == "tooltip" && node.parent != overlay) made.push(node);
			});
			for (tip in made) {
				var anchor = tip.parent;
				if (anchor == null) continue;
				var id = tip.id.value;
				var existing = lifted.get(id);
				var entry = {tip: tip, anchor: anchor};
				lifted.set(id, entry);
				if (existing == null) {
					overlay.add(tip.detach());
					continue;
				}
				var previous = existing.tip;
				tip.detach();
				if (previous.parent == overlay) previous.replaceWith(tip);
				else overlay.add(tip);
			}
		};
		return root;
	}
}
