package haxeon.ui.style;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.style.ComputedStyle.StyleSource;
import haxeon.ui.style.ComputedStyle.StyleValues;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty.StyleAxisProperty;
import haxeon.ui.style.StyleProperty.StyleBooleanProperty;
import haxeon.ui.style.StyleProperty.StyleColorProperty;
import haxeon.ui.style.StyleProperty.StyleInsetsProperty;
import haxeon.ui.style.StyleProperty.StyleIntegerProperty;
import haxeon.ui.style.StyleProperty.StyleNumberProperty;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleProperty.StyleRadiiProperty;
import haxeon.ui.style.StyleProperty.StyleTransformProperty;
import haxeon.ui.style.StyleProperty.StyleTypedProperty;
import std.bytes.Bytes;

/**
 * A style being made: the resolver's cascade, or other values for a resolved style (`ComputedStyle.edit`). `build`
 * makes the style, which never changes; the builder may go on, and copies its sources before their next change.
 */
@:access(haxeon.ui.style.ComputedStyle)
class StyleBuilder {
	@:allow(haxeon.ui.style.StyleProperty)
	var values:StyleValues;
	var codes:Bytes;
	var matchingRules:Array<StyleSource>;
	/* Whether a style holds `codes`, so a change copies them first. */
	var codesShared:Bool;
	/* Whether a style holds `matchingRules`. */
	var rulesShared:Bool;
	/* The tokens declarations that refer to theme tokens read; the resolver sets them. */
	internal var tokens:Null<haxeon.ui.theme.ThemeTokens> = null;

	/** A builder starting from `from`'s values, or from none. */
	public function new(?from:ComputedStyle) {
		if (from == null) {
			values = StyleValues();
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
	public function build():ComputedStyle {codesShared = true;
	rulesShared = true;
	return ComputedStyle(values, codes, matchingRules);
	}

	/* The tokens to resolve a token declaration against. Throws when the builder has none. */
	internal function themeTokens():haxeon.ui.theme.ThemeTokens {
		var result = tokens;
		if (result == null) throw Exception("A declaration of a theme token needs the theme's tokens");
		return result;
	}

	/** Whether `property` is set so far. */
	public function has(property:StylePropertyBase):Bool return ComputedStyle.codeAt(codes, property) != 0;

	/** Where the value of `property` set so far came from. */
	public function source(property:StylePropertyBase):Null<StyleSource>
		return StyleSource.ofCode(ComputedStyle.codeAt(codes, property));

	/** `property`'s value so far as a declaration, set or not. */
	internal function valueOf(property:StylePropertyBase):StyleValue
		return property.declarationInBuilder(this);

	/** `property`'s value so far as a declaration, for transitions; null when it is unset. */
	internal function declaration(property:StylePropertyBase):Null<StyleValue>
		return has(property) ? property.declarationInBuilder(this) : null;

	/** Sets a declaration's value. */
	internal function setDeclaration(value:StyleValue, source:Null<StyleSource>):Void {
		if (value == null) throw Exception("Computed styles require a declaration");
		value.writeTo(this, source);
	}

	/** Takes `property`'s value and source from `parent`, which has it set. */
	internal function inherit(parent:ComputedStyle, property:StylePropertyBase):Void {
		// Read through `parent`: a copy of its values in a local would box them.
		switch property.kind {
			case NumberValue:
				var number:StyleNumberProperty = cast property;
				setNumber(number, number.readPath.get(parent), null);
			case ColorValue:
				var color:StyleColorProperty = cast property;
				setColor(color, color.readPath.get(parent), null);
			case IntegerValue:
				var integer:StyleIntegerProperty = cast property;
				setInteger(integer, integer.readPath.get(parent), null);
			case _: setDeclaration(property.declarationIn(parent), null);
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
		property.writePath.set(this, value);
		mark(property, StyleSource.codeOf(source));
	}

	internal function setNumber(property:StyleNumberProperty, value:Float, source:Null<StyleSource>):Void {
		property.writePath.set(this, value);
		mark(property, StyleSource.codeOf(source));
	}

	internal function setBoolean(property:StyleBooleanProperty, value:Bool, source:Null<StyleSource>):Void {
		property.writePath.set(this, value);
		mark(property, StyleSource.codeOf(source));
	}

	internal function setInsets(property:StyleInsetsProperty, value:Insets, source:Null<StyleSource>):Void {
		property.writePath.set(this, value);
		mark(property, StyleSource.codeOf(source));
	}

	internal function setRadii(property:StyleRadiiProperty, value:CornerRadii, source:Null<StyleSource>):Void {
		property.writePath.set(this, value);
		mark(property, StyleSource.codeOf(source));
	}

	internal function setAxis(property:StyleAxisProperty, value:LayoutAxis, source:Null<StyleSource>):Void {
		property.writePath.set(this, value);
		mark(property, StyleSource.codeOf(source));
	}

	internal function setMatrix(property:StyleTransformProperty, value:Transform2D, source:Null<StyleSource>):Void {
		property.writePath.set(this, value);
		mark(property, StyleSource.codeOf(source));
	}

	internal function setInteger(property:StyleIntegerProperty, value:Int, source:Null<StyleSource>):Void {
		property.writePath.set(this, value);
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

	internal function setAlignSelfX(value:LayoutSelfAlignment, source:Null<StyleSource>):Void {
		values.node.alignSelfX = value;
		mark(StyleProperty.AlignSelfX, StyleSource.codeOf(source));
	}

	internal function setAlignSelfY(value:LayoutSelfAlignment, source:Null<StyleSource>):Void {
		values.node.alignSelfY = value;
		mark(StyleProperty.AlignSelfY, StyleSource.codeOf(source));
	}

	internal function setGrid(value:Null<GridTemplate>, source:Null<StyleSource>):Void {
		values.node.grid = value;
		mark(StyleProperty.Grid, StyleSource.codeOf(source));
	}

	internal function setGridItem(value:GridItem, source:Null<StyleSource>):Void {
		values.node.gridItem = value;
		mark(StyleProperty.GridItem, StyleSource.codeOf(source));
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
