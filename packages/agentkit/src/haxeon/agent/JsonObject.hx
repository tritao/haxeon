package haxeon.agent;

import std.json.Json;
import std.json.JsonValue;

/**
	A JSON object with typed lookups. Model output and tool arguments arrive as JSON text, so this parses once and each
	lookup says what it falls back to when a field is missing or of another kind.
**/
class JsonObject {
	final value:JsonValue;

	function new(value:JsonValue)
		this.value = value;

	/** Parses a JSON object, or returns null for malformed text and non-object values. */
	public static function parse(text:String):Null<JsonObject> {
		if (text == null)
			return null;
		return switch Json.parse(text) {
			case Ok(parsed) if (parsed.asObject() != null): new JsonObject(parsed);
			case _: null;
		}
	}

	/** Canonical JSON text for this object. */
	public function toString():String
		return Json.print(value);

	/** Whether the object has a field `name` that is not null. */
	public function has(name:String):Bool {
		var field = value.field(name);
		return field != null && !field.match(Null);
	}

	/** Field `name` as a string, or `fallback` when it is missing or not a string. */
	public function string(name:String, fallback:String = ""):String {
		var field = value.field(name), text = field == null ? null : field.asText();
		return text == null ? fallback : text;
	}

	/** Field `name` as an integer, truncating a fraction, or `fallback` when it is not a number in `Int`'s range. */
	public function int(name:String, fallback:Int = 0):Int {
		var field = value.field(name), number = field == null ? null : field.asNumber();
		return number == null || number < -2147483648.0 || number >= 2147483648.0 ? fallback : number.toInt();
	}

	/** Field `name` as a boolean, or `fallback` when it is not one. */
	public function bool(name:String, fallback:Bool = false):Bool {
		var field = value.field(name), flag = field == null ? null : field.asBool();
		return flag == null ? fallback : flag;
	}

	/** Field `name` as an object, or null when it is not one. */
	public function object(name:String):Null<JsonObject> {
		var field = value.field(name);
		return field == null || field.asObject() == null ? null : new JsonObject(field);
	}

	/** Elements that are objects; other elements are skipped. */
	public function objects(name:String):Array<JsonObject> {
		var field = value.field(name), items = field == null ? null : field.asList();
		return items == null ? [] : [for (item in items) if (item.asObject() != null) new JsonObject(item)];
	}

	/** Elements of array field `name` as objects, or null when missing, not an array, or any element is not an object. */
	public function strictObjects(name:String):Null<Array<JsonObject>> {
		var field = value.field(name), items = field == null ? null : field.asList();
		if (items == null)
			return null;
		var out:Array<JsonObject> = [];
		for (item in items) {
			if (item.asObject() == null)
				return null;
			out.push(new JsonObject(item));
		}
		return out;
	}

	/** The string elements of array field `name`; other elements are skipped. */
	public function strings(name:String):Array<String> {
		var field = value.field(name), items = field == null ? null : field.asList();
		if (items == null) return [];
		var out:Array<String> = [];
		for (item in items) {
			var text = item.asText();
			if (text != null) out.push(text);
		}
		return out;
	}
}
