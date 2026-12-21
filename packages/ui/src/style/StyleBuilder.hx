package haxeon.ui.style;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LengthUnit;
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
	/* The size of a rem, in pixels; negative when no one gave it, and a length in rems then throws. */
	internal var rootSize:Float = -1.0;
	/* The size a font size in ems counts: the parent's computed font size, or the edited style's. */
	internal var parentFontSize:Float;
	/*
	 * The properties whose value is an amount of ems or of rems, not pixels, by slot: bit `slot` of the low word, or bit
	 * `slot - 32` of the high one. A later write of the property clears its bit; resolution turns the amount into pixels.
	 */
	var emLow = 0;
	var emHigh = 0;
	var remLow = 0;
	var remHigh = 0;

	/** A builder starting from `from`'s values, or from none. */
	public function new(?from:ComputedStyle) {
		if (from == null) {
			values = StyleValues();
			codes = ComputedStyle.emptyCodes();
			matchingRules = [];
			parentFontSize = values.paint.fontSize;
		} else {
			values = from.values;
			codes = from.codes;
			matchingRules = from.matchingRules;
			parentFontSize = from.values.paint.fontSize;
		}
		codesShared = from != null;
		rulesShared = from != null;
	}

	/** The style of the values set so far, its lengths in ems and rems resolved to pixels. */
	public function build():ComputedStyle {
		resolveFontSize();
		resolveLengths();
		codesShared = true;
		rulesShared = true;
		return ComputedStyle(values, codes, matchingRules);
	}

	/** Records that `property`'s value, just written, is an amount of `unit`. */
	internal function markUnit(property:StylePropertyBase, unit:LengthUnit):Void {
		if (unit == LengthUnit.Px) return;
		var slot = property.slot;
		if (unit == LengthUnit.Em) {
			if (slot < 32) emLow |= 1 << slot;
			else emHigh |= 1 << (slot - 32);
		} else if (slot < 32) remLow |= 1 << slot;
		else remHigh |= 1 << (slot - 32);
	}

	/* The unit of `slot`'s value. */
	function unitAt(slot:Int):LengthUnit {
		var em = slot < 32 ? emLow & (1 << slot) : emHigh & (1 << (slot - 32));
		if (em != 0) return LengthUnit.Em;
		var rem = slot < 32 ? remLow & (1 << slot) : remHigh & (1 << (slot - 32));
		return rem != 0 ? LengthUnit.Rem : LengthUnit.Px;
	}

	inline function hasUnits():Bool return (emLow | emHigh | remLow | remHigh) != 0;

	function clearUnit(slot:Int):Void {
		if (slot < 32) {
			emLow &= ~(1 << slot);
			remLow &= ~(1 << slot);
		} else {
			emHigh &= ~(1 << (slot - 32));
			remHigh &= ~(1 << (slot - 32));
		}
	}

	/* The pixels of one unit: the font size `em` for ems, the root size for rems. */
	function unitSize(unit:LengthUnit, em:Float):Float {
		if (unit == LengthUnit.Em) return em;
		if (rootSize < 0.0) throw Exception("A length in rems needs the root size, which a build context gives");
		return rootSize;
	}

	/**
	 * Resolves a font size in ems against the parent's and one in rems against the root size. The resolver runs it before
	 * a font size transition, and `resolveLengths` after, so the other lengths follow the animated size.
	 */
	internal function resolveFontSize():Void {
		if (!hasUnits()) return;
		var property = StyleProperty.FontSize, unit = unitAt(property.slot);
		if (unit == LengthUnit.Px) return;
		clearUnit(property.slot);
		property.writePath.set(this, property.writePath.get(this) * unitSize(unit, parentFontSize));
	}

	/* Resolves every other length in ems against the node's font size and in rems against the root size. */
	internal function resolveLengths():Void {
		if (!hasUnits()) return;
		var fontSize = StyleProperty.FontSize.writePath.get(this);
		var properties = StyleProperty.all();
		for (slot in 0...properties.length) {
			var unit = unitAt(slot);
			if (unit == LengthUnit.Px) continue;
			clearUnit(slot);
			var size = unitSize(unit, fontSize), property = properties[slot];
			switch property.kind {
				case NumberValue:
					var number:StyleNumberProperty = cast property;
					number.writePath.set(this, number.writePath.get(this) * size);
				case InsetsValue:
					var insets:StyleInsetsProperty = cast property;
					var value = insets.writePath.get(this);
					insets.writePath.set(this,
						Insets(value.left * size, value.top * size, value.right * size, value.bottom * size));
				case RadiiValue:
					var radii:StyleRadiiProperty = cast property;
					var value = radii.writePath.get(this);
					radii.writePath.set(this, CornerRadii(value.topLeft * size, value.topRight * size,
						value.bottomRight * size, value.bottomLeft * size));
				case AxisValue:
					var axis:StyleAxisProperty = cast property;
					axis.writePath.set(this, axis.writePath.get(this).scaledLengths(size));
				case GridValue:
					var grid = values.node.grid;
					if (grid != null) values.node.grid = grid.pixels(size, size);
				case _: throw Exception('Style property ${property.name} is not a length');
			}
		}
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

	internal function setLineDistribution(value:LayoutDistribution, source:Null<StyleSource>):Void {
		values.node.lineDistribution = value;
		mark(StyleProperty.LineDistribution, StyleSource.codeOf(source));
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
		// A template carries its unit, so one from a local style resolves as a declared one does.
		if (value != null) markUnit(StyleProperty.Grid, value.unit);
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
		if (hasUnits()) clearUnit(property.slot);
		if (codesShared) {
			codes = codes.sub(0, codes.length);
			codesShared = false;
		}
		codes.setUInt16(property.slot * 2, code);
	}
}
