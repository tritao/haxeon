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
				throw new Exception('JsonObject.of: the field name "${fields[position].name}" repeats');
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
