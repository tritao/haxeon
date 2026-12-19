package haxeon.ui.widgets.overlays;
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
class Popup implements View {
	static final SlotKey = new haxeon.ui.core.Key("popup");

	/** The style type of the popup's root, "popup". */
	public static final Kind = new StyleType("popup");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The style type of its backdrop, "popup-backdrop". */
	public static final BackdropType = new StyleType("popup-backdrop");

	/** The style type of its content panel, "popup-content". */
	public static final ContentType = new StyleType("popup-content");

	/** The theme's rules for the popup, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(ContentType), [
			StyleValue.padding(new Insets(8.0, 8.0, 8.0, 8.0)),
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surface)
		].concat(StyleValue.radiusAll(5.0))),
		ThemeRules.background(BackdropType, \ThemeTokens.overlayBackdrop)
	];

	/* A backdrop that does not dim. */
	static final BackdropSource = new StyleSource("local", "popup-backdrop", -1, "local");

	/* A menu surface's own panel values. */
	static final MenuSurfaceSource = new StyleSource("local", "popup-content", -1, "local");

	final child:View;

	/** Its left edge, in its parent's coordinates, on a whole unit (see `snap`). */
	public final x:Float;

	/** Its top edge, in its parent's coordinates, on a whole unit (see `snap`). */
	public final y:Float;

	/** The popup's box. */
	public final style:LayoutStyle;
	/**
	 * The rectangle the popup opens at, in viewport coordinates, such as a pointer position; the layout places it below,
	 * or above when there is more room there, from its measured size (`LayoutAnchor`). Its edges are on whole units.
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
	public final onOutsideClick:Null<UiEvent->Bool>;

	/** Called when the user dismisses it; the caller removes it. */
	public final onDismiss:Void->Void;
	internal var hasDismissHandler(default, null):Bool;

	/**
	 * A popup showing `child` at (`x`, `y`) in its parent; the rest is given by name (`label: "Menu", modal: false`).
	 * Throws without content or with a position that is not finite.
	 */
	public function new(child:View, x:Float = 0.0, y:Float = 0.0, ?style:LayoutStyle, ?onDismiss:Void->Void,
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
			?onOutsideClick:UiEvent->Bool, ?styleId:String) {
		this.styleId = styleId;
		if (child == null || !finite(x)
			|| !finite(y)) throw new Exception("Popup requires content and a finite parent-relative position");
		this.child = child;
		this.x = snap(x);
		this.y = snap(y);
		this.style = style ?? new LayoutStyle();
		hasDismissHandler = onDismiss != null;
		this.onDismiss = onDismiss == null ? () -> {}
			: onDismiss;
		this.anchor = anchor == null ? null : snapRect(anchor);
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
		this.onOutsideClick = onOutsideClick;
	}

	/**
	 * A position on a whole layout unit. A popup opened at a pointer gets a fractional one, and a panel there straddles
	 * pixels: its border and its rows' edges are spread over two pixel rows each and look soft, where a popup opened at
	 * a laid-out box's edge is crisp. Snapped, both are alike.
	 */
	static inline function snap(value:Float):Float
		return Math.round(value);

	/** `rect` with each edge on a whole layout unit. */
	static function snapRect(rect:Rect):Rect {
		var left = snap(rect.x), top = snap(rect.y);
		return new Rect(left, top, snap(rect.x + rect.width) - left, snap(rect.y + rect.height) - top);
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withSlot(SlotKey, () -> {
			var rootStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				overlay = true,
				zIndex = layerZIndex
			};
			var rootId = context.rootId("popup-layer");
			var root = context.styled(rootId, LayoutVisualKind.Box,
				new StyleIdentity(Kind, styleId), rootStyle);
			root.hitTestSelf = false;
			root.focusTrap = modal;
			if (label != null) root.semantics = new Semantics(AccessibilityRole.Group, label);

			var backdropStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				zIndex = layerZIndex,
				visible = modal || dismissOnOutside
			};
			var color = backdropColor == null ? context.theme.tokens.overlayBackdrop : cast backdropColor;
			backdropStyle.background = modal && dimBackdrop ? color : Color.rgba(0.0, 0.0, 0.0, 0.0);
			var backdropId = context.id("backdrop");
			var backdropIdentity = new StyleIdentity(BackdropType, "backdrop");
			var backdropComputed = context.resolveStyled(backdropId, backdropIdentity, backdropStyle);
			if (!modal || !dimBackdrop) {
				var edited = backdropComputed.edit();
				edited.setColor(StyleProperty.Background, Color.rgba(0.0, 0.0, 0.0, 0.0),
					BackdropSource);
				backdropComputed = edited.build();
			}
			var backdrop = context.createResolvedNode(backdropId, LayoutVisualKind.Box, backdropComputed.toNodeStyle());
			context.applyStyled(backdrop, backdropIdentity, backdropComputed);
			if (dismissOnOutside && (hasDismissHandler || onOutsideClick != null)) backdrop.on(UiEventKind.Click,
				event -> {
					if (onOutsideClick == null || !onOutsideClick(event)) onDismiss();
					event.stopPropagation();
				});
			root.add(backdrop);

			var panelStyle = style;
			panelStyle.positioning = LayoutPositioning.Absolute;
			// An anchored panel is placed by the layout; its position would offset it from there.
			panelStyle.positionX = anchor == null ? x : 0.0;
			panelStyle.positionY = anchor == null ? y : 0.0;
			panelStyle.zIndex = layerZIndex + 1;
			var panelId = context.id("popup-content");
			var panelIdentity = new StyleIdentity(ContentType, styleId);
			var panelComputed = context.resolveStyled(panelId, panelIdentity, panelStyle);
			if (menuSurface) {
				var source = MenuSurfaceSource;
				var edited = panelComputed.edit();
				edited.setColor(StyleProperty.Background, context.theme.tokens.surface, source);
				edited.setColor(StyleProperty.BorderColor, context.theme.tokens.border, source);
				edited.setNumber(StyleProperty.BorderWidth, 1.0, source);
				edited.setInsets(StyleProperty.Padding, panelStyle.padding, source);
				edited.setNumber(StyleProperty.RadiusTopLeft, 6.0, source);
				edited.setNumber(StyleProperty.RadiusTopRight, 6.0, source);
				edited.setNumber(StyleProperty.RadiusBottomRight, 6.0, source);
				edited.setNumber(StyleProperty.RadiusBottomLeft, 6.0, source);
				edited.setColor(StyleProperty.ShadowColor, context.theme.tokens.selectionPopupShadow, source);
				edited.setNumber(StyleProperty.ShadowOffsetY, 6.0, source);
				edited.setNumber(StyleProperty.ShadowBlur, 20.0, source);
				panelComputed = edited.build();
			}
			var panel = context.createResolvedNode(panelId, LayoutVisualKind.Box, panelComputed.toNodeStyle());
			context.applyStyled(panel, panelIdentity, panelComputed);
			var content = context.withStyleParent(panelComputed,
				() -> context.buildKeyed(new Key("content"), child));
			// Below the anchor, above it when there is more room there, and kept inside the layer.
			if (anchor != null) panel.anchor = new LayoutAnchor(AnchorTarget.Area(anchor),
				side: AnchorSide.Below,
				flip: true, flipCross: flipHorizontally, within: AnchorBounds.Node(root.id.value),
				margin: viewportMargin.max(0.0));
			panel.add(content);
			root.add(panel);
			root.on(UiEventKind.KeyDown, event -> {
				if (event.key == UiKey.Escape && dismissOnEscape && hasDismissHandler) {
					event.preventDefault();
					onDismiss();
				}
			});
			return root;
		});
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}
