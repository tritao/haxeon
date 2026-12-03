package haxeon.ui.properties;

import std.text.Numbers;

/** Value snapshot exchanged between property descriptors and editors. */
enum PropertyValue {
	/** No value can be shown, such as when nothing is selected. */
	Unavailable;

	/** The selected objects hold different values. */
	Mixed;

	/** A boolean. */
	Bool(value:Bool);

	/** An integer. */
	Int(value:Int);

	/** A number. */
	Float(value:Float);

	/** A string. */
	Text(value:String);

	/** An option key. */
	Enum(value:String);
	/** Application-owned value payload tagged with its registered type ID. */
	Custom(typeId:String, value:Dynamic);

	/** Whether two values are equal; two nulls are. */
	public static function same(first:Null<PropertyValue>, second:Null<PropertyValue>):Bool {
		if (first == null || second == null)
			return first == null && second == null;
		return switch ([first, second]) {
			case [Unavailable, Unavailable] | [Mixed, Mixed]: true;
			case [Bool(a), Bool(b)]: a == b;
			case [Int(a), Int(b)]: a == b;
			case [Float(a), Float(b)]: a == b;
			case [Text(a), Text(b)] | [Enum(a), Enum(b)]: a == b;
			case [Custom(typeA, a), Custom(typeB, b)]: typeA == typeB && a == b;
			default: false;
		};
	}

	/** `value` as read-only text, with `mixedText` for Mixed. */
	public static function display(value:Null<PropertyValue>, mixedText:String = "—"):String {
		if (value == null)
			return "";
		return switch (value) {
			case Unavailable: "";
			case Mixed: mixedText;
			case Bool(data): data ? "true" : "false";
			case Int(data): '$data';
			case Float(data): formatFloat(data);
			case Text(data) | Enum(data): data;
			case Custom(_, data): data == null ? "" : '$data';
		};
	}

	/** `value` as text a field can edit. */
	public static function editableText(value:Null<PropertyValue>):String {
		if (value == null)
			return "";
		return switch (value) {
			case Text(data): data;
			case Enum(data): data;
			case Bool(data): data ? "true" : "false";
			case Int(data): '$data';
			case Float(data): formatFloat(data);
			case Unavailable | Mixed: "";
			case Custom(_, data): data == null ? "" : '$data';
		};
	}

	/** Text parsed as a value of `type`, or null when it does not parse. Custom types parse through their registry. */
	public static function parse(type:PropertyType, text:String):Null<PropertyValue> {
		var value = text == null ? "" : text.trim();
		return switch (type) {
			case Text: PropertyValue.Text(value);
			case Enum: PropertyValue.Enum(value);
			case Custom(_): null;
			case Bool: value == "true" ? PropertyValue.Bool(true) :
				value == "false" ? PropertyValue.Bool(false) : null;
			case Int: switch Numbers.parseInt(value) {
					case Ok(number) if ('$number' == value): PropertyValue.Int(number);
					case _: null;
				}
			case Float: switch Numbers.parseFloat(value) {
					case Ok(number) if (finite(number)): PropertyValue.Float(number);
					case _: null;
				}
		};
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;

	/** Keep editor fields readable without changing the stored numeric value. */
	static function formatFloat(value:Float):String {
		if (!finite(value) || value.abs() > 2000.0 || (value != 0.0 && value.abs() < 0.000001))
			return '$value';
		var scaled = (value.abs() * 1000000.0).round().toInt();
		var whole = (scaled / 1000000).toInt();
		var fraction = scaled % 1000000;
		var result = (value < 0.0 ? "-" : "") + '$whole';
		if (fraction == 0)
			return result;
		// Trailing zeros dropped: the fraction's digits, read as six places.
		var places = 6;
		while (fraction % 10 == 0) {
			fraction = (fraction / 10).toInt();
			places--;
		}
		return result + "." + '$fraction'.padStart(places, "0");
	}
}


/** Editor control family used to render and validate a property. */
enum PropertyType implements Equatable {
	/** A checkbox. */
	Bool;

	/** An integer field. */
	Int;

	/** A number field. */
	Float;

	/** A text field. */
	Text;

	/** A choice among options. */
	Enum;
	/** Application-defined property type resolved by PropertyEditorRegistry. */
	Custom(typeId:String);
}

/** Optional recursive structure for custom list controls. Domain validation stays
 * application-owned. Vectors have fixed components; lists own item actions. */
enum PropertyStructure {
	/** A single value of `type`. */
	Value(type:PropertyType);

	/** Named fields. */
	Record(fields:Array<PropertyRecordField>);

	/** A fixed number of numeric components. */
	Vector(components:Int);

	/** Items of `items` shape, between the length limits when given. */
	List(items:Null<PropertyStructure>, minimumLength:Null<Int>, maximumLength:Null<Int>, itemLabel:String);
}

/** Presentation metadata for a named field. Absent fields are added explicitly;
 * defaults and placeholder values are copied before staging. */
class PropertyRecordField {
	/** The field's name. */
	public final name:String;

	/** Its shape. */
	public final structure:PropertyStructure;

	/** Whether a record may leave it out. */
	public final optional:Bool;
	final initial:std.json.JsonValue;

	/** A field `name`, starting new records at `initial` (JSON `null` when not given). */
	public function new(name:String, structure:PropertyStructure, optional:Bool = false,
			?initial:std.json.JsonValue) {
		this.name = name;
		this.structure = structure;
		this.optional = optional;
		this.initial = initial == null ? std.json.JsonValue.Null : initial;
	}

	/** The value new records start with. */
	public function initialValue():std.json.JsonValue return initial;
}

/** Stable option metadata used by enum property editors. */
class PropertyOption {
	/** The value stored when it is chosen. */
	public final key:String;

	/** Its text in the menu. */
	public final label:String;

	/** Whether it can be chosen. */
	public var enabled:Bool;

	/** An option `key` shown as `label`. Throws for an empty key. */
	public function new(key:String, label:String, enabled:Bool = true) {
		if (key == null || key.isEmpty())
			throw "Property options require a stable key";
		this.key = key;
		this.label = label == null ? key : label;
		this.enabled = enabled;
	}
}
