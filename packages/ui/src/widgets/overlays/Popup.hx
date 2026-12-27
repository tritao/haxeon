package haxeon.ui.widgets.overlays;
import haxeon.ui.CornerRadii;
import haxeon.ui.LengthUnit;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.core.RenderNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutAnchor.AnchorSide;
import haxeon.ui.LayoutAnchor.AnchorBounds;
import haxeon.ui.LayoutAnchor.AnchorTarget;
import haxeon.ui.LayoutAnchor;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Key;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.Insets;

/** Parent-sized popup layer with optional modal focus and outside-click dismissal. */
struct Popup implements View implements Equatable {
	static final SlotKey = Key("popup");

	/** The style type of the popup's root, "popup". */
	public static final Kind = StyleType("popup");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The style type of its backdrop, "popup-backdrop". */
	public static final BackdropType = StyleType("popup-backdrop");

	/** The style type of its content panel, "popup-content". */
	public static final ContentType = StyleType("popup-content");

	/** The theme's rules for the popup, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(ContentType), [
			StyleValue.padding(Insets(0.5, 0.5, 0.5, 0.5), Rem),
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surface),
			StyleValue.radius(CornerRadii.all(5.0))
		]),
		ThemeRules.background(BackdropType, \ThemeTokens.overlayBackdrop)
	];

	/* A backdrop that does not dim. */
	static final BackdropSource = StyleSource("local", "popup-backdrop", -1, "local");

	/* A menu surface's own panel values. */
	static final MenuSurfaceSource = StyleSource("local", "popup-content", -1, "local");

	/** Its left edge, in its parent's coordinates. */
	public final x:Float;

	/** Its top edge, in its parent's coordinates. */
	public final y:Float;

	/** The popup's box. */
	public final style:LayoutStyle;
	/**
	 * The rectangle the popup opens at, in viewport coordinates, such as a pointer position; the layout places it below,
	 * or above when there is more room there, from its measured size (`LayoutAnchor`).
	 */
	public final anchor:Null<Rect>;

	/** The popup's accessible name. */
	public final label:Null<String>;

	/** Whether it keeps keyboard focus within itself. */
	public final modal:Bool;

	/** Whether the rest of the UI is dimmed behind it. */
	public final dimBackdrop:Bool;

	/** Whether a click outside it dismisses it. */
	public final dismissOnOutside:Bool;

	/** Whether Escape dismisses it. */
	public final dismissOnEscape:Bool;

	/** The color of the dimmed backdrop; the theme's when null. */
	public final backdropColor:Null<Color>;
	/** Absolute layer shared by the backdrop; content paints one layer above it. */
	public final layerZIndex:Int;
	/** Paint a square menu surface and its shadow beneath the popup content. */
	public final menuSurface:Bool;
	/** Space kept between an anchored popup and the window edges. */
	public final viewportMargin:Float;
	/**
	 * Open to the left of the anchor when the popup does not fit to its right
	 * but fits to its left, as native context menus do. Otherwise the popup is
	 * shifted to stay inside the layer.
	 */
	public final flipHorizontally:Bool;
	/** Handle an outside click (for example, a sibling menu trigger); true skips default dismissal. */
	public final onOutsideClick:Null<Handler<(UiEvent) -> Bool>>;

	/** Called when the user dismisses it; the caller removes it. Without one, the user cannot dismiss it. */
	public final onDismiss:Null<Handler<() -> Void>>;

	final child:Child;

	/**
	 * A popup showing `child` at (`x`, `y`) in its parent; the rest is given by name (`label: "Menu", modal: false`).
	 * Throws without content or with a position that is not finite.
	 */
	public function new(child:View, x:Float = 0.0, y:Float = 0.0, ?style:LayoutStyle, ?onDismiss:() -> Void,
			?anchor:Rect,
			?label:String,
			modal:Bool = true,
			dimBackdrop:Bool = true,
			dismissOnOutside:Bool = true,
			dismissOnEscape:Bool = true,
			?backdropColor:Color,
			layerZIndex:Int = 0,
			menuSurface:Bool = false,
			viewportMargin:Float = 0.0,
			flipHorizontally:Bool = false,
			?onOutsideClick:(UiEvent) -> Bool, ?styleId:String) {
		this.styleId = styleId;
		if (child == null || !finite(x)
			|| !finite(y)) {
			throw Exception("Popup requires content and a finite parent-relative position");
		}
		this.x = x;
		this.y = y;
		this.style = style ?? LayoutStyle();
		this.onDismiss = onDismiss == null ? null : Handler(onDismiss);
		this.child = Child(child);
		this.anchor = anchor;
		this.label = label;
		this.modal = modal;
		this.dimBackdrop = dimBackdrop;
		this.dismissOnOutside = dismissOnOutside;
		this.dismissOnEscape = dismissOnEscape;
		this.backdropColor = backdropColor;
		this.layerZIndex = layerZIndex;
		this.menuSurface = menuSurface;
		this.viewportMargin = viewportMargin;
		this.flipHorizontally = flipHorizontally;
		this.onOutsideClick = onOutsideClick == null ? null : Handler(onOutsideClick);
	}

	public function build(context:BuildContext):ViewRoot {
		var hasDismissHandler = onDismiss != null;
		return context.withSlot(SlotKey, () -> {
			var rootStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				overlay = true,
				zIndex = layerZIndex
			};
			var rootId = context.rootId("popup-layer");
			var root = context.styled(rootId, LayoutVisualKind.Box,
				StyleIdentity(Kind, styleId), rootStyle);
			root.hitTestSelf = false;
			root.focusTrap = modal;
			if (label != null) root.semantics = Semantics(AccessibilityRole.Group, label);

			var backdropStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				zIndex = layerZIndex,
				visible = modal || dismissOnOutside
			};
			var color = backdropColor == null ? context.theme.tokens.overlayBackdrop : cast backdropColor;
			backdropStyle.background = modal && dimBackdrop ? color : Color.rgba(0.0, 0.0, 0.0, 0.0);
			var backdropId = context.id("backdrop");
			var backdropIdentity = StyleIdentity(BackdropType, "backdrop");
			var backdropComputed = context.resolveStyled(backdropId, backdropIdentity, backdropStyle);
			if (!modal || !dimBackdrop) {
				var edited = backdropComputed.edit();
				edited.setColor(StyleProperty.Background, Color.rgba(0.0, 0.0, 0.0, 0.0),
					BackdropSource);
				backdropComputed = edited.build();
			}
			var backdrop = context.createResolvedNode(backdropId, LayoutVisualKind.Box, backdropComputed.toNodeStyle());
			context.applyStyled(backdrop, backdropIdentity, backdropComputed);
			if (dismissOnOutside && (hasDismissHandler || onOutsideClick != null)) {
				backdrop.on(UiEventKind.Click,
					event -> {
						final outside = onOutsideClick;
						if (outside == null || !outside.call(event)) onDismiss?.call();
						event.stopPropagation();
					});
			}
			if (modal) backdrop.on(UiEventKind.Scroll, event -> event.stopPropagation());
			root.add(backdrop);

			var panelStyle = style;
			panelStyle.positioning = LayoutPositioning.Absolute;
			// An anchored panel is placed by the layout; its position would offset it from there.
			panelStyle.positionX = anchor == null ? x : 0.0;
			panelStyle.positionY = anchor == null ? y : 0.0;
			panelStyle.zIndex = layerZIndex + 1;
			var panelId = context.id("popup-content");
			var panelIdentity = StyleIdentity(ContentType, styleId);
			var panelComputed = context.resolveStyled(panelId, panelIdentity, panelStyle);
			if (menuSurface) {
				var source = MenuSurfaceSource;
				var edited = panelComputed.edit();
				edited.setColor(StyleProperty.Background, context.theme.tokens.surface, source);
				edited.setColor(StyleProperty.BorderColor, context.theme.tokens.border, source);
				edited.setNumber(StyleProperty.BorderWidth, 1.0, source);
				edited.setInsets(StyleProperty.Padding, panelStyle.padding, source);
				edited.setRadii(StyleProperty.Radius, CornerRadii.all(6.0), source);
				edited.setColor(StyleProperty.ShadowColor, context.theme.tokens.selectionPopupShadow, source);
				edited.setNumber(StyleProperty.ShadowOffsetY, 6.0, source);
				edited.setNumber(StyleProperty.ShadowBlur, 20.0, source);
				panelComputed = edited.build();
			}
			var panel = context.createResolvedNode(panelId, LayoutVisualKind.Box, panelComputed.toNodeStyle());
			context.applyStyled(panel, panelIdentity, panelComputed);
			var content = context.withStyleParent(panelComputed,
				() -> context.buildKeyed(Key("content"), child.view));
			// Below the anchor, above it when there is more room there, and kept inside the layer.
			if (anchor != null) {
				panel.anchor = LayoutAnchor(AnchorTarget.Area(anchor),
					side: AnchorSide.Below,
					flip: true, flipCross: flipHorizontally, within: AnchorBounds.Node(root.id.value),
					margin: viewportMargin.max(0.0));
			}
			panel.add(content);
			// Trap wheel scroll at the popup surface so reaching the end of an inner list does not scroll the page beneath.
			panel.on(UiEventKind.Scroll, event -> event.stopPropagation());
			root.add(panel);
			root.on(UiEventKind.KeyDown, event -> {
				if (event.key == UiKey.Escape && dismissOnEscape && hasDismissHandler) {
					event.preventDefault();
					onDismiss?.call();
				}
			});
			return root;
		});
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}
