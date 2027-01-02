package haxeon.ui.style;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.NodeStyle.NodeStyleBox;
import haxeon.ui.Transform2D;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.PaintStyle.PaintStyleBox;
import haxeon.ui.style.StyleProperty.StyleAxisProperty;
import haxeon.ui.style.StyleProperty.StyleBooleanProperty;
import haxeon.ui.style.StyleProperty.StyleColorProperty;
import haxeon.ui.style.StyleProperty.StyleInsetsProperty;
import haxeon.ui.style.StyleProperty.StyleIntegerProperty;
import haxeon.ui.style.StyleProperty.StyleNumberProperty;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleProperty.StyleRadiiProperty;
import haxeon.ui.style.StyleProperty.StyleRecord;
import haxeon.ui.style.StyleProperty.StyleTransformProperty;
import haxeon.ui.style.StyleProperty.StyleTypedProperty;
import haxeon.ui.style.StyleProperty.StyleValueKind;
import std.Hashing;
import std.bytes.Bytes;

/**
 * The resolved style of a node: every property's value and where it came from. It never changes once made, so a resolver
 * hands the same style to every node that resolves alike; a widget that needs other values makes them with `edit`.
 *
 * The values are typed fields stored in the style itself (`StyleValues`); where each came from is one 16-bit code per
 * property in `codes`: 0 when it is unset, 1 when it has no source, and otherwise 2 + the source's global id.
 */
class ComputedStyle {
	// Includes covered state rules so inspection can filter them using the current routed states.
	/* The hash of what children inherit from this style, made the first time a child resolves under it; 0 until then. */
	internal var inheritedHashValue:Int = 0;

	/** A style with no property set: every property at its default. */
	public static function empty():ComputedStyle
		return ComputedStyle(NodeStyleBox.Default, PaintStyleBox.defaultInstance(), null, emptyCodes(), []);

	internal function new(internal final nodeBox:NodeStyleBox, internal final paintBox:PaintStyleBox,
			internal final extras:Null<ComputedStyleExtras>, internal final codes:Bytes,
			internal final matchingRules:Array<StyleSource>,
			internal final ruleStates:StyleState = StyleState.empty()) {}

	/** Codes with every property unset. */
	internal static function emptyCodes():Bytes {
		var result = Bytes.alloc(StylePropertyBase.slotCount() * 2);
		result.fill(0, result.length, 0);
		return result;
	}

	internal static inline function codeAt(codes:Bytes, property:StylePropertyBase):Int
		return codes.getUInt16(property.slot * 2);

	/** A builder holding this style's values, to make another style from them; this style stays as it is. */
	public function edit():StyleBuilder return StyleBuilder(this);

	/** Whether a rule or the widget set `property`; otherwise its default applies. */
	public function has(property:StylePropertyBase):Bool return property != null && codeAt(codes, property) != 0;

	/** The rule or layer `property`'s value came from, or null. */
	public function source(property:StylePropertyBase):Null<StyleSource>
		return StyleSource.ofCode(codeAt(codes, property));

	/** The value of `property`. */
	public inline function getColor(property:StyleColorProperty):Color return property.readPath.get(this);

	/** The value of `property`. */
	public function getInsets(property:StyleInsetsProperty):Insets return property.readPath.get(this);

	/** The value of `property`. */
	public function getRadii(property:StyleRadiiProperty):CornerRadii return property.readPath.get(this);

	/** The value of `property`. */
	public inline function getAxis(property:StyleAxisProperty):LayoutAxis return property.readPath.get(this);

	/** The value of `property`. */
	public function getMatrix(property:StyleTransformProperty):Transform2D return property.readPath.get(this);

	/** The value of `property`. */
	public inline function getNumber(property:StyleNumberProperty):Float return property.readPath.get(this);

	/** The value of `property`. */
	public function getInteger(property:StyleIntegerProperty):Int return property.readPath.get(this);

	/** The value of `property`. */
	public inline function getBoolean(property:StyleBooleanProperty):Bool return property.readPath.get(this);

	/** The decorations. A copy, which the caller may change. */
	public function getDecorations():Null<DecorationChain> {
		var result = getDecorationsReadOnly();
		return result?.copy();
	}

	/** The decorations. The stored value itself, without a copy: do not change it. */
	public function getDecorationsReadOnly():Null<DecorationChain> {
		var extra = extras;
		return extra == null ? StyleProperty.Decorations.defaultValue : extra.decorations;
	}

	/** The effects of `property`. A copy, which the caller may change. */
	public function getEffects(property:StyleTypedProperty<EffectChain>):Null<EffectChain> {
		var result = getEffectsReadOnly(property);
		return result?.copy();
	}

	/** The effects of `property`. The stored value itself, without a copy: do not change it. */
	public function getEffectsReadOnly(property:StyleTypedProperty<EffectChain>):Null<EffectChain> {
		var extra = extras;
		if (extra == null) {
			return property == StyleProperty.BackdropEffects
				? StyleProperty.BackdropEffects.defaultValue : StyleProperty.Effects.defaultValue;
		}
		return extra.effectsOf(property);
	}

	/** The mask. A copy, which the caller may change. */
	public function getMask():Null<Mask> {
		var result = getMaskReadOnly();
		return result?.copy();
	}

	/** The mask. The stored value itself, without a copy: do not change it. */
	public function getMaskReadOnly():Null<Mask> return extras?.mask;

	/** The rules that matched, in the order they applied. */
	public function matchingStyleRules():Array<StyleSource> {
		var matches:Array<StyleSource> = [];
		for (source in matchingRules) {
			if (ruleStates.contains(source.requiredStates)) matches.push(source);
		}
		return matches;
	}

	/** Every set value with its source, for inspection. */
	public function entries():Array<StyleInspectionEntry> {
		var result:Array<StyleInspectionEntry> = [];
		for (property in StyleProperty.all()) {
			if (has(property)) {
				result.push(StyleInspectionEntry(property.name, inspectedValue(property),
					source(property)));
			}
		}
		return result;
	}
	@:allow(haxeon.ui.core.UiInspector)
	function copyInspectionValues():Void {
		for (property in StyleProperty.all()) {
			if (property.copiedOnRead && has(property)) inspectedValue(property);
		}
	}

	/* `property`'s value for inspection: chains and the mask as copies, which run their copy hooks. */
	function inspectedValue(property:StylePropertyBase):Dynamic {
		return switch property.kind {
			case DecorationsValue: getDecorations();
			case EffectsValue:
				var extra = extras;
				var effects = extra == null
					? (property == StyleProperty.BackdropEffects
					? StyleProperty.BackdropEffects.defaultValue : StyleProperty.Effects.defaultValue)
					: extra.effectsOf(property);
				effects?.copy();
			case MaskValue: getMask();
			case _: property.declarationIn(this).inspect();
		};
	}

	/** The resolved layout and paint subset, as a node holds it. */
	public inline function toNodeStyle():NodeStyle return nodeBox.value;

	/** The shared immutable `NodeStyleBox` held by this computed style. */
	internal inline function toNodeStyleBox():NodeStyleBox return nodeBox;

	static var cachedInheritedProperties:Null<Array<StylePropertyBase>> = null;

	/** The style properties that inherit from parent to child. */
	internal static function inheritedProperties():Array<StylePropertyBase> {
		var result = cachedInheritedProperties;
		if (result != null) return result;
		result = [];
		for (property in StyleProperty.all()) {
			if (property.inherited) result.push(property);
		}
		cachedInheritedProperties = result;
		return result;
	}

	/** The font, size, letter spacing, weight and slant it gives text. */
	public function textStyle():haxeon.ui.TextStyle
		return haxeon.ui.TextStyle(paintBox.value.fontSize, TextCodes.fontOf(paintBox.value.font),
			paintBox.value.letterSpacing, haxeon.ui.TextStyle.FontWeight(paintBox.value.fontWeight),
			TextCodes.fontStyleOf(paintBox.value.fontStyle));

	/** The wrapping, alignment, line height, direction and tab width it gives paragraphs. */
	public function paragraphStyle():haxeon.ui.TextStyle.ParagraphStyle {
		var lineHeight = paintBox.value.lineHeight;
		return haxeon.ui.TextStyle.ParagraphStyle(TextCodes.wrapOf(paintBox.value.textWrap),
			TextCodes.alignmentOf(paintBox.value.textAlignment), lineHeight > 0.0 ? lineHeight : null,
			TextCodes.directionOf(paintBox.value.textDirection), paintBox.value.tabWidth);
	}

	/** A hash of the inherited properties' values and sources: equal for styles whose children inherit alike. */
	internal inline function inheritedHash():Int
		return inheritedHashValue != 0 ? inheritedHashValue : computeInheritedHash();

	internal function computeInheritedHash():Int {
		var result = 17;
		for (property in inheritedProperties()) {
			result = Hashing.mix(result, codeAt(codes, property));
			result = Hashing.mix(result, switch property.kind {
				case NumberValue: Hashing.hash((cast property:StyleNumberProperty).readPath.get(this));
				case ColorValue: Hashing.hash((cast property:StyleColorProperty).readPath.get(this));
				case IntegerValue: (cast property:StyleIntegerProperty).readPath.get(this);
				case _: throw Exception('Inherited property ${property.name} is not a number, a color or an integer');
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
			case NumberValue:
				var path = (cast property:StyleNumberProperty).readPath;
				sameExactly(path.get(this), path.get(other));
			case ColorValue:
				var path = (cast property:StyleColorProperty).readPath, left = path.get(this), right = path.get(other);
				sameExactly(left.red, right.red) && sameExactly(left.green, right.green)
					&& sameExactly(left.blue, right.blue) && sameExactly(left.alpha, right.alpha);
			case IntegerValue:
				var path = (cast property:StyleIntegerProperty).readPath;
				path.get(this) == path.get(other);
			case _: throw Exception('Inherited property ${property.name} is not a number, a color or an integer');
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
	public function new() {
		node = NodeStyle();
		paint = PaintStyle();
		decorations = StyleProperty.Decorations.defaultValue;
		effects = StyleProperty.Effects.defaultValue;
		backdropEffects = StyleProperty.BackdropEffects.defaultValue;
		mask = StyleProperty.Mask.defaultValue;
	}

}

/** Rare non-default decoration, effect, and mask fields stored off `ComputedStyle` when all four are at defaults. */
internal class ComputedStyleExtras {
	public function new(public final decorations:Null<DecorationChain>, public final effects:Null<EffectChain>,
			public final backdropEffects:Null<EffectChain>, public final mask:Null<Mask>) {}

	public static function of(decorations:Null<DecorationChain>, effects:Null<EffectChain>,
			backdropEffects:Null<EffectChain>, mask:Null<Mask>):Null<ComputedStyleExtras> {
		if (decorations == StyleProperty.Decorations.defaultValue
			&& effects == StyleProperty.Effects.defaultValue
			&& backdropEffects == StyleProperty.BackdropEffects.defaultValue
			&& mask == null) {
			return null;
		}
		return ComputedStyleExtras(decorations, effects, backdropEffects, mask);
	}

	public inline function effectsOf(property:StylePropertyBase):Null<EffectChain>
		return property == StyleProperty.BackdropEffects ? backdropEffects : effects;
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

	static final Unchanged = StyleDiff(false, StyleImpact.None);
	/** Results are immutable and `impact` is a mask of six bits, so each distinct changed result is created once. */
	static final changedByImpact:Array<Null<StyleDiff>> = [for (_ in 0...64) null];

	static function changedWith(impact:StyleImpact):StyleDiff {
		var cached = changedByImpact[impact.rawValue];
		if (cached != null)
			return cached;
		var created = StyleDiff(true, impact);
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
			var style = previous ?? current;
			if (style == null) return Unchanged;
			var impact:StyleImpact = StyleImpact.None, set = false;
			for (property in StyleProperty.all()) {
				if (style.has(property)) {
					set = true;
					impact |= property.impact;
				}
			}
			return set ? changedWith(impact) : Unchanged;
		}
		// The records are read through their boxes: copied into locals or arguments, they would be boxed.
		var impact:StyleImpact = StyleImpact.None, changed = false;
		if (previous.nodeBox != current.nodeBox) {
			var nodeMask = std.Diff.mask(previous.nodeBox.value, current.nodeBox.value);
			if (nodeMask != 0) {
				if (nodeFields == null) nodeFields = fieldsOf(StyleRecord.Node);
				var fields = nodeFields;
				for (index in 0...fields.bits.length) {
					var property = fields.properties[index];
					if ((nodeMask & fields.bits[index]) != 0 && differs(property, previous, current)) {
						changed = true;
						impact |= property.impact;
					}
				}
			}
		}
		if (previous.paintBox != current.paintBox) {
			var paintMask = std.Diff.mask(previous.paintBox.value, current.paintBox.value);
			if (paintMask != 0) {
				if (paintFields == null) paintFields = fieldsOf(StyleRecord.Paint);
				var fields = paintFields;
				for (index in 0...fields.bits.length) {
					var property = fields.properties[index];
					if ((paintMask & fields.bits[index]) != 0 && differs(property, previous, current)) {
						changed = true;
						impact |= property.impact;
					}
				}
			}
		}
		if (previous.extras != current.extras) {
			if (!sameChain(previous.getDecorationsReadOnly(), current.getDecorationsReadOnly())) {
				changed = true;
				impact |= StyleProperty.Decorations.impact;
			}
			if (!sameEffects(previous.getEffectsReadOnly(StyleProperty.Effects),
				current.getEffectsReadOnly(StyleProperty.Effects))) {
				changed = true;
				impact |= StyleProperty.Effects.impact;
			}
			if (!sameEffects(previous.getEffectsReadOnly(StyleProperty.BackdropEffects),
				current.getEffectsReadOnly(StyleProperty.BackdropEffects))) {
				changed = true;
				impact |= StyleProperty.BackdropEffects.impact;
			}
			var beforeMask = previous.getMaskReadOnly(), afterMask = current.getMaskReadOnly();
			if (beforeMask != afterMask && (beforeMask == null || afterMask == null || !beforeMask.isEqual(afterMask)))
				{
				changed = true;
				impact |= StyleProperty.Mask.impact;
			}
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
			case NumberValue:
				var path = (cast property:StyleNumberProperty).readPath;
				!sameNumber(path.get(before), path.get(after));
			case ColorValue:
				var path = (cast property:StyleColorProperty).readPath;
				!sameColor(path.get(before), path.get(after));
			case InsetsValue:
				var path = (cast property:StyleInsetsProperty).readPath,
					left = path.get(before),
					right = path.get(after);
				!(sameNumber(left.left, right.left) && sameNumber(left.top, right.top)
					&& sameNumber(left.right, right.right) && sameNumber(left.bottom, right.bottom));
			case RadiiValue:
				var path = (cast property:StyleRadiiProperty).readPath,
					left = path.get(before),
					right = path.get(after);
				!(sameNumber(left.topLeft, right.topLeft) && sameNumber(left.topRight, right.topRight)
					&& sameNumber(left.bottomRight, right.bottomRight)
					&& sameNumber(left.bottomLeft, right.bottomLeft));
			case AxisValue:
				var path = (cast property:StyleAxisProperty).readPath, left = path.get(before), right = path.get(after);
				!(left.sizing == right.sizing && sameNumber(left.value, right.value) && sameNumber(left.min, right.min)
					&& sameNumber(left.max, right.max) && sameNumber(left.growWeight, right.growWeight));
			case TransformValue:
				var path = (cast property:StyleTransformProperty).readPath,
					left = path.get(before),
					right = path.get(after);
				!(sameNumber(left.a, right.a) && sameNumber(left.b, right.b) && sameNumber(left.c, right.c)
					&& sameNumber(left.d, right.d) && sameNumber(left.tx, right.tx) && sameNumber(left.ty, right.ty));
			case _: true;
		};

	/* The fields of `record`, with their properties, for `compare`. */
	static function fieldsOf(record:StyleRecord):StyleFields {
		var result = StyleFields();
		for (property in StyleProperty.all()) {
			if (property.record == record) result.add(property.bit, property);
		}
		return result;
	}

	/**
	 * Checks the registry against the records once, when it is made: every field of `NodeStyle` and `PaintStyle` has one
	 * property, whose bit names the field its write path changes and whose read paths read that field back.
	 */
	internal static function checkFields(properties:Array<StylePropertyBase>):Void {
		var node = 0, paint = 0;
		var start = StyleBuilder().build();
		for (property in properties) {
			var probe = property.probe();
			if (property.record == StyleRecord.Own) {
				if (probe != null) throw Exception('Style property ${property.name} is a field of its own');
				continue;
			}
			if (probe == null) throw Exception('Style property ${property.name} has no probe');
			var builder = StyleBuilder();
			probe.applyTo(builder, null);
			var probed = builder.build();
			if (changedField(property, start, probed) != property.bit)
				throw Exception('Style property ${property.name} does not write the field its bit names');
			// What it reads back, written again on the defaults, changes that field the same way.
			for (read in [property.declarationIn(probed), property.declarationInBuilder(builder)]) {
				var back = StyleBuilder();
				read.applyTo(back, null);
				if (changedField(property, start, back.build()) != property.bit)
					throw Exception('Style property ${property.name} does not read the field it writes');
			}
			if (property.record == StyleRecord.Node) {
				if ((node & property.bit) != 0) throw Exception('Style property ${property.name} shares its field');
				node |= property.bit;
			} else {
				if ((paint & property.bit) != 0)
					throw Exception('Style property ${property.name} shares its field');
				paint |= property.bit;
			}
		}
		if (node != std.Diff.all<NodeStyle>())
			throw Exception("Every field of NodeStyle needs its style property");
		if (paint != std.Diff.all<PaintStyle>())
			throw Exception("Every field of PaintStyle needs its style property");
	}

	/* The fields of `property`'s record that differ between `left` and `right`, as `Diff` bits. */
	static function changedField(property:StylePropertyBase, left:ComputedStyle, right:ComputedStyle):Int
		return property.record == StyleRecord.Node ? std.Diff.mask(left.nodeBox.value, right.nodeBox.value)
			: std.Diff.mask(left.paintBox.value, right.paintBox.value);
}

/* The fields of a value-type record by their mask bits, each with the property it holds. */
private class StyleFields {
	public final bits:Array<Int> = [];
	public final properties:Array<StylePropertyBase> = [];
	public private(set) var covered:Int = 0;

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
	/** Which layer set it: "framework", "theme", "application", "scoped", their "-state" rules, or "local". */
	public final layer:String;

	/** The length the rule declared, in ems or rems ("0.75em"), for a value resolved to pixels; empty otherwise. */
	public final declared:String;

	/** A value's origin. */
	public function new(stylesheet:String, selector:String, rule:Int, layer:String, declared:String = "") {
		this.stylesheet = stylesheet ?? "";
		this.selector = selector ?? "";
		this.rule = rule;
		this.layer = layer ?? "";
		this.declared = declared;
	}

	/** This origin, for a value it declared as `declared` (`StyleSource.declared`). */
	public function declaring(declared:String):StyleSource {
		var made = StyleSource(stylesheet, selector, rule, layer, declared);
		made.requiredStates = requiredStates;
		return made;
	}

	/** A description for inspection. */
	public function toString():String
		return stylesheet + " " + selector + " (rule " + rule + ", " + layer + (declared == "" ? "" : ", " + declared)
			+ ")";

	/* Every distinct source a style has named, by content: a style stores a source as its index here. */
	static final known:Array<StyleSource> = [];
	static final byContent:Map<String, Int> = Map();
	/* The index of this source in `known`, once a style names it. */
	var id:Int = -1;

	/** The code a style stores for `source`: 1 for none, otherwise 2 + its global id. */
	internal static function codeOf(source:Null<StyleSource>):Int {
		if (source == null) return 1;
		if (source.id < 0) {
			// Each text after its byte length, so no two sources share a key.
			var content = source.stylesheet.byteLength() + ":" + source.stylesheet + source.selector.byteLength() + ":"
				+ source.selector + source.rule + ":" + source.layer + ":" + source.declared;
			var found = byContent.get(content);
			if (found == null) {
				if (known.length >= 0xffff - 2)
					throw Exception("Styles name more distinct sources than a code can hold");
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

	/** Formats common typed values for headless logs and the interactive inspector, with the length declared for them. */
	public function describe():String {
		var described = describeValue();
		return source == null || source.declared == "" ? described : described + " (" + source.declared + ")";
	}

	function describeValue():String {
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
				var effects:Null<EffectChain> = cast value;
				effects == null ? "null" : effects.toString();
			case "mask":
				var mask:Null<Mask> = cast value;
				mask == null ? "null" : mask.toString();
			default:
				'$value';
		};
	}
}
