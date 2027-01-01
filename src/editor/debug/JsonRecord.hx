package editor.debug;

import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/**
 * A JSON object the adapter writes, built a field at a time, in the order the fields are given. A field whose value is null is
 * left out, as the Debug Adapter Protocol leaves out an absent one.
 */
final class JsonRecord {
	final fields:Array<JsonField> = [];

	public function new() {}

	public function field(name:String, value:Null<JsonValue>):JsonRecord {
		if (value != null)
			fields.push(new JsonField(name, value));
		return this;
	}

	public function text(name:String, value:Null<String>):JsonRecord
		return field(name, value == null ? null : JsonValue.Text(value));

	public function int(name:String, value:Null<Int>):JsonRecord
		return field(name, value == null ? null : JsonValue.Integer(value));

	public function number(name:String, value:Float):JsonRecord
		return field(name, JsonValue.Number(value));

	public function bool(name:String, value:Null<Bool>):JsonRecord
		return field(name, value == null ? null : JsonValue.Bool(value));

	public function record(name:String, value:Null<JsonRecord>):JsonRecord
		return field(name, value == null ? null : value.value());

	public function records(name:String, values:Array<JsonRecord>):JsonRecord
		return field(name, JsonValue.List([for (item in values) item.value()]));

	public function texts(name:String, values:Array<String>):JsonRecord
		return field(name, JsonValue.List([for (item in values) JsonValue.Text(item)]));

	public function value():JsonValue
		return JsonValue.Object(JsonObject.of(fields));
}
