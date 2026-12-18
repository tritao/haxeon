package haxeon.ui.widgets.controls;
import haxeon.ui.core.ChosenValue;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Align;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.TextField;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.Density;
import haxeon.ui.widgets.Icon;

import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.widgets.controls.Button;
/** Reusable single-line search input with leading affordance and clear action. */
class SearchField implements Stateful<ChosenValue<String>> {
	/** The class of a search field's text field. */
	public static final InputClass = new StyleClass("search-input");

	/** The theme's rules for the input, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(TextField.WidgetType, InputClass), [
			StyleValue.background(ThemeRules.Clear),
			StyleValue.padding(new Insets(0.0, 0.0, 0.0, 0.0)),
			StyleValue.borderWidth(0.0)
		])
	];

	/** Identifies the field among its siblings, so its text and focus survive rebuilds: required, and never empty. */
	public final key:String;

	/** The query. */
	public final value:String;

	/** The hint shown while the query is empty; "Search" by default. */
	public final placeholder:String;

	/** The field's accessible name; the placeholder unless set. */
	public final label:String;

	/** Whether the field accepts input. */
	public final enabled:Bool;

	/** The caller's style: the fields it assigns, over the theme's field (`ThemeTokens.fieldHeight`, `fieldPadding`). */
	public final style:Null<LayoutStyle>;

	/** Called with the query after each edit. */
	public final onChange:Null<String->Void>;

	/** Called with the query when the user presses Enter. */
	public final onSubmit:Null<String->Void>;

	/** A search field showing `value`. Throws when `key` is empty. */
	public function new(key:String,
			value:String = "",
			?onChange:String->Void,
			?style:LayoutStyle,
			placeholder:String = "Search",
			?label:String,
			enabled:Bool = true,
			?onSubmit:String->Void) {
		if (key == null || key.isEmpty()) throw new Exception("Search fields require a stable key");
		this.key = key;
		this.value = value == null ? "" : value;
		this.onChange = onChange;
		this.placeholder = placeholder == null || placeholder.isEmpty() ? "Search" : placeholder;
		this.style = style;
		this.label = label == null ? this.placeholder : label;
		this.enabled = enabled;
		this.onSubmit = onSubmit;
	}

	public function scopeKey():String
		return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is SearchField)) return false;
		var other:SearchField = cast previous;
		return key == other.key && value == other.value && placeholder == other.placeholder && label == other.label
			&& enabled == other.enabled && onChange == other.onChange && onSubmit == other.onSubmit
			&& (style == null
			|| other.style == null ? style == other.style : haxeon.Diff.mask(style, other.style) == 0);
	}

	public function createState(context:BuildContext):ChosenValue<String>
		return new ChosenValue(value);

	public function updateState(chosen:ChosenValue<String>):Void
		chosen.adopt(value);

	public function body(context:BuildContext, chosen:ChosenValue<String>):ViewRoot {
		var touchDensity = context.density == Density.Touch;
		var style = defaultStyle(context.theme.tokens, touchDensity).overriddenBy(this.style);
		// The icon and the text centred in the row, whatever the caller's style says.
		style.childAlignY = LayoutAlignmentY.Center;
		var touchSized = touchDensity || (style.height.sizing == LayoutSizing.Fixed && style.height.value >= 40.0);
		// What the user typed last, until the caller gives a different query.
		var value = chosen.value;
		var iconSize = touchSized ? 18.0 : 15.0;
		var leadingBox = touchSized ? 20.0 : 18.0;
		var icon = new Icon("search-icon", IconName.Search, iconSize, context.theme.tokens.textSecondary);
		var leadingStyle = new LayoutStyle {
			width = LayoutAxis.fixed(leadingBox),
			height = LayoutAxis.fixed(leadingBox)
		};
		var leading = new Align("leading", icon, LayoutAlignmentX.Center, LayoutAlignmentY.Center, leadingStyle);

		var inputStyle = new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(24.0)};
		// The field's box is the row around it; the theme's search-input rule makes the input's own box invisible.
		var input = new TextField("input", value, next -> {
			value = next;
			chosen.value = next;
			if (onChange != null) onChange(next);
		}, inputStyle, label, placeholder:, enabled:, classes: [InputClass],
			onSubmit:);

		var children:Array<KeyedView> = [new KeyedView("icon", leading), new KeyedView("input", input)];
		if (!value.isEmpty()) {
			var clearStyle = new LayoutStyle();
			var paddingY = style.padding.top + style.padding.bottom;
			var clearHeight = touchSized
				? (style.height.sizing == LayoutSizing.Fixed
				? (style.height.value - paddingY).max(24.0).min(44.0)
				: 24.0)
				: 24.0;
			clearStyle.width = LayoutAxis.fixed(touchSized ? 40.0 : 24.0);
			clearStyle.height = LayoutAxis.fixed(clearHeight);
			clearStyle.padding = touchSized ? new Insets(0.0, 0.0, 0.0, 0.0) : new Insets(2.0, 2.0, 2.0, 2.0);
			clearStyle.childAlignX = LayoutAlignmentX.Center;
			clearStyle.childAlignY = LayoutAlignmentY.Center;
			clearStyle.childDistribution = LayoutDistribution.Center;
			clearStyle.background = Color.rgba(0.0, 0.0, 0.0, 0.0);
			var clear = new Button("", clearStyle, () -> {
				value = "";
				chosen.value = "";
				if (onChange != null) onChange("");
			}, "clear", enabled:, variant: ButtonVariant.Navigation, leadingIcon: IconName.Close,
				accessibilityLabel: "Clear search");
			children.push(new KeyedView("clear", clear));
		}
		return new Row("search-field", children, style).build(context);
	}

	static function defaultStyle(tokens:haxeon.ui.theme.ThemeTokens, touchDensity:Bool):LayoutStyle {
		var result = new LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(touchDensity ? tokens.fieldHeight.max(44.0) : tokens.fieldHeight),
			padding = tokens.fieldPadding,
			childGap = tokens.spacingMedium,
			childAlignY = LayoutAlignmentY.Center
		};
		return result;
	}
}
