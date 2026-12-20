package haxeon.ui.widgets.controls;

import haxeon.ui.core.ChosenValue;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.text.TextField;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.Density;
import haxeon.ui.widgets.Icon;

import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.text.TextField.FieldControl;
/** Reusable single-line search input with leading affordance and clear action. */
struct SearchField implements Stateful<ChosenValue<String>> implements Equatable {
	/** The kind of component it is, "search-field". */
	public static final Kind = new StyleType("search-field");

	/** The class of a search field's text field. */
	public static final InputClass = new StyleClass("search-input");

	/** The theme's rules for the input, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		// The field's corners are a combo box trigger's, so the two look alike side by side.
		ThemeRules.rule(ThemeRules.select(TextField.Kind, InputClass),
			StyleValue.radiusAllToken(\ThemeTokens.radiusMedium))
	];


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
	public final onChange:Null<Handler<String->Void>>;

	/** Called with the query when the user presses Enter. */
	public final onSubmit:Null<Handler<String->Void>>;

	/** A search field showing `value`. */
	public function new(value:String = "",
			?onChange:String->Void,
			?style:LayoutStyle,
			placeholder:String = "Search",
			?label:String,
			enabled:Bool = true,
			?onSubmit:String->Void) {
		this.value = value == null ? "" : value;
		this.onChange = onChange == null ? null : new Handler(onChange);
		this.placeholder = placeholder == null || placeholder.isEmpty() ? "Search" : placeholder;
		this.style = style;
		this.label = label == null ? this.placeholder : label;
		this.enabled = enabled;
		this.onSubmit = onSubmit == null ? null : new Handler(onSubmit);
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):ChosenValue<String>
		return new ChosenValue(value);

	public function updateState(chosen:ChosenValue<String>):Void
		chosen.adopt(value);

	public function body(context:BuildContext, chosen:ChosenValue<String>):ViewRoot {
		var touchDensity = context.density == Density.Touch;
		var style = defaultStyle(context.theme.tokens, touchDensity).overriddenBy(this.style);
		var touchSized = touchDensity || (style.height.sizing == LayoutSizing.Fixed && style.height.value >= 40.0);
		// What the user typed last, until the caller gives a different query.
		var value = chosen.value;
		var tokens = context.theme.tokens;
		// A kept body is described again with the caller's new callbacks: call the newest description's.
		var latest:Void->SearchField = context.latest();
		function changed(query:String):Void {
			var current = latest().onChange;
			if (current != null) current.call(query);
		}
		var icon = new Icon(IconName.Search, touchSized ? 18.0 : 15.0,
			enabled ? tokens.textSecondary : tokens.textDisabled);
		var clear:Null<View> = null;
		if (!value.isEmpty()) {
			var clearStyle = new LayoutStyle {
				width = LayoutAxis.fixed(touchSized ? 40.0 : 22.0),
				height = LayoutAxis.fixed(touchSized ? 40.0 : 22.0),
				padding = new Insets(2.0, 2.0, 2.0, 2.0),
				childAlignX = LayoutAlignmentX.Center,
				childAlignY = LayoutAlignmentY.Center,
				childDistribution = LayoutDistribution.Center
			};
			clear = new FieldControl(new Button("", clearStyle, () -> {
				value = "";
				chosen.value = "";
				changed("");
			}, enabled:, classes: [ComboBox.AccessoryClass], leadingIcon: IconName.Close, iconSize: 14.0,
				accessibilityLabel: "Clear search"));
		}
		// One field: the search icon and the clear button sit inside its box, as a combo box's do.
		return context.build(new TextField(value, next -> {
			value = next;
			chosen.value = next;
			changed(next);
		}, style, label, placeholder:, enabled:, classes: [InputClass], onSubmit: onSubmit == null ? null : query -> {
			var current = latest().onSubmit;
			if (current != null) current.call(query);
		}, leading: icon, trailing: clear));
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
