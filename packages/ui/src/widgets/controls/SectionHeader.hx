package haxeon.ui.widgets.controls;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.Length;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Key;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleType;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.TextRole;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.LinearLayout;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.text.Text;

/**
 * Tinted section header bar for inspectors and dock panels, supporting both static and collapsible modes:
 * - Static (`onToggle == null`): `surfaceSunken` row with caption title, optional `CountBadge`, and optional trailing view.
 * - Collapsible (`onToggle != null`): matching tinted `Button` with chevron icon, caption title, optional `CountBadge`,
 *   optional trailing view, and combined accessibility label.
 */
struct SectionHeader implements View implements Equatable {
	/** The style type of static section header bars, "section-header". */
	public static final Kind = StyleType("section-header");

	/** The button class applied to collapsible section headers. */
	public static final ButtonClass = StyleClass("section-header-button");

	/** The theme's default rules for static and collapsible section headers, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Kind), [
			StyleValue.height(LayoutAxis.fixed(24.0)),
			StyleValue.padding(Insets(8.0, 0.0, 6.0, 0.0)),
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.borderWidth(0.0),
			StyleValue.radiusToken(\ThemeTokens.radiusSmall)
		]),
		ThemeRules.rule(ThemeRules.select(Button.Kind, ButtonClass), [
			StyleValue.height(LayoutAxis.fixed(26.0)),
			StyleValue.padding(Insets(6.0, 0.0, 6.0, 0.0)),
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.borderWidth(0.0),
			StyleValue.radiusToken(\ThemeTokens.radiusSmall),
			StyleValue.fontSize(11.0)
		]),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceHover, ButtonClass, StyleState.Hovered),
		ThemeRules.background(Button.Kind, \ThemeTokens.surfaceRaised, ButtonClass, StyleState.Pressed),
		ThemeRules.border(Button.Kind, \ThemeTokens.focusRing, 1.0, ButtonClass, StyleState.FocusVisible),
		ThemeRules.rule(ThemeRules.select(Button.Kind, ButtonClass, StyleState.Disabled), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceSunken),
			StyleValue.borderWidth(0.0)
		])
	];

	static final SlotKey = Key("section-header");
	static final NoClasses:Array<StyleClass> = [];
	static final LabelTextStyle = TextStyleOverride.combine(TextStyleOverride.text(Length.px(11.0), Length.px(0.8)),
		TextStyleOverride.paragraph(TextWrap.None));

	/** Heading text displayed in the bar and used for its accessible label. */
	public final title:String;

	/** Whether a collapsible section is expanded (selects downward vs rightward chevron). */
	public final expanded:Bool;

	/** Optional item count rendered as a trailing `CountBadge` and included in collapsible accessibility labels. */
	public final count:Null<Int>;

	/** Optional extra vertical spacing placed above the header bar. */
	public final topSpace:Float;

	/** Toggle callback; when null the header renders as a static bar. */
	public final onToggle:Null<Handler<() -> Void>>;

	/** Optional trailing view rendered at the right end of the bar (after `CountBadge`, if any). */
	public final trailing:Null<Child>;

	final styleId:Null<String>;
	final classes:Array<StyleClass>;

	/** Optional layout overrides for the bar itself. */
	public final style:LayoutStyle;

	/**
	 * Creates a section header showing `title`. Provide `onToggle` for a collapsible disclosure button; omit it for a
	 * static tinted bar.
	 */
	public function new(title:String, expanded:Bool = true, ?onToggle:() -> Void, ?count:Int, ?trailing:View,
			topSpace:Float = 0.0, ?style:LayoutStyle, ?styleId:String, ?classes:Array<StyleClass>) {
		this.title = title ?? "";
		this.expanded = expanded;
		this.onToggle = onToggle == null ? null : Handler(onToggle);
		this.count = count;
		this.trailing = trailing == null ? null : Child(trailing);
		this.topSpace = topSpace;
		this.styleId = styleId;
		this.classes = classes == null || classes.length == 0 ? NoClasses : classes.copy();
		this.style = style ?? LayoutStyle();
	}

	public function build(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var items:Array<Keyed> = [
			Keyed("text", Text(title, LayoutStyle {width = LayoutAxis.grow()}, tokens.textSecondary, LabelTextStyle,
				TextRole.Caption))
		];
		if (count != null) items.push(Keyed("count", CountBadge(count)));
		var trailingView = trailing?.view;
		if (trailingView != null) items.push(Keyed("trailing", trailingView));

		var toggle = onToggle;
		var bar:ViewRoot;
		if (toggle != null) {
			var accessible = count == null ? title : title + " (" + count + ")";
			var buttonStyle = LayoutStyle {
				width = LayoutAxis.stretch(),
				childGap = 6.0,
				clipHorizontal = true
			}.overriddenBy(style);
			var labelRow = Row(items, LayoutStyle {
				width = LayoutAxis.grow(),
				childAlignY = LayoutAlignmentY.Center,
				childGap = 6.0
			});
			var buttonClasses = classes.length == 0 ? [ButtonClass] : [ButtonClass].concat(classes);
			bar = Button(accessible, buttonStyle, () -> toggle.call(), true, ButtonVariant.Navigation,
				classes: buttonClasses,
				leadingIcon: expanded ? IconName.ChevronDown : IconName.ChevronRight,
				labelView: labelRow,
				iconSize: Length.px(12.0),
				accessibilityLabel: accessible,
				styleId: styleId).build(context);
		} else {
			var barStyle = LayoutStyle {
				width = LayoutAxis.stretch(),
				childAlignY = LayoutAlignmentY.Center,
				childGap = 6.0
			}.overriddenBy(style);
			barStyle.direction = LayoutDirection.LeftToRight;
			bar = LinearLayout.build(context, SlotKey, Kind, styleId, barStyle, items, null, classes);
		}
		if (topSpace <= 0.0) return bar;
		return Column([
			Keyed("gap", Spacer(LayoutAxis.stretch(), LayoutAxis.fixed(topSpace))),
			Keyed("bar", PrebuiltBar(bar))
		], LayoutStyle {width = LayoutAxis.stretch()}).build(context);
	}
}

private struct PrebuiltBar implements View {
	final node:ViewRoot;

	public function new(node:ViewRoot) this.node = node;

	public function build(context:BuildContext):ViewRoot return node;
}
