package haxeon.agent;

import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject as JsonFields;
import std.json.JsonValue;

private typedef Property = {
	var name:String;
	var type:String;
	var description:String;
	var required:Bool;
	var choices:Array<String>;
}

private typedef JsonSchemaObject = {
	var type:String;
	var properties:JsonValue;
	var required:Array<String>;
}

/** JSON Schema for a tool's arguments: a flat object whose properties are strings, integers or booleans. */
class ToolSchema {
	final properties:Array<Property> = [];

	/** A schema with no parameters. */
	public function new() {}

	/** Adds a string parameter, limited to `choices` when given. Returns this schema. */
	public function string(name:String, description:String, required:Bool = true, ?choices:Array<String>):ToolSchema
		return add(name, "string", description, required, choices);

	/** Adds an integer parameter. Returns this schema. */
	public function integer(name:String, description:String, required:Bool = false):ToolSchema
		return add(name, "integer", description, required, null);

	/** Adds a boolean parameter. Returns this schema. */
	public function boolean(name:String, description:String, required:Bool = false):ToolSchema
		return add(name, "boolean", description, required, null);

	function add(name:String, type:String, description:String, required:Bool, choices:Null<Array<String>>):ToolSchema {
		properties.push({
			name: name,
			type: type,
			description: description,
			required: required,
			choices: choices == null ? [] : choices
		});
		return this;
	}

	/** The schema as JSON Schema. */
	public function toJson():String {
		var fields:Array<JsonField> = [];
		var required:Array<String> = [];
		for (property in properties) {
			var parts = [
				JsonField("type", Text(property.type)),
				JsonField("description", Text(property.description))
			];
			if (property.choices.length > 0)
				parts.push(JsonField("enum", List([for (choice in property.choices) Text(choice)])));
			fields.push(JsonField(property.name, Object(JsonFields.of(parts))));
			if (property.required)
				required.push(property.name);
		}
		var schema:JsonSchemaObject = {
			type: "object",
			properties: Object(JsonFields.of(fields)),
			required: required
		};
		return Json.encode(schema);
	}
}
