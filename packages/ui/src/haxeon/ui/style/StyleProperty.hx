package haxeon.ui.style;

import haxeon.ui.Paint;
import haxeon.ui.TextLayout;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Transform2D;

import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.Decoration;
/** The type of a property's value. */
internal enum abstract StyleValueKind(Int) {
	var NumberValue = 0;
	var IntegerValue = 1;
	var BooleanValue = 2;
	var DirectionValue = 3;
	var AlignXValue = 4;
	var AlignYValue = 5;
	var DistributionValue = 6;
	var PositioningValue = 7;
	var WrapModeValue = 8;
	var AlignSelfValue = 9;
	var ColorValue = 10;
	var InsetsValue = 11;
	var AxisValue = 12;
	var TransformValue = 13;
	var DecorationsValue = 14;
	var EffectsValue = 15;
	var MaskValue = 16;
}

/**
 * Each property's slot: its index in `StyleProperty.all()`, a constant, so a computed style finds the field holding a
 * property's value with a switch.
 */
internal enum abstract StyleSlot(Int) to Int {
	var Width = 0;
	var Height = 1;
	var Direction = 2;
	var ChildAlignX = 3;
	var ChildAlignY = 4;
	var ChildDistribution = 5;
	var Positioning = 6;
	var AspectRatio = 7;
	var WrapMode = 8;
	var RowGap = 9;
	var ColumnGap = 10;
	var AlignSelf = 11;
	var PositionX = 12;
	var PositionY = 13;
	var ZIndex = 14;
	var Overlay = 15;
	var ClipToParent = 16;
	var Padding = 17;
	var ChildGap = 18;
	var Background = 19;
	var RadiusTopLeft = 20;
	var RadiusTopRight = 21;
	var RadiusBottomRight = 22;
	var RadiusBottomLeft = 23;
	var ClipHorizontal = 24;
	var ClipVertical = 25;
	var Visible = 26;
	var Transform = 27;
	var TransformOriginX = 28;
	var TransformOriginY = 29;
	var TextColor = 30;
	var FontSize = 31;
	var LetterSpacing = 32;
	var BorderColor = 33;
	var BorderWidth = 34;
	var ShadowColor = 35;
	var ShadowOffsetX = 36;
	var ShadowOffsetY = 37;
	var ShadowBlur = 38;
	var ShadowSpread = 39;
	var Decorations = 40;
	var Opacity = 41;
	var Effects = 42;
	var BackdropEffects = 43;
	var Mask = 44;
	var ProgressTrackColor = 45;
	var ProgressFillColor = 46;
	var SliderTrackColor = 47;
	var SliderFillColor = 48;
	var SliderThumbColor = 49;
}

/**
 * Metadata shared by typed style properties. The set of properties is closed: `StyleProperty` makes every one, and a
 * computed style holds each in a typed field.
 */
class StylePropertyBase {
	/** How many properties there are. */
	static inline var Count:Int = 50;

	/** The property's name, as the inspector shows it. */
	public final name:String;
	/** Its index in `StyleProperty.all()`, so tables of properties are arrays rather than maps by name. */
	public final slot:Int;
	/** Values of this property are mutable objects that a computed style hands out as copies. */
	public final copiedOnRead:Bool;

	/** The type of its value. */
	internal final kind:StyleValueKind;

	/** Whether a box takes its parent's value when no rule sets it. */
	public final inherited:Bool;

	/** What a change of the value must redo: layout, text layout, paint or compositing. */
	public final impact:StyleImpact;

	/** Whether transitions can animate the value; otherwise it switches at once. */
	public var hasInterpolation(default, null):Bool;

	internal function new(slot:StyleSlot, kind:StyleValueKind, name:String, inherited:Bool, impact:StyleImpact) {
		if (name == null || name.isEmpty())
			throw "Style properties require a name";
		this.name = name;
		this.slot = slot;
		this.kind = kind;
		this.copiedOnRead = kind == DecorationsValue || kind == EffectsValue || kind == MaskValue;
		this.inherited = inherited;
		this.impact = impact;
		this.hasInterpolation = false;
	}

	/** How many slots there are. */
	public static inline function slotCount():Int
		return Count;
}

/** Metadata and layout bridge for one typed style property; `StyleProperty` holds the properties themselves. */
class StyleTypedProperty<T> extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:T;

	/**
	 * A property named `name`; `inherited` properties take the parent's value when not set, and `impact` says what a
	 * change must redo.
	 */
	internal function new(slot:StyleSlot, kind:StyleValueKind, name:String, defaultValue:T, inherited:Bool,
			impact:StyleImpact) {
		super(slot, kind, name, inherited, impact);
		this.defaultValue = defaultValue;
	}
}

/**
 * The style properties, such as `StyleProperty.Width`, and the list of all of them. No property class extends this one:
 * its statics construct properties, which would otherwise wait for their own superclass's statics.
 */
class StyleProperty {

	static function floatInterpolate(left:Float, right:Float, amount:Float):Float
		return left + (right - left) * amount;

	static function colorInterpolate(left:Color, right:Color, amount:Float):Color
		return Color.rgba(left.red + (right.red - left.red) * amount,
			left.green + (right.green - left.green) * amount,
			left.blue + (right.blue - left.blue) * amount,
			left.alpha + (right.alpha - left.alpha) * amount);

	/** The box's width: fixed, fit to content, grow, or a percentage. Fits by default. */
	public static final Width:StyleAxisProperty = new StyleAxisProperty(StyleSlot.Width, "width", LayoutAxis.fit(),
		false,
		StyleImpact.Layout);

	/** The box's height: fixed, fit to content, grow, or a percentage. Fits by default. */
	public static final Height:StyleAxisProperty = new StyleAxisProperty(StyleSlot.Height, "height", LayoutAxis.fit(),
		false,
		StyleImpact.Layout);

	/** Whether children are laid out top to bottom (the default) or left to right. */
	public static final Direction:StyleTypedProperty<LayoutDirection> = new StyleTypedProperty(StyleSlot.Direction,
		DirectionValue, "direction",
		LayoutDirection.TopToBottom, false, StyleImpact.Layout);

	/** Where children sit horizontally within the box. Start by default. */
	public static final ChildAlignX:StyleTypedProperty<LayoutAlignmentX> = new StyleTypedProperty(StyleSlot.ChildAlignX,
		AlignXValue, "childAlignX",
		LayoutAlignmentX.Start, false, StyleImpact.Layout);

	/** Where children sit vertically within the box. Start by default. */
	public static final ChildAlignY:StyleTypedProperty<LayoutAlignmentY> = new StyleTypedProperty(StyleSlot.ChildAlignY,
		AlignYValue, "childAlignY",
		LayoutAlignmentY.Start, false, StyleImpact.Layout);

	/** How spare space along the main axis is shared between children. Start by default. */
	public static final ChildDistribution:StyleTypedProperty<LayoutDistribution> =
		new StyleTypedProperty(StyleSlot.ChildDistribution, DistributionValue, "childDistribution",
		LayoutDistribution.Start, false, StyleImpact.Layout);

	/**
	 * Whether the box flows with its siblings (the default) or is placed at `PositionX`, `PositionY` within its
	 * parent.
	 */
	public static final Positioning:StyleTypedProperty<LayoutPositioning> =
		new StyleTypedProperty(StyleSlot.Positioning, PositioningValue, "positioning",
		LayoutPositioning.Flow, false, StyleImpact.Layout);

	/** Width over height the box keeps; 0, the default, keeps none. */
	public static final AspectRatio:StyleTypedProperty<Float> = new StyleTypedProperty(StyleSlot.AspectRatio,
		NumberValue, "aspectRatio", 0.0, false,
		StyleImpact.Layout);

	/** Whether children wrap onto further lines when they overflow. No wrapping by default. */
	public static final WrapMode:StyleTypedProperty<LayoutWrapMode> = new StyleTypedProperty(StyleSlot.WrapMode,
		WrapModeValue, "wrapMode",
		LayoutWrapMode.NoWrap,
		false, StyleImpact.Layout);

	/** Space between wrapped lines, in logical pixels. */
	public static final RowGap:StyleTypedProperty<Float> = new StyleTypedProperty(StyleSlot.RowGap, NumberValue,
		"rowGap", 0.0, false,
		StyleImpact.Layout);

	/** Space between children on a wrapped line, in logical pixels. */
	public static final ColumnGap:StyleTypedProperty<Float> = new StyleTypedProperty(StyleSlot.ColumnGap, NumberValue,
		"columnGap", 0.0, false,
		StyleImpact.Layout);

	/** Overrides the parent's cross-axis alignment for this box; inherits it by default. */
	public static final AlignSelf:StyleTypedProperty<LayoutSelfAlignment> = new StyleTypedProperty(StyleSlot.AlignSelf,
		AlignSelfValue, "alignSelf",
		LayoutSelfAlignment.Inherit, false, StyleImpact.Layout);

	/** The left edge of a placed box, within its parent. */
	public static final PositionX:StyleTypedProperty<Float> = new StyleTypedProperty(StyleSlot.PositionX, NumberValue,
		"positionX", 0.0, false,
		StyleImpact.Layout);

	/** The top edge of a placed box, within its parent. */
	public static final PositionY:StyleTypedProperty<Float> = new StyleTypedProperty(StyleSlot.PositionY, NumberValue,
		"positionY", 0.0, false,
		StyleImpact.Layout);

	/** Stacking order among siblings: higher draws on top and takes the pointer first. */
	public static final ZIndex:StyleTypedProperty<Int> = new StyleTypedProperty(StyleSlot.ZIndex, IntegerValue,
		"zIndex", 0, false,
		StyleImpact.Paint | StyleImpact.HitGeometry);

	/** Whether the box paints above ordinary content, within the nearest enclosing overlay; needs absolute positioning. */
	public static final Overlay:StyleTypedProperty<Bool> = new StyleTypedProperty(StyleSlot.Overlay, BooleanValue,
		"overlay", false, false,
		StyleImpact.Paint | StyleImpact.HitGeometry);

	/** Whether the parent's clip applies to the box. True by default. */
	public static final ClipToParent:StyleTypedProperty<Bool> = new StyleTypedProperty(StyleSlot.ClipToParent,
		BooleanValue, "clipToParent", true, false,
		StyleImpact.Paint | StyleImpact.HitGeometry);

	/** Space between the box's edges and its children. */
	public static final Padding:StyleInsetsProperty = new StyleInsetsProperty(StyleSlot.Padding, "padding",
		new Insets(0.0, 0.0, 0.0, 0.0),
		false, StyleImpact.Layout);

	/** Space between consecutive children, in logical pixels. */
	public static final ChildGap:StyleTypedProperty<Float> = new StyleTypedProperty(StyleSlot.ChildGap, NumberValue,
		"childGap", 0.0, false,
		StyleImpact.Layout);

	/** The box's fill. Transparent by default. */
	public static final Background:StyleColorProperty = new StyleColorProperty(StyleSlot.Background, "background",
		Color.rgba(0.0, 0.0, 0.0, 0.0), false, StyleImpact.Paint, colorInterpolate);

	/** The top-left corner radius. */
	public static final RadiusTopLeft:StyleTypedProperty<Float> = new StyleInterpolatedProperty(StyleSlot.RadiusTopLeft,
		NumberValue, "radiusTopLeft", 0.0,
		false,
		StyleImpact.Paint, floatInterpolate);

	/** The top-right corner radius. */
	public static final RadiusTopRight:StyleTypedProperty<Float> =
		new StyleInterpolatedProperty(StyleSlot.RadiusTopRight, NumberValue, "radiusTopRight", 0.0,
		false, StyleImpact.Paint, floatInterpolate);

	/** The bottom-right corner radius. */
	public static final RadiusBottomRight:StyleTypedProperty<Float> =
		new StyleInterpolatedProperty(StyleSlot.RadiusBottomRight, NumberValue, "radiusBottomRight",
		0.0,
		false, StyleImpact.Paint, floatInterpolate);

	/** The bottom-left corner radius. */
	public static final RadiusBottomLeft:StyleTypedProperty<Float> =
		new StyleInterpolatedProperty(StyleSlot.RadiusBottomLeft, NumberValue, "radiusBottomLeft",
		0.0,
		false, StyleImpact.Paint, floatInterpolate);

	/** Whether children are clipped at the box's left and right edges. */
	public static final ClipHorizontal:StyleTypedProperty<Bool> = new StyleTypedProperty(StyleSlot.ClipHorizontal,
		BooleanValue, "clipHorizontal", false, false,
		StyleImpact.Paint | StyleImpact.HitGeometry);

	/** Whether children are clipped at the box's top and bottom edges. */
	public static final ClipVertical:StyleTypedProperty<Bool> = new StyleTypedProperty(StyleSlot.ClipVertical,
		BooleanValue, "clipVertical", false, false,
		StyleImpact.Paint | StyleImpact.HitGeometry);

	/** Whether the box and its children are drawn and hit tested; hidden, it still takes its place in layout. True by default. */
	public static final Visible:StyleTypedProperty<Bool> = new StyleTypedProperty(StyleSlot.Visible, BooleanValue,
		"visible", true, false,
		StyleImpact.Paint | StyleImpact.HitGeometry);

	/** A 2D transform applied when compositing, around the transform origin; layout is unaffected. */
	public static final Transform:StyleTransformProperty = new StyleTransformProperty(StyleSlot.Transform, "transform",
		Transform2D.identity(), false, StyleImpact.Composite | StyleImpact.HitGeometry);

	/** The transform origin's horizontal position, as a fraction of the width. 0.5 by default. */
	public static final TransformOriginX:StyleTypedProperty<Float> =
		new StyleInterpolatedProperty(StyleSlot.TransformOriginX, NumberValue, "transformOriginX",
		0.5,
		false, StyleImpact.Composite | StyleImpact.HitGeometry, floatInterpolate);

	/** The transform origin's vertical position, as a fraction of the height. 0.5 by default. */
	public static final TransformOriginY:StyleTypedProperty<Float> =
		new StyleInterpolatedProperty(StyleSlot.TransformOriginY, NumberValue, "transformOriginY",
		0.5,
		false, StyleImpact.Composite | StyleImpact.HitGeometry, floatInterpolate);

	/** The border's color. */
	public static final BorderColor:StyleColorProperty = new StyleColorProperty(StyleSlot.BorderColor, "borderColor",
		Color.rgba(0.0, 0.0, 0.0, 0.0), false, StyleImpact.Paint, colorInterpolate);

	/** The border's width, in logical pixels; 0 draws none. */
	public static final BorderWidth:StyleTypedProperty<Float> = new StyleInterpolatedProperty(StyleSlot.BorderWidth,
		NumberValue, "borderWidth", 0.0, false,
		StyleImpact.Paint, floatInterpolate);
	/** The box shadow's color; transparent draws none. */
	public static final ShadowColor:StyleColorProperty = new StyleColorProperty(StyleSlot.ShadowColor, "shadowColor",
		Color.rgba(0.0, 0.0, 0.0, 0.0), false, StyleImpact.Paint, colorInterpolate);

	/** How far the shadow is moved right. */
	public static final ShadowOffsetX:StyleTypedProperty<Float> = new StyleInterpolatedProperty(StyleSlot.ShadowOffsetX,
		NumberValue, "shadowOffsetX", 0.0,
		false,
		StyleImpact.Paint, floatInterpolate);

	/** How far the shadow is moved down. */
	public static final ShadowOffsetY:StyleTypedProperty<Float> = new StyleInterpolatedProperty(StyleSlot.ShadowOffsetY,
		NumberValue, "shadowOffsetY", 0.0,
		false,
		StyleImpact.Paint, floatInterpolate);
	/** UI-facing blur radius. The native renderer converts it to Gaussian sigma. */
	public static final ShadowBlur:StyleTypedProperty<Float> = new StyleInterpolatedProperty(StyleSlot.ShadowBlur,
		NumberValue, "shadowBlur", 0.0, false,
		StyleImpact.Paint, floatInterpolate);

	/** How far the shadow grows beyond the box before blurring. */
	public static final ShadowSpread:StyleTypedProperty<Float> = new StyleInterpolatedProperty(StyleSlot.ShadowSpread,
		NumberValue, "shadowSpread", 0.0,
		false,
		StyleImpact.Paint, floatInterpolate);
	static function decorationInterpolate(from:DecorationChain, to:DecorationChain, amount:Float):DecorationChain {
		var fn = DecorationChain.interpolator;
		return fn != null ? fn(from, to, amount) : (amount < 0.5 ? from : to);
	}

	static function effectInterpolate(from:EffectChain, to:EffectChain, amount:Float):EffectChain {
		var fn = EffectChain.interpolator;
		return fn != null ? fn(from, to, amount) : (amount < 0.5 ? from : to);
	}

	/** Ordered post-layout geometry and image decorations. */
	public static final Decorations:StyleTypedProperty<DecorationChain> =
		new StyleInterpolatedProperty(StyleSlot.Decorations, DecorationsValue, "decorations",
		DecorationChain.empty(), false, StyleImpact.Paint,
		decorationInterpolate);

	/** How opaque the box and its children are, from 0 to 1, applied as one layer. */
	public static final Opacity:StyleTypedProperty<Float> = new StyleInterpolatedProperty(StyleSlot.Opacity,
		NumberValue, "opacity", 1.0, false,
		StyleImpact.Composite, floatInterpolate);
	/** Ordered post-layout filters applied to this node and its descendants. */
	public static final Effects:StyleTypedProperty<EffectChain> = new StyleInterpolatedProperty(StyleSlot.Effects,
		EffectsValue, "effects",
		EffectChain.empty(), false, StyleImpact.Composite,
		effectInterpolate);
	/** Ordered filters applied to the already-rendered backdrop behind this node. */
	public static final BackdropEffects:StyleTypedProperty<EffectChain> =
		new StyleInterpolatedProperty(StyleSlot.BackdropEffects, EffectsValue, "backdropEffects",
		EffectChain.empty(), false, StyleImpact.Composite,
		effectInterpolate);
	/** Source-alpha mask applied during isolated-layer composition. */
	public static final Mask:StyleTypedProperty<Null<Mask>> = new StyleTypedProperty<Null<Mask>>(StyleSlot.Mask,
		MaskValue, "mask",
		null, false,
		StyleImpact.Composite);
	/** Paint inputs used by the retained custom progress renderer. */
	public static final ProgressTrackColor:StyleColorProperty = new StyleColorProperty(StyleSlot.ProgressTrackColor,
		"progressTrackColor",
		Color.rgba(0.19, 0.21, 0.25, 1.0), false,
		StyleImpact.Paint, colorInterpolate);

	/** The filled part of a progress bar. */
	public static final ProgressFillColor:StyleColorProperty = new StyleColorProperty(StyleSlot.ProgressFillColor,
		"progressFillColor",
		Color.rgba(0.22, 0.52, 0.84, 1.0), false,
		StyleImpact.Paint, colorInterpolate);
	/** Paint inputs used by the retained custom slider renderer. */
	public static final SliderTrackColor:StyleColorProperty = new StyleColorProperty(StyleSlot.SliderTrackColor,
		"sliderTrackColor",
		Color.rgba(0.16, 0.18, 0.22, 1.0), false,
		StyleImpact.Paint, colorInterpolate);

	/** The part of a slider's track before the thumb. */
	public static final SliderFillColor:StyleColorProperty = new StyleColorProperty(StyleSlot.SliderFillColor,
		"sliderFillColor",
		Color.rgba(0.22, 0.48, 0.86, 1.0), false,
		StyleImpact.Paint, colorInterpolate);

	/** A slider's thumb. */
	public static final SliderThumbColor:StyleColorProperty = new StyleColorProperty(StyleSlot.SliderThumbColor,
		"sliderThumbColor",
		Color.rgba(0.96, 0.97, 0.99, 1.0), false,
		StyleImpact.Paint, colorInterpolate);

	/** Inherited typography/paint inputs are computed here and applied by text widgets. */
	public static final TextColor:StyleColorProperty = new StyleColorProperty(StyleSlot.TextColor, "textColor",
		Color.rgba(1.0, 1.0, 1.0, 1.0), true, StyleImpact.Paint);

	/** The text size, in logical pixels; inherited. */
	public static final FontSize:StyleTypedProperty<Float> = new StyleTypedProperty(StyleSlot.FontSize, NumberValue,
		"fontSize", 16.0, true,
		StyleImpact.Layout | StyleImpact.TextLayout | StyleImpact.Paint);

	/** Extra space between letters, in logical pixels; inherited. */
	public static final LetterSpacing:StyleTypedProperty<Float> = new StyleTypedProperty(StyleSlot.LetterSpacing,
		NumberValue, "letterSpacing", 0.0, true,
		StyleImpact.TextLayout | StyleImpact.Paint);

	static var definitions:Null<Array<StylePropertyBase>> = null;

	static function baseProperty(property:StylePropertyBase):StylePropertyBase
		return property;

	/** Stable registry used by default construction, local-style projection, and inspection. */
	public static function all():Array<StylePropertyBase> {
		var existing = definitions;
		if (existing != null)
			return existing;
		var created = [
			baseProperty(Width), baseProperty(Height), baseProperty(Direction),
			baseProperty(ChildAlignX), baseProperty(ChildAlignY), baseProperty(ChildDistribution),
			baseProperty(Positioning), baseProperty(AspectRatio), baseProperty(WrapMode),
			baseProperty(RowGap), baseProperty(ColumnGap), baseProperty(AlignSelf),
			baseProperty(PositionX), baseProperty(PositionY), baseProperty(ZIndex),
			baseProperty(Overlay), baseProperty(ClipToParent), baseProperty(Padding), baseProperty(ChildGap),
			baseProperty(Background), baseProperty(RadiusTopLeft), baseProperty(RadiusTopRight),
			baseProperty(RadiusBottomRight), baseProperty(RadiusBottomLeft),
			baseProperty(ClipHorizontal), baseProperty(ClipVertical), baseProperty(Visible),
			baseProperty(Transform), baseProperty(TransformOriginX), baseProperty(TransformOriginY),
			baseProperty(TextColor), baseProperty(FontSize),
			baseProperty(LetterSpacing), baseProperty(BorderColor), baseProperty(BorderWidth),
			baseProperty(ShadowColor),
			baseProperty(ShadowOffsetX), baseProperty(ShadowOffsetY), baseProperty(ShadowBlur),
			baseProperty(ShadowSpread),
			baseProperty(Decorations),
			baseProperty(Opacity), baseProperty(Effects), baseProperty(BackdropEffects),
			baseProperty(StyleProperty.Mask),
			baseProperty(ProgressTrackColor), baseProperty(ProgressFillColor),
			baseProperty(SliderTrackColor), baseProperty(SliderFillColor),
			baseProperty(SliderThumbColor)
		];
		for (index in 0...created.length)
			if (created[index].slot != index)
				throw 'Style property ${created[index].name} is not in its slot';
		definitions = created;
		return created;
	}
}

/** Interpolation is an explicit capability; discrete properties carry no function signature. */
class StyleInterpolatedProperty<T> extends StyleTypedProperty<T> {
	/** Blends two values, for transitions. */
	public final interpolate:T->T->Float->T;

	/** A property that transitions can animate, blending with `interpolate`. */
	internal function new(slot:StyleSlot, kind:StyleValueKind, name:String, defaultValue:T, inherited:Bool,
			impact:StyleImpact, @:escaping interpolate:T->T->Float->T) {
		if (interpolate == null) throw "An interpolated style property requires an interpolator";
		super(slot, kind, name, defaultValue, inherited, impact);
		this.interpolate = interpolate;
		hasInterpolation = true;
	}

}

/** A property holding a `Color`, such as `Background`; transitions can animate it. */
class StyleColorProperty extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:Color;
	final colorInterpolate:Null<Color->Color->Float->Color>;

	internal function new(slot:StyleSlot, name:String, defaultValue:Color, inherited:Bool, impact:StyleImpact,
			?interpolate:Color->Color->Float->Color) {
		super(slot, ColorValue, name, inherited, impact);
		this.defaultValue = defaultValue;
		colorInterpolate = interpolate;
		hasInterpolation = interpolate != null;
	}

	/** The color `amount` of the way from `left` to `right`. */
	public function interpolateColor(left:Color, right:Color, amount:Float):Color {
		if (colorInterpolate == null) throw "Style property does not support interpolation";
		return colorInterpolate(left, right, amount);
	}
}

/** A property holding `Insets`, such as `Padding`. */
class StyleInsetsProperty extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:Insets;

	internal function new(slot:StyleSlot, name:String, defaultValue:Insets, inherited:Bool, impact:StyleImpact) {
		super(slot, InsetsValue, name, inherited, impact);
		this.defaultValue = defaultValue;
	}
}

/** A property holding a `LayoutAxis`, such as `Width`. */
class StyleAxisProperty extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:LayoutAxis;

	internal function new(slot:StyleSlot, name:String, defaultValue:LayoutAxis, inherited:Bool, impact:StyleImpact) {
		super(slot, AxisValue, name, inherited, impact);
		this.defaultValue = defaultValue;
	}
}

/** A property holding a `Transform2D`, such as `Transform`. */
class StyleTransformProperty extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:Transform2D;

	internal function new(slot:StyleSlot, name:String, defaultValue:Transform2D, inherited:Bool, impact:StyleImpact) {
		super(slot, TransformValue, name, inherited, impact);
		this.defaultValue = defaultValue;
	}
}
