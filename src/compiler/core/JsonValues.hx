package compiler.core;

import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonReader;
import std.json.JsonToken;
import std.json.JsonValue;
import std.json.JsonWriter;

/**
 * The `std.json.JsonValue` a manifest, lockfile or registry index is, from JSON here or from TOML (`TomlDocument`), and what
 * reading and rewriting one takes. A field that is `null` means what a missing one means.
 */
class JsonValues {
	/** The one field of the object that stands for a TOML date or time, which JSON has no value for. No document names it. */
	static inline final DATE_TIME = "\u0001toml.date-time";

	/**
	 * The value the JSON `text` holds, nested without a limit; of a repeated field name the last value wins, as with
	 * `DynamicJson.parse`, whose errors these are. `std.json.Json.parse` refuses both.
	 */
	public static function parse(text:String):JsonValue
		return new Reader(text).document();

	/**
	 * Writes `value` as the next value of `out`, which `JsonText.writer` made, as `DynamicJson` writes what it parses: where
	 * `JsonText.write` keeps every digit of an `Integer`, one outside the `Int` range is written here as the `Float` nearest.
	 */
	public static function write(out:JsonWriter, value:Null<JsonValue>):Void
		switch value {
			case null | Null:
				out.nil();
			case Bool(flag):
				out.bool(flag);
			case Integer(whole):
				if (whole >= -2147483648 && whole <= 2147483647)
					out.int(whole.toInt());
				else
					out.float(whole.toFloat());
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

	/**
	 * The items of `value`, which a message holds where an array belongs, for a reader without an error of its own: the
	 * failure names what is there instead, and `null` fails as the access of one does.
	 */
	public static function items(value:Null<JsonValue>):Array<JsonValue>
		return switch value {
			case List(items): items;
			case _: throw new Exception(mismatch(value, "array"));
		}

	/** The strings of the array `value`, as `items` reads it; an item that is no string, `null` too, fails as one does. */
	public static function stringItems(value:Null<JsonValue>):Array<String>
		return [for (item in items(value))
			switch item {
				case Text(text): text;
				case _: throw new Exception(mismatch(item, "String"));
			}];

	/** The string `value` is, or null when it holds nothing, for a reader without an error of its own, as `items`. */
	public static function text(value:Null<JsonValue>):Null<String>
		return switch value {
			case null | Null: null;
			case Text(text): text;
			case _: throw new Exception(mismatch(value, "String"));
		}

	/** The `Int` `value` is, or 0 when it holds nothing (a number with a fraction loses it), failing as `text` does. */
	public static function int(value:Null<JsonValue>):Int
		return switch value {
			case null | Null: 0;
			case Integer(whole) if (whole >= -2147483648 && whole <= 2147483647): whole.toInt();
			case Integer(whole): Math.trunc(whole.toFloat());
			case Number(number): Math.trunc(number);
			case _: throw new Exception(mismatch(value, "i32"));
		}

	/** The message of reading `value` as the `expected` it is not. */
	public static function mismatch(value:Null<JsonValue>, expected:String):String {
		var found = switch value {
			case null | Null: return "Null access";
			case Bool(_): "bool";
			case Integer(whole): whole >= -2147483648 && whole <= 2147483647 ? "i32" : "f64";
			case Number(_): "f64";
			case Text(_): "String";
			case List(_): "array";
			case Object(_): "dynobj";
		}
		return 'Can\'t cast $found to $expected';
	}

	/** `value`, or null when it is JSON's `null`. */
	public static function present(value:Null<JsonValue>):Null<JsonValue>
		return value == null || value.match(Null) ? null : value;

	/** The field `name` of the table `object`, or null when it is left out or `null`. */
	public static function get(object:JsonObject, name:String):Null<JsonValue>
		return present(object.field(name));

	/** The fields of `value` when it is a table: an object that does not stand for a date or time. */
	public static function table(value:Null<JsonValue>):Null<JsonObject>
		return switch value {
			case Object(fields) if (!fields.has(DATE_TIME)): fields;
			case _: null;
		}

	/** The value that stands for the TOML date or time written as `text`. */
	public static function dateTime(text:String):JsonValue
		return JsonValue.Object(JsonObject.of([new JsonField(DATE_TIME, JsonValue.Text(text))]));

	/** The text of the date or time `value` stands for, or null when it is something else. */
	public static function dateTimeText(value:Null<JsonValue>):Null<String>
		return switch value {
			case Object(fields): fields.string(DATE_TIME);
			case _: null;
		}

	/** The array of the strings `values`. */
	public static function strings(values:Array<String>):JsonValue
		return JsonValue.List([for (value in values) JsonValue.Text(value)]);

	/** A copy of `object` whose field `name` is `value`, in the field's place or, for a new one, at the end. */
	public static function with(object:JsonObject, name:String, value:JsonValue):JsonObject {
		var fields = [
			for (field in object)
				field.name == name ? new JsonField(name, value) : field
		];
		if (!object.has(name))
			fields.push(new JsonField(name, value));
		return JsonObject.of(fields);
	}

	/** A copy of `object` without the field `name`. */
	public static function without(object:JsonObject, name:String):JsonObject
		return JsonObject.of([for (field in object) if (field.name != name) field]);

	/** `value` as an error message quotes what a setting holds: a string without quotes, `[a,b]`, `{name : value}`. */
	public static function display(value:Null<JsonValue>):String {
		var date = dateTimeText(value);
		if (date != null)
			return date;
		return switch value {
			case null | Null: "null";
			case Bool(flag): '$flag';
			case Integer(whole): '$whole';
			case Number(number): '$number';
			case Text(text): text;
			case List(items): "[" + [for (item in items) display(item)].join(",") + "]";
			case Object(fields): "{" + [for (field in fields) '${field.name} : ${display(field.value)}'].join(", ")
				+ "}";
		}
	}
}

/**
 * Builds a `JsonValue` from the tokens of a `JsonReader`, with a stack of the open arrays and objects instead of calls, so that
 * their depth needs no call stack.
 */
@:noWarning("throw-non-exception")
private class Reader {
	final reader:JsonReader;

	public function new(text:String)
		this.reader = new JsonReader(text, 0x7fffffff, true);

	public function document():JsonValue {
		var result = value();
		var after = reader.next();
		if (!after.match(End))
			throw invalid(after);
		return result;
	}

	function value():JsonValue {
		var open:Array<OpenContainer> = [];
		while (true) {
			var token = reader.next();
			var result:JsonValue;
			switch token {
				case Null:
					result = JsonValue.Null;
				case Bool(scalar):
					result = JsonValue.Bool(scalar);
				case Integer(scalar):
					result = JsonValue.Integer(scalar);
				case Number(scalar):
					result = JsonValue.Number(scalar);
				case Text(scalar):
					result = JsonValue.Text(scalar);
				case ListStart:
					open.push(new OpenContainer(false));
					continue;
				case ObjectStart:
					open.push(new OpenContainer(true));
					continue;
				case Name(name) if (open.length > 0 && open[open.length - 1].isObject):
					open[open.length - 1].name = name;
					continue;
				case ListEnd if (open.length > 0 && !open[open.length - 1].isObject):
					result = close(open);
				case ObjectEnd if (open.length > 0 && open[open.length - 1].isObject):
					result = close(open);
				case _:
					throw invalid(token);
			}
			if (open.length == 0)
				return result;
			open[open.length - 1].add(result);
		}
	}

	static function close(open:Array<OpenContainer>):JsonValue {
		var closed = open[open.length - 1];
		open.pop();
		return closed.isObject ? JsonValue.Object(JsonObject.of(closed.fields)) : JsonValue.List(closed.items);
	}

	/** The error for `token` where it cannot be, for the caller to throw. */
	function invalid(token:JsonToken):Exception
		return new Exception('invalid JSON: ${token.match(Failed(_)) ? '$token' : "unexpected " + '$token'}');
}

/** An array or object being read: its items, or its fields and the name of the one whose value comes next. */
private class OpenContainer {
	public final isObject:Bool;
	public final items:Array<JsonValue> = [];
	public final fields:Array<JsonField> = [];
	public var name = "";

	/** Where each name is in `fields`: a repeated one takes the first one's place, with the last value. */
	final positions:Map<String, Int> = [];

	public function new(isObject:Bool)
		this.isObject = isObject;

	public function add(value:JsonValue):Void {
		if (!isObject) {
			items.push(value);
			return;
		}
		var field = new JsonField(name, value), known = positions.get(name);
		if (known == null) {
			positions.set(name, fields.length);
			fields.push(field);
		} else
			fields[known] = field;
	}
}
