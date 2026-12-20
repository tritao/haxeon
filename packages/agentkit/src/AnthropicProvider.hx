package haxeon.agent;

import haxeon.agent.Message.WireMessage;
import std.bytes.Bytes;
import std.json.Json;
import std.json.JsonObject as JsonFields;
import std.json.JsonValue;
import std.text.StringBuilder;

private typedef WireToolSpec = {
	var name:String;
	var description:String;
	@:rename("input_schema") var inputSchema:JsonValue;
}

@:omitNull
private typedef MessagesRequestBody = {
	var model:String;
	@:rename("max_tokens") var maxTokens:Int;
	var stream:Bool;
	var messages:Array<WireMessage>;
	var system:Null<String>;
	var tools:Null<Array<WireToolSpec>>;
}

private typedef ErrorDetail = {
	var message:Null<String>;
}

private typedef ErrorEnvelope = {
	var error:Null<ErrorDetail>;
}

private typedef StreamContentBlock = {
	var type:Null<String>;
	var id:Null<String>;
	var name:Null<String>;
}

private typedef ContentBlockStartEvent = {
	@:rename("content_block") var contentBlock:Null<StreamContentBlock>;
}

@:wire(tag = "type")
private enum StreamDelta {
	@:rename("text_delta") TextDelta(text:String);
	@:rename("input_json_delta") InputJsonDelta(partial_json:String);
}

private typedef ContentBlockDeltaEvent = {
	var delta:StreamDelta;
}

private typedef MessageDeltaBody = {
	@:rename("stop_reason") var stopReason:Null<String>;
}

private typedef MessageDeltaEvent = {
	var delta:Null<MessageDeltaBody>;
}

/** Anthropic Messages API over a host-supplied streaming transport. */
class AnthropicProvider implements ModelProvider {
	/** The Anthropic API's address. */
	public static inline var DefaultBaseUrl = "https://api.anthropic.com";

	/** The `anthropic-version` header it sends. */
	public static inline var ApiVersion = "2023-06-01";

	/** A provider posting to `baseUrl` over `transport` with `apiKey`. */
	public function new(final transport:HttpTransport, final apiKey:String, final baseUrl:String = DefaultBaseUrl) {}

	/** Posts `request` and streams the model's reply to `sink`. */
	public function start(request:ModelRequest, sink:ModelSink):Cancelable {
		var stream = AnthropicStream(sink);
		var headers = [
			HttpHeaderField("content-type", "application/json"),
			HttpHeaderField("x-api-key", apiKey),
			HttpHeaderField("anthropic-version", ApiVersion)
		];
		stream.attach(transport.postStream(HttpStreamRequest(baseUrl + "/v1/messages", headers, body(request)),
			stream));
		return stream;
	}

	/** The Messages API request body for `request`, as JSON. */
	public static function body(request:ModelRequest):String {
		var tools:Null<Array<WireToolSpec>> = request.tools.length == 0 ? null : [for (tool in request.tools)
			{name: tool.name,
			description: tool.description,
			inputSchema: switch Json.parse(tool.schemaJson) {
				case Ok(value): value;
				case Err(_): Object(JsonFields.of([]));
			}
		}];
		var payload:MessagesRequestBody = {
			model: request.model,
			maxTokens: request.maxTokens,
			stream: true,
			messages: [for (message in request.messages) message.toWire()],
			system: request.system == "" ? null : request.system,
			tools: tools
		};
		return Json.encode(payload);
	}
}

/** Decodes one streamed response. Cancelling silences the sink without reporting an error. */
private class AnthropicStream implements HttpStreamSink implements Cancelable {
	final parser:SseParser;
	var transportRequest:Null<Cancelable>;
	var status = 0;
	var errorBody = "";
	var errorBytes = 0;
	var finished = false;
	var stopReason:Null<StopReason>;
	var toolId = "";
	var toolName = "";
	var toolJson = StringBuilder();
	var inTool = false;

	public function new(final sink:ModelSink) {
		parser = SseParser(onEvent);
	}

	public function attach(request:Cancelable):Void {
		transportRequest = request;
		if (finished)
			request.cancel();
	}

	public function cancel():Void {
		if (finished)
			return;
		finished = true;
		var request = transportRequest;
		transportRequest = null;
		if (request != null)
			request.cancel();
	}

	public function headers(status:Int):Void
		this.status = status;

	public function chunk(bytes:Bytes):Void {
		if (finished)
			return;
		if (status != 200) {
			if (errorBytes < 8192) {
				errorBody += bytes.toString();
				errorBytes += bytes.length;
			}
			return;
		}
		parser.feed(bytes);
	}

	public function complete():Void {
		if (finished)
			return;
		if (status != 200) {
			failWith(httpError());
			return;
		}
		parser.finish();
		if (!finished)
			failWith("The model stream ended before the message completed");
	}

	public function fail(message:String):Void
		failWith(message);

	function failWith(message:String):Void {
		if (finished)
			return;
		finished = true;
		var request = transportRequest;
		transportRequest = null;
		if (request != null)
			request.cancel();
		sink.fail(message);
	}

	function httpError():String {
		var message = switch Json.decode<ErrorEnvelope>(errorBody) {
			case Ok(envelope) if (envelope.error != null && envelope.error.message != null):
				envelope.error.message;
			case _: "";
		};
		return "Model request failed (HTTP " + status + ")" + (message == "" ? "" : ": " + message);
	}

	function onEvent(name:String, data:String):Void {
		if (finished)
			return;
		switch name {
			case "content_block_start":
				switch Json.decode<ContentBlockStartEvent>(data) {
					case Ok(event) if (event.contentBlock != null && event.contentBlock.type == "tool_use"):
						inTool = true;
						toolId = event.contentBlock.id ?? "";
						toolName = event.contentBlock.name ?? "";
						toolJson = StringBuilder();
					case _:
						inTool = false;
				}
			case "content_block_delta":
				switch Json.decode<ContentBlockDeltaEvent>(data) {
					case Ok({delta: TextDelta(text)}):
						sink.text(text);
					case Ok({delta: InputJsonDelta(partial)}):
						toolJson.append(partial);
					case _:
				}
			case "content_block_stop":
				if (inTool) {
					inTool = false;
					var json = toolJson.toString();
					sink.toolUse(ToolCall(toolId, toolName, json == "" ? "{}" : json));
				}
			case "message_delta":
				switch Json.decode<MessageDeltaEvent>(data) {
					case Ok(event) if (event.delta != null):
						stopReason = reason(event.delta.stopReason ?? "");
					case _:
				}
			case "message_stop":
				finished = true;
				sink.complete(stopReason == null ? EndTurn : stopReason);
			case "error":
				var message = switch Json.decode<ErrorEnvelope>(data) {
					case Ok(envelope) if (envelope.error != null && envelope.error.message != null):
						envelope.error.message;
					case _: data;
				};
				failWith("Model error: " + message);
			default:
		}
	}

	static function reason(name:String):StopReason
		return switch name {
			case "tool_use": ToolCalls;
			case "max_tokens": MaxTokens;
			default: EndTurn;
		};
}
