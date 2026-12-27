package haxeon.mcp;

import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.rpc.ServiceDispatch;
import std.rpc.ServiceDispatch.ProgressEvent;

/** The error codes JSON-RPC 2.0 reserves. */
private enum RpcErrorCode:Int {
	ParseError = -32700;
	InvalidRequest = -32600;
	MethodNotFound = -32601;
	InvalidParams = -32602;
	InternalError = -32603;
}

private struct RpcError {
	public final code:RpcErrorCode;
	public final message:String;
}

/**
 * The server side of the Model Context Protocol over any transport: one JSON-RPC message in, at most one answer out, and
 * before it the progress of a call that asks for it. It offers each command of a registry as a tool, and keeps no session state.
 */
class McpProtocol {
	/** The protocol revisions spoken, newest first. They differ in nothing a tools-only server does. */
	static final VERSIONS = ["2025-11-25", "2025-06-18"];

	final registry:CommandRegistry;
	final version:String;
	final serverName:String;

	/** Serves the commands of `registry` as `serverName` version `version`. */
	public function new(registry:CommandRegistry, version:String, serverName:String = "haxeon") {
		this.registry = registry;
		this.version = version;
		this.serverName = serverName;
	}

	/**
	 * The answer to a message, or null for a notification, which gets none. A `tools/call` whose `_meta` has a `progressToken`
	 * first passes `notify` a `notifications/progress` message for each step the command reports, while it runs.
	 */
	public function handle(message:String, escaping ?notify:(String) -> Void):Null<String> {
		final response = switch Json.parse(message) {
			case Ok(request): respond(request, notify);
			case Err(error): failed(JsonValue.Null, RpcError(ParseError, 'Invalid JSON: $error'));
		};
		return response == null ? null : Json.print(response);
	}

	function respond(message:JsonValue, escaping ?notify:(String) -> Void):Null<JsonValue> {
		final request = message.asObject();
		if (request == null) {
			return failed(JsonValue.Null, RpcError(InvalidRequest, "Expected one JSON-RPC request object"));
		}
		final id = request.field("id");
		final validId = id == null || id.match(Text(_)) || id.match(Integer(_));
		final method = request.string("method");
		if (request.string("jsonrpc") != "2.0" || method == null || !validId) {
			return failed(validId && id != null ? id : JsonValue.Null,
				RpcError(InvalidRequest, 'A request needs "jsonrpc": "2.0", a "method" and a string or integer "id"'));
		}
		// Nothing a client only notifies of, `notifications/initialized` included, needs acting on.
		if (id == null) return null;
		final params = (request.field("params") ?? object([])).asObject();
		if (params == null) return failed(id, RpcError(InvalidParams, '"params" must be an object'));
		return switch call(method, params, notify) {
			case Ok(result): envelope(id, JsonField("result", result));
			case Err(error): failed(id, error);
		};
	}

	function call(method:String, params:JsonObject,
			escaping ?notify:(String) -> Void):Result<JsonValue, RpcError> return switch method {
				case "initialize": Ok(initialize(params));
				case "ping": Ok(object([]));
				case "tools/list": Ok(object([JsonField("tools", List([for (command in registry.list()) object([
					JsonField("name", Text(command.name)),
					JsonField("description", Text(command.doc)),
					JsonField("inputSchema", command.inputSchema),
					JsonField("annotations", object([JsonField("readOnlyHint", Bool(command.readOnly))]))
				])]))]));
				case "tools/call": callTool(params, notify);
				case _: Err(RpcError(MethodNotFound, 'Unknown method "$method"'));
			}

	function initialize(params:JsonObject):JsonValue {
		final asked = params.string("protocolVersion");
		return object([
			JsonField("protocolVersion", Text(asked != null && VERSIONS.contains(asked) ? asked : VERSIONS[0])),
			JsonField("capabilities", object([JsonField("tools", object([]))])),
			JsonField("serverInfo", object([JsonField("name", Text(serverName)), JsonField("version", Text(version))]))
		]);
	}

	/**
	 * Arguments the command does not take are a JSON-RPC error, as it was not called. Its own refusal is a result with
	 * `isError`, which the model that called reads, and its error's JSON is in `structuredContent`.
	 */
	function callTool(params:JsonObject, escaping ?notify:(String) -> Void):Result<JsonValue, RpcError> {
		final name = params.string("name");
		if (name == null) return Err(RpcError(InvalidParams, '"name" must be a string'));
		if (registry.find(name) == null) return Err(RpcError(InvalidParams, 'Unknown tool "$name"'));
		final args = params.field("arguments") ?? object([]);
		if (args.asObject() == null) return Err(RpcError(InvalidParams, '"arguments" must be an object'));
		// Without a token nothing is reported, and the command need not make reports.
		final listener:Null<(ProgressEvent) -> Void> = (notify == null
			|| params.field("_meta")?.field("progressToken") == null) ? null
			: ServiceDispatch.progressNotifications(Object(params), message -> notify(Json.print(message)));
		try {
			return Ok(switch registry.dispatchJson(name, args, listener) {
				case Ok(value): toolResult(Json.print(value), false);
				case Err(HandlerError(message, data)): toolResult(message, true, data);
				case Err(InvalidArgs(message)): return Err(RpcError(InvalidParams, message));
			});
		} catch (error:Exception) {
			return Err(RpcError(InternalError, 'Tool "$name" failed: ${error.message}'));
		}
	}

	/** `error` goes under a key of its own, since `structuredContent` must be an object and an error may be plain text. */
	static function toolResult(text:String, isError:Bool, ?error:JsonValue):JsonValue {
		final fields = [
			JsonField("content", List([object([JsonField("type", Text("text")), JsonField("text", Text(text))])])),
			JsonField("isError", Bool(isError))
		];
		if (error != null) fields.push(JsonField("structuredContent", object([JsonField("error", error)])));
		return object(fields);
	}

	static function failed(id:JsonValue, error:RpcError):JsonValue return envelope(id, JsonField("error", object([
		JsonField("code", Integer(error.code.rawValue)),
		JsonField("message", Text(error.message))
	])));

	static function envelope(id:JsonValue, outcome:JsonField):JsonValue
		return object([JsonField("jsonrpc", Text("2.0")), JsonField("id", id), outcome]);

	static function object(fields:Array<JsonField>):JsonValue return Object(JsonObject.of(fields));
}
