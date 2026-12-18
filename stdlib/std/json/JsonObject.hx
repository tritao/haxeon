package std.json;

/**
 * The fields of a JSON object, in order, each name once. A name looked up in a large object is found through an index
 * built the first time one is looked up.
 */
class JsonObject {
	/** Up to this many fields a lookup walks them; above it, it goes through the index. */
	static inline final SCAN_LIMIT = 8;

	final fields:Array<JsonField>;
	var index:Null<Map<String, Int>> = null;

	function new(fields:Array<JsonField>)
		this.fields = fields;

	/** An object of `fields`, in order. Throws when two have the same name, which an object cannot hold. */
	public static function of(fields:Array<JsonField>):JsonObject {
		var object = new JsonObject(fields.copy());
		for (position in 0...fields.length)
			if (object.find(fields[position].name) != position)
				throw new Exception('the JSON field name "${fields[position].name}" repeats');
		return object;
	}

	/** An object of `fields`, whose names the caller has already found distinct. It keeps `fields`. */
	internal static function ofDistinct(fields:Array<JsonField>):JsonObject
		return new JsonObject(fields);

	/** How many fields the object has. */
	public var length(get, never):Int;

	inline function get_length():Int
		return fields.length;

	/** The value of the field `name`, or null when there is none. */
	public function field(name:String):Null<JsonValue> {
		var position = find(name);
		return position < 0 ? null : fields[position].value;
	}

	/** Whether the object has a field `name`, whatever its value, `null` included. */
	public function has(name:String):Bool
		return find(name) >= 0;

	/** The string in the field `name`, or null when there is no such field or it holds no string. */
	public function string(name:String):Null<String>
		return switch field(name) {
			case Text(value): value;
			case _: null;
		}

	/** The boolean in the field `name`, or null when there is no such field or it holds no boolean. */
	public function bool(name:String):Null<Bool>
		return switch field(name) {
			case Bool(value): value;
			case _: null;
		}

	/**
	 * The number in the field `name` as a `Float`, an `Integer` included (to the nearest `Float`), or null when there is
	 * no such field or it holds no number.
	 */
	public function number(name:String):Null<Float>
		return switch field(name) {
			case Integer(value): value.toFloat();
			case Number(value): value;
			case _: null;
		}

	/**
	 * The number in the field `name` as an `Int`, or null when there is no such field, it holds no number, or the number
	 * is not whole or lies outside the `Int` range. Nothing is rounded or wrapped.
	 */
	public function int(name:String):Null<Int>
		return switch field(name) {
			case Integer(value) if (value >= -2147483648 && value <= 2147483647): value.toInt();
			// NaN and the infinities fail the range test, and every Float within it is exact once truncated.
			case Number(value) if (value >= -2147483648.0 && value <= 2147483647.0 && value.truncate() == value):
				value.toInt();
			case _: null;
		}

	/** The object in the field `name`, or null when there is no such field or it holds no object. */
	public function object(name:String):Null<JsonObject>
		return switch field(name) {
			case Object(fields): fields;
			case _: null;
		}

	/** The items of the array in the field `name`, or null when there is no such field or it holds no array. */
	public function array(name:String):Null<Array<JsonValue>>
		return switch field(name) {
			case List(items): items;
			case _: null;
		}

	/** The field at `position`, from 0 below `length`. */
	public function fieldAt(position:Int):JsonField
		return fields[position];

	/** The fields, in order. */
	public function iterator():Iterator<JsonField>
		return fields.iterator();

	/** The position of the first field named `name`, or -1. */
	function find(name:String):Int {
		if (fields.length <= SCAN_LIMIT) {
			for (position in 0...fields.length)
				if (fields[position].name == name)
					return position;
			return -1;
		}
		var lookup = index;
		if (lookup == null) {
			lookup = new Map();
			var position = fields.length;
			// From the end, so a repeated name (refused by `of`) maps to its first field.
			while (position-- > 0)
				lookup[fields[position].name] = position;
			index = lookup;
		}
		var position = lookup[name];
		return position == null ? -1 : position;
	}
}
