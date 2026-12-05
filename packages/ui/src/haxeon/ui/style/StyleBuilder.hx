package haxeon.ui.style;

import haxe.io.Bytes;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.Transform2D;
import haxeon.ui.style.ComputedStyle.StyleSource;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty.StyleAxisProperty;
import haxeon.ui.style.StyleProperty.StyleColorProperty;
import haxeon.ui.style.StyleProperty.StyleInsetsProperty;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleProperty.StyleTransformProperty;
import haxeon.ui.style.StyleProperty.StyleTypedProperty;

/**
 * A style being made: the resolver's cascade, or other values for a resolved style (`ComputedStyle.edit`). `build`
 * makes the style, which never changes; the builder may go on, and copies what the style holds before its next change.
 */
@:access(haxeon.ui.style.ComputedStyle)
class StyleBuilder {
	static inline var MaxSources:Int = 255;

	var values:Array<StyleValue>;
	/* Where each slot's value came from: 0 for none, otherwise 1 + its index in `sources`. */
	var slotSources:Bytes;
	var sources:Array<StyleSource>;
	var matchingRules:Array<StyleSource>;
	/* Whether a style holds `values`, `slotSources` and `sources`, so a change copies them first. */
	var shared:Bool;
	/* Whether a style holds `matchingRules`. */
	var rulesShared:Bool;

	/** A builder starting from `from`'s values, or from none. */
	public function new(?from:ComputedStyle) {
		if (from == null) {
			values = [];
			slotSources = Bytes.alloc(StylePropertyBase.slotCount());
			slotSources.fill(0, slotSources.length, 0);
			sources = [];
			matchingRules = [];
		} else {
			values = from.values;
			slotSources = from.slotSources;
			sources = from.sources;
			matchingRules = from.matchingRules;
		}
		shared = from != null;
		rulesShared = from != null;
	}

	/** The style of the values set so far. */
	public function build():ComputedStyle {
		shared = true;
		rulesShared = true;
		return new ComputedStyle(values, slotSources, sources, matchingRules);
	}

	/** Whether `property` is set so far. */
	public function has(property:StylePropertyBase):Bool {
		var slot = property.slot;
		return slot < values.length && values[slot] != null;
	}

	/** Where the value of `property` set so far came from. */
	public function source(property:StylePropertyBase):Null<StyleSource> {
		var slot = property.slot;
		var held = slot < slotSources.length ? slotSources.get(slot) : 0;
		return held == 0 ? null : sources[held - 1];
	}

	internal function declaration(property:StylePropertyBase):Null<StyleValue>
		return property.slot < values.length ? values[property.slot] : null;

	/** Sets an immutable typed declaration. */
	internal function setDeclaration(value:StyleValue, source:Null<StyleSource>):Void {
		if (value == null) throw "Computed styles require a declaration";
		if (shared) {
			values = values.copy();
			slotSources = slotSources.sub(0, slotSources.length);
			sources = sources.copy();
			shared = false;
		}
		var slot = value.property.slot;
		if (slot >= values.length) values.resize(slot + 1);
		if (slot >= slotSources.length) {
			var grown = Bytes.alloc(StylePropertyBase.slotCount());
			grown.fill(0, grown.length, 0);
			grown.blit(0, slotSources, 0, slotSources.length);
			slotSources = grown;
		}
		values[slot] = value;
		slotSources.set(slot, source == null ? 0 : sourceIndex(source) + 1);
	}

	/** The index of `source` in `sources`, added if new; when the table is full, it keeps only the sources in use. */
	function sourceIndex(source:StyleSource):Int {
		var index = sources.indexOf(source);
		if (index >= 0) return index;
		if (sources.length == MaxSources) {
			var kept:Array<StyleSource> = [];
			for (slot in 0...slotSources.length) {
				var held = slotSources.get(slot);
				if (held == 0) continue;
				var known = sources[held - 1];
				var at = kept.indexOf(known);
				if (at < 0) {
					at = kept.length;
					kept.push(known);
				}
				slotSources.set(slot, at + 1);
			}
			sources = kept;
			if (sources.length == MaxSources) throw "A computed style holds more distinct sources than it can name";
		}
		sources.push(source);
		return sources.length - 1;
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

	internal function setColor(property:StyleColorProperty, value:Color, source:Null<StyleSource>):Void
		setDeclaration(StyleValue.color(property, value), source);
	internal function setInsets(property:StyleInsetsProperty, value:Insets, source:Null<StyleSource>):Void
		setDeclaration(StyleValue.insets(property, value), source);
	internal function setAxis(property:StyleAxisProperty, value:LayoutAxis, source:Null<StyleSource>):Void
		setDeclaration(StyleValue.axis(property, value), source);
	internal function setMatrix(property:StyleTransformProperty, value:Transform2D, source:Null<StyleSource>):Void
		setDeclaration(StyleValue.matrix(property, value), source);
	internal function setNumber(property:StyleTypedProperty<Float>, value:Float, source:Null<StyleSource>):Void
		setDeclaration(StyleValue.number(property, value), source);
	internal function setInteger(property:StyleTypedProperty<Int>, value:Int, source:Null<StyleSource>):Void
		setDeclaration(StyleValue.integer(property, value), source);
	internal function setBoolean(property:StyleTypedProperty<Bool>, value:Bool, source:Null<StyleSource>):Void
		setDeclaration(StyleValue.boolean(property, value), source);
	internal function setDecorations(value:DecorationChain, source:Null<StyleSource>):Void
		setDeclaration(StyleValue.decorations(value), source);
	internal function setEffects(property:StyleTypedProperty<EffectChain>, value:EffectChain,
			source:Null<StyleSource>):Void
		setDeclaration(StyleValue.effectProperty(property, value), source);
	internal function setMask(value:Mask, source:Null<StyleSource>):Void
		setDeclaration(StyleValue.mask(value), source);
}
