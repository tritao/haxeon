package std.json;

import std.json.Json;

/**
 * A JSON value: what `Json.parse` reads and `Json.print` writes. A number written as an integer is an `Integer`, so
 * nothing within the `Int64` range is rounded on the way in, and one written with a fraction or exponent a `Number`.
 */
enum JsonValue {
	/** `null`. */
	Null;

	/** `true` or `false`. */
	Bool(value:Bool);

	/** An integer. */
	Integer(value:Int64);

	/**
	 * A number with a fraction or exponent, or an integer beyond the `Int64` range. It must be finite: `Json.print`
	 * throws for NaN or an infinity, which JSON cannot write.
	 */
	Number(value:Float);

	/** A string. */
	Text(value:String);

	/** An array. */
	List(items:Array<JsonValue>);

	/** An object. */
	Object(fields:JsonObject);

	/** The value of the field `name`, or null when this is not an object or has no such field. */
	public function field(name:String):Null<JsonValue>
		return switch this {
			case Object(fields): fields.field(name);
			case _: null;
		}

	/** The item at `index`, or null when this is not an array or `index` is outside it. */
	public function at(index:Int):Null<JsonValue>
		return switch this {
			case List(items) if (index >= 0 && index < items.length): items[index];
			case _: null;
		}

	/** The boolean, or null when this is not one. */
	public function asBool():Null<Bool>
		return switch this {
			case Bool(value): value;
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
			case Number(value): value;
			case _: null;
		}

	/** The string, or null when this is not one. */
	public function asText():Null<String>
		return switch this {
			case Text(value): value;
			case _: null;
		}

	/** The items, or null when this is not an array. */
	public function asList():Null<Array<JsonValue>>
		return switch this {
			case List(items): items;
			case _: null;
		}

	/** The fields, or null when this is not an object. */
	public function asObject():Null<JsonObject>
		return switch this {
			case Object(fields): fields;
			case _: null;
		}

	/** This value as compact JSON text (`Json.print`). */
	public function toString():String
		return Json.print(this);
}
