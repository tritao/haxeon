package haxeon.agent;

import std.json.Json;
import std.json.JsonObject as Fields;
import std.json.JsonValue;

/**
	A JSON object with typed lookups. Model output and tool arguments arrive as JSON text, so this parses once and each
	lookup says what it falls back to when a field is missing or of another kind.
**/
class JsonObject {
	final fields:Fields;

	function new(fields:Fields)
		this.fields = fields;

	/** Parses a JSON object, or returns null for malformed text and non-object values. */
	public static function parse(text:String):Null<JsonObject> {
		if (text == null)
			return null;
		return switch Json.parse(text) {
			case Ok(parsed): wrap(parsed);
			case Err(_): null;
		}
	}

	/** Canonical JSON text for this object. */
	public function toString():String
		return Json.print(Object(fields));

	/** Whether the object has a field `name` that is not null. */
	public function has(name:String):Bool {
		var field = fields.field(name);
		return field != null && !field.match(Null);
	}

	/** Field `name` as a string, or `fallback` when it is missing or not a string. */
	public function string(name:String, fallback:String = ""):String
		return fields.string(name) ?? fallback;

	/** Field `name` as an integer, truncating a fraction, or `fallback` when it is not a number in `Int`'s range. */
	public function int(name:String, fallback:Int = 0):Int {
		var number = fields.number(name);
		return number == null || number < -2147483648.0 || number >= 2147483648.0 ? fallback : number.toInt();
	}

	/** Field `name` as a boolean, or `fallback` when it is not one. */
	public function bool(name:String, fallback:Bool = false):Bool
		return fields.bool(name) ?? fallback;

	/** Field `name` as an object, or null when it is not one. */
	public function object(name:String):Null<JsonObject> {
		var inner = fields.object(name);
		return inner == null ? null : new JsonObject(inner);
	}

	/** Elements that are objects; other elements are skipped. */
	public function objects(name:String):Array<JsonObject> {
		var out:Array<JsonObject> = [];
		for (item in fields.array(name) ?? []) {
			var object = wrap(item);
			if (object != null)
				out.push(object);
		}
		return out;
	}

	/** Elements of array field `name` as objects, or null when missing, not an array, or any element is not an object. */
	public function strictObjects(name:String):Null<Array<JsonObject>> {
		var items = fields.array(name);
		if (items == null)
			return null;
		var out:Array<JsonObject> = [];
		for (item in items) {
			var object = wrap(item);
			if (object == null)
				return null;
			out.push(object);
		}
		return out;
	}

	/** The string elements of array field `name`; other elements are skipped. */
	public function strings(name:String):Array<String> {
		var out:Array<String> = [];
		for (item in fields.array(name) ?? [])
			switch item {
				case Text(text):
					out.push(text);
				case _:
			}
		return out;
	}

	/** `value` as an object, or null when it is another kind of value. */
	static function wrap(value:JsonValue):Null<JsonObject>
		return switch value {
			case Object(fields): new JsonObject(fields);
			case _: null;
		}
}
