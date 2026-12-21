package haxeon.ui.style;


import haxeon.ui.LengthInsets;
import haxeon.ui.Color;
import haxeon.ui.GridTemplate.GridTrackSizing;
import haxeon.ui.Insets;
import haxeon.ui.Length;
import haxeon.ui.LengthUnit;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Paint;
import haxeon.ui.Transform2D;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty.StyleAxisProperty;
import haxeon.ui.style.StyleProperty.StyleBooleanProperty;
import haxeon.ui.style.StyleProperty.StyleColorProperty;
import haxeon.ui.style.StyleProperty.StyleInsetsProperty;
import haxeon.ui.style.StyleProperty.StyleIntegerProperty;
import haxeon.ui.style.StyleProperty.StyleLengthProperty;
import haxeon.ui.style.StyleProperty.StyleNumberProperty;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleProperty.StyleRadiiProperty;
import haxeon.ui.style.StyleProperty.StyleTransformProperty;
import haxeon.ui.style.StyleProperty.StyleTypedProperty;
import haxeon.ui.style.StyleProperty.StyleValueKind;
import haxeon.ui.theme.ThemeTokens;

/** One typed declaration passed to a StyleRule. */
class StyleValue {
	/** The property the declaration sets. */
	public final property:StylePropertyBase;

	function new(property:StylePropertyBase) {
		if (property == null)
			throw Exception("Style declarations require a property");
		this.property = property;
	}

	/** Applies a declaration without exposing its value as Dynamic. */
	public function applyTo(style:StyleBuilder, source:Null<StyleSource>):Void
		writeTo(style, source);

	/* The last source `declaredSource` made, from which source and for which text. */
	var declaredFrom:Null<StyleSource> = null;
	var declaredText:String = "";
	var declaredMade:Null<StyleSource> = null;

	/* `source` for a value declared as `text`, made once per source and text. */
	function declaredSource(source:Null<StyleSource>, text:String):Null<StyleSource> {
		if (source == null || text == "") return source;
		if (declaredFrom != source || declaredText != text) {
			declaredFrom = source;
			declaredText = text;
			declaredMade = source.declaring(text);
		}
		return declaredMade;
	}

	/* `amounts` with `unit`'s suffix each, for a source's declared length; empty in pixels. */
	static function lengthText(unit:LengthUnit, amounts:Array<Float>):String {
		var suffix = switch unit {
			case Px: return "";
			case Em: "em";
			case Rem: "rem";
		};
		return [for (amount in amounts) '$amount$suffix'].join(" ");
	}

	/* Writes the value into `style`'s storage, by the setter of its kind. */
	@:allow(haxeon.ui.style.StyleBuilder)
	function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		throw Exception("Style declarations require a concrete value kind");

	/*
	 * Reads the theme tokens the declaration refers to, so what tracks the read sees them change, and adds their values
	 * to `values` when given.
	 */
	@:allow(haxeon.ui.style.StyleSheet)
	function readTokens(tokens:ThemeTokens, values:Null<Array<Float>>):Void {}

	/** Materializes the value for inspection or other explicitly dynamic consumers. */
	public function inspect():Dynamic
		throw Exception("Style declarations require a concrete value kind");

	/** Compares two declarations according to their property's value semantics. */
	public function sameAs(other:StyleValue):Bool
		throw Exception("Style declarations require a concrete value kind");

	/** Produces a typed interpolated declaration for a property that supports transitions. */
	public function interpolateTo(other:StyleValue, amount:Float):StyleValue
		throw Exception("Style property does not support interpolation");

	/** Copies exposed reference values at the dynamic inspection boundary. */
	public function inspectForRead():Dynamic {
		if (property == StyleProperty.Decorations) {
			var value = decorationsOf(this);
			return value == null ? null : value.copy();
		}
		if (property == StyleProperty.Effects || property == StyleProperty.BackdropEffects) {
			var value = effectsOf(this);
			return value == null ? null : value.copy();
		}
		if (property == StyleProperty.Mask) {
			var value = maskOf(this);
			return value == null ? null : value.copy();
		}
		return inspect();
	}

	internal static inline function colorOf(value:StyleValue):Color return (cast value:StyleColorValue).value;
	internal static inline function insetsOf(value:StyleValue):Insets return (cast value:StyleInsetsValue).value;
	internal static inline function radiiOf(value:StyleValue):CornerRadii return (cast value:StyleRadiiValue).value;
	internal static inline function axisOf(value:StyleValue):LayoutAxis return (cast value:StyleAxisValue).value;
	internal static inline function matrixOf(value:StyleValue):Transform2D return (cast value:StyleTransformValue)
		.value;
	internal static inline function numberOf(value:StyleValue):Float return (cast value:StyleFloatValue).value;
	internal static inline function integerOf(value:StyleValue):Int return (cast value:StyleScalarValue).value;
	internal static inline function directionOf(value:StyleValue):LayoutDirection
		return StyleScalarValue.toDirection((cast value:StyleScalarValue).value);
	internal static inline function alignmentXOf(value:StyleValue):LayoutAlignmentX
		return StyleScalarValue.toAlignX((cast value:StyleScalarValue).value);
	internal static inline function alignmentYOf(value:StyleValue):LayoutAlignmentY
		return StyleScalarValue.toAlignY((cast value:StyleScalarValue).value);
	internal static inline function distributionOf(value:StyleValue):LayoutDistribution
		return StyleScalarValue.toDistribution((cast value:StyleScalarValue).value);
	internal static inline function positioningOf(value:StyleValue):LayoutPositioning
		return StyleScalarValue.toPositioning((cast value:StyleScalarValue).value);
	internal static inline function wrapModeOf(value:StyleValue):LayoutWrapMode
		return StyleScalarValue.toWrapMode((cast value:StyleScalarValue).value);
	internal static inline function selfAlignmentOf(value:StyleValue):LayoutSelfAlignment
		return StyleScalarValue.toAlignSelf((cast value:StyleScalarValue).value);
	internal static inline function booleanOf(value:StyleValue):Bool return (cast value:StyleScalarValue).value != 0;
	internal static inline function decorationsOf(value:StyleValue):DecorationChain
		return (cast value:StyleReferenceValue<DecorationChain>).value;
	internal static inline function effectsOf(value:StyleValue):EffectChain
		return (cast value:StyleReferenceValue<EffectChain>).value;
	internal static inline function maskOf(value:StyleValue):Null<Mask>
		return (cast value:StyleReferenceValue<Null<Mask>>).value;

	static var defaultValues:Null<Array<StyleValue>>;

	/** Immutable built-in defaults, constructed once and reused by every resolution: each property's, by slot. */
	public static function defaults():Array<StyleValue> {
		var existing = defaultValues;
		if (existing != null) return existing;
		// A computed style starts with every property at its default.
		var start = StyleBuilder();
		var result = [for (property in StyleProperty.all()) start.valueOf(property)];
		defaultValues = result;
		return result;
	}

	/** Creates a typed declaration for an arbitrary property of the corresponding kind. */
	public static function number(property:StyleNumberProperty, value:Float):StyleValue
		return StyleFloatValue(property, value, LengthUnit.Px);

	/** Sets the length property `property` to `amount` of `unit`. */
	public static function length(property:StyleLengthProperty, amount:Float, unit:LengthUnit):StyleValue
		return StyleFloatValue(property, amount, unit);

	/** Sets the color property `property`. */
	public static function color(property:StyleColorProperty, value:Color):StyleValue
		return StyleColorValue(property, value);

	/** Sets the true-or-false property `property`. */
	public static function boolean(property:StyleBooleanProperty, value:Bool):StyleValue
		return StyleScalarValue(property, value ? 1 : 0);

	/** Sets the integer property `property`. */
	public static function integer(property:StyleIntegerProperty, value:Int):StyleValue
		return StyleScalarValue(property, value);

	/**
	 * Sets the sizing property `property`, its value (when fixed), minimum and maximum in `unit`; a percentage and a grow
	 * weight are not lengths.
	 */
	public static function axis(property:StyleAxisProperty, value:LayoutAxis, unit:LengthUnit = Px):StyleValue
		return StyleAxisValue(property, value, unit);

	/** Sets the insets property `property`, each side in `unit`. */
	public static function insets(property:StyleInsetsProperty, value:Insets, unit:LengthUnit = Px):StyleValue
		return StyleInsetsValue(property, value, unit);

	/**
	 * Sets the color property `property` to the theme token `token` (`\ThemeTokens.accent`): the value the active
	 * theme gives it when the style is resolved, so a theme switch or a token change restyles.
	 */
	public static function colorToken(property:StyleColorProperty, token:KeyPath<ThemeTokens, Color>):StyleValue
		return StyleColorTokenValue(property, token);

	/** Sets the number property `property` to the theme token `token`, as `colorToken` does. */
	public static function numberToken(property:StyleNumberProperty, token:KeyPath<ThemeTokens, Float>):StyleValue
		return StyleNumberTokenValue(property, token);

	/** Sets the length property `property` to the theme token `token`, in the token's own unit, as `colorToken` does. */
	public static function lengthToken(property:StyleLengthProperty, token:KeyPath<ThemeTokens, Length>):StyleValue
		return StyleLengthTokenValue(property, token);

	/** Sets `StyleProperty.FontWeight` to the theme token `token`, as `colorToken` does. */
	public static function fontWeightToken(token:KeyPath<ThemeTokens, haxeon.ui.TextStyle.FontWeight>):StyleValue
		return StyleFontWeightTokenValue(token);

	/** Sets the insets property `property` to the theme token `token`, in the token's own unit, as `colorToken` does. */
	public static function insetsToken(property:StyleInsetsProperty,
			token:KeyPath<ThemeTokens, LengthInsets>):StyleValue
		return StyleInsetsTokenValue(property, token);

	/** Sets `StyleProperty.Radius`: every corner to the theme token `token`, in `unit`. */
	public static function radiusToken(token:KeyPath<ThemeTokens, Float>, unit:LengthUnit = Px):StyleValue
		return StyleRadiusTokenValue(token, unit);

	/** Sets the transform property `property`. */
	public static function matrix(property:StyleTransformProperty, value:Transform2D):StyleValue
		return StyleTransformValue(property, value);

	/** Sets `StyleProperty.Width`. */
	public static function width(value:LayoutAxis, unit:LengthUnit = Px):StyleValue
		return StyleAxisValue(StyleProperty.Width, value, unit);

	/** Sets `StyleProperty.Height`. */
	public static function height(value:LayoutAxis, unit:LengthUnit = Px):StyleValue
		return StyleAxisValue(StyleProperty.Height, value, unit);

	/** Sets `StyleProperty.Direction`. */
	public static function direction(value:LayoutDirection):StyleValue
		return StyleScalarValue(StyleProperty.Direction, StyleScalarValue.fromDirection(value));

	/** Sets `StyleProperty.ChildAlignX`. */
	public static function alignX(value:LayoutAlignmentX):StyleValue
		return StyleScalarValue(StyleProperty.ChildAlignX, StyleScalarValue.fromAlignX(value));

	/** Sets `StyleProperty.ChildAlignY`. */
	public static function alignY(value:LayoutAlignmentY):StyleValue
		return StyleScalarValue(StyleProperty.ChildAlignY, StyleScalarValue.fromAlignY(value));

	/** Sets `StyleProperty.ChildDistribution`. */
	public static function distribution(value:LayoutDistribution):StyleValue
		return StyleScalarValue(StyleProperty.ChildDistribution, StyleScalarValue.fromDistribution(value));

	/** Sets `StyleProperty.Positioning`. */
	public static function positioning(value:LayoutPositioning):StyleValue
		return StyleScalarValue(StyleProperty.Positioning, StyleScalarValue.fromPositioning(value));

	/** Sets `StyleProperty.AspectRatio`. */
	public static function aspectRatio(value:Float):StyleValue
		return StyleFloatValue(StyleProperty.AspectRatio, value, LengthUnit.Px);

	/** Sets `StyleProperty.LineDistribution`. */
	public static function lineDistribution(value:LayoutDistribution):StyleValue
		return StyleScalarValue(StyleProperty.LineDistribution, StyleScalarValue.fromDistribution(value));

	/** Sets `StyleProperty.WrapMode`. */
	public static function wrapMode(value:LayoutWrapMode):StyleValue
		return StyleScalarValue(StyleProperty.WrapMode, StyleScalarValue.fromWrapMode(value));

	/** Sets `StyleProperty.RowGap`. */
	public static function rowGap(value:Float, unit:LengthUnit = Px):StyleValue
		return StyleFloatValue(StyleProperty.RowGap, value, unit);

	/** Sets `StyleProperty.ColumnGap`. */
	public static function columnGap(value:Float, unit:LengthUnit = Px):StyleValue
		return StyleFloatValue(StyleProperty.ColumnGap, value, unit);

	/** Sets `StyleProperty.AlignSelfX`. */
	public static function alignSelfX(value:LayoutSelfAlignment):StyleValue
		return StyleScalarValue(StyleProperty.AlignSelfX, StyleScalarValue.fromAlignSelf(value));

	/** Sets `StyleProperty.AlignSelfY`. */
	public static function alignSelfY(value:LayoutSelfAlignment):StyleValue
		return StyleScalarValue(StyleProperty.AlignSelfY, StyleScalarValue.fromAlignSelf(value));

	/** Sets `StyleProperty.Grid`. */
	public static function grid(value:Null<GridTemplate>):StyleValue
		return StyleGridValue(value);

	/** Sets `StyleProperty.GridItem`. */
	public static function gridItem(value:GridItem):StyleValue
		return StyleGridItemValue(value);

	/** Sets `StyleProperty.Background`. */
	public static function background(value:Color):StyleValue
		return StyleColorValue(StyleProperty.Background, value);

	/** Sets `StyleProperty.Padding`. */
	public static function padding(value:Insets, unit:LengthUnit = Px):StyleValue
		return StyleInsetsValue(StyleProperty.Padding, value, unit);

	/** Sets `StyleProperty.Transform`. */
	public static function transform(value:Transform2D):StyleValue
		return StyleTransformValue(StyleProperty.Transform, value);

	/** Sets `StyleProperty.Padding`: `horizontal` on the left and right, `vertical` on the top and bottom. */
	public static function paddingSymmetric(horizontal:Float, vertical:Float, unit:LengthUnit = Px):StyleValue
		return padding(Insets(horizontal, vertical, horizontal, vertical), unit);

	/** Sets `StyleProperty.Radius`. */
	public static function radius(value:CornerRadii, unit:LengthUnit = Px):StyleValue
		return StyleRadiiValue(StyleProperty.Radius, value, unit);

	/** Sets `StyleProperty.TextColor`. */
	public static function textColor(value:Color):StyleValue
		return StyleColorValue(StyleProperty.TextColor, value);

	/** Sets `StyleProperty.FontSize`. */
	public static function fontSize(value:Float, unit:LengthUnit = Px):StyleValue
		return StyleFloatValue(StyleProperty.FontSize, value, unit);

	/** Sets `StyleProperty.LetterSpacing`. */
	public static function letterSpacing(value:Float, unit:LengthUnit = Px):StyleValue
		return StyleFloatValue(StyleProperty.LetterSpacing, value, unit);

	/** Sets `StyleProperty.Font`. */
	public static function font(value:haxeon.ui.FontCollection.FontFamily):StyleValue
		return StyleScalarValue(StyleProperty.Font, TextCodes.font(value));

	/** Sets `StyleProperty.FontWeight`. */
	public static function fontWeight(value:haxeon.ui.TextStyle.FontWeight):StyleValue
		return StyleScalarValue(StyleProperty.FontWeight, value.value);

	/** Sets `StyleProperty.FontStyle`. */
	public static function fontStyle(value:haxeon.ui.TextStyle.FontStyle):StyleValue
		return StyleScalarValue(StyleProperty.FontStyle, TextCodes.fontStyle(value));

	/** Sets `StyleProperty.TextDecorationLine`, the lines a text span draws; for rules of text spans only. */
	public static function textDecorationLine(value:haxeon.ui.TextStyle.TextDecorationLine):StyleValue
		return StyleScalarValue(StyleProperty.TextDecorationLine, TextCodes.decorationLine(value));

	/** Sets `StyleProperty.TextWrap`. */
	public static function textWrap(value:haxeon.ui.TextStyle.TextWrap):StyleValue
		return StyleScalarValue(StyleProperty.TextWrap, TextCodes.wrap(value));

	/** Sets `StyleProperty.TextAlignment`. */
	public static function textAlignment(value:haxeon.ui.TextStyle.TextAlignment):StyleValue
		return StyleScalarValue(StyleProperty.TextAlignment, TextCodes.alignment(value));

	/** Sets `StyleProperty.LineHeight`: the distance between baselines, or 0 for the font's own. */
	public static function lineHeight(value:Float, unit:LengthUnit = Px):StyleValue
		return StyleFloatValue(StyleProperty.LineHeight, value, unit);

	/** Sets `StyleProperty.TextDirection`. */
	public static function textDirection(value:haxeon.ui.TextStyle.TextDirection):StyleValue
		return StyleScalarValue(StyleProperty.TextDirection, TextCodes.direction(value));

	/** Sets `StyleProperty.TabWidth`. */
	public static function tabWidth(value:Int):StyleValue
		return StyleScalarValue(StyleProperty.TabWidth, value);

	/** Sets `StyleProperty.BorderColor`. */
	public static function borderColor(value:Color):StyleValue
		return StyleColorValue(StyleProperty.BorderColor, value);

	/** Sets `StyleProperty.BorderWidth`. */
	public static function borderWidth(value:Float, unit:LengthUnit = Px):StyleValue
		return StyleFloatValue(StyleProperty.BorderWidth, value, unit);

	/** Sets `StyleProperty.ShadowColor`. */
	public static function shadowColor(value:Color):StyleValue
		return StyleColorValue(StyleProperty.ShadowColor, value);

	/** Sets both shadow offsets. */
	public static function shadowOffset(x:Float, y:Float, unit:LengthUnit = Px):Array<StyleValue>
		return [
			StyleFloatValue(StyleProperty.ShadowOffsetX, x, unit),
			StyleFloatValue(StyleProperty.ShadowOffsetY, y, unit)
		];

	/** Sets `StyleProperty.ShadowBlur`. */
	public static function shadowBlur(value:Float, unit:LengthUnit = Px):StyleValue
		return StyleFloatValue(StyleProperty.ShadowBlur, value, unit);

	/** Sets `StyleProperty.ShadowSpread`. */
	public static function shadowSpread(value:Float, unit:LengthUnit = Px):StyleValue
		return StyleFloatValue(StyleProperty.ShadowSpread, value, unit);

	/** Sets `StyleProperty.Decorations`. */
	public static function decorations(value:DecorationChain):StyleValue
		return StyleReferenceValue(StyleProperty.Decorations, value);

	/** Sets `StyleProperty.Opacity`. */
	public static function opacity(value:Float):StyleValue
		return StyleFloatValue(StyleProperty.Opacity, value, LengthUnit.Px);

	/** Sets `StyleProperty.Effects`. */
	public static function effects(value:EffectChain):StyleValue
		return StyleReferenceValue(StyleProperty.Effects, value);

	/** Sets the effect chain property `property`. */
	public static function effectProperty(property:StyleTypedProperty<EffectChain>, value:EffectChain):StyleValue
		return StyleReferenceValue(property, value);

	/** Sets `StyleProperty.BackdropEffects`. */
	public static function backdropEffects(value:EffectChain):StyleValue
		return StyleReferenceValue(StyleProperty.BackdropEffects, value);

	/** Sets `StyleProperty.Mask`. */
	public static function mask(value:Null<Mask>):StyleValue
		return StyleReferenceValue(StyleProperty.Mask, value);

	/** Sets `StyleProperty.ProgressTrackColor`. */
	public static function progressTrackColor(value:Color):StyleValue
		return StyleColorValue(StyleProperty.ProgressTrackColor, value);

	/** Sets `StyleProperty.ProgressFillColor`. */
	public static function progressFillColor(value:Color):StyleValue
		return StyleColorValue(StyleProperty.ProgressFillColor, value);

	/** Sets `StyleProperty.SliderTrackColor`. */
	public static function sliderTrackColor(value:Color):StyleValue
		return StyleColorValue(StyleProperty.SliderTrackColor, value);

	/** Sets `StyleProperty.SliderFillColor`. */
	public static function sliderFillColor(value:Color):StyleValue
		return StyleColorValue(StyleProperty.SliderFillColor, value);

	/** Sets `StyleProperty.SliderThumbColor`. */
	public static function sliderThumbColor(value:Color):StyleValue
		return StyleColorValue(StyleProperty.SliderThumbColor, value);

}

private class StyleColorValue extends StyleValue {
	public function new(property:StyleColorProperty, public final value:Color) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setColor(cast property, value, source);
	override public function inspect():Dynamic return value;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleColorValue)
			&& std.Equality.equals(value, (cast other:StyleColorValue).value);
	override public function interpolateTo(other:StyleValue, amount:Float):StyleValue {
		var typed:StyleColorProperty = cast property;
		if (!typed.hasInterpolation
			|| other.property != property) throw Exception("Style property does not support interpolation");
		return StyleColorValue(typed, typed.interpolateColor(value, (cast other:StyleColorValue).value, amount));
	}
}

private class StyleInsetsValue extends StyleValue {
	public function new(property:StyleInsetsProperty, public final value:Insets, public final unit:LengthUnit) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void {
		style.setInsets(cast property, value, unit == Px ? source : declaredSource(source,
			StyleValue.lengthText(unit, [value.left, value.top, value.right, value.bottom])));
		style.markUnit(property, unit);
	}
	override public function inspect():Dynamic return value;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleInsetsValue)
			&& std.Equality.equals(value, (cast other:StyleInsetsValue).value)
			&& unit == (cast other:StyleInsetsValue).unit;
}

private class StyleGridValue extends StyleValue {
	public function new(public final value:Null<GridTemplate>) {
		super(StyleProperty.Grid);
	}
	/* The column tracks' declared sizes: a fixed track's size, another's least size when it has one. */
	static function gridText(value:GridTemplate):String {
		var sizes = [for (track in value.columns) track.sizing == GridTrackSizing.Fixed ? track.value : track.min];
		return StyleValue.lengthText(value.unit, sizes);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void {
		var grid = value;
		style.setGrid(grid, grid == null || grid.unit == Px ? source : declaredSource(source, gridText(grid)));
	}
	override public function inspect():Dynamic return value;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleGridValue)
			&& value == (cast other:StyleGridValue).value;
}

private class StyleGridItemValue extends StyleValue {
	public function new(public final value:GridItem) {
		super(StyleProperty.GridItem);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setGridItem(value, source);
	override public function inspect():Dynamic return value;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleGridItemValue)
			&& value == (cast other:StyleGridItemValue).value;
}

private class StyleRadiiValue extends StyleValue {
	public function new(property:StyleRadiiProperty, public final value:CornerRadii, public final unit:LengthUnit) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void {
		style.setRadii(cast property, value, unit == Px ? source : declaredSource(source,
			StyleValue.lengthText(unit, [value.topLeft, value.topRight, value.bottomRight, value.bottomLeft])));
		style.markUnit(property, unit);
	}
	override public function inspect():Dynamic return value;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleRadiiValue)
			&& std.Equality.equals(value, (cast other:StyleRadiiValue).value)
			&& unit == (cast other:StyleRadiiValue).unit;
	override public function interpolateTo(other:StyleValue, amount:Float):StyleValue {
		if (other.property != property || unit != (cast other:StyleRadiiValue).unit)
			throw Exception("Style property does not support interpolation");
		return StyleRadiiValue(cast property, value.interpolate(StyleValue.radiiOf(other), amount), unit);
	}
}

private class StyleAxisValue extends StyleValue {
	public function new(property:StyleAxisProperty, public final value:LayoutAxis, public final unit:LengthUnit) {
		super(property);
	}
	/* The axis's lengths as declared: a fixed size, or the bounds it has and then a grow basis. */
	static function axisText(value:LayoutAxis, unit:LengthUnit):String {
		if (value.sizing == LayoutSizing.Fixed) return StyleValue.lengthText(unit, [value.value]);
		var lengths = value.max > 0.0 ? [value.min, value.max] : value.min > 0.0 ? [value.min] : [];
		if (value.sizing == LayoutSizing.Grow && value.value >= 0.0) lengths.push(value.value);
		return lengths.length == 0 ? "" : StyleValue.lengthText(unit, lengths);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void {
		style.setAxis(cast property, value, unit == Px ? source : declaredSource(source, axisText(value, unit)));
		style.markUnit(property, unit);
	}
	override public function inspect():Dynamic return value;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleAxisValue)
			&& std.Equality.equals(value, (cast other:StyleAxisValue).value)
			&& unit == (cast other:StyleAxisValue).unit;
}

private class StyleTransformValue extends StyleValue {
	public function new(property:StyleTransformProperty, public final value:Transform2D) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setMatrix(cast property, value, source);
	override public function inspect():Dynamic return value;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleTransformValue)
			&& std.Equality.equals(value, (cast other:StyleTransformValue).value);
}

private class StyleFloatValue extends StyleValue {
	/* `unit` is `Px` but for a length property's (`StyleValue.length`). */
	public function new(property:StyleNumberProperty, public final value:Float, public final unit:LengthUnit) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void {
		style.setNumber(cast property, value,
			unit == Px ? source : declaredSource(source, StyleValue.lengthText(unit, [value])));
		style.markUnit(property, unit);
	}
	override public function inspect():Dynamic return value;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleFloatValue)
			&& value == (cast other:StyleFloatValue).value && unit == (cast other:StyleFloatValue).unit;
	override public function interpolateTo(other:StyleValue, amount:Float):StyleValue {
		if (!property.hasInterpolation || other.property != property || unit != (cast other:StyleFloatValue).unit)
			throw Exception("Style property does not support interpolation");
		var target = (cast other:StyleFloatValue).value;
		return StyleFloatValue(cast property, value + (target - value) * amount, unit);
	}
}

private class StyleScalarValue extends StyleValue {
	public function new(property:StylePropertyBase, public final value:Int) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		switch property.kind {
			case IntegerValue: style.setInteger(cast property, value, source);
			case BooleanValue: style.setBoolean(cast property, value != 0, source);
			case DirectionValue: style.setDirection(toDirection(value), source);
			case AlignXValue: style.setChildAlignX(toAlignX(value), source);
			case AlignYValue: style.setChildAlignY(toAlignY(value), source);
			case DistributionValue: style.setChildDistribution(toDistribution(value), source);
			case PositioningValue: style.setPositioning(toPositioning(value), source);
			case WrapModeValue: style.setWrapMode(toWrapMode(value), source);
			case LineDistributionValue: style.setLineDistribution(toDistribution(value), source);
			case AlignSelfXValue: style.setAlignSelfX(toAlignSelf(value), source);
			case AlignSelfYValue: style.setAlignSelfY(toAlignSelf(value), source);
			case _: throw Exception('Unknown scalar style property ${property.name}');
		}
	override public function inspect():Dynamic
		return switch property.kind {
			case IntegerValue: value;
			case BooleanValue: value != 0;
			case DirectionValue: toDirection(value);
			case AlignXValue: toAlignX(value);
			case AlignYValue: toAlignY(value);
			case DistributionValue | LineDistributionValue: toDistribution(value);
			case PositioningValue: toPositioning(value);
			case WrapModeValue: toWrapMode(value);
			case AlignSelfXValue | AlignSelfYValue: toAlignSelf(value);
			case _: value;
		};
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleScalarValue)
			&& value == (cast other:StyleScalarValue).value;

	public static inline function fromDirection(v:LayoutDirection):Int
		return v == LeftToRight ? 0 : 1;
	public static inline function toDirection(v:Int):LayoutDirection
		return v == 0 ? LeftToRight : TopToBottom;

	public static inline function fromAlignX(v:LayoutAlignmentX):Int
		return switch v {
			case Start: 0;
			case End: 1;
			case Center: 2;
		};
	public static inline function toAlignX(v:Int):LayoutAlignmentX
		return switch v {
			case 0: Start;
			case 1: End;
			case _: Center;
		};

	public static inline function fromAlignY(v:LayoutAlignmentY):Int
		return switch v {
			case Start: 0;
			case End: 1;
			case Center: 2;
			case Baseline: 3;
		};
	public static inline function toAlignY(v:Int):LayoutAlignmentY
		return switch v {
			case 0: Start;
			case 1: End;
			case 2: Center;
			case _: Baseline;
		};

	public static inline function fromDistribution(v:LayoutDistribution):Int
		return switch v {
			case Start: 0;
			case Center: 1;
			case End: 2;
			case SpaceBetween: 3;
			case SpaceAround: 4;
			case SpaceEvenly: 5;
		};
	public static inline function toDistribution(v:Int):LayoutDistribution
		return switch v {
			case 0: Start;
			case 1: Center;
			case 2: End;
			case 3: SpaceBetween;
			case 4: SpaceAround;
			case _: SpaceEvenly;
		};

	public static inline function fromPositioning(v:LayoutPositioning):Int
		return v == Flow ? 0 : 1;
	public static inline function toPositioning(v:Int):LayoutPositioning
		return v == 0 ? Flow : Absolute;

	public static inline function fromWrapMode(v:LayoutWrapMode):Int
		return v == NoWrap ? 0 : 1;
	public static inline function toWrapMode(v:Int):LayoutWrapMode
		return v == 0 ? NoWrap : Wrap;

	public static inline function fromAlignSelf(v:LayoutSelfAlignment):Int
		return switch v {
			case Inherit: 0;
			case Start: 1;
			case End: 2;
			case Center: 3;
			case Baseline: 4;
		};
	public static inline function toAlignSelf(v:Int):LayoutSelfAlignment
		return switch v {
			case 0: Inherit;
			case 1: Start;
			case 2: End;
			case 3: Center;
			case _: Baseline;
		};
}

private class StyleReferenceValue<T> extends StyleValue {
	public function new(property:StyleTypedProperty<T>, public final value:T) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		switch property.kind {
			case DecorationsValue: style.setDecorations(cast value, source);
			case EffectsValue: style.setEffects(cast property, cast value, source);
			case _: style.setMask(cast value, source);
		}
	override public function inspect():Dynamic return value;
	override public function sameAs(other:StyleValue):Bool {
		if (other == null || property != other.property) return false;
		if (property == StyleProperty.Decorations) {
			var left = StyleValue.decorationsOf(this), right = StyleValue.decorationsOf(other);
			return left == right || (left != null && right != null && left.isEqual(right));
		}
		if (property == StyleProperty.Effects || property == StyleProperty.BackdropEffects) {
			var left = StyleValue.effectsOf(this), right = StyleValue.effectsOf(other);
			return left == right || (left != null && right != null && left.isEqual(right));
		}
		if (property == StyleProperty.Mask) {
			var left = StyleValue.maskOf(this), right = StyleValue.maskOf(other);
			return left == right || (left != null && right != null && left.isEqual(right));
		}
		throw Exception('Unknown reference property ${property.name}');
	}
	override public function interpolateTo(other:StyleValue, amount:Float):StyleValue {
		if (!property.hasInterpolation
			|| other.property != property) throw Exception("Style property does not support interpolation");
		if (property == StyleProperty.Decorations) {
			var blended = StyleProperty.interpolateDecorationsValue(StyleValue.decorationsOf(this),
				StyleValue.decorationsOf(other), amount);
			return StyleReferenceValue(StyleProperty.Decorations, blended);
		}
		if (property == StyleProperty.Effects || property == StyleProperty.BackdropEffects) {
			var typed:StyleTypedProperty<EffectChain> = cast property;
			var blended = StyleProperty.interpolateEffectsValue(StyleValue.effectsOf(this),
				StyleValue.effectsOf(other), amount);
			return StyleReferenceValue(typed, blended);
		}
		throw Exception("Style property does not support interpolation");
	}
}

// A token declaration writes the token's value in the active theme, which the resolver gives the builder. Its value is
// never interpolated or compared by value: transitions read the resolved value back from the builder.
private class StyleColorTokenValue extends StyleValue {
	public function new(property:StyleColorProperty, public final token:KeyPath<ThemeTokens, Color>) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setColor(cast property, token.get(style.themeTokens()), source);
	override function readTokens(tokens:ThemeTokens, values:Null<Array<Float>>):Void {
		var color = token.get(tokens);
		if (values != null) {
			values.push(color.red);
			values.push(color.green);
			values.push(color.blue);
			values.push(color.alpha);
		}
	}
	override public function inspect():Dynamic return token;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleColorTokenValue)
			&& token == (cast other:StyleColorTokenValue).token;
}

private class StyleNumberTokenValue extends StyleValue {
	public function new(property:StyleNumberProperty, public final token:KeyPath<ThemeTokens, Float>) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setNumber(cast property, token.get(style.themeTokens()), source);
	override function readTokens(tokens:ThemeTokens, values:Null<Array<Float>>):Void {
		var number = token.get(tokens);
		if (values != null) values.push(number);
	}
	override public function inspect():Dynamic return token;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleNumberTokenValue)
			&& token == (cast other:StyleNumberTokenValue).token;
}

private class StyleFontWeightTokenValue extends StyleValue {
	public function new(public final token:KeyPath<ThemeTokens, haxeon.ui.TextStyle.FontWeight>) {
		super(StyleProperty.FontWeight);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setInteger(StyleProperty.FontWeight, token.get(style.themeTokens()).value, source);
	override function readTokens(tokens:ThemeTokens, values:Null<Array<Float>>):Void {
		var weight = token.get(tokens);
		if (values != null) values.push(weight.value);
	}
	override public function inspect():Dynamic return token;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleFontWeightTokenValue)
			&& token == (cast other:StyleFontWeightTokenValue).token;
}

private class StyleRadiusTokenValue extends StyleValue {
	public function new(public final token:KeyPath<ThemeTokens, Float>, public final unit:LengthUnit) {
		super(StyleProperty.Radius);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void {
		var radius = token.get(style.themeTokens());
		style.setRadii(StyleProperty.Radius, CornerRadii.all(radius), unit == Px ? source : declaredSource(source,
			StyleValue.lengthText(unit, [radius])));
		style.markUnit(property, unit);
	}
	override function readTokens(tokens:ThemeTokens, values:Null<Array<Float>>):Void {
		var radius = token.get(tokens);
		if (values != null) values.push(radius);
	}
	override public function inspect():Dynamic return token;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleRadiusTokenValue)
			&& token == (cast other:StyleRadiusTokenValue).token && unit == (cast other:StyleRadiusTokenValue).unit;
}

private class StyleInsetsTokenValue extends StyleValue {
	public function new(property:StyleInsetsProperty, public final token:KeyPath<ThemeTokens, LengthInsets>) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void {
		var value = token.get(style.themeTokens());
		var insets = value.insets;
		style.setInsets(cast property, insets, value.unit == Px ? source : declaredSource(source,
			StyleValue.lengthText(value.unit, [insets.left, insets.top, insets.right, insets.bottom])));
		style.markUnit(property, value.unit);
	}
	override function readTokens(tokens:ThemeTokens, values:Null<Array<Float>>):Void {
		var value = token.get(tokens);
		if (values != null) {
			var insets = value.insets;
			values.push(insets.left);
			values.push(insets.top);
			values.push(insets.right);
			values.push(insets.bottom);
			values.push(value.unit == LengthUnit.Px ? 0 : value.unit == LengthUnit.Em ? 1 : 2);
		}
	}
	override public function inspect():Dynamic return token;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleInsetsTokenValue)
			&& token == (cast other:StyleInsetsTokenValue).token;
}

private class StyleLengthTokenValue extends StyleValue {
	public function new(property:StyleLengthProperty, public final token:KeyPath<ThemeTokens, Length>) {
		super(property);
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void {
		var length = token.get(style.themeTokens());
		style.setNumber(cast property, length.amount, length.unit == Px ? source : declaredSource(source,
			StyleValue.lengthText(length.unit, [length.amount])));
		style.markUnit(property, length.unit);
	}
	override function readTokens(tokens:ThemeTokens, values:Null<Array<Float>>):Void {
		var length = token.get(tokens);
		if (values != null) {
			values.push(length.amount);
			values.push(length.unit == LengthUnit.Px ? 0 : length.unit == LengthUnit.Em ? 1 : 2);
		}
	}
	override public function inspect():Dynamic return token;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleLengthTokenValue)
			&& token == (cast other:StyleLengthTokenValue).token;
}
