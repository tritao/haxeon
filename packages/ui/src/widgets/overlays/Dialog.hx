package haxeon.ui.widgets.overlays;
import haxeon.ui.CornerRadii;
import haxeon.ui.LengthUnit;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Handler;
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
struct Dialog implements View implements Equatable {
	static final SlotKey = Key("dialog");

	/** The style type of the dialog's root, "dialog". */
	public static final Kind = StyleType("dialog");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The style type of its backdrop, "dialog-backdrop". */
	public static final BackdropType = StyleType("dialog-backdrop");

	/** The style type of the box that centres its panel, "dialog-center". */
	public static final CenterType = StyleType("dialog-center");

	/** The style type of its panel, "dialog-panel". */
	public static final PanelType = StyleType("dialog-panel");

	/** The style type of its title, "dialog-heading". */
	public static final HeadingType = StyleType("dialog-heading");

	/** The theme's rules for the dialog, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.background(BackdropType, \ThemeTokens.overlayBackdrop),
		ThemeRules.rule(ThemeRules.select(PanelType), [
			StyleValue.padding(Insets(1.5, 1.5, 1.5, 1.5), Rem),
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surface),
			StyleValue.length(StyleProperty.ChildGap, 1.0, Rem),
			StyleValue.radius(CornerRadii.all(8.0))
		]),
		ThemeRules.textColor(HeadingType, \ThemeTokens.textPrimary)
	];

	/** The dialog's title, which also names it to assistive technology. */
	public final title:String;

	/** Its width, in logical pixels. */
	public final width:Float;

	/** Whether a click outside it dismisses it. */
	public final dismissOnOutside:Bool;

	/** Whether Escape dismisses it. */
	public final dismissOnEscape:Bool;

	/** Called when the user dismisses it; the caller removes it. Without one, the user cannot dismiss it. */
	public final onDismiss:Null<Handler<() -> Void>>;

	final content:Child;

	/** A modal dialog titled `title` showing `content`, `width` pixels wide. */
	public function new(title:String, content:View, ?onDismiss:() -> Void, width:Float = 440.0,
			dismissOnOutside:Bool = true, dismissOnEscape:Bool = true, ?styleId:String) {
		this.styleId = styleId;
		if (content == null || !finite(width)
			|| width <= 0.0) {
			throw Exception("Dialog requires content and a positive finite width");
		}
		this.title = title ?? "";
		this.width = width;
		this.onDismiss = onDismiss == null ? null : Handler(onDismiss);
		this.content = Child(content);
		this.dismissOnOutside = dismissOnOutside;
		this.dismissOnEscape = dismissOnEscape;
	}

	public function build(context:BuildContext):ViewRoot {
		var hasDismissHandler = onDismiss != null;
		return context.withSlot(SlotKey, () -> {
			var rootStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute,
				overlay = true
			};
			var rootId = context.rootId("dialog");
			var root = context.styled(rootId, LayoutVisualKind.Box,
				StyleIdentity(Kind, styleId), rootStyle);
			root.focusTrap = true;
			root.hitTestSelf = false;
			root.semantics = Semantics(AccessibilityRole.Dialog, title, states: AccessibilityState.Modal,
				actions: hasDismissHandler ? AccessibilityAction.Dismiss : AccessibilityAction.empty());

			var backdropStyle = LayoutStyle {
				width = LayoutAxis.grow(),
				height = LayoutAxis.grow(),
				positioning = LayoutPositioning.Absolute
			};
			var backdropId = context.id("backdrop");
			var backdrop = context.styled(backdropId, LayoutVisualKind.Box,
				StyleIdentity(BackdropType, "backdrop"), backdropStyle);
			if (dismissOnOutside && hasDismissHandler) {
				backdrop.on(UiEventKind.Click, event -> {
					onDismiss?.call();
					event.stopPropagation();
				});
			}
			root.add(backdrop);

			var centerStyle = LayoutStyle {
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
				StyleIdentity(CenterType, "center"), centerStyle);
			var panelStyle = LayoutStyle();
			panelStyle.width = LayoutAxis.fixed(width);
			var panelId = context.id("dialog-panel");
			var panel = context.styled(panelId, LayoutVisualKind.Box,
				StyleIdentity(PanelType, "panel"), panelStyle);
			var panelComputed = panel.computedStyle;
			if (!title.isEmpty()) {
				var heading = context.withStyleParent(panelComputed,
					() -> context.withSlot(Key("title"), () -> {
						var headingId = context.id("heading");
						var headingIdentity = StyleIdentity(HeadingType, "title");
						var headingComputed = context.resolveStyled(headingId, headingIdentity, LayoutStyle());
						var node = context.createResolvedNode(headingId, LayoutVisualKind.Text,
							headingComputed.toNodeStyle());
						context.applyStyled(node, headingIdentity, headingComputed);
						node.text = title;
						node.textColor = headingComputed.getColor(haxeon.ui.style.StyleProperty.TextColor);
						node.textStyle =
							node.textStyle
							.withFontSize(headingComputed.getNumber(haxeon.ui.style.StyleProperty.FontSize))
							.withLetterSpacing(headingComputed.getNumber(haxeon.ui.style.StyleProperty.LetterSpacing));
						node.semantics = Semantics(AccessibilityRole.Heading, title);
						return node;
					}));
				panel.add(heading);
			}
			var child = context.withStyleParent(panelComputed,
				() -> context.buildKeyed(Key("content"), content.view));
			panel.add(child);
			center.add(panel);
			root.add(center);
			root.on(UiEventKind.KeyDown, event -> {
				if (event.key == UiKey.Escape && dismissOnEscape && hasDismissHandler) {
					event.preventDefault();
					onDismiss?.call();
				}
			});
			if (hasDismissHandler) {
				root.on(UiEventKind.Activate, event -> {
					if (event.target.equals(root.id)) onDismiss?.call();
				});
			}
			return root;
		});
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}
