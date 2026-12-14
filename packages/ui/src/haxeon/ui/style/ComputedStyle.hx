package haxeon.ui.style;

import haxe.io.Bytes;
import haxeon.Hashing;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.Transform2D;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.StyleProperty.StyleAxisProperty;
import haxeon.ui.style.StyleProperty.StyleColorProperty;
import haxeon.ui.style.StyleProperty.StyleInsetsProperty;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleProperty.StyleSlot;
import haxeon.ui.style.StyleProperty.StyleTransformProperty;
import haxeon.ui.style.StyleProperty.StyleTypedProperty;
import haxeon.ui.style.StyleProperty.StyleValueKind;

/**
 * The resolved style of a node: every property's value and where it came from. It never changes once made, so a resolver
 * hands the same style to every node that resolves alike; a widget that needs other values makes them with `edit`.
 *
 * The values are typed fields stored in the style itself (`StyleValues`); where each came from is one 16-bit code per
 * property in `codes`: 0 when it is unset, 1 when it has no source, and otherwise 2 + the source's global id.
 */
class ComputedStyle {
	/* Assigned only by the constructor; a var because calling a method of a value-type record needs a writable place. */
	@:allow(haxeon.ui.style.StyleDiff)
	var values:StyleValues;
	final codes:Bytes;
	// Includes covered state rules so inspection can filter them using the current routed states.
	internal final matchingRules:Array<StyleSource>;
	internal final ruleStates:StyleState;
	/* The hash of what children inherit from this style, made the first time a child resolves under it; 0 until then. */
	internal var inheritedHashValue:Int = 0;

	/** A style with no property set: every property at its default. */
	public static function empty():ComputedStyle
		return new ComputedStyle(new StyleValues(), emptyCodes(), []);

	@:allow(haxeon.ui.style.StyleBuilder)
	function new(values:StyleValues, codes:Bytes, matchingRules:Array<StyleSource>, ruleStates:StyleState = StyleState.empty()) {
		this.values = values;
		this.codes = codes;
		this.matchingRules = matchingRules;
		this.ruleStates = ruleStates;
	}

	/** Codes with every property unset. */
	internal static function emptyCodes():Bytes {
		var result = Bytes.alloc(StylePropertyBase.slotCount() * 2);
		result.fill(0, result.length, 0);
		return result;
	}

	internal static inline function codeAt(codes:Bytes, property:StylePropertyBase):Int
		return codes.getUInt16(property.slot * 2);

	/** A builder holding this style's values, to make another style from them; this style stays as it is. */
	public function edit():StyleBuilder return new StyleBuilder(this);

	/** Whether a rule or the widget set `property`; otherwise its default applies. */
	public function has(property:StylePropertyBase):Bool return property != null && codeAt(codes, property) != 0;

	/** The rule or layer `property`'s value came from, or null. */
	public function source(property:StylePropertyBase):Null<StyleSource>
		return StyleSource.ofCode(codeAt(codes, property));

	/** `property`'s value as a declaration, for transitions; null when it is unset. */
	internal function declaration(property:StylePropertyBase):Null<StyleValue>
		return has(property) ? values.declaration(property) : null;

	/** The value of `property`. */
	public inline function getColor(property:StyleColorProperty):Color return values.color(property);

	/** The value of `property`. */
	public function getInsets(property:StyleInsetsProperty):Insets return values.node.padding;

	/** The value of `property`. */
	public inline function getAxis(property:StyleAxisProperty):LayoutAxis return values.axis(property);

	/** The value of `property`. */
	public function getMatrix(property:StyleTransformProperty):Transform2D return values.node.transform;

	/** The value of `property`. */
	public inline function getNumber(property:StyleTypedProperty<Float>):Float return values.number(property);

	/** The value of `property`. */
	public function getInteger(property:StyleTypedProperty<Int>):Int return values.node.zIndex;

	/** The value of `property`. */
	public inline function getBoolean(property:StyleTypedProperty<Bool>):Bool return values.boolean(property);

	/** The decorations. A copy, which the caller may change. */
	public function getDecorations():Null<DecorationChain> {
		var result = values.decorations;
		return result == null ? null : result.copy();
	}

	/** The decorations. The stored value itself, without a copy: do not change it. */
	public function getDecorationsReadOnly():Null<DecorationChain> return values.decorations;

	/** The effects of `property`. A copy, which the caller may change. */
	public function getEffects(property:StyleTypedProperty<EffectChain>):Null<EffectChain> {
		var result = values.effectsOf(property);
		return result == null ? null : result.copy();
	}

	/** The effects of `property`. The stored value itself, without a copy: do not change it. */
	public function getEffectsReadOnly(property:StyleTypedProperty<EffectChain>):Null<EffectChain>
		return values.effectsOf(property);

	/** The mask. A copy, which the caller may change. */
	public function getMask():Null<Mask> {
		var result = values.mask;
		return result == null ? null : result.copy();
	}

	/** The mask. The stored value itself, without a copy: do not change it. */
	public function getMaskReadOnly():Null<Mask> return values.mask;

	/** The rules that matched, in the order they applied. */
	public function matchingStyleRules():Array<StyleSource> {
		var matches:Array<StyleSource> = [];
		for (source in matchingRules) if (ruleStates.contains(source.requiredStates)) matches.push(source);
		return matches;
	}

	// Routing can change the matching rules without changing a value. Never mutate the shared cache entry.
	internal function forInspection(states:StyleState):ComputedStyle {
		if (states == ruleStates) return this;
		return new ComputedStyle(values, codes, matchingRules, states);
	}

	/** Every set value with its source, for inspection. */
	public function entries():Array<StyleInspectionEntry> {
		var result:Array<StyleInspectionEntry> = [];
		for (property in StyleProperty.all())
			if (has(property)) result.push(new StyleInspectionEntry(property.name, inspectedValue(property),
				source(property)));
		return result;
	}
	@:allow(haxeon.ui.core.UiInspector)
	function copyInspectionValues():Void {
		for (property in StyleProperty.all())
			if (property.copiedOnRead && has(property)) inspectedValue(property);
	}

	/* `property`'s value for inspection: chains and the mask as copies, which run their copy hooks. */
	function inspectedValue(property:StylePropertyBase):Dynamic {
		return switch property.kind {
			case DecorationsValue: values.decorations == null ? null : values.decorations.copy();
			case EffectsValue:
				var effects = values.effectsOf(property);
				effects == null ? null : effects.copy();
			case MaskValue: values.mask == null ? null : values.mask.copy();
			case NumberValue: values.number(cast property);
			case IntegerValue: values.node.zIndex;
			case BooleanValue: values.boolean(cast property);
			case DirectionValue: values.node.direction;
			case AlignXValue: values.node.childAlignX;
			case AlignYValue: values.node.childAlignY;
			case DistributionValue: values.node.childDistribution;
			case PositioningValue: values.node.positioning;
			case WrapModeValue: values.node.wrapMode;
			case AlignSelfValue: values.node.alignSelf;
			case ColorValue: values.color(cast property);
			case InsetsValue: values.node.padding;
			case AxisValue: values.axis(cast property);
			case TransformValue: values.node.transform;
		};
	}


	/** The resolved layout and paint subset, as a node holds it. */
	public inline function toNodeStyle():NodeStyle return values.node;

	static var cachedInheritedProperties:Null<Array<StylePropertyBase>> = null;

	/** The style properties that inherit from parent to child. */
	internal static function inheritedProperties():Array<StylePropertyBase> {
		var result = cachedInheritedProperties;
		if (result != null) return result;
		result = [];
		for (property in StyleProperty.all())
			if (property.inherited) result.push(property);
		cachedInheritedProperties = result;
		return result;
	}

	/** A hash of the inherited properties' values and sources: equal for styles whose children inherit alike. */
	internal inline function inheritedHash():Int
		return inheritedHashValue != 0 ? inheritedHashValue : computeInheritedHash();

	internal function computeInheritedHash():Int {
		var result = 17;
		for (property in inheritedProperties()) {
			result = Hashing.mix(result, codeAt(codes, property));
			result = Hashing.mix(result, switch property.kind {
				case NumberValue: Hashing.hash(values.number(cast property));
				case ColorValue: Hashing.hash(values.color(cast property));
				case _: throw 'Inherited property ${property.name} is not a number or a color';
			});
		}
		// 0 marks the hash as not made yet.
		inheritedHashValue = result == 0 ? 1 : result;
		return inheritedHashValue;
	}

	/**
	 * Whether `other` gives children the same value of the inherited `property`, from the same source. Exactly the same:
	 * a sign of zero is kept, as a child shows it.
	 */
	internal function inheritsAlike(other:ComputedStyle, property:StylePropertyBase):Bool {
		if (codeAt(codes, property) != codeAt(other.codes, property)) return false;
		return switch property.kind {
			case NumberValue: sameExactly(values.number(cast property), other.values.number(cast property));
			case ColorValue:
				var left = values.color(cast property), right = other.values.color(cast property);
				sameExactly(left.red, right.red) && sameExactly(left.green, right.green)
					&& sameExactly(left.blue, right.blue) && sameExactly(left.alpha, right.alpha);
			case _: throw 'Inherited property ${property.name} is not a number or a color';
		};
	}

	static inline function sameExactly(left:Float, right:Float):Bool
		return left == right ? left != 0.0 || 1.0 / left == 1.0 / right : left != left && right != right;
}

/**
 * Every value of a computed style, in typed fields: the node's (`NodeStyle`), the rest (`PaintStyle`), and the chains
 * and mask. Unset values hold their property's default.
 */
internal struct StyleValues {
	public var node:NodeStyle;
	public var paint:PaintStyle;
	public var decorations:Null<DecorationChain>;
	public var effects:Null<EffectChain>;
	public var backdropEffects:Null<EffectChain>;
	public var mask:Null<Mask>;

	/** Every value at its property's default. */
	public function new() {node = new NodeStyle();
	paint = new PaintStyle();
	decorations = StyleProperty.Decorations.defaultValue;
	effects = StyleProperty.Effects.defaultValue;
	backdropEffects = StyleProperty.BackdropEffects.defaultValue;
	mask = StyleProperty.Mask.defaultValue;
	}

	public function color(property:StyleColorProperty):Color return switch (cast property.slot:StyleSlot) {
		case Background: node.background;
		case TextColor: paint.textColor;
		case BorderColor: paint.borderColor;
		case ShadowColor: paint.shadowColor;
		case ProgressTrackColor: paint.progressTrackColor;
		case ProgressFillColor: paint.progressFillColor;
		case SliderTrackColor: paint.sliderTrackColor;
		case SliderFillColor: paint.sliderFillColor;
		case SliderThumbColor: paint.sliderThumbColor;
		case _: throw 'Not a color property: ${property.name}';
	};

	public function number(property:StyleTypedProperty<Float>):Float return switch (cast property.slot:StyleSlot) {
		case AspectRatio: node.aspectRatio;
		case RowGap: node.rowGap;
		case ColumnGap: node.columnGap;
		case PositionX: node.positionX;
		case PositionY: node.positionY;
		case ChildGap: node.childGap;
		case RadiusTopLeft: node.radiusTopLeft;
		case RadiusTopRight: node.radiusTopRight;
		case RadiusBottomRight: node.radiusBottomRight;
		case RadiusBottomLeft: node.radiusBottomLeft;
		case TransformOriginX: node.transformOriginX;
		case TransformOriginY: node.transformOriginY;
		case FontSize: paint.fontSize;
		case LetterSpacing: paint.letterSpacing;
		case BorderWidth: paint.borderWidth;
		case ShadowOffsetX: paint.shadowOffsetX;
		case ShadowOffsetY: paint.shadowOffsetY;
		case ShadowBlur: paint.shadowBlur;
		case ShadowSpread: paint.shadowSpread;
		case Opacity: paint.opacity;
		case _: throw 'Not a number property: ${property.name}';
	};

	public function boolean(property:StyleTypedProperty<Bool>):Bool return switch (cast property.slot:StyleSlot) {
		case Overlay: node.overlay;
		case ClipToParent: node.clipToParent;
		case ClipHorizontal: node.clipHorizontal;
		case ClipVertical: node.clipVertical;
		case Visible: node.visible;
		case _: throw 'Not a boolean property: ${property.name}';
	};

	public function axis(property:StyleAxisProperty):LayoutAxis
		return property == StyleProperty.Height ? node.height : node.width;

	public function effectsOf(property:StylePropertyBase):Null<EffectChain>
		return property == StyleProperty.BackdropEffects ? backdropEffects : effects;

	/** `property`'s value as a declaration. */
	public function declaration(property:StylePropertyBase):StyleValue return switch property.kind {
		case NumberValue: StyleValue.number(cast property, number(cast property));
		case IntegerValue: StyleValue.integer(cast property, node.zIndex);
		case BooleanValue: StyleValue.boolean(cast property, boolean(cast property));
		case DirectionValue: StyleValue.direction(node.direction);
		case AlignXValue: StyleValue.alignX(node.childAlignX);
		case AlignYValue: StyleValue.alignY(node.childAlignY);
		case DistributionValue: StyleValue.distribution(node.childDistribution);
		case PositioningValue: StyleValue.positioning(node.positioning);
		case WrapModeValue: StyleValue.wrapMode(node.wrapMode);
		case AlignSelfValue: StyleValue.alignSelf(node.alignSelf);
		case ColorValue: StyleValue.color(cast property, color(cast property));
		case InsetsValue: StyleValue.insets(cast property, node.padding);
		case AxisValue: StyleValue.axis(cast property, axis(cast property));
		case TransformValue: StyleValue.matrix(cast property, node.transform);
		case DecorationsValue: StyleValue.decorations(decorations ?? DecorationChain.empty());
		case EffectsValue: StyleValue.effectProperty(cast property, effectsOf(property) ?? EffectChain.empty());
		case MaskValue: StyleValue.mask(mask);
	};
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

	/* Each record's fields with their properties, made on the first comparison. */
	static var nodeFields:Null<StyleFields> = null;
	static var paintFields:Null<StyleFields> = null;

	/**
	 * Compares resolved values only. Provenance changes do not invalidate work when the resulting value is unchanged.
	 * Numbers compare as numbers, except that NaN equals NaN, so a NaN value is not a change every frame; 0 and -0 lay
	 * out and paint the same, so they are not one either. A style against none differs in every property it sets.
	 */
	public static function compare(previous:Null<ComputedStyle>, current:Null<ComputedStyle>):StyleDiff {
		if (previous == current) return Unchanged;
		if (previous == null || current == null) {
			var style = previous != null ? previous : current;
			if (style == null) return Unchanged;
			var impact:StyleImpact = StyleImpact.None, set = false;
			for (property in StyleProperty.all()) if (style.has(property)) {
				set = true;
				impact |= property.impact;
			}
			return set ? changedWith(impact) : Unchanged;
		}
		// The records are read through their styles: copied into locals or arguments, they would be boxed.
		var impact:StyleImpact = StyleImpact.None, changed = false;
		var nodeMask = haxeon.Diff.mask(previous.values.node, current.values.node);
		if (nodeMask != 0) {
			if (nodeFields == null) nodeFields = nodeTable();
			var fields = nodeFields;
			for (index in 0...fields.bits.length) {
				var property = fields.properties[index];
				if ((nodeMask & fields.bits[index]) != 0 && differs(property, previous, current)) {
					changed = true;
					impact |= property.impact;
				}
			}
		}
		var paintMask = haxeon.Diff.mask(previous.values.paint, current.values.paint);
		if (paintMask != 0) {
			if (paintFields == null) paintFields = paintTable();
			var fields = paintFields;
			for (index in 0...fields.bits.length) {
				var property = fields.properties[index];
				if ((paintMask & fields.bits[index]) != 0 && differs(property, previous, current)) {
					changed = true;
					impact |= property.impact;
				}
			}
		}
		if (!sameChain(previous.values.decorations, current.values.decorations)) {
			changed = true;
			impact |= StyleProperty.Decorations.impact;
		}
		if (!sameEffects(previous.values.effects, current.values.effects)) {
			changed = true;
			impact |= StyleProperty.Effects.impact;
		}
		if (!sameEffects(previous.values.backdropEffects, current.values.backdropEffects)) {
			changed = true;
			impact |= StyleProperty.BackdropEffects.impact;
		}
		var beforeMask = previous.values.mask, afterMask = current.values.mask;
		if (beforeMask != afterMask && (beforeMask == null || afterMask == null || !beforeMask.isEqual(afterMask))) {
			changed = true;
			impact |= StyleProperty.Mask.impact;
		}
		return changed ? changedWith(impact) : Unchanged;
	}

	static inline function sameChain(left:Null<DecorationChain>, right:Null<DecorationChain>):Bool
		return left == right || (left != null && right != null && left.isEqual(right));

	static inline function sameEffects(left:Null<EffectChain>, right:Null<EffectChain>):Bool
		return left == right || (left != null && right != null && left.isEqual(right));

	static inline function sameNumber(left:Float, right:Float):Bool
		return left == right || (left != left && right != right);

	static function sameColor(left:Color, right:Color):Bool
		return sameNumber(left.red, right.red) && sameNumber(left.green, right.green)
			&& sameNumber(left.blue, right.blue) && sameNumber(left.alpha, right.alpha);

	/* Whether a field the generated mask flags differs, NaN being equal to NaN; fields without numbers do. */
	static function differs(property:StylePropertyBase, before:ComputedStyle, after:ComputedStyle):Bool
		return switch property.kind {
			case NumberValue: !sameNumber(before.values.number(cast property), after.values.number(cast property));
			case ColorValue: !sameColor(before.values.color(cast property), after.values.color(cast property));
			case InsetsValue:
				var left = before.values.node.padding, right = after.values.node.padding;
				!(sameNumber(left.left, right.left) && sameNumber(left.top, right.top)
					&& sameNumber(left.right, right.right) && sameNumber(left.bottom, right.bottom));
			case AxisValue:
				var left = before.values.axis(cast property), right = after.values.axis(cast property);
				!(left.sizing == right.sizing && sameNumber(left.value, right.value) && sameNumber(left.min, right.min)
					&& sameNumber(left.max, right.max) && sameNumber(left.growWeight, right.growWeight));
			case TransformValue:
				var left = before.values.node.transform, right = after.values.node.transform;
				!(sameNumber(left.a, right.a) && sameNumber(left.b, right.b) && sameNumber(left.c, right.c)
					&& sameNumber(left.d, right.d) && sameNumber(left.tx, right.tx) && sameNumber(left.ty, right.ty));
			case _: true;
		};

	/* The fields of `NodeStyle`, with their properties, for `compare`; checked to name every field. */
	static function nodeTable():StyleFields {
		var result = new StyleFields();
		result.add(haxeon.Diff.bit(\NodeStyle.width), StyleProperty.Width);
		result.add(haxeon.Diff.bit(\NodeStyle.height), StyleProperty.Height);
		result.add(haxeon.Diff.bit(\NodeStyle.aspectRatio), StyleProperty.AspectRatio);
		result.add(haxeon.Diff.bit(\NodeStyle.direction), StyleProperty.Direction);
		result.add(haxeon.Diff.bit(\NodeStyle.childAlignX), StyleProperty.ChildAlignX);
		result.add(haxeon.Diff.bit(\NodeStyle.childAlignY), StyleProperty.ChildAlignY);
		result.add(haxeon.Diff.bit(\NodeStyle.childDistribution), StyleProperty.ChildDistribution);
		result.add(haxeon.Diff.bit(\NodeStyle.positioning), StyleProperty.Positioning);
		result.add(haxeon.Diff.bit(\NodeStyle.wrapMode), StyleProperty.WrapMode);
		result.add(haxeon.Diff.bit(\NodeStyle.rowGap), StyleProperty.RowGap);
		result.add(haxeon.Diff.bit(\NodeStyle.columnGap), StyleProperty.ColumnGap);
		result.add(haxeon.Diff.bit(\NodeStyle.alignSelf), StyleProperty.AlignSelf);
		result.add(haxeon.Diff.bit(\NodeStyle.positionX), StyleProperty.PositionX);
		result.add(haxeon.Diff.bit(\NodeStyle.positionY), StyleProperty.PositionY);
		result.add(haxeon.Diff.bit(\NodeStyle.zIndex), StyleProperty.ZIndex);
		result.add(haxeon.Diff.bit(\NodeStyle.clipToParent), StyleProperty.ClipToParent);
		result.add(haxeon.Diff.bit(\NodeStyle.overlay), StyleProperty.Overlay);
		result.add(haxeon.Diff.bit(\NodeStyle.padding), StyleProperty.Padding);
		result.add(haxeon.Diff.bit(\NodeStyle.childGap), StyleProperty.ChildGap);
		result.add(haxeon.Diff.bit(\NodeStyle.background), StyleProperty.Background);
		result.add(haxeon.Diff.bit(\NodeStyle.radiusTopLeft), StyleProperty.RadiusTopLeft);
		result.add(haxeon.Diff.bit(\NodeStyle.radiusTopRight), StyleProperty.RadiusTopRight);
		result.add(haxeon.Diff.bit(\NodeStyle.radiusBottomLeft), StyleProperty.RadiusBottomLeft);
		result.add(haxeon.Diff.bit(\NodeStyle.radiusBottomRight), StyleProperty.RadiusBottomRight);
		result.add(haxeon.Diff.bit(\NodeStyle.clipHorizontal), StyleProperty.ClipHorizontal);
		result.add(haxeon.Diff.bit(\NodeStyle.clipVertical), StyleProperty.ClipVertical);
		result.add(haxeon.Diff.bit(\NodeStyle.visible), StyleProperty.Visible);
		result.add(haxeon.Diff.bit(\NodeStyle.transform), StyleProperty.Transform);
		result.add(haxeon.Diff.bit(\NodeStyle.transformOriginX), StyleProperty.TransformOriginX);
		result.add(haxeon.Diff.bit(\NodeStyle.transformOriginY), StyleProperty.TransformOriginY);
		if (result.covered != haxeon.Diff.all<NodeStyle>())
			throw "Every field of NodeStyle needs its property in StyleDiff";
		return result;
	}

	/* The fields of `PaintStyle`, with their properties, for `compare`; checked to name every field. */
	static function paintTable():StyleFields {
		var result = new StyleFields();
		result.add(haxeon.Diff.bit(\PaintStyle.borderColor), StyleProperty.BorderColor);
		result.add(haxeon.Diff.bit(\PaintStyle.borderWidth), StyleProperty.BorderWidth);
		result.add(haxeon.Diff.bit(\PaintStyle.shadowColor), StyleProperty.ShadowColor);
		result.add(haxeon.Diff.bit(\PaintStyle.shadowOffsetX), StyleProperty.ShadowOffsetX);
		result.add(haxeon.Diff.bit(\PaintStyle.shadowOffsetY), StyleProperty.ShadowOffsetY);
		result.add(haxeon.Diff.bit(\PaintStyle.shadowBlur), StyleProperty.ShadowBlur);
		result.add(haxeon.Diff.bit(\PaintStyle.shadowSpread), StyleProperty.ShadowSpread);
		result.add(haxeon.Diff.bit(\PaintStyle.opacity), StyleProperty.Opacity);
		result.add(haxeon.Diff.bit(\PaintStyle.progressTrackColor), StyleProperty.ProgressTrackColor);
		result.add(haxeon.Diff.bit(\PaintStyle.progressFillColor), StyleProperty.ProgressFillColor);
		result.add(haxeon.Diff.bit(\PaintStyle.sliderTrackColor), StyleProperty.SliderTrackColor);
		result.add(haxeon.Diff.bit(\PaintStyle.sliderFillColor), StyleProperty.SliderFillColor);
		result.add(haxeon.Diff.bit(\PaintStyle.sliderThumbColor), StyleProperty.SliderThumbColor);
		result.add(haxeon.Diff.bit(\PaintStyle.textColor), StyleProperty.TextColor);
		result.add(haxeon.Diff.bit(\PaintStyle.fontSize), StyleProperty.FontSize);
		result.add(haxeon.Diff.bit(\PaintStyle.letterSpacing), StyleProperty.LetterSpacing);
		if (result.covered != haxeon.Diff.all<PaintStyle>())
			throw "Every field of PaintStyle needs its property in StyleDiff";
		return result;
	}

}

/* The fields of a value-type record by their mask bits, each with the property it holds. */
private class StyleFields {
	public final bits:Array<Int> = [];
	public final properties:Array<StylePropertyBase> = [];
	public var covered(default, null):Int = 0;

	public function new() {}

	public function add(bit:Int, property:StylePropertyBase):Void {
		bits.push(bit);
		properties.push(property);
		covered |= bit;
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
	// Only a covered background depends on the state at inspection time. Other sources matched at resolution.
	internal var requiredStates:StyleState = StyleState.empty();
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

	/* Every distinct source a style has named, by content: a style stores a source as its index here. */
	static final known:Array<StyleSource> = [];
	static final byContent:Map<String, Int> = new Map();
	/* The index of this source in `known`, once a style names it. */
	var id:Int = -1;

	/** The code a style stores for `source`: 1 for none, otherwise 2 + its global id. */
	internal static function codeOf(source:Null<StyleSource>):Int {
		if (source == null) return 1;
		if (source.id < 0) {
			// Each text after its byte length, so no two sources share a key.
			var content = source.stylesheet.byteLength() + ":" + source.stylesheet + source.selector.byteLength() + ":"
				+ source.selector + source.rule + ":" + source.layer;
			var found = byContent.get(content);
			if (found == null) {
				if (known.length >= 0xffff - 2) throw "Styles name more distinct sources than a code can hold";
				found = known.length;
				known.push(source);
				byContent.set(content, found);
			}
			source.id = found;
		}
		return source.id + 2;
	}

	/** The source a style's code names: null for 0 (unset) and 1 (none). */
	internal static inline function ofCode(code:Int):Null<StyleSource>
		return code < 2 ? null : known[code - 2];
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
