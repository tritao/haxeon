package haxeon.ui.style;

import haxe.io.Bytes;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.Transform2D;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty.StyleAxisProperty;
import haxeon.ui.style.StyleProperty.StyleColorProperty;
import haxeon.ui.style.StyleProperty.StyleInsetsProperty;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleProperty.StyleTransformProperty;
import haxeon.ui.style.StyleProperty.StyleTypedProperty;

/**
 * The resolved style of a node: every property's value and where it came from. It never changes once made, so a resolver
 * hands the same style to every node that resolves alike; a widget that needs other values makes them with `edit`.
 */
class ComputedStyle {
	var values:Array<StyleValue>;
	/**
	 * Where each slot's value came from, as one byte: 0 for none, otherwise 1 + its index in `sources`. A style has a few
	 * distinct sources (the defaults, its matching rules, the local style), so the slots hold no pointers.
	 */
	var slotSources:Bytes;
	/** The distinct sources `slotSources` names. */
	var sources:Array<StyleSource>;
	internal var matchingRules(default, null):Array<StyleSource>;
	/* The resolver's key for what children inherit from this style, made the first time a child resolves under it. */
	var inheritedKey:Null<String> = null;

	/** A style with no property set: every property at its default. */
	public static function empty():ComputedStyle
		return new ComputedStyle([], Bytes.alloc(0), [], []);

	@:allow(haxeon.ui.style.StyleBuilder)
	function new(values:Array<StyleValue>, slotSources:Bytes, sources:Array<StyleSource>,
			matchingRules:Array<StyleSource>) {
		this.values = values;
		this.slotSources = slotSources;
		this.sources = sources;
		this.matchingRules = matchingRules;
	}

	/** A builder holding this style's values, to make another style from them; this style stays as it is. */
	public function edit():StyleBuilder return new StyleBuilder(this);

	inline function isSet(slot:Int):Bool return slot < values.length && values[slot] != null;
	inline function valueAt(slot:Int):Null<StyleValue> return slot < values.length ? values[slot] : null;
	inline function sourceAt(slot:Int):Null<StyleSource> {
		var held = slot < slotSources.length ? slotSources.get(slot) : 0;
		return held == 0 ? null : sources[held - 1];
	}

	/** Whether a rule or the widget set `property`; otherwise its default applies. */
	public function has(property:StylePropertyBase):Bool return property != null && isSet(property.slot);

	/** Where the value of `property` came from, or null for the default. */
	public function source(property:StylePropertyBase):Null<StyleSource> return sourceAt(property.slot);
	/** Internal typed value access, including null-valued reference declarations. */
	@:allow(haxeon.ui.style.StyleResolver)
	function declaration(property:StylePropertyBase):Null<StyleValue> return valueAt(property.slot);

	/** The value of `property`. */
	public function getColor(property:StyleColorProperty):Color {
		var value = valueAt(property.slot);
		return value == null ? property.defaultValue : StyleValue.colorOf(value);
	}

	/** The value of `property`. */
	public function getInsets(property:StyleInsetsProperty):Insets {
		var value = valueAt(property.slot);
		return value == null ? property.defaultValue : StyleValue.insetsOf(value);
	}

	/** The value of `property`. */
	public function getAxis(property:StyleAxisProperty):LayoutAxis {
		var value = valueAt(property.slot);
		return value == null ? property.defaultValue : StyleValue.axisOf(value);
	}

	/** The value of `property`. */
	public function getMatrix(property:StyleTransformProperty):Transform2D {
		var value = valueAt(property.slot);
		return value == null ? property.defaultValue : StyleValue.matrixOf(value);
	}

	/** The value of `property`. */
	public function getNumber(property:StyleTypedProperty<Float>):Float {
		var value = valueAt(property.slot);
		return value == null ? property.defaultValue : StyleValue.numberOf(value);
	}

	/** The value of `property`. */
	public function getInteger(property:StyleTypedProperty<Int>):Int {
		var value = valueAt(property.slot);
		return value == null ? property.defaultValue : StyleValue.integerOf(value);
	}

	/** The value of `property`. */
	public function getBoolean(property:StyleTypedProperty<Bool>):Bool {
		var value = valueAt(property.slot);
		return value == null ? property.defaultValue : StyleValue.booleanOf(value);
	}

	/** The decorations. A copy, which the caller may change. */
	public function getDecorations():DecorationChain {
		var value = valueAt(StyleProperty.Decorations.slot);
		if (value == null) return StyleProperty.Decorations.defaultValue;
		var result = StyleValue.decorationsOf(value);
		return result == null ? null : result.copy();
	}

	/** The decorations. The stored value itself, without a copy: do not change it. */
	public function getDecorationsReadOnly():DecorationChain {
		var value = valueAt(StyleProperty.Decorations.slot);
		return value == null ? StyleProperty.Decorations.defaultValue : StyleValue.decorationsOf(value);
	}

	/** The effects of `property`. A copy, which the caller may change. */
	public function getEffects(property:StyleTypedProperty<EffectChain>):EffectChain {
		var value = valueAt(property.slot);
		if (value == null) return property.defaultValue;
		var result = StyleValue.effectsOf(value);
		return result == null ? null : result.copy();
	}

	/** The effects of `property`. The stored value itself, without a copy: do not change it. */
	public function getEffectsReadOnly(property:StyleTypedProperty<EffectChain>):EffectChain {
		var value = valueAt(property.slot);
		return value == null ? property.defaultValue : StyleValue.effectsOf(value);
	}

	/** The mask. A copy, which the caller may change. */
	public function getMask():Mask {
		var value = valueAt(StyleProperty.Mask.slot);
		if (value == null) return StyleProperty.Mask.defaultValue;
		var result = StyleValue.maskOf(value);
		return result == null ? null : result.copy();
	}

	/** The mask. The stored value itself, without a copy: do not change it. */
	public function getMaskReadOnly():Mask {
		var value = valueAt(StyleProperty.Mask.slot);
		return value == null ? StyleProperty.Mask.defaultValue : StyleValue.maskOf(value);
	}

	internal function sharesValuesWith(other:Null<ComputedStyle>):Bool return other != null && values == other.values;
	@:allow(haxeon.ui.style.StyleDiff)
	function sameValue(property:StylePropertyBase, other:ComputedStyle):Bool
		return values[property.slot].sameAs(other.values[property.slot]);

	/** The rules that matched, in the order they applied. */
	public function matchingStyleRules():Array<StyleSource> return matchingRules.copy();

	/** Every set value with its source, for inspection. */
	public function entries():Array<StyleInspectionEntry> {
		var result:Array<StyleInspectionEntry> = [];
		for (property in StyleProperty.all())
			if (isSet(property.slot)) result.push(new StyleInspectionEntry(property.name,
				values[property.slot].inspectForRead(), sourceAt(property.slot)));
		return result;
	}
	@:allow(haxeon.ui.core.UiInspector)
	function copyInspectionValues():Void {
		for (property in StyleProperty.all())
			if (property.copiedOnRead && isSet(property.slot)) values[property.slot].inspectForRead();
	}

	/** The resolved layout and paint subset, as a node holds it, without mutating any input style. */
	public function toNodeStyle():NodeStyle {
		var result = new NodeStyle();
		if (isSet(StyleProperty.Width.slot)) result.width = getAxis(StyleProperty.Width);
		if (isSet(StyleProperty.Height.slot)) result.height = getAxis(StyleProperty.Height);
		if (isSet(StyleProperty.Direction.slot)) result.direction =
			StyleValue.directionOf(values[StyleProperty.Direction.slot]);
		if (isSet(StyleProperty.ChildAlignX.slot)) result.childAlignX =
			StyleValue.alignmentXOf(values[StyleProperty.ChildAlignX.slot]);
		if (isSet(StyleProperty.ChildAlignY.slot)) result.childAlignY =
			StyleValue.alignmentYOf(values[StyleProperty.ChildAlignY.slot]);
		if (isSet(StyleProperty.ChildDistribution.slot)) result.childDistribution =
			StyleValue.distributionOf(values[StyleProperty.ChildDistribution.slot]);
		if (isSet(StyleProperty.Positioning.slot)) result.positioning =
			StyleValue.positioningOf(values[StyleProperty.Positioning.slot]);
		if (isSet(StyleProperty.AspectRatio.slot)) result.aspectRatio = getNumber(StyleProperty.AspectRatio);
		if (isSet(StyleProperty.WrapMode.slot)) result.wrapMode =
			StyleValue.wrapModeOf(values[StyleProperty.WrapMode.slot]);
		if (isSet(StyleProperty.RowGap.slot)) result.rowGap = getNumber(StyleProperty.RowGap);
		if (isSet(StyleProperty.ColumnGap.slot)) result.columnGap = getNumber(StyleProperty.ColumnGap);
		if (isSet(StyleProperty.AlignSelf.slot)) result.alignSelf =
			StyleValue.selfAlignmentOf(values[StyleProperty.AlignSelf.slot]);
		if (isSet(StyleProperty.PositionX.slot)) result.positionX = getNumber(StyleProperty.PositionX);
		if (isSet(StyleProperty.PositionY.slot)) result.positionY = getNumber(StyleProperty.PositionY);
		if (isSet(StyleProperty.ZIndex.slot)) result.zIndex = getInteger(StyleProperty.ZIndex);
		if (isSet(StyleProperty.Overlay.slot)) result.overlay = getBoolean(StyleProperty.Overlay);
		if (isSet(StyleProperty.ClipToParent.slot)) result.clipToParent = getBoolean(StyleProperty.ClipToParent);
		if (isSet(StyleProperty.Padding.slot)) result.padding = getInsets(StyleProperty.Padding);
		if (isSet(StyleProperty.ChildGap.slot)) result.childGap = getNumber(StyleProperty.ChildGap);
		if (isSet(StyleProperty.Background.slot)) result.background = getColor(StyleProperty.Background);
		if (isSet(StyleProperty.RadiusTopLeft.slot)) result.radiusTopLeft = getNumber(StyleProperty.RadiusTopLeft);
		if (isSet(StyleProperty.RadiusTopRight.slot)) result.radiusTopRight = getNumber(StyleProperty.RadiusTopRight);
		if (isSet(StyleProperty.RadiusBottomRight.slot)) result.radiusBottomRight =
			getNumber(StyleProperty.RadiusBottomRight);
		if (isSet(StyleProperty.RadiusBottomLeft.slot)) result.radiusBottomLeft =
			getNumber(StyleProperty.RadiusBottomLeft);
		if (isSet(StyleProperty.ClipHorizontal.slot)) result.clipHorizontal = getBoolean(StyleProperty.ClipHorizontal);
		if (isSet(StyleProperty.ClipVertical.slot)) result.clipVertical = getBoolean(StyleProperty.ClipVertical);
		if (isSet(StyleProperty.Visible.slot)) result.visible = getBoolean(StyleProperty.Visible);
		if (isSet(StyleProperty.Transform.slot)) result.transform = getMatrix(StyleProperty.Transform);
		if (isSet(StyleProperty.TransformOriginX.slot)) result.transformOriginX =
			getNumber(StyleProperty.TransformOriginX);
		if (isSet(StyleProperty.TransformOriginY.slot)) result.transformOriginY =
			getNumber(StyleProperty.TransformOriginY);
		return result;
	}

	internal inline function cachedInheritedKey():Null<String> return inheritedKey;
	internal inline function rememberInheritedKey(key:String):Void inheritedKey = key;
}

/** Value-level difference between two computed styles, classified by impact. */
class StyleDiff {
	/** Whether any value differs. */
	public final changed:Bool;
	/** What the differences must redo. */
	public final impact:StyleImpact;

	/** A comparison's result. */
	public function new(changed:Bool, impact:StyleImpact) {
		this.changed = changed;
		this.impact = impact;
	}

	static final Unchanged = new StyleDiff(false, StyleImpact.None);
	/** Results are immutable and `impact` is a mask of six bits, so each distinct changed result is created once. */
	static final changedByImpact:Array<Null<StyleDiff>> = [for (_ in 0...64) null];

	static function changedWith(impact:StyleImpact):StyleDiff {
		var cached = changedByImpact[impact.rawValue];
		if (cached != null)
			return cached;
		var created = new StyleDiff(true, impact);
		changedByImpact[impact.rawValue] = created;
		return created;
	}

	/**
	 * Compares resolved values only. Provenance changes do not invalidate work
	 * when the resulting value is unchanged.
	 */
	public static function compare(previous:Null<ComputedStyle>, current:Null<ComputedStyle>):StyleDiff {
		if (previous == current || previous != null && previous.sharesValuesWith(current))
			return Unchanged;

		var changed = false;
		var impact:StyleImpact = StyleImpact.None;
		for (property in StyleProperty.all()) {
			var previousHas = previous != null && previous.has(property);
			var currentHas = current != null && current.has(property);
			if (previousHas == currentHas && (!previousHas || previous.sameValue(property, current)))
				continue;
			changed = true;
			impact |= property.impact;
		}
		return changed ? changedWith(impact) : Unchanged;
	}
}

/** Work categories affected by a resolved style property. */
enum abstract StyleImpact(Int) implements Flags {
	/** Nothing to redo. */
	var None = 0;
	/** Layout must run again. */
	var Layout = 1 << 0;
	/** Text must be shaped and wrapped again. */
	var TextLayout = 1 << 1;
	/** The box must be painted again. */
	var Paint = 1 << 2;
	/** Only compositing changes: opacity, transforms or effects. */
	var Composite = 1 << 3;
	/** The accessibility tree must be updated. */
	var Semantics = 1 << 4;
	/** Changes resolved visual geometry used by native picking without relayout. */
	var HitGeometry = 1 << 5;
}

/** Optional provenance attached to one computed property. */
class StyleSource {
	/** The name of the sheet the value came from. */
	public final stylesheet:String;
	/** The rule's selector, as text. */
	public final selector:String;
	/** The rule's place in its sheet, or -1 for values not from a sheet. */
	public final rule:Int;
	/** Which layer set it: "framework", "theme", "application", their "-state" rules, or "local". */
	public final layer:String;

	/** A value's origin. */
	public function new(stylesheet:String, selector:String, rule:Int, layer:String) {
		this.stylesheet = stylesheet == null ? "" : stylesheet;
		this.selector = selector == null ? "" : selector;
		this.rule = rule;
		this.layer = layer == null ? "" : layer;
	}

	/** A description for inspection. */
	public function toString():String
		return stylesheet + " " + selector + " (rule " + rule + ", " + layer + ")";
}

/** Inspectable computed property entry kept as a standalone Haxe module. */
class StyleInspectionEntry {
	/** The property's name. */
	public final name:String;
	/** Its value. */
	public final value:Dynamic;
	/** The rule that set it, or null for the default. */
	public final source:Null<StyleSource>;

	/** One inspected value. */
	public function new(name:String, value:Dynamic, source:Null<StyleSource>) {
		this.name = name;
		this.value = value;
		this.source = source;
	}

	/** Formats common typed values for headless logs and the interactive inspector. */
	public function describe():String {
		return switch name {
			case "background" | "borderColor" | "shadowColor" | "textColor" | "progressTrackColor"
				| "progressFillColor" | "sliderTrackColor" | "sliderFillColor" | "sliderThumbColor":
				var color:Null<Color> = cast value;
				color == null ? "null" : 'rgba(${color.red}, ${color.green}, ${color.blue}, ${color.alpha})';
			case "padding":
				var insets:Null<Insets> = cast value;
				insets == null ? "null" : '${insets.left}, ${insets.top}, ${insets.right}, ${insets.bottom}';
			case "width" | "height":
				var axis:Null<LayoutAxis> = cast value;
				axis == null ? "null" : axis.sizing + "(" + axis.value + ")";
			case "effects" | "backdropEffects":
				var effects:EffectChain = cast value;
				effects == null ? "null" : effects.toString();
			case "mask":
				var mask:Mask = cast value;
				mask == null ? "null" : mask.toString();
			default:
				'$value';
		};
	}
}
