package compiler.core;

import std.json.Json;
import std.json.JsonValue;
import std.json.JsonWriter;

/**
 * The compiler's messages, records and identities of a fixed shape, written from typed values without boxing them as
 * `Dynamic`, and read back. `writer` gives the bytes `DynamicJson.stringify` gives (upper case `\u00xx` digits, a whole
 * `Float` without a fraction, `null` for a number that is not finite), which `std.json.Json.print` does not.
 */
class JsonText {
	/** A writer of the compiler's JSON: compact, or indented by `indent` per level. */
	public static function writer(indent:String = ""):JsonWriter
		return new JsonWriter(indent, true);

	/** `value` as a JSON string, or `null`. */
	public static function quote(value:Null<String>):String
		return writer().string(value).toString();

	/** `values` as a JSON array of strings. */
	public static function strings(values:Array<String>):String
		return writer().strings(values).toString();

	/** `value` as a JSON number, or `null` when it is not finite. */
	public static function number(value:Float):String
		return writer().float(value).toString();

	/**
	 * Writes `value` as the next value of `out`, which `writer` made: as `DynamicJson` writes what it parses, where
	 * `std.json.Json.print` keeps the fraction of a whole `Number`.
	 */
	public static function write(out:JsonWriter, value:JsonValue):Void
		switch value {
			case Null:
				out.nil();
			case Bool(flag):
				out.bool(flag);
			case Integer(whole):
				out.int64(whole);
			case Number(number):
				out.float(number);
			case Text(text):
				out.string(text);
			case List(items):
				out.beginArray();
				for (item in items)
					write(out, item);
				out.endArray();
			case Object(fields):
				out.beginObject();
				for (field in fields) {
					out.name(field.name);
					write(out, field.value);
				}
				out.endObject();
		}

	/** The value `text` holds, or null when it is not JSON (or repeats a field name). */
	public static function read(text:String):Null<JsonValue>
		return switch Json.parse(text, 64) {
			case Ok(value): value;
			case Err(_): null;
		}

	/** The field `name` of `value`; null when it is left out, is `null`, or `value` is not an object. */
	public static function field(value:JsonValue, name:String):Null<JsonValue> {
		var found = value.field(name);
		return found == null || found.match(Null) ? null : found;
	}

	/** The string `value` is, or null when it is none. */
	public static function textOf(value:Null<JsonValue>):Null<String>
		return value == null ? null : value.asText();

	/** The `Int` `value` is, or null when it is no integer in the `Int` range. */
	public static function intOf(value:Null<JsonValue>):Null<Int> {
		var integer = value == null ? null : value.asInteger();
		return integer == null || integer < -2147483648 || integer > 2147483647 ? null : integer.toInt();
	}
}
