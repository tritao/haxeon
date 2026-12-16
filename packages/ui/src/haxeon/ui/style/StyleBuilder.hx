package haxeon.ui.style;

import haxe.io.Bytes;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.style.ComputedStyle.StyleSource;
import haxeon.ui.style.ComputedStyle.StyleValues;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty.StyleAxisProperty;
import haxeon.ui.style.StyleProperty.StyleColorProperty;
import haxeon.ui.style.StyleProperty.StyleInsetsProperty;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleProperty.StyleSlot;
import haxeon.ui.style.StyleProperty.StyleTransformProperty;
import haxeon.ui.style.StyleProperty.StyleTypedProperty;

/**
 * A style being made: the resolver's cascade, or other values for a resolved style (`ComputedStyle.edit`). `build`
 * makes the style, which never changes; the builder may go on, and copies its sources before their next change.
 */
@:access(haxeon.ui.style.ComputedStyle)
class StyleBuilder {
	var values:StyleValues;
	var codes:Bytes;
	var matchingRules:Array<StyleSource>;
	/* Whether a style holds `codes`, so a change copies them first. */
	var codesShared:Bool;
	/* Whether a style holds `matchingRules`. */
	var rulesShared:Bool;

	/** A builder starting from `from`'s values, or from none. */
	public function new(?from:ComputedStyle) {
		if (from == null) {
			values = new StyleValues();
			codes = ComputedStyle.emptyCodes();
			matchingRules = [];
		} else {
			values = from.values;
			codes = from.codes;
			matchingRules = from.matchingRules;
		}
		codesShared = from != null;
		rulesShared = from != null;
	}

	/** The style of the values set so far. */
	public function build():ComputedStyle {
		codesShared = true;
		rulesShared = true;
		return new ComputedStyle(values, codes, matchingRules);
	}

	/** Whether `property` is set so far. */
	public function has(property:StylePropertyBase):Bool return ComputedStyle.codeAt(codes, property) != 0;

	/** Where the value of `property` set so far came from. */
	public function source(property:StylePropertyBase):Null<StyleSource>
		return StyleSource.ofCode(ComputedStyle.codeAt(codes, property));

	/** `property`'s value so far as a declaration, for transitions; null when it is unset. */
	internal function declaration(property:StylePropertyBase):Null<StyleValue>
		return has(property) ? values.declaration(property) : null;

	/** Sets a declaration's value. */
	internal function setDeclaration(value:StyleValue, source:Null<StyleSource>):Void {
		if (value == null) throw "Computed styles require a declaration";
		value.writeTo(this, source);
	}

	/** Takes `property`'s value and source from `parent`, which has it set. */
	internal function inherit(parent:ComputedStyle, property:StylePropertyBase):Void {
		// Read through `parent`: a copy of its values in a local would box them.
		switch property.kind {
			case NumberValue: setNumber(cast property, parent.values.number(cast property), null);
			case ColorValue: setColor(cast property, parent.values.color(cast property), null);
			case _: setDeclaration(parent.values.declaration(property), null);
		}
		mark(property, ComputedStyle.codeAt(parent.codes, property));
	}

	/** Records a rule that matched, after those recorded before it. */
	internal function recordMatch(source:StyleSource):Void {
		if (source == null) return;
		if (rulesShared) {
			matchingRules = matchingRules.copy();
			rulesShared = false;
		}
		matchingRules.push(source);
	}

	internal function setColor(property:StyleColorProperty, value:Color, source:Null<StyleSource>):Void {
		switch (cast property.slot:StyleSlot) {
			case Background: values.node.background = value;
			case TextColor: values.paint.textColor = value;
			case BorderColor: values.paint.borderColor = value;
			case ShadowColor: values.paint.shadowColor = value;
			case ProgressTrackColor: values.paint.progressTrackColor = value;
			case ProgressFillColor: values.paint.progressFillColor = value;
			case SliderTrackColor: values.paint.sliderTrackColor = value;
			case SliderFillColor: values.paint.sliderFillColor = value;
			case SliderThumbColor: values.paint.sliderThumbColor = value;
			case _: throw 'Not a color property: ${property.name}';
		}
		mark(property, StyleSource.codeOf(source));
	}

	internal function setNumber(property:StyleTypedProperty<Float>, value:Float, source:Null<StyleSource>):Void {
		switch (cast property.slot:StyleSlot) {
			case AspectRatio: values.node.aspectRatio = value;
			case RowGap: values.node.rowGap = value;
			case ColumnGap: values.node.columnGap = value;
			case PositionX: values.node.positionX = value;
			case PositionY: values.node.positionY = value;
			case ChildGap: values.node.childGap = value;
			case RadiusTopLeft: values.node.radiusTopLeft = value;
			case RadiusTopRight: values.node.radiusTopRight = value;
			case RadiusBottomRight: values.node.radiusBottomRight = value;
			case RadiusBottomLeft: values.node.radiusBottomLeft = value;
			case TransformOriginX: values.node.transformOriginX = value;
			case TransformOriginY: values.node.transformOriginY = value;
			case FontSize: values.paint.fontSize = value;
			case LetterSpacing: values.paint.letterSpacing = value;
			case BorderWidth: values.paint.borderWidth = value;
			case ShadowOffsetX: values.paint.shadowOffsetX = value;
			case ShadowOffsetY: values.paint.shadowOffsetY = value;
			case ShadowBlur: values.paint.shadowBlur = value;
			case ShadowSpread: values.paint.shadowSpread = value;
			case Opacity: values.paint.opacity = value;
			case _: throw 'Not a number property: ${property.name}';
		}
		mark(property, StyleSource.codeOf(source));
	}

	internal function setBoolean(property:StyleTypedProperty<Bool>, value:Bool, source:Null<StyleSource>):Void {
		switch (cast property.slot:StyleSlot) {
			case Overlay: values.node.overlay = value;
			case ClipToParent: values.node.clipToParent = value;
			case ClipHorizontal: values.node.clipHorizontal = value;
			case ClipVertical: values.node.clipVertical = value;
			case Visible: values.node.visible = value;
			case _: throw 'Not a boolean property: ${property.name}';
		}
		mark(property, StyleSource.codeOf(source));
	}

	internal function setInsets(property:StyleInsetsProperty, value:Insets, source:Null<StyleSource>):Void {
		values.node.padding = value;
		mark(property, StyleSource.codeOf(source));
	}

	internal function setAxis(property:StyleAxisProperty, value:LayoutAxis, source:Null<StyleSource>):Void {
		if (property == StyleProperty.Height) values.node.height = value;
		else values.node.width = value;
		mark(property, StyleSource.codeOf(source));
	}

	internal function setMatrix(property:StyleTransformProperty, value:Transform2D, source:Null<StyleSource>):Void {
		values.node.transform = value;
		mark(property, StyleSource.codeOf(source));
	}

	internal function setInteger(property:StyleTypedProperty<Int>, value:Int, source:Null<StyleSource>):Void {
		values.node.zIndex = value;
		mark(property, StyleSource.codeOf(source));
	}

	internal function setDirection(value:LayoutDirection, source:Null<StyleSource>):Void {
		values.node.direction = value;
		mark(StyleProperty.Direction, StyleSource.codeOf(source));
	}

	internal function setChildAlignX(value:LayoutAlignmentX, source:Null<StyleSource>):Void {
		values.node.childAlignX = value;
		mark(StyleProperty.ChildAlignX, StyleSource.codeOf(source));
	}

	internal function setChildAlignY(value:LayoutAlignmentY, source:Null<StyleSource>):Void {
		values.node.childAlignY = value;
		mark(StyleProperty.ChildAlignY, StyleSource.codeOf(source));
	}

	internal function setChildDistribution(value:LayoutDistribution, source:Null<StyleSource>):Void {
		values.node.childDistribution = value;
		mark(StyleProperty.ChildDistribution, StyleSource.codeOf(source));
	}

	internal function setPositioning(value:LayoutPositioning, source:Null<StyleSource>):Void {
		values.node.positioning = value;
		mark(StyleProperty.Positioning, StyleSource.codeOf(source));
	}

	internal function setWrapMode(value:LayoutWrapMode, source:Null<StyleSource>):Void {
		values.node.wrapMode = value;
		mark(StyleProperty.WrapMode, StyleSource.codeOf(source));
	}

	internal function setAlignSelf(value:LayoutSelfAlignment, source:Null<StyleSource>):Void {
		values.node.alignSelf = value;
		mark(StyleProperty.AlignSelf, StyleSource.codeOf(source));
	}

	internal function setDecorations(value:DecorationChain, source:Null<StyleSource>):Void {
		values.decorations = value;
		mark(StyleProperty.Decorations, StyleSource.codeOf(source));
	}

	internal function setEffects(property:StyleTypedProperty<EffectChain>, value:EffectChain,
			source:Null<StyleSource>):Void {
		if (property == StyleProperty.BackdropEffects) values.backdropEffects = value;
		else values.effects = value;
		mark(property, StyleSource.codeOf(source));
	}

	internal function setMask(value:Null<Mask>, source:Null<StyleSource>):Void {
		values.mask = value;
		mark(StyleProperty.Mask, StyleSource.codeOf(source));
	}

	/* Records where `property`'s value came from, copying the codes first if a style holds them. */
	function mark(property:StylePropertyBase, code:Int):Void {
		if (codesShared) {
			codes = codes.sub(0, codes.length);
			codesShared = false;
		}
		codes.setUInt16(property.slot * 2, code);
	}
}
