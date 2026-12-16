package haxeon.ui.style;

import haxeon.ui.widgets.layout.Padding;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Paint;
import haxeon.ui.Transform2D;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty.StyleAxisProperty;
import haxeon.ui.style.StyleProperty.StyleColorProperty;
import haxeon.ui.style.StyleProperty.StyleInsetsProperty;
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

	/** Immutable built-in defaults, constructed once and reused by every resolution. */
	public static function defaults():Array<StyleValue> {
		if (defaultValues != null) return defaultValues;
		// By slot; a slot is null until its property's default is set, and none is left so.
		var bySlot:Array<Null<StyleValue>> = [];
		bySlot.resize(StylePropertyBase.slotCount());
		bySlot[StyleProperty.Width.slot] = axis(StyleProperty.Width, StyleProperty.Width.defaultValue);
		bySlot[StyleProperty.Height.slot] = axis(StyleProperty.Height, StyleProperty.Height.defaultValue);
		bySlot[StyleProperty.Direction.slot] = direction(StyleProperty.Direction.defaultValue);
		bySlot[StyleProperty.ChildAlignX.slot] = alignX(StyleProperty.ChildAlignX.defaultValue);
		bySlot[StyleProperty.ChildAlignY.slot] = alignY(StyleProperty.ChildAlignY.defaultValue);
		bySlot[StyleProperty.ChildDistribution.slot] = distribution(StyleProperty.ChildDistribution.defaultValue);
		bySlot[StyleProperty.Positioning.slot] = positioning(StyleProperty.Positioning.defaultValue);
		bySlot[StyleProperty.AspectRatio.slot] = number(StyleProperty.AspectRatio,
			StyleProperty.AspectRatio.defaultValue);
		bySlot[StyleProperty.WrapMode.slot] = wrapMode(StyleProperty.WrapMode.defaultValue);
		bySlot[StyleProperty.RowGap.slot] = number(StyleProperty.RowGap, StyleProperty.RowGap.defaultValue);
		bySlot[StyleProperty.ColumnGap.slot] = number(StyleProperty.ColumnGap, StyleProperty.ColumnGap.defaultValue);
		bySlot[StyleProperty.AlignSelf.slot] = alignSelf(StyleProperty.AlignSelf.defaultValue);
		bySlot[StyleProperty.PositionX.slot] = number(StyleProperty.PositionX, StyleProperty.PositionX.defaultValue);
		bySlot[StyleProperty.PositionY.slot] = number(StyleProperty.PositionY, StyleProperty.PositionY.defaultValue);
		bySlot[StyleProperty.ZIndex.slot] = integer(StyleProperty.ZIndex, StyleProperty.ZIndex.defaultValue);
		bySlot[StyleProperty.Overlay.slot] = boolean(StyleProperty.Overlay, StyleProperty.Overlay.defaultValue);
		bySlot[StyleProperty.ClipToParent.slot] = boolean(StyleProperty.ClipToParent,
			StyleProperty.ClipToParent.defaultValue);
		bySlot[StyleProperty.Padding.slot] = insets(StyleProperty.Padding, StyleProperty.Padding.defaultValue);
		bySlot[StyleProperty.ChildGap.slot] = number(StyleProperty.ChildGap, StyleProperty.ChildGap.defaultValue);
		bySlot[StyleProperty.Background.slot] = color(StyleProperty.Background, StyleProperty.Background.defaultValue);
		bySlot[StyleProperty.RadiusTopLeft.slot] = number(StyleProperty.RadiusTopLeft,
			StyleProperty.RadiusTopLeft.defaultValue);
		bySlot[StyleProperty.RadiusTopRight.slot] = number(StyleProperty.RadiusTopRight,
			StyleProperty.RadiusTopRight.defaultValue);
		bySlot[StyleProperty.RadiusBottomRight.slot] = number(StyleProperty.RadiusBottomRight,
			StyleProperty.RadiusBottomRight.defaultValue);
		bySlot[StyleProperty.RadiusBottomLeft.slot] = number(StyleProperty.RadiusBottomLeft,
			StyleProperty.RadiusBottomLeft.defaultValue);
		bySlot[StyleProperty.ClipHorizontal.slot] = boolean(StyleProperty.ClipHorizontal,
			StyleProperty.ClipHorizontal.defaultValue);
		bySlot[StyleProperty.ClipVertical.slot] = boolean(StyleProperty.ClipVertical,
			StyleProperty.ClipVertical.defaultValue);
		bySlot[StyleProperty.Visible.slot] = boolean(StyleProperty.Visible, StyleProperty.Visible.defaultValue);
		bySlot[StyleProperty.Transform.slot] = matrix(StyleProperty.Transform, StyleProperty.Transform.defaultValue);
		bySlot[StyleProperty.TransformOriginX.slot] = number(StyleProperty.TransformOriginX,
			StyleProperty.TransformOriginX.defaultValue);
		bySlot[StyleProperty.TransformOriginY.slot] = number(StyleProperty.TransformOriginY,
			StyleProperty.TransformOriginY.defaultValue);
		bySlot[StyleProperty.BorderColor.slot] = color(StyleProperty.BorderColor,
			StyleProperty.BorderColor.defaultValue);
		bySlot[StyleProperty.BorderWidth.slot] = number(StyleProperty.BorderWidth,
			StyleProperty.BorderWidth.defaultValue);
		bySlot[StyleProperty.ShadowColor.slot] = color(StyleProperty.ShadowColor,
			StyleProperty.ShadowColor.defaultValue);
		bySlot[StyleProperty.ShadowOffsetX.slot] = number(StyleProperty.ShadowOffsetX,
			StyleProperty.ShadowOffsetX.defaultValue);
		bySlot[StyleProperty.ShadowOffsetY.slot] = number(StyleProperty.ShadowOffsetY,
			StyleProperty.ShadowOffsetY.defaultValue);
		bySlot[StyleProperty.ShadowBlur.slot] = number(StyleProperty.ShadowBlur, StyleProperty.ShadowBlur.defaultValue);
		bySlot[StyleProperty.ShadowSpread.slot] = number(StyleProperty.ShadowSpread,
			StyleProperty.ShadowSpread.defaultValue);
		bySlot[StyleProperty.Decorations.slot] = decorations(StyleProperty.Decorations.defaultValue);
		bySlot[StyleProperty.Opacity.slot] = number(StyleProperty.Opacity, StyleProperty.Opacity.defaultValue);
		bySlot[StyleProperty.Effects.slot] = effects(StyleProperty.Effects.defaultValue);
		bySlot[StyleProperty.BackdropEffects.slot] = backdropEffects(StyleProperty.BackdropEffects.defaultValue);
		bySlot[StyleProperty.Mask.slot] = mask(StyleProperty.Mask.defaultValue);
		bySlot[StyleProperty.ProgressTrackColor.slot] = color(StyleProperty.ProgressTrackColor,
			StyleProperty.ProgressTrackColor.defaultValue);
		bySlot[StyleProperty.ProgressFillColor.slot] = color(StyleProperty.ProgressFillColor,
			StyleProperty.ProgressFillColor.defaultValue);
		bySlot[StyleProperty.SliderTrackColor.slot] = color(StyleProperty.SliderTrackColor,
			StyleProperty.SliderTrackColor.defaultValue);
		bySlot[StyleProperty.SliderFillColor.slot] = color(StyleProperty.SliderFillColor,
			StyleProperty.SliderFillColor.defaultValue);
		bySlot[StyleProperty.SliderThumbColor.slot] = color(StyleProperty.SliderThumbColor,
			StyleProperty.SliderThumbColor.defaultValue);
		bySlot[StyleProperty.TextColor.slot] = color(StyleProperty.TextColor, StyleProperty.TextColor.defaultValue);
		bySlot[StyleProperty.FontSize.slot] = number(StyleProperty.FontSize, StyleProperty.FontSize.defaultValue);
		bySlot[StyleProperty.LetterSpacing.slot] = number(StyleProperty.LetterSpacing,
			StyleProperty.LetterSpacing.defaultValue);
		for (property in StyleProperty.all())
			if (bySlot[property.slot] == null) throw 'Missing typed default for ${property.name}';
		var result = [for (slot in 0...bySlot.length) {
			var value = bySlot[slot];
			if (value == null) throw 'No property has style slot $slot';
			value;
		}];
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
		return new StyleScalarValue(property, value ? 1 : 0);

	/** Sets the integer property `property`. */
	public static function integer(property:StyleTypedProperty<Int>, value:Int):StyleValue
		return new StyleScalarValue(property, value);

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
		return new StyleScalarValue(StyleProperty.Direction, StyleScalarValue.fromDirection(value));

	/** Sets `StyleProperty.ChildAlignX`. */
	public static function alignX(value:LayoutAlignmentX):StyleValue
		return new StyleScalarValue(StyleProperty.ChildAlignX, StyleScalarValue.fromAlignX(value));

	/** Sets `StyleProperty.ChildAlignY`. */
	public static function alignY(value:LayoutAlignmentY):StyleValue
		return new StyleScalarValue(StyleProperty.ChildAlignY, StyleScalarValue.fromAlignY(value));

	/** Sets `StyleProperty.ChildDistribution`. */
	public static function distribution(value:LayoutDistribution):StyleValue
		return new StyleScalarValue(StyleProperty.ChildDistribution, StyleScalarValue.fromDistribution(value));

	/** Sets `StyleProperty.Positioning`. */
	public static function positioning(value:LayoutPositioning):StyleValue
		return new StyleScalarValue(StyleProperty.Positioning, StyleScalarValue.fromPositioning(value));

	/** Sets `StyleProperty.AspectRatio`. */
	public static function aspectRatio(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.AspectRatio, value);

	/** Sets `StyleProperty.WrapMode`. */
	public static function wrapMode(value:LayoutWrapMode):StyleValue
		return new StyleScalarValue(StyleProperty.WrapMode, StyleScalarValue.fromWrapMode(value));

	/** Sets `StyleProperty.RowGap`. */
	public static function rowGap(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.RowGap, value);

	/** Sets `StyleProperty.ColumnGap`. */
	public static function columnGap(value:Float):StyleValue
		return new StyleFloatValue(StyleProperty.ColumnGap, value);

	/** Sets `StyleProperty.AlignSelf`. */
	public static function alignSelf(value:LayoutSelfAlignment):StyleValue
		return new StyleScalarValue(StyleProperty.AlignSelf, StyleScalarValue.fromAlignSelf(value));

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
	public static function mask(value:Null<Mask>):StyleValue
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
	override public function sameAs(other:StyleValue):Bool
		return other != null && property == other.property && (other is StyleFloatValue)
			&& value == (cast other:StyleFloatValue).value;
	override public function interpolateTo(other:StyleValue, amount:Float):StyleValue {
		if (!property.hasInterpolation
			|| other.property != property) throw "Style property does not support interpolation";
		var target = (cast other:StyleFloatValue).value;
		return new StyleFloatValue(cast property, value + (target - value) * amount);
	}
}

private class StyleScalarValue extends StyleValue {
	public final value:Int;
	public function new(property:StylePropertyBase, value:Int) {
		super(property);
		this.value = value;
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
			case AlignSelfValue: style.setAlignSelf(toAlignSelf(value), source);
			case _: throw 'Unknown scalar style property ${property.name}';
		}
	override public function inspect():Dynamic
		return switch property.kind {
			case IntegerValue: value;
			case BooleanValue: value != 0;
			case DirectionValue: toDirection(value);
			case AlignXValue: toAlignX(value);
			case AlignYValue: toAlignY(value);
			case DistributionValue: toDistribution(value);
			case PositioningValue: toPositioning(value);
			case WrapModeValue: toWrapMode(value);
			case AlignSelfValue: toAlignSelf(value);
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
		if (property == StyleProperty.Decorations) {
			var blended = StyleProperty.interpolateDecorationsValue(StyleValue.decorationsOf(this),
				StyleValue.decorationsOf(other), amount);
			return new StyleReferenceValue(StyleProperty.Decorations, blended);
		}
		if (property == StyleProperty.Effects || property == StyleProperty.BackdropEffects) {
			var typed:StyleTypedProperty<EffectChain> = cast property;
			var blended = StyleProperty.interpolateEffectsValue(StyleValue.effectsOf(this),
				StyleValue.effectsOf(other), amount);
			return new StyleReferenceValue(typed, blended);
		}
		throw "Style property does not support interpolation";
	}
}
