package std.toml;

import std.toml.Toml;

/**
 * The fields of a TOML table, in the order the document wrote them, each key once. A key looked up in a large table is
 * found through an index built the first time one is looked up.
 */
class TomlTable {
	/** Up to this many fields a lookup walks them; above it, it goes through the index. */
	static inline final SCAN_LIMIT = 8;

	final fields:Array<TomlField>;
	var index:Null<Map<String, Int>> = null;

	function new(fields:Array<TomlField>)
		this.fields = fields;

	/** A table of `fields`, in order. Throws when two have the same name, which a table cannot hold. */
	public static function of(fields:Array<TomlField>):TomlTable {
		var table = new TomlTable(fields.copy());
		for (position in 0...fields.length)
			if (table.find(fields[position].name) != position)
				throw new Exception('the TOML key "${fields[position].name}" repeats');
		return table;
	}

	/** A table of `fields`, whose names the caller has already found distinct. It keeps `fields`. */
	internal static function ofDistinct(fields:Array<TomlField>):TomlTable
		return new TomlTable(fields);

	/** How many fields the table has. */
	public var length(get, never):Int;

	inline function get_length():Int
		return fields.length;

	/** The value of the field `name`, or null when there is none. */
	public function field(name:String):Null<TomlValue> {
		var position = find(name);
		return position < 0 ? null : fields[position].value;
	}

	/** Whether the table has a field `name`. */
	public function has(name:String):Bool
		return find(name) >= 0;

	/** The string in the field `name`, or null when there is no such field or it holds no string. */
	public function string(name:String):Null<String>
		return switch field(name) {
			case String(value): value;
			case _: null;
		}

	/** The boolean in the field `name`, or null when there is no such field or it holds no boolean. */
	public function bool(name:String):Null<Bool>
		return switch field(name) {
			case Bool(value): value;
			case _: null;
		}

	/** The integer in the field `name`, or null when there is no such field or it holds no `Integer`. */
	public function integer(name:String):Null<Int64>
		return switch field(name) {
			case Integer(value): value;
			case _: null;
		}

	/**
	 * The integer in the field `name` as an `Int`, or null when there is no such field, it holds no `Integer`, or the
	 * integer lies outside the `Int` range. Nothing is wrapped, and a float is not an integer here, as TOML keeps them
	 * apart.
	 */
	public function int(name:String):Null<Int>
		return switch field(name) {
			case Integer(value) if (value >= -2147483648 && value <= 2147483647): value.toInt();
			case _: null;
		}

	/**
	 * The number in the field `name` as a `Float`, an `Integer` included (to the nearest `Float`), or null when there is
	 * no such field or it holds no number.
	 */
	public function number(name:String):Null<Float>
		return switch field(name) {
			case Integer(value): value.toFloat();
			case Float(value): value;
			case _: null;
		}

	/** The date or time in the field `name`, or null when there is no such field or it holds no date or time. */
	public function dateTime(name:String):Null<TomlDateTime>
		return switch field(name) {
			case DateTime(value): value;
			case _: null;
		}

	/** The table in the field `name`, or null when there is no such field or it holds no table. */
	public function table(name:String):Null<TomlTable>
		return switch field(name) {
			case Table(fields): fields;
			case _: null;
		}

	/**
	 * The items of the array in the field `name`, an array of tables included, or null when there is no such field or it
	 * holds no array.
	 */
	public function array(name:String):Null<Array<TomlValue>>
		return switch field(name) {
			case Array(items): items;
			case _: null;
		}

	/** The field at `position`, from 0 below `length`. */
	public function fieldAt(position:Int):TomlField
		return fields[position];

	/** The fields, in order. */
	public function iterator():Iterator<TomlField>
		return fields.iterator();

	/** This table as a TOML document (`Toml.stringify`). */
	public function toString():String
		return Toml.stringify(this);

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
