package haxeon.ui.style;

import haxeon.ui.Paint;
import haxeon.ui.TextLayout;

import haxeon.ui.Color;
import haxeon.ui.GridTemplate.GridTrack;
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
	var AlignSelfYValue = 9;
	var ColorValue = 10;
	var InsetsValue = 11;
	var AxisValue = 12;
	var TransformValue = 13;
	var DecorationsValue = 14;
	var EffectsValue = 15;
	var MaskValue = 16;
	var RadiiValue = 17;
	var AlignSelfXValue = 18;
	var GridValue = 19;
	var GridItemValue = 20;
	var LineDistributionValue = 21;
}

/** Which record of a computed style holds a property's value. */
internal enum abstract StyleRecord(Int) {
	/** `NodeStyle`, the values a node is laid out and painted with. */
	var Node = 0;

	/** `PaintStyle`, the rest of the scalar values. */
	var Paint = 1;

	/** A field of its own in `StyleValues`: the decoration and effect chains and the mask. */
	var Own = 2;
}

/**
 * Metadata shared by typed style properties. The set of properties is closed: `StyleProperty` makes every one, and a
 * computed style holds each in a typed field.
 */
class StylePropertyBase {
	/** How many properties there are. */
	static inline final Count:Int = 62;

	static var nextSlot:Int = 0;

	/** The property's name, as the inspector shows it. */
	public final name:String;
	/** Its index in `StyleProperty.all()`, in the order the properties are made, so tables of properties are arrays. */
	public final slot:Int;
	/** Values of this property are mutable objects that a computed style hands out as copies. */
	public final copiedOnRead:Bool;

	/** The type of its value. */
	internal final kind:StyleValueKind;

	/** The record of a computed style that holds the value. */
	internal final record:StyleRecord;

	/** The `Diff` bit of the value's field in `record`; 0 for a field of its own. */
	internal final bit:Int;

	/** Whether a box takes its parent's value when no rule sets it. */
	public final inherited:Bool;

	/** What a change of the value must redo: layout, text layout, paint or compositing. */
	public final impact:StyleImpact;

	/** Whether transitions can animate the value; otherwise it switches at once. */
	public private(set) var hasInterpolation:Bool;

	internal function new(kind:StyleValueKind, name:String, record:StyleRecord, bit:Int, inherited:Bool,
			impact:StyleImpact, interpolated:Bool = false) {
		if (name == null || name.isEmpty())
			throw Exception("Style properties require a name");
		this.name = name;
		this.slot = nextSlot++;
		this.kind = kind;
		this.record = record;
		this.bit = bit;
		this.copiedOnRead = kind == DecorationsValue || kind == EffectsValue || kind == MaskValue;
		this.inherited = inherited;
		this.impact = impact;
		this.hasInterpolation = interpolated;
	}

	/** How many slots there are. */
	public static inline function slotCount():Int
		return Count;

	/* The value `style` holds, as a declaration. */
	internal function declarationIn(style:ComputedStyle):StyleValue
		throw Exception('Style property $name has no value kind');

	/* The value `builder` holds so far, as a declaration. */
	internal function declarationInBuilder(builder:StyleBuilder):StyleValue
		throw Exception('Style property $name has no value kind');

	/* A value unlike the default, for the registry's check of where the property is held; null for a field of its own. */
	internal function probe():Null<StyleValue>
		return null;
}

/**
 * Metadata for a property whose value is a reference: an enum, a chain or the mask, each with a setter of its own on
 * `StyleBuilder`. Properties of value types have classes of their own (`StyleNumberProperty` and its kin), which hold key
 * paths to their fields so their values are never boxed.
 */
class StyleTypedProperty<T> extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:T;

	internal function new(kind:StyleValueKind, name:String, record:StyleRecord, bit:Int, defaultValue:T, inherited:Bool,
			impact:StyleImpact, interpolated:Bool = false) {
		super(kind, name, record, bit, inherited, impact, interpolated);
		this.defaultValue = defaultValue;
	}

	// Each enum and chain kind is one property, so a switch by kind names each field once.
	override internal function declarationIn(style:ComputedStyle):StyleValue
		return switch kind {
			case DirectionValue: StyleValue.direction(style.nodeBox.value.direction);
			case AlignXValue: StyleValue.alignX(style.nodeBox.value.childAlignX);
			case AlignYValue: StyleValue.alignY(style.nodeBox.value.childAlignY);
			case DistributionValue: StyleValue.distribution(style.nodeBox.value.childDistribution);
			case PositioningValue: StyleValue.positioning(style.nodeBox.value.positioning);
			case WrapModeValue: StyleValue.wrapMode(style.nodeBox.value.wrapMode);
			case LineDistributionValue: StyleValue.lineDistribution(style.nodeBox.value.lineDistribution);
			case AlignSelfXValue: StyleValue.alignSelfX(style.nodeBox.value.alignSelfX);
			case AlignSelfYValue: StyleValue.alignSelfY(style.nodeBox.value.alignSelfY);
			case GridValue: StyleValue.grid(style.nodeBox.value.grid);
			case GridItemValue: StyleValue.gridItem(style.nodeBox.value.gridItem);
			case DecorationsValue: StyleValue.decorations(style.getDecorationsReadOnly() ?? DecorationChain.empty());
			case EffectsValue:
				var extra = style.extras;
				var value = extra == null
					? (slot == StyleProperty.BackdropEffects.slot
					? StyleProperty.BackdropEffects.defaultValue : StyleProperty.Effects.defaultValue)
					: (slot == StyleProperty.BackdropEffects.slot ? extra.backdropEffects : extra.effects);
				StyleValue.effectProperty(cast this, value ?? EffectChain.empty());
			case MaskValue: StyleValue.mask(style.getMaskReadOnly());
			case _: throw Exception('Style property $name has a value kind of its own class');
		};

	override internal function declarationInBuilder(builder:StyleBuilder):StyleValue
		return switch kind {
			case DirectionValue: StyleValue.direction(builder.values.node.direction);
			case AlignXValue: StyleValue.alignX(builder.values.node.childAlignX);
			case AlignYValue: StyleValue.alignY(builder.values.node.childAlignY);
			case DistributionValue: StyleValue.distribution(builder.values.node.childDistribution);
			case PositioningValue: StyleValue.positioning(builder.values.node.positioning);
			case WrapModeValue: StyleValue.wrapMode(builder.values.node.wrapMode);
			case LineDistributionValue: StyleValue.lineDistribution(builder.values.node.lineDistribution);
			case AlignSelfXValue: StyleValue.alignSelfX(builder.values.node.alignSelfX);
			case AlignSelfYValue: StyleValue.alignSelfY(builder.values.node.alignSelfY);
			case GridValue: StyleValue.grid(builder.values.node.grid);
			case GridItemValue: StyleValue.gridItem(builder.values.node.gridItem);
			case DecorationsValue: StyleValue.decorations(builder.values.decorations ?? DecorationChain.empty());
			case EffectsValue: StyleValue.effectProperty(cast this,
				(slot == StyleProperty.BackdropEffects.slot ? builder.values.backdropEffects : builder.values.effects)
				?? EffectChain.empty());
			case MaskValue: StyleValue.mask(builder.values.mask);
			case _: throw Exception('Style property $name has a value kind of its own class');
		};

	override internal function probe():Null<StyleValue>
		return switch kind {
			case DirectionValue: StyleValue.direction(StyleProperty.Direction.defaultValue
				== LayoutDirection.LeftToRight
				? LayoutDirection.TopToBottom : LayoutDirection.LeftToRight);
			case AlignXValue: StyleValue.alignX(StyleProperty.ChildAlignX.defaultValue == LayoutAlignmentX.Center
				? LayoutAlignmentX.End : LayoutAlignmentX.Center);
			case AlignYValue: StyleValue.alignY(StyleProperty.ChildAlignY.defaultValue == LayoutAlignmentY.Center
				? LayoutAlignmentY.End : LayoutAlignmentY.Center);
			case DistributionValue: StyleValue.distribution(StyleProperty.ChildDistribution.defaultValue
				== LayoutDistribution.Center ? LayoutDistribution.End : LayoutDistribution.Center);
			case PositioningValue: StyleValue.positioning(StyleProperty.Positioning.defaultValue
				== LayoutPositioning.Flow
				? LayoutPositioning.Absolute : LayoutPositioning.Flow);
			case WrapModeValue: StyleValue.wrapMode(StyleProperty.WrapMode.defaultValue == LayoutWrapMode.NoWrap
				? LayoutWrapMode.Wrap : LayoutWrapMode.NoWrap);
			case LineDistributionValue: StyleValue.lineDistribution(LayoutDistribution.SpaceBetween);
			case AlignSelfXValue: StyleValue.alignSelfX(LayoutSelfAlignment.Center);
			case AlignSelfYValue: StyleValue.alignSelfY(LayoutSelfAlignment.Center);
			case GridValue: StyleValue.grid(GridTemplate.of([GridTrack.fit()]));
			case GridItemValue: StyleValue.gridItem(GridItem.at(1, 1));
			case _: null;
		};
}

/**
 * A property holding a `Float`, such as `ChildGap`. Its value is written through the builder and read through the computed
 * style by key paths rooted at them, which change the record in place; a path rooted at the record would copy it back whole.
 */
class StyleNumberProperty extends StyleTypedProperty<Float> {
	internal final writePath:WritableKeyPath<StyleBuilder, Float>;
	internal final readPath:KeyPath<ComputedStyle, Float>;

	internal function new(name:String, write:WritableKeyPath<StyleBuilder, Float>, read:KeyPath<ComputedStyle, Float>,
			record:StyleRecord, bit:Int, defaultValue:Float, inherited:Bool, impact:StyleImpact,
			interpolated:Bool = false) {
		super(NumberValue, name, record, bit, defaultValue, inherited, impact, interpolated);
		writePath = write;
		readPath = read;
	}

	override internal function declarationIn(style:ComputedStyle):StyleValue
		return StyleValue.number(this, readPath.get(style));

	override internal function declarationInBuilder(builder:StyleBuilder):StyleValue
		return StyleValue.number(this, writePath.get(builder));

	override internal function probe():Null<StyleValue>
		return StyleValue.number(this, defaultValue + 1.0);
}

/**
 * A number property that measures distance, such as `ChildGap` or `FontSize`: a declaration may give it in ems or rems
 * (`LengthUnit`), which the style builder resolves to logical pixels.
 */
class StyleLengthProperty extends StyleNumberProperty {
	internal function new(name:String, write:WritableKeyPath<StyleBuilder, Float>, read:KeyPath<ComputedStyle, Float>,
			record:StyleRecord, bit:Int, defaultValue:Float, inherited:Bool, impact:StyleImpact,
			interpolated:Bool = false) {
		super(name, write, read, record, bit, defaultValue, inherited, impact, interpolated);
	}
}

/** A property holding a `Bool`, such as `Visible`; held as `StyleNumberProperty` describes. */
class StyleBooleanProperty extends StyleTypedProperty<Bool> {
	internal final writePath:WritableKeyPath<StyleBuilder, Bool>;
	internal final readPath:KeyPath<ComputedStyle, Bool>;

	internal function new(name:String, write:WritableKeyPath<StyleBuilder, Bool>, read:KeyPath<ComputedStyle, Bool>,
			record:StyleRecord, bit:Int, defaultValue:Bool, inherited:Bool, impact:StyleImpact) {
		super(BooleanValue, name, record, bit, defaultValue, inherited, impact);
		writePath = write;
		readPath = read;
	}

	override internal function declarationIn(style:ComputedStyle):StyleValue
		return StyleValue.boolean(this, readPath.get(style));

	override internal function declarationInBuilder(builder:StyleBuilder):StyleValue
		return StyleValue.boolean(this, writePath.get(builder));

	override internal function probe():Null<StyleValue>
		return StyleValue.boolean(this, !defaultValue);
}

/** A property holding an `Int`, such as `ZIndex`; held as `StyleNumberProperty` describes. */
class StyleIntegerProperty extends StyleTypedProperty<Int> {
	internal final writePath:WritableKeyPath<StyleBuilder, Int>;
	internal final readPath:KeyPath<ComputedStyle, Int>;

	internal function new(name:String, write:WritableKeyPath<StyleBuilder, Int>, read:KeyPath<ComputedStyle, Int>,
			record:StyleRecord, bit:Int, defaultValue:Int, inherited:Bool, impact:StyleImpact) {
		super(IntegerValue, name, record, bit, defaultValue, inherited, impact);
		writePath = write;
		readPath = read;
	}

	override internal function declarationIn(style:ComputedStyle):StyleValue
		return StyleValue.integer(this, readPath.get(style));

	override internal function declarationInBuilder(builder:StyleBuilder):StyleValue
		return StyleValue.integer(this, writePath.get(builder));

	override internal function probe():Null<StyleValue>
		return StyleValue.integer(this, defaultValue + 1);
}

/**
 * The style properties, such as `StyleProperty.Width`, and the list of all of them. No property class extends this one:
 * its statics construct properties, which would otherwise wait for their own superclass's statics.
 */
class StyleProperty {

	internal static function interpolateColorValue(left:Color, right:Color, amount:Float):Color
		return Color.rgba(left.red + (right.red - left.red) * amount,
			left.green + (right.green - left.green) * amount,
			left.blue + (right.blue - left.blue) * amount,
			left.alpha + (right.alpha - left.alpha) * amount);

	internal static function interpolateDecorationsValue(left:DecorationChain, right:DecorationChain,
			amount:Float):DecorationChain {
		var fn = DecorationChain.interpolator;
		return fn != null ? fn(left, right, amount) : (amount < 0.5 ? left : right);
	}

	internal static function interpolateEffectsValue(left:EffectChain, right:EffectChain,
			amount:Float):EffectChain {
		var fn = EffectChain.interpolator;
		return fn != null ? fn(left, right, amount) : (amount < 0.5 ? left : right);
	}

	/** The box's width: fixed, fit to content, grow, or a percentage. Fits by default. */
	public static final Width:StyleAxisProperty = StyleAxisProperty("width", \StyleBuilder.values.node.width,
		\ComputedStyle.nodeBox.value.width, StyleRecord.Node, std.Diff.bit(\NodeStyle.width), LayoutAxis.fit(), false,
		StyleImpact.Layout);

	/** The box's height: fixed, fit to content, grow, or a percentage. Fits by default. */
	public static final Height:StyleAxisProperty = StyleAxisProperty("height", \StyleBuilder.values.node.height,
		\ComputedStyle.nodeBox.value.height, StyleRecord.Node, std.Diff.bit(\NodeStyle.height), LayoutAxis.fit(),
		false, StyleImpact.Layout);

	/** Whether children are laid out top to bottom (the default) or left to right. */
	public static final Direction:StyleTypedProperty<LayoutDirection> =
		StyleTypedProperty<LayoutDirection>(DirectionValue, "direction", StyleRecord.Node,
		std.Diff.bit(\NodeStyle.direction), LayoutDirection.TopToBottom, false, StyleImpact.Layout);

	/** Where children sit horizontally within the box. Start by default. */
	public static final ChildAlignX:StyleTypedProperty<LayoutAlignmentX> =
		StyleTypedProperty<LayoutAlignmentX>(AlignXValue, "childAlignX", StyleRecord.Node,
		std.Diff.bit(\NodeStyle.childAlignX), LayoutAlignmentX.Start, false, StyleImpact.Layout);

	/** Where children sit vertically within the box. Start by default. */
	public static final ChildAlignY:StyleTypedProperty<LayoutAlignmentY> =
		StyleTypedProperty<LayoutAlignmentY>(AlignYValue, "childAlignY", StyleRecord.Node,
		std.Diff.bit(\NodeStyle.childAlignY), LayoutAlignmentY.Start, false, StyleImpact.Layout);

	/** How spare space along the main axis is shared between children. Start by default. */
	public static final ChildDistribution:StyleTypedProperty<LayoutDistribution> =
		StyleTypedProperty<LayoutDistribution>(DistributionValue, "childDistribution", StyleRecord.Node,
		std.Diff.bit(\NodeStyle.childDistribution), LayoutDistribution.Start, false, StyleImpact.Layout);

	/**
	 * Whether the box flows with its siblings (the default) or is placed at `PositionX`, `PositionY` within its
	 * parent.
	 */
	public static final Positioning:StyleTypedProperty<LayoutPositioning> =
		StyleTypedProperty<LayoutPositioning>(PositioningValue, "positioning", StyleRecord.Node,
		std.Diff.bit(\NodeStyle.positioning), LayoutPositioning.Flow, false, StyleImpact.Layout);

	/** Width over height the box keeps; 0, the default, keeps none. */
	public static final AspectRatio:StyleNumberProperty = StyleNumberProperty("aspectRatio",
		\StyleBuilder.values.node.aspectRatio, \ComputedStyle.nodeBox.value.aspectRatio, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.aspectRatio), 0.0, false, StyleImpact.Layout);

	/** Whether children wrap onto further lines when they overflow. No wrapping by default. */
	public static final WrapMode:StyleTypedProperty<LayoutWrapMode> =
		StyleTypedProperty<LayoutWrapMode>(WrapModeValue, "wrapMode", StyleRecord.Node,
		std.Diff.bit(\NodeStyle.wrapMode), LayoutWrapMode.NoWrap, false, StyleImpact.Layout);

	/** How the room across a wrapping flow is shared among its lines. Start by default. */
	public static final LineDistribution:StyleTypedProperty<LayoutDistribution> =
		StyleTypedProperty<LayoutDistribution>(LineDistributionValue, "lineDistribution", StyleRecord.Node,
		std.Diff.bit(\NodeStyle.lineDistribution), LayoutDistribution.Start, false, StyleImpact.Layout);

	/** Space between wrapped lines or grid rows, in logical pixels; `ChildGap` when zero. */
	public static final RowGap:StyleLengthProperty = StyleLengthProperty("rowGap", \StyleBuilder.values.node.rowGap,
		\ComputedStyle.nodeBox.value.rowGap, StyleRecord.Node, std.Diff.bit(\NodeStyle.rowGap), 0.0, false,
		StyleImpact.Layout);

	/** Space between children on a wrapped line or grid columns, in logical pixels; `ChildGap` when zero. */
	public static final ColumnGap:StyleLengthProperty = StyleLengthProperty("columnGap",
		\StyleBuilder.values.node.columnGap, \ComputedStyle.nodeBox.value.columnGap, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.columnGap), 0.0, false, StyleImpact.Layout);

	/** How the box aligns horizontally in its grid cell; as its parent aligns its children by default. */
	public static final AlignSelfX:StyleTypedProperty<LayoutSelfAlignment> =
		StyleTypedProperty<LayoutSelfAlignment>(AlignSelfXValue, "alignSelfX", StyleRecord.Node,
		std.Diff.bit(\NodeStyle.alignSelfX), LayoutSelfAlignment.Inherit, false, StyleImpact.Layout);

	/**
	 * How the box aligns vertically in its grid cell, or across its parent's flow; as its parent aligns its children by
	 * default.
	 */
	public static final AlignSelfY:StyleTypedProperty<LayoutSelfAlignment> =
		StyleTypedProperty<LayoutSelfAlignment>(AlignSelfYValue, "alignSelfY", StyleRecord.Node,
		std.Diff.bit(\NodeStyle.alignSelfY), LayoutSelfAlignment.Inherit, false, StyleImpact.Layout);

	/** The box's grid tracks, which lay its children out in a grid (ADR 0049); null, a flow, by default. */
	public static final Grid:StyleTypedProperty<Null<GridTemplate>> =
		StyleTypedProperty<Null<GridTemplate>>(GridValue, "grid", StyleRecord.Node, std.Diff.bit(\NodeStyle.grid), null,
		false, StyleImpact.Layout);

	/** Where the box goes in a grid container; the next free cell by default. */
	public static final GridItem:StyleTypedProperty<haxeon.ui.GridItem> =
		StyleTypedProperty<haxeon.ui.GridItem>(GridItemValue, "gridItem", StyleRecord.Node,
		std.Diff.bit(\NodeStyle.gridItem), haxeon.ui.GridItem(), false, StyleImpact.Layout);

	/** The left edge of a placed box, within its parent. */
	public static final PositionX:StyleLengthProperty = StyleLengthProperty("positionX",
		\StyleBuilder.values.node.positionX, \ComputedStyle.nodeBox.value.positionX, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.positionX), 0.0, false, StyleImpact.Layout);

	/** The top edge of a placed box, within its parent. */
	public static final PositionY:StyleLengthProperty = StyleLengthProperty("positionY",
		\StyleBuilder.values.node.positionY, \ComputedStyle.nodeBox.value.positionY, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.positionY), 0.0, false, StyleImpact.Layout);

	/** Stacking order among siblings: higher draws on top and takes the pointer first. */
	public static final ZIndex:StyleIntegerProperty = StyleIntegerProperty("zIndex",
		\StyleBuilder.values.node.zIndex, \ComputedStyle.nodeBox.value.zIndex, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.zIndex), 0, false, StyleImpact.Paint | StyleImpact.HitGeometry);

	/** Whether the box paints above ordinary content, within the nearest enclosing overlay; needs absolute positioning. */
	public static final Overlay:StyleBooleanProperty = StyleBooleanProperty("overlay",
		\StyleBuilder.values.node.overlay, \ComputedStyle.nodeBox.value.overlay, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.overlay), false, false, StyleImpact.Paint | StyleImpact.HitGeometry);

	/** Whether the parent's clip applies to the box. True by default. */
	public static final ClipToParent:StyleBooleanProperty = StyleBooleanProperty("clipToParent",
		\StyleBuilder.values.node.clipToParent, \ComputedStyle.nodeBox.value.clipToParent, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.clipToParent), true, false, StyleImpact.Paint | StyleImpact.HitGeometry);

	/** Space between the box's edges and its children. */
	public static final Padding:StyleInsetsProperty = StyleInsetsProperty("padding",
		\StyleBuilder.values.node.padding, \ComputedStyle.nodeBox.value.padding, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.padding), Insets(0.0, 0.0, 0.0, 0.0), false, StyleImpact.Layout);

	/** Space between consecutive children, in logical pixels. */
	public static final ChildGap:StyleLengthProperty = StyleLengthProperty("childGap",
		\StyleBuilder.values.node.childGap, \ComputedStyle.nodeBox.value.childGap, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.childGap), 0.0, false, StyleImpact.Layout);

	/** The box's fill. Transparent by default. */
	public static final Background:StyleColorProperty = StyleColorProperty("background",
		\StyleBuilder.values.node.background, \ComputedStyle.nodeBox.value.background, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.background), Color.rgba(0.0, 0.0, 0.0, 0.0), false, StyleImpact.Paint, true);

	/** The box's corner radii, which its background, border and clip follow. Square by default. */
	public static final Radius:StyleRadiiProperty = StyleRadiiProperty("radius", \StyleBuilder.values.node.radius,
		\ComputedStyle.nodeBox.value.radius, StyleRecord.Node, std.Diff.bit(\NodeStyle.radius), CornerRadii.all(0.0),
		false,
		StyleImpact.Paint);

	/** Whether children are clipped at the box's left and right edges. */
	public static final ClipHorizontal:StyleBooleanProperty = StyleBooleanProperty("clipHorizontal",
		\StyleBuilder.values.node.clipHorizontal, \ComputedStyle.nodeBox.value.clipHorizontal, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.clipHorizontal), false, false, StyleImpact.Paint | StyleImpact.HitGeometry);

	/** Whether children are clipped at the box's top and bottom edges. */
	public static final ClipVertical:StyleBooleanProperty = StyleBooleanProperty("clipVertical",
		\StyleBuilder.values.node.clipVertical, \ComputedStyle.nodeBox.value.clipVertical, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.clipVertical), false, false, StyleImpact.Paint | StyleImpact.HitGeometry);

	/** Whether the box and its children are drawn and hit tested; hidden, it still takes its place in layout. True by default. */
	public static final Visible:StyleBooleanProperty = StyleBooleanProperty("visible",
		\StyleBuilder.values.node.visible, \ComputedStyle.nodeBox.value.visible, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.visible), true, false, StyleImpact.Paint | StyleImpact.HitGeometry);

	/** A 2D transform applied when compositing, around the transform origin; layout is unaffected. */
	public static final Transform:StyleTransformProperty = StyleTransformProperty("transform",
		\StyleBuilder.values.node.transform, \ComputedStyle.nodeBox.value.transform, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.transform), Transform2D.identity(), false,
		StyleImpact.Composite | StyleImpact.HitGeometry);

	/** The transform origin's horizontal position, as a fraction of the width. 0.5 by default. */
	public static final TransformOriginX:StyleNumberProperty = StyleNumberProperty("transformOriginX",
		\StyleBuilder.values.node.transformOriginX, \ComputedStyle.nodeBox.value.transformOriginX, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.transformOriginX), 0.5, false, StyleImpact.Composite | StyleImpact.HitGeometry,
		true);

	/** The transform origin's vertical position, as a fraction of the height. 0.5 by default. */
	public static final TransformOriginY:StyleNumberProperty = StyleNumberProperty("transformOriginY",
		\StyleBuilder.values.node.transformOriginY, \ComputedStyle.nodeBox.value.transformOriginY, StyleRecord.Node,
		std.Diff.bit(\NodeStyle.transformOriginY), 0.5, false, StyleImpact.Composite | StyleImpact.HitGeometry,
		true);

	/** Inherited typography/paint inputs are computed here and applied by text widgets. */
	public static final TextColor:StyleColorProperty = StyleColorProperty("textColor",
		\StyleBuilder.values.paint.textColor, \ComputedStyle.paintBox.value.textColor, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.textColor), Color.rgba(1.0, 1.0, 1.0, 1.0), true, StyleImpact.Paint);

	/** The text size, in logical pixels; inherited. */
	public static final FontSize:StyleLengthProperty = StyleLengthProperty("fontSize",
		\StyleBuilder.values.paint.fontSize, \ComputedStyle.paintBox.value.fontSize, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.fontSize), 16.0, true,
		StyleImpact.Layout | StyleImpact.TextLayout | StyleImpact.Paint);

	/** Extra space between letters, in logical pixels; inherited. */
	public static final LetterSpacing:StyleLengthProperty = StyleLengthProperty("letterSpacing",
		\StyleBuilder.values.paint.letterSpacing, \ComputedStyle.paintBox.value.letterSpacing, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.letterSpacing), 0.0, true, StyleImpact.TextLayout | StyleImpact.Paint);

	/** The font family, as `TextCodes.font` numbers it; inherited. `FontFamily.Default` by default. */
	public static final Font:StyleIntegerProperty = StyleIntegerProperty("font",
		\StyleBuilder.values.paint.font, \ComputedStyle.paintBox.value.font, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.font), 0, true, StyleImpact.Layout | StyleImpact.TextLayout | StyleImpact.Paint);

	/** The weight, from 100 to 900, matched to the family's faces; inherited. 400 (regular) by default. */
	public static final FontWeight:StyleIntegerProperty = StyleIntegerProperty("fontWeight",
		\StyleBuilder.values.paint.fontWeight, \ComputedStyle.paintBox.value.fontWeight, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.fontWeight), 400, true,
		StyleImpact.Layout | StyleImpact.TextLayout | StyleImpact.Paint);

	/** The slant, as `TextCodes.fontStyle` numbers it; inherited. Upright by default. */
	public static final FontStyle:StyleIntegerProperty = StyleIntegerProperty("fontStyle",
		\StyleBuilder.values.paint.fontStyle, \ComputedStyle.paintBox.value.fontStyle, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.fontStyle), 0, true,
		StyleImpact.Layout | StyleImpact.TextLayout | StyleImpact.Paint);

	/** How lines break, as `TextCodes.wrap` numbers it; inherited. Wrapping at words, then characters, by default. */
	public static final TextWrap:StyleIntegerProperty = StyleIntegerProperty("textWrap",
		\StyleBuilder.values.paint.textWrap, \ComputedStyle.paintBox.value.textWrap, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.textWrap), 2, true,
		StyleImpact.Layout | StyleImpact.TextLayout | StyleImpact.Paint);

	/** How lines align, as `TextCodes.alignment` numbers it; inherited. Start by default. */
	public static final TextAlignment:StyleIntegerProperty = StyleIntegerProperty("textAlignment",
		\StyleBuilder.values.paint.textAlignment, \ComputedStyle.paintBox.value.textAlignment, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.textAlignment), 0, true, StyleImpact.TextLayout | StyleImpact.Paint);

	/** The distance between baselines, in logical pixels, or 0 for the font's own; inherited. 0 by default. */
	public static final LineHeight:StyleLengthProperty = StyleLengthProperty("lineHeight",
		\StyleBuilder.values.paint.lineHeight, \ComputedStyle.paintBox.value.lineHeight, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.lineHeight), 0.0, true,
		StyleImpact.Layout | StyleImpact.TextLayout | StyleImpact.Paint);

	/** The base direction of paragraphs, as `TextCodes.direction` numbers it; inherited. Auto by default. */
	public static final TextDirection:StyleIntegerProperty = StyleIntegerProperty("textDirection",
		\StyleBuilder.values.paint.textDirection, \ComputedStyle.paintBox.value.textDirection, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.textDirection), 0, true,
		StyleImpact.Layout | StyleImpact.TextLayout | StyleImpact.Paint);

	/** Tab stops, in space advances, or 0 for the shaper's; inherited. 0 by default. */
	public static final TabWidth:StyleIntegerProperty = StyleIntegerProperty("tabWidth",
		\StyleBuilder.values.paint.tabWidth, \ComputedStyle.paintBox.value.tabWidth, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.tabWidth), 0, true,
		StyleImpact.Layout | StyleImpact.TextLayout | StyleImpact.Paint);

	/**
	 * The lines a span of text draws over its glyphs, as `TextCodes.decorationLine` numbers them; text spans only, not
	 * inherited. None by default.
	 */
	public static final TextDecorationLine:StyleIntegerProperty = StyleIntegerProperty("textDecorationLine",
		\StyleBuilder.values.paint.textDecorationLine, \ComputedStyle.paintBox.value.textDecorationLine,
		StyleRecord.Paint, std.Diff.bit(\PaintStyle.textDecorationLine), 0, false, StyleImpact.Paint);

	/** The color of a span's lines; text spans only. Transparent by default, which draws them in the glyphs' color. */
	public static final TextDecorationColor:StyleColorProperty = StyleColorProperty("textDecorationColor",
		\StyleBuilder.values.paint.textDecorationColor, \ComputedStyle.paintBox.value.textDecorationColor,
		StyleRecord.Paint, std.Diff.bit(\PaintStyle.textDecorationColor), Color.rgba(0.0, 0.0, 0.0, 0.0), false,
		StyleImpact.Paint);

	/** The color a span of text is marked with behind its glyphs; text spans only. Transparent, no mark, by default. */
	public static final TextMark:StyleColorProperty = StyleColorProperty("textMark",
		\StyleBuilder.values.paint.textMark, \ComputedStyle.paintBox.value.textMark, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.textMark), Color.rgba(0.0, 0.0, 0.0, 0.0), false, StyleImpact.Paint);

	/** Whether only rules for text spans (`StyleType.TextSpan`) may set `property`: a span's lines and mark. */
	public static function spanOnly(property:StylePropertyBase):Bool
		return property == TextDecorationLine || property == TextDecorationColor || property == TextMark;

	/** The border's color. */
	public static final BorderColor:StyleColorProperty = StyleColorProperty("borderColor",
		\StyleBuilder.values.paint.borderColor, \ComputedStyle.paintBox.value.borderColor, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.borderColor), Color.rgba(0.0, 0.0, 0.0, 0.0), false, StyleImpact.Paint, true);

	/** The border's width, in logical pixels; 0 draws none. */
	public static final BorderWidth:StyleLengthProperty = StyleLengthProperty("borderWidth",
		\StyleBuilder.values.paint.borderWidth, \ComputedStyle.paintBox.value.borderWidth, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.borderWidth), 0.0, false, StyleImpact.Paint, true);

	/** The box shadow's color; transparent draws none. */
	public static final ShadowColor:StyleColorProperty = StyleColorProperty("shadowColor",
		\StyleBuilder.values.paint.shadowColor, \ComputedStyle.paintBox.value.shadowColor, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.shadowColor), Color.rgba(0.0, 0.0, 0.0, 0.0), false, StyleImpact.Paint, true);

	/** How far the shadow is moved right. */
	public static final ShadowOffsetX:StyleLengthProperty = StyleLengthProperty("shadowOffsetX",
		\StyleBuilder.values.paint.shadowOffsetX, \ComputedStyle.paintBox.value.shadowOffsetX, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.shadowOffsetX), 0.0, false, StyleImpact.Paint, true);

	/** How far the shadow is moved down. */
	public static final ShadowOffsetY:StyleLengthProperty = StyleLengthProperty("shadowOffsetY",
		\StyleBuilder.values.paint.shadowOffsetY, \ComputedStyle.paintBox.value.shadowOffsetY, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.shadowOffsetY), 0.0, false, StyleImpact.Paint, true);

	/** UI-facing blur radius. The native renderer converts it to Gaussian sigma. */
	public static final ShadowBlur:StyleLengthProperty = StyleLengthProperty("shadowBlur",
		\StyleBuilder.values.paint.shadowBlur, \ComputedStyle.paintBox.value.shadowBlur, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.shadowBlur), 0.0, false, StyleImpact.Paint, true);

	/** How far the shadow grows beyond the box before blurring. */
	public static final ShadowSpread:StyleLengthProperty = StyleLengthProperty("shadowSpread",
		\StyleBuilder.values.paint.shadowSpread, \ComputedStyle.paintBox.value.shadowSpread, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.shadowSpread), 0.0, false, StyleImpact.Paint, true);

	/** Ordered post-layout geometry and image decorations. */
	public static final Decorations:StyleTypedProperty<DecorationChain> =
		StyleTypedProperty<DecorationChain>(DecorationsValue, "decorations", StyleRecord.Own, 0,
		DecorationChain.empty(), false, StyleImpact.Paint, true);

	/** How opaque the box and its children are, from 0 to 1, applied as one layer. */
	public static final Opacity:StyleNumberProperty = StyleNumberProperty("opacity",
		\StyleBuilder.values.paint.opacity, \ComputedStyle.paintBox.value.opacity, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.opacity), 1.0, false, StyleImpact.Composite, true);

	/** Ordered post-layout filters applied to this node and its descendants. */
	public static final Effects:StyleTypedProperty<EffectChain> = StyleTypedProperty<EffectChain>(EffectsValue,
		"effects", StyleRecord.Own, 0, EffectChain.empty(), false, StyleImpact.Composite, true);

	/** Ordered filters applied to the already-rendered backdrop behind this node. */
	public static final BackdropEffects:StyleTypedProperty<EffectChain> =
		StyleTypedProperty<EffectChain>(EffectsValue, "backdropEffects", StyleRecord.Own, 0, EffectChain.empty(),
		false, StyleImpact.Composite, true);

	/** Source-alpha mask applied during isolated-layer composition. */
	public static final Mask:StyleTypedProperty<Null<Mask>> = StyleTypedProperty<Null<Mask>>(MaskValue, "mask",
		StyleRecord.Own, 0, null, false, StyleImpact.Composite);

	/** Paint inputs used by the retained custom progress renderer. */
	public static final ProgressTrackColor:StyleColorProperty = StyleColorProperty("progressTrackColor",
		\StyleBuilder.values.paint.progressTrackColor, \ComputedStyle.paintBox.value.progressTrackColor,
		StyleRecord.Paint, std.Diff.bit(\PaintStyle.progressTrackColor), Color.rgba(0.19, 0.21, 0.25, 1.0), false,
		StyleImpact.Paint, true);

	/** The filled part of a progress bar. */
	public static final ProgressFillColor:StyleColorProperty = StyleColorProperty("progressFillColor",
		\StyleBuilder.values.paint.progressFillColor, \ComputedStyle.paintBox.value.progressFillColor,
		StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.progressFillColor), Color.rgba(0.22, 0.52, 0.84, 1.0), false, StyleImpact.Paint,
		true);

	/** Paint inputs used by the retained custom slider renderer. */
	public static final SliderTrackColor:StyleColorProperty = StyleColorProperty("sliderTrackColor",
		\StyleBuilder.values.paint.sliderTrackColor, \ComputedStyle.paintBox.value.sliderTrackColor, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.sliderTrackColor), Color.rgba(0.16, 0.18, 0.22, 1.0), false, StyleImpact.Paint,
		true);

	/** The part of a slider's track before the thumb. */
	public static final SliderFillColor:StyleColorProperty = StyleColorProperty("sliderFillColor",
		\StyleBuilder.values.paint.sliderFillColor, \ComputedStyle.paintBox.value.sliderFillColor, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.sliderFillColor), Color.rgba(0.22, 0.48, 0.86, 1.0), false, StyleImpact.Paint,
		true);

	/** A slider's thumb. */
	public static final SliderThumbColor:StyleColorProperty = StyleColorProperty("sliderThumbColor",
		\StyleBuilder.values.paint.sliderThumbColor, \ComputedStyle.paintBox.value.sliderThumbColor, StyleRecord.Paint,
		std.Diff.bit(\PaintStyle.sliderThumbColor), Color.rgba(0.96, 0.97, 0.99, 1.0), false, StyleImpact.Paint,
		true);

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
			baseProperty(LineDistribution),
			baseProperty(RowGap), baseProperty(ColumnGap), baseProperty(AlignSelfX), baseProperty(AlignSelfY),
			baseProperty(Grid),
			baseProperty(StyleProperty.GridItem),
			baseProperty(PositionX), baseProperty(PositionY), baseProperty(ZIndex),
			baseProperty(Overlay), baseProperty(ClipToParent), baseProperty(Padding), baseProperty(ChildGap),
			baseProperty(Background), baseProperty(Radius),
			baseProperty(ClipHorizontal), baseProperty(ClipVertical), baseProperty(Visible),
			baseProperty(Transform), baseProperty(TransformOriginX), baseProperty(TransformOriginY),
			baseProperty(TextColor), baseProperty(FontSize),
			baseProperty(LetterSpacing), baseProperty(Font), baseProperty(FontWeight),
			baseProperty(StyleProperty.FontStyle),
			baseProperty(TextWrap), baseProperty(TextAlignment),
			baseProperty(LineHeight), baseProperty(TextDirection), baseProperty(TabWidth),
			baseProperty(StyleProperty.TextDecorationLine), baseProperty(TextDecorationColor), baseProperty(TextMark),
			baseProperty(BorderColor),
			baseProperty(BorderWidth),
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
		if (created.length != StylePropertyBase.slotCount())
			throw Exception("Every style property needs its place in StyleProperty.all()");
		for (index in 0...created.length) {
			if (created[index].slot != index)
				throw Exception('Style property ${created[index].name} is not in its slot');
		}
		StyleDiff.checkFields(created);
		definitions = created;
		return created;
	}
}

/** A property holding a `Color`, such as `Background`; transitions can animate it. Held as `StyleNumberProperty` describes. */
class StyleColorProperty extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:Color;

	internal final writePath:WritableKeyPath<StyleBuilder, Color>;
	internal final readPath:KeyPath<ComputedStyle, Color>;

	internal function new(name:String, write:WritableKeyPath<StyleBuilder, Color>, read:KeyPath<ComputedStyle, Color>,
			record:StyleRecord, bit:Int, defaultValue:Color, inherited:Bool, impact:StyleImpact,
			interpolated:Bool = false) {
		super(ColorValue, name, record, bit, inherited, impact, interpolated);
		this.defaultValue = defaultValue;
		writePath = write;
		readPath = read;
	}

	/** The color `amount` of the way from `left` to `right`. */
	public function interpolateColor(left:Color, right:Color, amount:Float):Color {
		if (!hasInterpolation) throw Exception("Style property does not support interpolation");
		return StyleProperty.interpolateColorValue(left, right, amount);
	}

	override internal function declarationIn(style:ComputedStyle):StyleValue
		return StyleValue.color(this, readPath.get(style));

	override internal function declarationInBuilder(builder:StyleBuilder):StyleValue
		return StyleValue.color(this, writePath.get(builder));

	override internal function probe():Null<StyleValue>
		return StyleValue.color(this, Color.rgba(defaultValue.red, defaultValue.green, defaultValue.blue,
			defaultValue.alpha == 0.5 ? 0.25 : 0.5));
}

/** A property holding `Insets`, such as `Padding`. Held as `StyleNumberProperty` describes. */
class StyleInsetsProperty extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:Insets;

	internal final writePath:WritableKeyPath<StyleBuilder, Insets>;
	internal final readPath:KeyPath<ComputedStyle, Insets>;

	internal function new(name:String, write:WritableKeyPath<StyleBuilder, Insets>, read:KeyPath<ComputedStyle, Insets>,
			record:StyleRecord, bit:Int, defaultValue:Insets, inherited:Bool, impact:StyleImpact) {
		super(InsetsValue, name, record, bit, inherited, impact);
		this.defaultValue = defaultValue;
		writePath = write;
		readPath = read;
	}

	override internal function declarationIn(style:ComputedStyle):StyleValue
		return StyleValue.insets(this, readPath.get(style));

	override internal function declarationInBuilder(builder:StyleBuilder):StyleValue
		return StyleValue.insets(this, writePath.get(builder));

	override internal function probe():Null<StyleValue>
		return StyleValue.insets(this, Insets(defaultValue.left + 1.0, defaultValue.top, defaultValue.right,
			defaultValue.bottom));
}

/** A property holding `CornerRadii`, such as `Radius`; transitions interpolate it corner by corner. */
class StyleRadiiProperty extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:CornerRadii;

	internal final writePath:WritableKeyPath<StyleBuilder, CornerRadii>;
	internal final readPath:KeyPath<ComputedStyle, CornerRadii>;

	internal function new(name:String, write:WritableKeyPath<StyleBuilder, CornerRadii>,
			read:KeyPath<ComputedStyle, CornerRadii>, record:StyleRecord, bit:Int, defaultValue:CornerRadii,
			inherited:Bool, impact:StyleImpact) {
		super(RadiiValue, name, record, bit, inherited, impact, true);
		this.defaultValue = defaultValue;
		writePath = write;
		readPath = read;
	}

	override internal function declarationIn(style:ComputedStyle):StyleValue
		return StyleValue.radius(readPath.get(style));

	override internal function declarationInBuilder(builder:StyleBuilder):StyleValue
		return StyleValue.radius(writePath.get(builder));

	override internal function probe():Null<StyleValue>
		return StyleValue.radius(CornerRadii(defaultValue.topLeft + 1.0, defaultValue.topRight,
			defaultValue.bottomRight, defaultValue.bottomLeft));
}

/** A property holding a `LayoutAxis`, such as `Width`. Held as `StyleNumberProperty` describes. */
class StyleAxisProperty extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:LayoutAxis;

	internal final writePath:WritableKeyPath<StyleBuilder, LayoutAxis>;
	internal final readPath:KeyPath<ComputedStyle, LayoutAxis>;

	internal function new(name:String, write:WritableKeyPath<StyleBuilder, LayoutAxis>,
			read:KeyPath<ComputedStyle, LayoutAxis>, record:StyleRecord, bit:Int, defaultValue:LayoutAxis,
			inherited:Bool,
			impact:StyleImpact) {
		super(AxisValue, name, record, bit, inherited, impact);
		this.defaultValue = defaultValue;
		writePath = write;
		readPath = read;
	}

	override internal function declarationIn(style:ComputedStyle):StyleValue
		return StyleValue.axis(this, readPath.get(style));

	override internal function declarationInBuilder(builder:StyleBuilder):StyleValue
		return StyleValue.axis(this, writePath.get(builder));

	override internal function probe():Null<StyleValue>
		return StyleValue.axis(this, LayoutAxis.fixed(1.0));
}

/** A property holding a `Transform2D`, such as `Transform`. Held as `StyleNumberProperty` describes. */
class StyleTransformProperty extends StylePropertyBase {
	/** The value when no rule sets the property. */
	public final defaultValue:Transform2D;

	internal final writePath:WritableKeyPath<StyleBuilder, Transform2D>;
	internal final readPath:KeyPath<ComputedStyle, Transform2D>;

	internal function new(name:String, write:WritableKeyPath<StyleBuilder, Transform2D>,
			read:KeyPath<ComputedStyle, Transform2D>, record:StyleRecord, bit:Int, defaultValue:Transform2D,
			inherited:Bool, impact:StyleImpact) {
		super(TransformValue, name, record, bit, inherited, impact);
		this.defaultValue = defaultValue;
		writePath = write;
		readPath = read;
	}

	override internal function declarationIn(style:ComputedStyle):StyleValue
		return StyleValue.matrix(this, readPath.get(style));

	override internal function declarationInBuilder(builder:StyleBuilder):StyleValue
		return StyleValue.matrix(this, writePath.get(builder));

	override internal function probe():Null<StyleValue>
		return StyleValue.matrix(this, Transform2D.translation(1.0, 0.0));
}
