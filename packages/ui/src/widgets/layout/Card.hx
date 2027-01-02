package haxeon.ui.widgets.layout;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleType;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.Keyed;

/**
 * Single-node bordered vertical container styled by the active theme's raised surface, border, and medium corner
 * radius (`Card.Kind`). When `selected` is true, `StyleState.Selected` switches its fill and border to the theme's
 * `selection` and `accent` tokens. Application style sheets can override any property via `Card.Kind`, `styleId`,
 * or `classes`.
 */
struct Card implements View implements Equatable {
	/** The style type of cards, "card". */
	public static final Kind = StyleType("card");

	/** The theme's default rules for cards, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Kind), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.surfaceRaised),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.border),
			StyleValue.borderWidth(1.0),
			StyleValue.radiusToken(\ThemeTokens.radiusMedium)
		]),
		ThemeRules.rule(ThemeRules.select(Kind, null, StyleState.Selected), [
			StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.selection),
			StyleValue.colorToken(StyleProperty.BorderColor, \ThemeTokens.accent)
		])
	];

	static final SlotKey = Key("card");
	static final EmptyChildren:Array<Keyed> = [];
	static final NoClasses:Array<StyleClass> = [];

	final children:Array<Keyed>;
	final styleId:Null<String>;
	final classes:Array<StyleClass>;

	/** Whether the card renders in `StyleState.Selected` with accent border and selection fill. */
	public final selected:Bool;

	/** The card's box: children laid out top to bottom with padding and gap. */
	public final style:LayoutStyle;

	/**
	 * A styled vertical card around `children`, each keyed so its state survives reordering. `padding` defaults to
	 * `Insets(10, 8, 10, 8)` and `childGap` to `6`. Pass `selected: true` for accent-highlighted cards.
	 */
	public function new(children:Array<Keyed>, ?padding:Insets, childGap:Float = 6.0, selected:Bool = false,
			?style:LayoutStyle, ?styleId:String, ?classes:Array<StyleClass>) {
		this.styleId = styleId;
		this.classes = classes == null || classes.length == 0 ? NoClasses : classes.copy();
		this.children = children ?? EmptyChildren;
		this.selected = selected;
		var cardStyle = LayoutStyle {
			width = LayoutAxis.stretch(),
			height = LayoutAxis.fit(),
			padding = padding ?? Insets(10.0, 8.0, 10.0, 8.0),
			childGap
		};
		cardStyle.assignFrom(style);
		cardStyle.direction = LayoutDirection.TopToBottom;
		this.style = cardStyle;
	}

	public function build(context:BuildContext):ViewRoot {
		var authored = selected ? StyleState.Selected : StyleState.empty();
		return LinearLayout.build(context, SlotKey, Kind, styleId, style, children, null, classes, authored);
	}
}
