package haxeon.ui.widgets.overlays;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;

/** Centered modal composition with trapped keyboard focus and dismissal hooks. */
class Dialog implements View {
	static final Slot = new haxeon.ui.core.Key("dialog");

	/** The style type of the dialog's root, "dialog". */
	public static final Kind = new StyleType("dialog");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The style type of its backdrop, "dialog-backdrop". */
	public static final BackdropType = new StyleType("dialog-backdrop");

	/** The style type of the box that centres its panel, "dialog-center". */
	public static final CenterType = new StyleType("dialog-center");

	/** The style type of its panel, "dialog-panel". */
	public static final PanelType = new StyleType("dialog-panel");

	/** The style type of its title, "dialog-heading". */
	public static final HeadingType = new StyleType("dialog-heading");

	/** The theme's rules for the dialog, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.background(BackdropType, \ThemeTokens.overlayBackdrop),
		ThemeRules.rule(ThemeRules.select(PanelType), [
			StyleValue.padding(new Insets(24.0, 24.0, 24.0, 24.0)),
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surface),
			StyleValue.number(StyleProperty.ChildGap, 16.0)
		].concat(StyleValue.radiusAll(8.0))),
		ThemeRules.textColor(HeadingType, \ThemeTokens.textPrimary)
	];

	final content:View;

	/** The dialog's title, which also names it to assistive technology. */
	public final title:String;

	/** Its width, in logical pixels. */
	public final width:Float;

	/** Whether a click outside it dismisses it. */
	public final dismissOnOutside:Bool;

	/** Whether Escape dismisses it. */
	public final dismissOnEscape:Bool;

	/** Called when the user dismisses it; the caller removes it. */
	public final onDismiss:Void->Void;
	internal var hasDismissHandler(default, null):Bool;

	/** A modal dialog titled `title` showing `content`, `width` pixels wide. */
	public function new(title:String, content:View, ?onDismiss:Void->Void, width:Float = 440.0,
			dismissOnOutside:Bool = true, dismissOnEscape:Bool = true, ?styleId:String) {
		this.styleId = styleId;
		if (content == null || !finite(width)
			|| width <= 0.0) throw new Exception("Dialog requires content and a positive finite width");
		this.title = title == null ? "" : title;
		this.content = content;
		this.width = width;
		hasDismissHandler = onDismiss != null;
		this.onDismiss = onDismiss == null ? () -> {}
			: onDismiss;
		this.dismissOnOutside = dismissOnOutside;
		this.dismissOnEscape = dismissOnEscape;
	}

	public function build(context:BuildContext):ViewRoot {
		return context.withScope(Slot, () -> {
			var rootStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				overlay = true
			};
			var rootId = context.rootId("dialog");
			var root = context.styled(rootId, LayoutVisualKind.Box,
				new StyleIdentity(Kind, styleId), rootStyle);
			root.focusTrap = true;
			root.hitTestSelf = false;
			var semantics = new Semantics(AccessibilityRole.Dialog, title);
			semantics.states |= AccessibilityState.Modal;
			if (hasDismissHandler) semantics.actions |= AccessibilityAction.Dismiss;
			root.semantics = semantics;

			var backdropStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute
			};
			var backdropId = context.id("backdrop");
			var backdrop = context.styled(backdropId, LayoutVisualKind.Box,
				new StyleIdentity(BackdropType, "backdrop"), backdropStyle);
			if (dismissOnOutside && hasDismissHandler) backdrop.on(UiEventKind.Click, event -> {
				onDismiss();
				event.stopPropagation();
			});
			root.add(backdrop);

			var centerStyle = new LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				zIndex = 1,
				childAlignX = LayoutAlignmentX.Center,
				childAlignY = LayoutAlignmentY.Center,
				childDistribution = LayoutDistribution.Center
			};
			var centerId = context.id("dialog-center");
			var center = context.styled(centerId, LayoutVisualKind.Box,
				new StyleIdentity(CenterType, "center"), centerStyle);
			var panelStyle = new LayoutStyle();
			panelStyle.width = LayoutAxis.fixed(width);
			var panelId = context.id("dialog-panel");
			var panel = context.styled(panelId, LayoutVisualKind.Box,
				new StyleIdentity(PanelType, "panel"), panelStyle);
			var panelComputed = panel.computedStyle;
			if (!title.isEmpty()) {
				var heading = context.withStyleParent(panelComputed,
					() -> context.withScope(new Key("title"), () -> {
						var headingId = context.id("heading");
						var headingIdentity = new StyleIdentity(HeadingType, "title");
						var headingComputed = context.resolveStyled(headingId, headingIdentity, new LayoutStyle());
						var node = context.createResolvedNode(headingId, LayoutVisualKind.Text,
							headingComputed.toNodeStyle());
						context.applyStyled(node, headingIdentity, headingComputed);
						node.text = title;
						node.textColor = headingComputed.getColor(haxeon.ui.style.StyleProperty.TextColor);
						node.textStyle =
							node.textStyle.withFontSize(headingComputed.getNumber(haxeon.ui.style.StyleProperty
							.FontSize))
							.withLetterSpacing(headingComputed.getNumber(haxeon.ui.style.StyleProperty.LetterSpacing));
						node.semantics = new Semantics(AccessibilityRole.Heading, title);
						return node;
					}));
				panel.add(heading);
			}
			var child = context.withStyleParent(panelComputed,
				() -> context.withScope(new Key("content"), () -> content.build(context)));
			panel.add(child);
			center.add(panel);
			root.add(center);
			root.on(UiEventKind.KeyDown, event -> {
				if (event.key == UiKey.Escape && dismissOnEscape && hasDismissHandler) {
					event.preventDefault();
					onDismiss();
				}
			});
			if (hasDismissHandler) root.on(UiEventKind.Activate, event -> {
				if (event.target.equals(root.id)) onDismiss();
			});
			return root;
		});
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}
