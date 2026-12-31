package compiler.core;

import std.json.Json;
import std.json.JsonValue;
import std.text.StringBuilder;

/**
 * Writes compact JSON from typed values, one call per token: what the compiler's messages, records and identities of a fixed
 * shape are written with, without boxing them as `Dynamic`. The bytes are those `DynamicJson.stringify` gives (upper case
 * `\u00xx` digits, a whole `Float` without a fraction, `null` for a number that is not finite), which `std.json.Json.print`
 * does not. The caller nests the calls: every value in an object follows its `name`.
 */
class JsonText {
	final output = new StringBuilder();

	/** Whether the next name or value follows one in the same array or object. */
	var separate = false;

	public function new() {}

	public function toString():String
		return output.toString();

	public function beginObject():JsonText
		return open("{");

	public function endObject():JsonText
		return close("}");

	public function beginArray():JsonText
		return open("[");

	public function endArray():JsonText
		return close("]");

	/** The name of the next field. */
	public function name(name:String):JsonText {
		comma();
		output.appendJson(name, true);
		output.append(":");
		separate = false;
		return this;
	}

	/** `value` as a string, or `null`. */
	public function string(value:Null<String>):JsonText {
		if (value == null)
			return nil();
		comma();
		output.appendJson(value, true);
		return this;
	}

	public function int(value:Int):JsonText
		return literal('$value');

	public function float(value:Float):JsonText
		return literal(value.isFinite() ? '$value' : "null");

	public function bool(value:Bool):JsonText
		return literal(value ? "true" : "false");

	public function nil():JsonText
		return literal("null");

	/** `values` as an array of strings, or `null`. */
	public function strings(values:Null<Array<String>>):JsonText {
		if (values == null)
			return nil();
		beginArray();
		for (value in values)
			string(value);
		return endArray();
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

	function literal(text:String):JsonText {
		comma();
		output.append(text);
		return this;
	}

	function open(bracket:String):JsonText {
		comma();
		output.append(bracket);
		separate = false;
		return this;
	}

	function close(bracket:String):JsonText {
		output.append(bracket);
		separate = true;
		return this;
	}

	function comma():Void {
		if (separate)
			output.append(",");
		separate = true;
	}
}
