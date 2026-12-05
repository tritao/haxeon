package haxeon.ui.style;

import haxeon.ui.widgets.layout.Padding;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty.StyleAxisProperty;
import haxeon.ui.style.StyleProperty.StyleColorProperty;
import haxeon.ui.style.StyleProperty.StyleInsetsProperty;
import haxeon.ui.style.StyleProperty.StyleInterpolatedProperty;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleProperty.StyleTransformProperty;
import haxeon.ui.style.StyleProperty.StyleTypedProperty;
import haxeon.ui.style.StyleProperty.StyleValueKind;

/** One typed declaration passed to a StyleRule. */
class StyleValue {
	/** The property the declaration sets. */
	public final property:StylePropertyBase;

	function new(property:StylePropertyBase) {
		if (property == null)
			throw "Style declarations require a property";
		this.property = property;
	}

	/** Applies a declaration without exposing its value as Dynamic. */
	public function applyTo(style:StyleBuilder, source:Null<StyleSource>):Void
		writeTo(style, source);

	/* Writes the value into `style`'s storage, by the setter of its kind. */
	@:allow(haxeon.ui.style.StyleBuilder)
	function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		throw "Style declarations require a concrete value kind";

	/** Materializes the value for inspection or other explicitly dynamic consumers. */
	public function inspect():Dynamic
		throw "Style declarations require a concrete value kind";

	/** Compares two declarations according to their property's value semantics. */
	public function sameAs(other:StyleValue):Bool
		throw "Style declarations require a concrete value kind";

	/** Collision-free cache key for this property's current value. */
	public function key():String
		throw "Style declarations require a concrete value kind";

	/** Produces a typed interpolated declaration for a property that supports transitions. */
	public function interpolateTo(other:StyleValue, amount:Float):StyleValue
		throw "Style property does not support interpolation";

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
	internal static inline function axisOf(value:StyleValue):LayoutAxis return (cast value:StyleAxisValue).value;
	internal static inline function matrixOf(value:StyleValue):Transform2D return (cast value:StyleTransformValue)
		.value;
	internal static inline function numberOf(value:StyleValue):Float return (cast value:StyleFloatValue).value;
	internal static inline function integerOf(value:StyleValue):Int return (cast value:StyleIntegerValue).value;
	internal static inline function directionOf(value:StyleValue):LayoutDirection return (cast value:StyleDirectionValue)
		.value;
	internal static inline function alignmentXOf(value:StyleValue):LayoutAlignmentX return (cast value:StyleChildAlignXValue)
		.value;
	internal static inline function alignmentYOf(value:StyleValue):LayoutAlignmentY return (cast value:StyleChildAlignYValue)
		.value;
	internal static inline function distributionOf(value:StyleValue):LayoutDistribution return (cast value:StyleChildDistributionValue)
		.value;
	internal static inline function positioningOf(value:StyleValue):LayoutPositioning return (cast value:StylePositioningValue)
		.value;
	internal static inline function wrapModeOf(value:StyleValue):LayoutWrapMode return (cast value:StyleWrapModeValue)
		.value;
	internal static inline function selfAlignmentOf(value:StyleValue):LayoutSelfAlignment return (cast value:StyleAlignSelfValue)
		.value;
	internal static inline function booleanOf(value:StyleValue):Bool return (cast value:StyleBoolValue).value;
	internal static inline function decorationsOf(value:StyleValue):DecorationChain
		return (cast value:StyleReferenceValue<DecorationChain>).value;
	internal static inline function effectsOf(value:StyleValue):EffectChain
		return (cast value:StyleReferenceValue<EffectChain>).value;
	internal static inline function maskOf(value:StyleValue):Mask return (cast value:StyleReferenceValue<Mask>).value;

	static var defaultValues:Null<Array<StyleValue>>;

	/** Immutable built-in defaults, constructed once and reused by every resolution. */
	public static function defaults():Array<StyleValue> {
		if (defaultValues != null) return defaultValues;
		var result:Array<StyleValue> = [];
		result.resize(StylePropertyBase.slotCount());
		result[StyleProperty.Width.slot] = axis(StyleProperty.Width, StyleProperty.Width.defaultValue);
		result[StyleProperty.Height.slot] = axis(StyleProperty.Height, StyleProperty.Height.defaultValue);
		result[StyleProperty.Direction.slot] = new StyleDirectionValue(StyleProperty.Direction,
			StyleProperty.Direction.defaultValue);
		result[StyleProperty.ChildAlignX.slot] = new StyleChildAlignXValue(StyleProperty.ChildAlignX,
			StyleProperty.ChildAlignX.defaultValue);
		result[StyleProperty.ChildAlignY.slot] = new StyleChildAlignYValue(StyleProperty.ChildAlignY,
			StyleProperty.ChildAlignY.defaultValue);
		result[StyleProperty.ChildDistribution.slot] = new StyleChildDistributionValue(StyleProperty.ChildDistribution,
			StyleProperty.ChildDistribution.defaultValue);
		result[StyleProperty.Positioning.slot] = new StylePositioningValue(StyleProperty.Positioning,
			StyleProperty.Positioning.defaultValue);
		result[StyleProperty.AspectRatio.slot] = number(StyleProperty.AspectRatio,
			StyleProperty.AspectRatio.defaultValue);
		result[StyleProperty.WrapMode.slot] = new StyleWrapModeValue(StyleProperty.WrapMode,
			StyleProperty.WrapMode.defaultValue);
		result[StyleProperty.RowGap.slot] = number(StyleProperty.RowGap, StyleProperty.RowGap.defaultValue);
		result[StyleProperty.ColumnGap.slot] = number(StyleProperty.ColumnGap, StyleProperty.ColumnGap.defaultValue);
		result[StyleProperty.AlignSelf.slot] = new StyleAlignSelfValue(StyleProperty.AlignSelf,
			StyleProperty.AlignSelf.defaultValue);
		result[StyleProperty.PositionX.slot] = number(StyleProperty.PositionX, StyleProperty.PositionX.defaultValue);
		result[StyleProperty.PositionY.slot] = number(StyleProperty.PositionY, StyleProperty.PositionY.defaultValue);
		result[StyleProperty.ZIndex.slot] = new StyleIntegerValue(StyleProperty.ZIndex,
			cast StyleProperty.ZIndex.defaultValue);
		result[StyleProperty.Overlay.slot] = boolean(StyleProperty.Overlay, StyleProperty.Overlay.defaultValue);
		result[StyleProperty.ClipToParent.slot] = boolean(StyleProperty.ClipToParent,
			StyleProperty.ClipToParent.defaultValue);
		result[StyleProperty.Padding.slot] = insets(StyleProperty.Padding, StyleProperty.Padding.defaultValue);
		result[StyleProperty.ChildGap.slot] = number(StyleProperty.ChildGap, StyleProperty.ChildGap.defaultValue);
		result[StyleProperty.Background.slot] = color(StyleProperty.Background, StyleProperty.Background.defaultValue);
		result[StyleProperty.RadiusTopLeft.slot] = number(StyleProperty.RadiusTopLeft,
			StyleProperty.RadiusTopLeft.defaultValue);
		result[StyleProperty.RadiusTopRight.slot] = number(StyleProperty.RadiusTopRight,
			StyleProperty.RadiusTopRight.defaultValue);
		result[StyleProperty.RadiusBottomRight.slot] = number(StyleProperty.RadiusBottomRight,
			StyleProperty.RadiusBottomRight.defaultValue);
		result[StyleProperty.RadiusBottomLeft.slot] = number(StyleProperty.RadiusBottomLeft,
			StyleProperty.RadiusBottomLeft.defaultValue);
		result[StyleProperty.ClipHorizontal.slot] = boolean(StyleProperty.ClipHorizontal,
			StyleProperty.ClipHorizontal.defaultValue);
		result[StyleProperty.ClipVertical.slot] = boolean(StyleProperty.ClipVertical,
			StyleProperty.ClipVertical.defaultValue);
		result[StyleProperty.Visible.slot] = boolean(StyleProperty.Visible, StyleProperty.Visible.defaultValue);
		result[StyleProperty.Transform.slot] = matrix(StyleProperty.Transform, StyleProperty.Transform.defaultValue);
		result[StyleProperty.TransformOriginX.slot] = number(StyleProperty.TransformOriginX,
			StyleProperty.TransformOriginX.defaultValue);
		result[StyleProperty.TransformOriginY.slot] = number(StyleProperty.TransformOriginY,
			StyleProperty.TransformOriginY.defaultValue);
		result[StyleProperty.BorderColor.slot] = color(StyleProperty.BorderColor,
			StyleProperty.BorderColor.defaultValue);
		result[StyleProperty.BorderWidth.slot] = number(StyleProperty.BorderWidth,
			StyleProperty.BorderWidth.defaultValue);
		result[StyleProperty.ShadowColor.slot] = color(StyleProperty.ShadowColor,
			StyleProperty.ShadowColor.defaultValue);
		result[StyleProperty.ShadowOffsetX.slot] = number(StyleProperty.ShadowOffsetX,
			StyleProperty.ShadowOffsetX.defaultValue);
		result[StyleProperty.ShadowOffsetY.slot] = number(StyleProperty.ShadowOffsetY,
			StyleProperty.ShadowOffsetY.defaultValue);
		result[StyleProperty.ShadowBlur.slot] = number(StyleProperty.ShadowBlur, StyleProperty.ShadowBlur.defaultValue);
		result[StyleProperty.ShadowSpread.slot] = number(StyleProperty.ShadowSpread,
			StyleProperty.ShadowSpread.defaultValue);
		result[StyleProperty.Decorations.slot] = decorations(StyleProperty.Decorations.defaultValue);
		result[StyleProperty.Opacity.slot] = number(StyleProperty.Opacity, StyleProperty.Opacity.defaultValue);
		result[StyleProperty.Effects.slot] = effects(StyleProperty.Effects.defaultValue);
		result[StyleProperty.BackdropEffects.slot] = backdropEffects(StyleProperty.BackdropEffects.defaultValue);
		result[StyleProperty.Mask.slot] = mask(StyleProperty.Mask.defaultValue);
		result[StyleProperty.ProgressTrackColor.slot] = color(StyleProperty.ProgressTrackColor,
			StyleProperty.ProgressTrackColor.defaultValue);
		result[StyleProperty.ProgressFillColor.slot] = color(StyleProperty.ProgressFillColor,
			StyleProperty.ProgressFillColor.defaultValue);
		result[StyleProperty.SliderTrackColor.slot] = color(StyleProperty.SliderTrackColor,
			StyleProperty.SliderTrackColor.defaultValue);
		result[StyleProperty.SliderFillColor.slot] = color(StyleProperty.SliderFillColor,
			StyleProperty.SliderFillColor.defaultValue);
		result[StyleProperty.SliderThumbColor.slot] = color(StyleProperty.SliderThumbColor,
			StyleProperty.SliderThumbColor.defaultValue);
		result[StyleProperty.TextColor.slot] = color(StyleProperty.TextColor, StyleProperty.TextColor.defaultValue);
		result[StyleProperty.FontSize.slot] = number(StyleProperty.FontSize, StyleProperty.FontSize.defaultValue);
		result[StyleProperty.LetterSpacing.slot] = number(StyleProperty.LetterSpacing,
			StyleProperty.LetterSpacing.defaultValue);
		for (property in StyleProperty.all())
			if (result[property.slot] == null) throw 'Missing typed default for ${property.name}';
		defaultValues = result;
		return result;
	}

	/** Creates a typed declaration for an arbitrary property of the corresponding kind. */
	public static function number(property:StyleTypedProperty<Float>, value:Float):StyleValue
		return new StyleFloatValue(property, value);

	/** Sets the color property `property`. */
	public static function color(property:StyleColorProperty, value:Color):StyleValue
		return new StyleColorValue(property, value);

	/** Sets the true-or-false property `property`. */
	public static function boolean(property:StyleTypedProperty<Bool>, value:Bool):StyleValue
		return new StyleBoolValue(property, value);

	/** Sets the integer property `property`. */
	public static function integer(property:StyleTypedProperty<Int>, value:Int):StyleValue
		return new StyleIntegerValue(property, value);

	/** Sets the sizing property `property`. */
	public static function axis(property:StyleAxisProperty, value:LayoutAxis):StyleValue
		return new StyleAxisValue(property, value);

	/** Sets the insets property `property`. */
	public static function insets(property:StyleInsetsProperty, value:Insets):StyleValue
		return new StyleInsetsValue(property, value);

	/** Sets the transform property `property`. */
	public static function matrix(property:StyleTransformProperty, value:Transform2D):StyleValue
		return new StyleTransformValue(property, value);

	/** Sets `StyleProperty.Width`. */
	public static function width(value:LayoutAxis):StyleValue
		return new StyleAxisValue(StyleProperty.Width, value);

	/** Sets `StyleProperty.Height`. */
	public static function height(value:LayoutAxis):StyleValue
		return new StyleAxisValue(StyleProperty.Height, value);

	/** Sets `StyleProperty.Direction`. */
	public static function direction(value:LayoutDirection):StyleValue
		return new StyleDirectionValue(StyleProperty.Direction, value);

	/** Sets `StyleProperty.ChildAlignX`. */
	public static function alignX(value:LayoutAlignmentX):StyleValue
		return new StyleChildAlignXValue(StyleProperty.ChildAlignX, value);

	/** Sets `StyleProperty.ChildAlignY`. */
	public static function alignY(value:LayoutAlignmentY):StyleValue
		return new StyleChildAlignYValue(StyleProperty.ChildAlignY, value);

	/** Sets `StyleProperty.ChildDistribution`. */
	public static function distribution(value:LayoutDistribution):StyleValue
		return new StyleChildDistributionValue(StyleProperty.ChildDistribution, value);

	/** Sets `StyleProperty.Positioning`. */
	public static function positioning(value:LayoutPositioning):StyleValue
		return new StylePositioningValue(StyleProperty.Positioning, value);

	/** Sets `StyleProperty.AspectRatio`. */
	public static function aspectRatio(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.AspectRatio, value);

	/** Sets `StyleProperty.WrapMode`. */
	public static function wrapMode(value:LayoutWrapMode):StyleValue
		return new StyleWrapModeValue(StyleProperty.WrapMode, value);

	/** Sets `StyleProperty.RowGap`. */
	public static function rowGap(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.RowGap, value);

	/** Sets `StyleProperty.ColumnGap`. */
	public static function columnGap(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.ColumnGap, value);

	/** Sets `StyleProperty.AlignSelf`. */
	public static function alignSelf(value:LayoutSelfAlignment):StyleValue
		return new StyleAlignSelfValue(StyleProperty.AlignSelf, value);

	/** Sets `StyleProperty.Background`. */
	public static function background(value:Color):StyleValue
		return new StyleColorValue(StyleProperty.Background, value);

	/** Sets `StyleProperty.Padding`. */
	public static function padding(value:Insets):StyleValue
		return new StyleInsetsValue(StyleProperty.Padding, value);

	/** Sets `StyleProperty.Transform`. */
	public static function transform(value:Transform2D):StyleValue
		return new StyleTransformValue(StyleProperty.Transform, value);

	/** Sets `StyleProperty.Padding`: `horizontal` on the left and right, `vertical` on the top and bottom. */
	public static function paddingSymmetric(horizontal:Float, vertical:Float):StyleValue
		return padding(new Insets(horizontal, vertical, horizontal, vertical));

	/** Sets one corner's radius, `property` being one of the `Radius` properties. */
	public static function radius(property:StyleTypedProperty<Float>, value:Float):StyleValue
		return new StyleFloatValue(property, value);

	/** Sets all four corner radii to `value`. */
	public static function radiusAll(value:Float):Array<StyleValue>
		return [
			radius(StyleProperty.RadiusTopLeft, value),
			radius(StyleProperty.RadiusTopRight, value),
			radius(StyleProperty.RadiusBottomRight, value),
			radius(StyleProperty.RadiusBottomLeft, value)
		];

	/** Sets `StyleProperty.TextColor`. */
	public static function textColor(value:Color):StyleValue
		return new StyleColorValue(StyleProperty.TextColor, value);

	/** Sets `StyleProperty.FontSize`. */
	public static function fontSize(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.FontSize, value);

	/** Sets `StyleProperty.LetterSpacing`. */
	public static function letterSpacing(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.LetterSpacing, value);

	/** Sets `StyleProperty.BorderColor`. */
	public static function borderColor(value:Color):StyleValue
		return new StyleColorValue(StyleProperty.BorderColor, value);

	/** Sets `StyleProperty.BorderWidth`. */
	public static function borderWidth(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.BorderWidth, value);

	/** Sets `StyleProperty.ShadowColor`. */
	public static function shadowColor(value:Color):StyleValue
		return new StyleColorValue(StyleProperty.ShadowColor, value);

	/** Sets both shadow offsets. */
	public static function shadowOffset(x:Float, y:Float):Array<StyleValue>
		return [
			new StyleFloatValue(StyleProperty.ShadowOffsetX, x),
			new StyleFloatValue(StyleProperty.ShadowOffsetY, y)
		];

	/** Sets `StyleProperty.ShadowBlur`. */
	public static function shadowBlur(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.ShadowBlur, value);

	/** Sets `StyleProperty.ShadowSpread`. */
	public static function shadowSpread(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.ShadowSpread, value);

	/** Sets `StyleProperty.Decorations`. */
	public static function decorations(value:DecorationChain):StyleValue
		return new StyleReferenceValue(StyleProperty.Decorations, value);

	/** Sets `StyleProperty.Opacity`. */
	public static function opacity(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.Opacity, value);

	/** Sets `StyleProperty.Effects`. */
	public static function effects(value:EffectChain):StyleValue
		return new StyleReferenceValue(StyleProperty.Effects, value);

	/** Sets the effect chain property `property`. */
	public static function effectProperty(property:StyleTypedProperty<EffectChain>, value:EffectChain):StyleValue
		return new StyleReferenceValue(property, value);

	/** Sets `StyleProperty.BackdropEffects`. */
	public static function backdropEffects(value:EffectChain):StyleValue
		return new StyleReferenceValue(StyleProperty.BackdropEffects, value);

	/** Sets `StyleProperty.Mask`. */
	public static function mask(value:Mask):StyleValue
		return new StyleReferenceValue(StyleProperty.Mask, value);

	/** Sets `StyleProperty.ProgressTrackColor`. */
	public static function progressTrackColor(value:Color):StyleValue
		return new StyleColorValue(StyleProperty.ProgressTrackColor, value);

	/** Sets `StyleProperty.ProgressFillColor`. */
	public static function progressFillColor(value:Color):StyleValue
		return new StyleColorValue(StyleProperty.ProgressFillColor, value);

	/** Sets `StyleProperty.SliderTrackColor`. */
	public static function sliderTrackColor(value:Color):StyleValue
		return new StyleColorValue(StyleProperty.SliderTrackColor, value);

	/** Sets `StyleProperty.SliderFillColor`. */
	public static function sliderFillColor(value:Color):StyleValue
		return new StyleColorValue(StyleProperty.SliderFillColor, value);

	/** Sets `StyleProperty.SliderThumbColor`. */
	public static function sliderThumbColor(value:Color):StyleValue
		return new StyleColorValue(StyleProperty.SliderThumbColor, value);

}

private class StyleColorValue extends StyleValue {
	public final value:Color;
	public function new(property:StyleColorProperty, value:Color) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setColor(cast property, value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return value.red + "," + value.green + "," + value.blue + "," + value.alpha;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleColorValue)
			&& haxeon.Equality.equals(value, (cast other:StyleColorValue).value);
	override public function interpolateTo(other:StyleValue, amount:Float):StyleValue {
		var typed:StyleColorProperty = cast property;
		if (!typed.hasInterpolation
			|| other.property != property) throw "Style property does not support interpolation";
		return new StyleColorValue(typed, typed.interpolateColor(value, (cast other:StyleColorValue).value, amount));
	}
}

private class StyleInsetsValue extends StyleValue {
	public final value:Insets;
	public function new(property:StyleInsetsProperty, value:Insets) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setInsets(cast property, value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return value.left + "," + value.top + "," + value.right + "," + value.bottom;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleInsetsValue)
			&& haxeon.Equality.equals(value, (cast other:StyleInsetsValue).value);
}

private class StyleAxisValue extends StyleValue {
	public final value:LayoutAxis;
	public function new(property:StyleAxisProperty, value:LayoutAxis) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setAxis(cast property, value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return value.sizing + "," + value.value + "," + value.min + ","
		+ value.max + "," + value.growWeight;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleAxisValue)
			&& haxeon.Equality.equals(value, (cast other:StyleAxisValue).value);
}

private class StyleTransformValue extends StyleValue {
	public final value:Transform2D;
	public function new(property:StyleTransformProperty, value:Transform2D) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setMatrix(cast property, value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return value.a + "," + value.b + "," + value.c + "," + value.d + ","
		+ value.tx + "," + value.ty;
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleTransformValue)
			&& haxeon.Equality.equals(value, (cast other:StyleTransformValue).value);
}

private class StyleFloatValue extends StyleValue {
	public final value:Float;
	public function new(property:StyleTypedProperty<Float>, value:Float) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setNumber(cast property, value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return '$value';
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleFloatValue)
			&& value == (cast other:StyleFloatValue).value;
	override public function interpolateTo(other:StyleValue, amount:Float):StyleValue {
		if (!property.hasInterpolation
			|| other.property != property) throw "Style property does not support interpolation";
		var typed:StyleInterpolatedProperty<Float> = cast property;
		return new StyleFloatValue(typed, typed.interpolate(value, (cast other:StyleFloatValue).value, amount));
	}
}

private class StyleDirectionValue extends StyleValue {
	public final value:LayoutDirection;
	public function new(property:StyleTypedProperty<LayoutDirection>, value:LayoutDirection) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setDirection(value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return '${Type.enumIndex(value)}';
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleDirectionValue)
			&& value == (cast other:StyleDirectionValue).value;
}

private class StyleChildAlignXValue extends StyleValue {
	public final value:LayoutAlignmentX;
	public function new(property:StyleTypedProperty<LayoutAlignmentX>, value:LayoutAlignmentX) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setChildAlignX(value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return '${Type.enumIndex(value)}';
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleChildAlignXValue)
			&& value == (cast other:StyleChildAlignXValue).value;
}

private class StyleChildAlignYValue extends StyleValue {
	public final value:LayoutAlignmentY;
	public function new(property:StyleTypedProperty<LayoutAlignmentY>, value:LayoutAlignmentY) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setChildAlignY(value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return '${Type.enumIndex(value)}';
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleChildAlignYValue)
			&& value == (cast other:StyleChildAlignYValue).value;
}

private class StyleChildDistributionValue extends StyleValue {
	public final value:LayoutDistribution;
	public function new(property:StyleTypedProperty<LayoutDistribution>, value:LayoutDistribution) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setChildDistribution(value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return '${Type.enumIndex(value)}';
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleChildDistributionValue)
			&& value == (cast other:StyleChildDistributionValue).value;
}

private class StylePositioningValue extends StyleValue {
	public final value:LayoutPositioning;
	public function new(property:StyleTypedProperty<LayoutPositioning>, value:LayoutPositioning) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setPositioning(value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return '${Type.enumIndex(value)}';
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StylePositioningValue)
			&& value == (cast other:StylePositioningValue).value;
}

private class StyleWrapModeValue extends StyleValue {
	public final value:LayoutWrapMode;
	public function new(property:StyleTypedProperty<LayoutWrapMode>, value:LayoutWrapMode) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setWrapMode(value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return '${Type.enumIndex(value)}';
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleWrapModeValue)
			&& value == (cast other:StyleWrapModeValue).value;
}

private class StyleAlignSelfValue extends StyleValue {
	public final value:LayoutSelfAlignment;
	public function new(property:StyleTypedProperty<LayoutSelfAlignment>, value:LayoutSelfAlignment) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setAlignSelf(value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return '${Type.enumIndex(value)}';
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleAlignSelfValue)
			&& value == (cast other:StyleAlignSelfValue).value;
}

private class StyleIntegerValue extends StyleValue {
	public final value:Int;
	public function new(property:StylePropertyBase, value:Int) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setInteger(cast property, value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return '$value';
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleIntegerValue)
			&& value == (cast other:StyleIntegerValue).value;
}

private class StyleBoolValue extends StyleValue {
	public final value:Bool;
	public function new(property:StyleTypedProperty<Bool>, value:Bool) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		style.setBoolean(cast property, value, source);
	override public function inspect():Dynamic return value;
	override public function key():String return '$value';
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleBoolValue)
			&& value == (cast other:StyleBoolValue).value;
}

private class StyleReferenceValue<T> extends StyleValue {
	public final value:T;
	public function new(property:StyleTypedProperty<T>, value:T) {
		super(property);
		this.value = value;
	}
	override function writeTo(style:StyleBuilder, source:Null<StyleSource>):Void
		switch property.kind {
			case DecorationsValue: style.setDecorations(cast value, source);
			case EffectsValue: style.setEffects(cast property, cast value, source);
			case _: style.setMask(cast value, source);
		}
	override public function inspect():Dynamic return value;
	override public function key():String {
		if (value == null) return "null";
		if (property == StyleProperty.Effects
			|| property == StyleProperty.BackdropEffects) return StyleValue.effectsOf(this).key();
		if (property == StyleProperty.Decorations) return StyleValue.decorationsOf(this).key();
		if (property == StyleProperty.Mask) return StyleValue.maskOf(this).describe();
		throw 'No typed cache key for ${property.name}';
	}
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
		throw 'Unknown reference property ${property.name}';
	}
	override public function interpolateTo(other:StyleValue, amount:Float):StyleValue {
		if (!property.hasInterpolation
			|| other.property != property) throw "Style property does not support interpolation";
		var typed:StyleInterpolatedProperty<T> = cast property;
		return new StyleReferenceValue(typed,
			typed.interpolate(value, (cast other:StyleReferenceValue<T>).value, amount));
	}
}
