package std.toml;

import std.toml.Toml;

/**
 * A TOML value: what `Toml.parse` reads into a table and `Toml.stringify` writes from one. An integer is an `Integer`,
 * kept whole across the `Int64` range TOML allows, and a number with a fraction or exponent (or `inf`, `nan`) a `Float`.
 */
enum TomlValue {
	/** A string, of any of TOML's four kinds. */
	String(value:String);

	/** An integer, written in decimal, hexadecimal, octal or binary. */
	Integer(value:Int64);

	/** A float, `inf`, `-inf` and `nan` included. */
	Float(value:Float);

	/** `true` or `false`. */
	Bool(value:Bool);

	/** A date, a time, or both. */
	DateTime(value:TomlDateTime);

	/** An array, whose items may be of different kinds. */
	Array(items:Array<TomlValue>);

	/** A table: a `[header]` section, an inline table, or an item of an array of tables. */
	Table(fields:TomlTable);

	/** The value of the field `name`, or null when this is not a table or has no such field. */
	public function field(name:String):Null<TomlValue>
		return switch this {
			case Table(fields): fields.field(name);
			case _: null;
		}

	/** The item at `index`, or null when this is not an array or `index` is outside it. */
	public function at(index:Int):Null<TomlValue>
		return switch this {
			case Array(items) if (index >= 0 && index < items.length): items[index];
			case _: null;
		}

	/** The string, or null when this is not one. */
	public function asString():Null<String>
		return switch this {
			case String(value): value;
			case _: null;
		}

	/** The integer, or null when this is not an `Integer`. */
	public function asInteger():Null<Int64>
		return switch this {
			case Integer(value): value;
			case _: null;
		}

	/** The number as a `Float`, an `Integer` included (to the nearest `Float`), or null when this is not a number. */
	public function asNumber():Null<Float>
		return switch this {
			case Integer(value): value.toFloat();
			case Float(value): value;
			case _: null;
		}

	/** The boolean, or null when this is not one. */
	public function asBool():Null<Bool>
		return switch this {
			case Bool(value): value;
			case _: null;
		}

	/** The date or time, or null when this is not one. */
	public function asDateTime():Null<TomlDateTime>
		return switch this {
			case DateTime(value): value;
			case _: null;
		}

	/** The items, or null when this is not an array. */
	public function asArray():Null<Array<TomlValue>>
		return switch this {
			case Array(items): items;
			case _: null;
		}

	/** The fields, or null when this is not a table. */
	public function asTable():Null<TomlTable>
		return switch this {
			case Table(fields): fields;
			case _: null;
		}

	/** This value as TOML writes it after `key = `, a table as an inline table. Throws for what TOML cannot write. */
	public function toString():String
		return Toml.stringifyValue(this);
}
