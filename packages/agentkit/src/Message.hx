package haxeon.agent;

import std.json.Json;
import std.json.JsonObject as JsonFields;
import std.json.JsonValue;

@:wire(tag = "type")
internal enum WireContentBlock {
	@:rename("text") Text(text:String);
	@:rename("tool_use") ToolUse(id:String, name:String, input:Null<JsonValue>);
	@:rename("tool_result") ToolResult(tool_use_id:String, content:String, is_error:Null<Bool>);
}

internal typedef WireMessage = {
	var role:Role;
	var content:Array<WireContentBlock>;
}

/** One message of a conversation: who sent it and its content blocks. */
class Message {
	/** Who sent it. */
	public final role:Role;

	/** Its text, tool calls and tool results. */
	public final content:Array<ContentBlock>;

	/** A message from `role`. */
	public function new(role:Role, content:Array<ContentBlock>) {
		this.role = role;
		this.content = content;
	}

	/** A user message holding `text`. */
	public static function user(text:String):Message
		return Message(User, [Text(text)]);

	/** Its text blocks, joined. */
	public function text():String {
		var parts:Array<String> = [];
		for (block in content) {
			if (block is Text(text)) {
				parts.push(text);
			}
		}
		return parts.join("");
	}

	/** The tool calls it makes. */
	public function toolUses():Array<ToolCall> {
		var calls:Array<ToolCall> = [];
		for (block in content) {
			if (block is ToolUse(id, name, inputJson)) {
				calls.push(ToolCall(id, name, inputJson));
			}
		}
		return calls;
	}

	/** It as Messages API JSON. */
	public function toJson():String
		return Json.encode(toWire());

	/** Restores one message from `toJson`; null when the shape is not recognised. */
	public static function fromJson(json:JsonObject):Null<Message>
		return switch Json.decode<WireMessage>(json.toString()) {
			case Ok(wire): fromWire(wire);
			case Err(_): null;
		};

	internal function toWire():WireMessage
		return {role: role,
			content: [for (block in content)
			switch block {
				case Text(text):
					WireContentBlock.Text(text);
				case ToolUse(id, name, inputJson):
					var input:JsonValue = switch Json.parse(inputJson) {
						case Ok(Object(fields)): Object(fields);
						case _: Object(JsonFields.of([]));
					};
					WireContentBlock.ToolUse(id, name, input);
				case ToolOutput(id, content, isError):
					WireContentBlock.ToolResult(id, content, isError);
			}]};

	internal static function fromWire(wire:WireMessage):Message
		return Message(wire.role, [for (block in wire.content)
			switch block {
				case Text(text):
					ContentBlock.Text(text);
				case ToolUse(id, name, input):
					var inputJson = switch input {
						case Object(fields): Json.print(Object(fields));
						case _: "{}";
					};
					ContentBlock.ToolUse(id, name, inputJson);
				case ToolResult(id, content, isError):
					ContentBlock.ToolOutput(id, content, isError ?? false);
			}]);
}
