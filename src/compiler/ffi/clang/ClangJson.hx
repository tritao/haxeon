package compiler.ffi.clang;

import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonReader;
import std.json.JsonToken;
import std.json.JsonValue;

/**
 * Reads Clang's JSON, its AST dumps and compilation databases, as `JsonValue`s. Not `Json.parse`: an expression nests as
 * deep as its source does, and Clang may write a name twice in one object, of which the last value wins.
 */
class ClangJson {
	/** The value `text` holds. Throws when `text` is not one JSON value. */
	public static function parse(text:String):JsonValue {
		var reader = new JsonReader(text, 0x7fffffff, true),
			open:Array<OpenValue> = [];
		while (true) {
			var token = reader.next(), value:JsonValue;
			switch token {
				case Null:
					value = JsonValue.Null;
				case Bool(scalar):
					value = JsonValue.Bool(scalar);
				case Integer(scalar):
					value = JsonValue.Integer(scalar);
				case Number(scalar):
					value = JsonValue.Number(scalar);
				case Text(scalar):
					value = JsonValue.Text(scalar);
				case ListStart:
					open.push(new OpenValue(false));
					continue;
				case ObjectStart:
					open.push(new OpenValue(true));
					continue;
				case Name(name) if (open.length > 0):
					open[open.length - 1].name = name;
					continue;
				case ListEnd if (open.length > 0):
					value = JsonValue.List(close(open).items);
				case ObjectEnd if (open.length > 0):
					value = JsonValue.Object(JsonObject.of(close(open).fields));
				case _:
					throw invalid(token);
			}
			if (open.length == 0) {
				var after = reader.next();
				if (!after.match(End))
					throw invalid(after);
				return value;
			}
			open[open.length - 1].add(value);
		}
	}

	static function close(open:Array<OpenValue>):OpenValue {
		var closed = open[open.length - 1];
		open.pop();
		return closed;
	}

	static function invalid(token:JsonToken):Exception
		return new Exception('invalid JSON: ${token.match(Failed(_)) ? '$token' : "unexpected " + '$token'}');
}

/** An array or object being read: its items, or its fields and the name of the one whose value comes next. */
private class OpenValue {
	public final items:Array<JsonValue> = [];
	public final fields:Array<JsonField> = [];
	public var name = "";

	final isObject:Bool;

	public function new(isObject:Bool)
		this.isObject = isObject;

	public function add(value:JsonValue):Void {
		if (!isObject) {
			items.push(value);
			return;
		}
		// An object has few fields, so the search for a repeated name stays short.
		for (index in 0...fields.length)
			if (fields[index].name == name) {
				fields[index] = new JsonField(name, value);
				return;
			}
		fields.push(new JsonField(name, value));
	}
}
