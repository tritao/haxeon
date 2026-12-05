package haxeon.ui.widgets.overlays;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutAnchor.AnchorSide;
import haxeon.ui.LayoutAnchor.AnchorBounds;
import haxeon.ui.LayoutAnchor.AnchorTarget;
import haxeon.ui.LayoutAnchor;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.ComputedStyle;

/** Parent-sized popup layer with optional modal focus and outside-click dismissal. */
class Popup implements View {
	/* A backdrop that does not dim. */
	static final BackdropSource = new StyleSource("local", "popup-backdrop", -1, "local");

	/* A menu surface's own panel values. */
	static final MenuSurfaceSource = new StyleSource("local", "popup-content", -1, "local");

	final key:Key;
	final child:View;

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
	public final onOutsideClick:Null<UiEvent->Bool>;

	/** Called when the user dismisses it; the caller removes it. */
	public final onDismiss:Void->Void;
	internal var hasDismissHandler(default, null):Bool;

	/**
	 * A popup showing `child` at (`x`, `y`) in its parent; the rest is given by name (`label: "Menu", modal: false`).
	 * Throws without content or with a position that is not finite.
	 */
	public function new(key:String,
			child:View, x:Float = 0.0, y:Float = 0.0, ?style:LayoutStyle, ?onDismiss:Void->Void,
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
			?onOutsideClick:UiEvent->Bool) {
		if (child == null || !finite(x)
			|| !finite(y)) throw "Popup requires content and a finite parent-relative position";
		this.key = new Key(key);
		this.child = child;
		this.x = x;
		this.y = y;
		this.style = style ?? new LayoutStyle();
		hasDismissHandler = onDismiss != null;
		this.onDismiss = onDismiss == null ? () -> {}
			: onDismiss;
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
		this.onOutsideClick = onOutsideClick;
	}

	public function body(context:BuildContext):ViewRoot {
		return context.withScope(key, () -> {
			var rootStyle = new LayoutStyle();
			rootStyle.width = LayoutAxis.grow();
			rootStyle.height = LayoutAxis.grow();
			rootStyle.positioning = LayoutPositioning.Absolute;
			rootStyle.overlay = true;
			rootStyle.zIndex = layerZIndex;
			var rootId = context.rootId("popup-layer");
			var root = context.styled(rootId, LayoutVisualKind.Box,
				new StyleIdentity("popup", key.rawValue, key.rawValue, null, ["popup"]), rootStyle);
			root.hitTestSelf = false;
			root.focusTrap = modal;
			if (label != null) root.semantics = new Semantics(AccessibilityRole.Group, label);

			var backdropStyle = new LayoutStyle();
			backdropStyle.width = LayoutAxis.grow();
			backdropStyle.height = LayoutAxis.grow();
			backdropStyle.positioning = LayoutPositioning.Absolute;
			backdropStyle.zIndex = layerZIndex;
			backdropStyle.visible = modal || dismissOnOutside;
			var color = backdropColor == null ? context.theme.tokens.overlayBackdrop : cast backdropColor;
			backdropStyle.background = modal && dimBackdrop ? color : Color.rgba(0.0, 0.0, 0.0, 0.0);
			var backdropId = context.id("backdrop");
			var backdropIdentity = new StyleIdentity("popup-backdrop", "backdrop", "backdrop", null, ["popup"]);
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
			var panelIdentity = new StyleIdentity("popup-content", key.rawValue, key.rawValue, null, ["popup"]);
			var panelComputed = context.resolveStyled(panelId, panelIdentity, panelStyle);
			if (menuSurface) {
				var source = MenuSurfaceSource;
				var edited = panelComputed.edit();
				edited.setColor(StyleProperty.Background, Color.rgba(0.0, 0.0, 0.0, 0.0), source);
				edited.setInsets(StyleProperty.Padding, panelStyle.padding, source);
				edited.setNumber(StyleProperty.RadiusTopLeft, 0.0, source);
				edited.setNumber(StyleProperty.RadiusTopRight, 0.0, source);
				edited.setNumber(StyleProperty.RadiusBottomRight, 0.0, source);
				edited.setNumber(StyleProperty.RadiusBottomLeft, 0.0, source);
				panelComputed = edited.build();
			}
			var panel = context.createResolvedNode(panelId, LayoutVisualKind.Box, panelComputed.toNodeStyle());
			context.applyStyled(panel, panelIdentity, panelComputed);
			if (menuSurface) {
				var surfaceStyle = new LayoutStyle();
				surfaceStyle.width = LayoutAxis.grow();
				surfaceStyle.height = LayoutAxis.grow();
				surfaceStyle.positioning = LayoutPositioning.Absolute;
				surfaceStyle.zIndex = -1;
				surfaceStyle.clipToParent = false;
				var surface = context.createNode(context.rootId("popup-surface"), LayoutVisualKind.Custom,
					surfaceStyle);
				surface.hitTestSelf = false;
				var background = context.theme.tokens.surface;
				var border = context.theme.tokens.border;
				surface.onPaint((canvas, geometry) -> {
					var width = geometry.width;
					var height = geometry.height;
					if (width <= 2.0 || height <= 2.0) return;
					canvas.fillRoundedRect(new Rect(0.0, 0.0, width, height), 6.0, border);
					canvas.fillRoundedRect(new Rect(1.0, 1.0, width - 2.0, height - 2.0), 5.0, background);
				});
				panel.add(surface);
				var shadowStyle = new LayoutStyle();
				shadowStyle.width = LayoutAxis.grow();
				shadowStyle.height = LayoutAxis.grow();
				shadowStyle.positioning = LayoutPositioning.Absolute;
				shadowStyle.zIndex = layerZIndex + 1;
				var shadowLayer = context.createNode(context.rootId("popup-shadow"), LayoutVisualKind.Custom,
					shadowStyle);
				shadowLayer.hitTestSelf = false;
				var shadow = context.theme.tokens.selectionPopupShadow;
				// A soft key shadow lifts the menu; a tight contact shadow at half
				// strength defines its edge against similarly coloured content.
				var contactShadow = Color.rgba(shadow.red, shadow.green, shadow.blue, shadow.alpha * 0.5);
				shadowLayer.onPaint((canvas, geometry) -> {
					var bounds = panel.resolved;
					if (bounds == null) return;
					var rect = new Rect(bounds.x - geometry.x, bounds.y - geometry.y, bounds.width, bounds.height);
					var corners = [6.0, 6.0, 6.0, 6.0];
					canvas.drawBoxShadow(rect, 0.0, 6.0, 20.0, 0.0, corners, shadow);
					canvas.drawBoxShadow(rect, 0.0, 1.0, 3.0, 0.0, corners, contactShadow);
				});
				root.add(shadowLayer);
			}
			var content = context.withStyleParent(panelComputed,
				() -> context.withScope(new Key("content"), () -> child.build(context)));
			// Below the anchor, above it when there is more room there, and kept inside the layer.
			if (anchor != null) panel.layout.anchor = new LayoutAnchor(AnchorTarget.Area(anchor),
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
