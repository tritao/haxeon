import haxeon.mcp.CommandError;
import haxeon.mcp.CommandRegistry;
import haxeon.mcp.McpProtocol;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.rpc.ServiceDispatch;
import std.rpc.ServiceDispatch.ProgressReporter;
import std.test.Expect;

@:wire struct AddRequest {
	public final a:Int;
	public final b:Int;
}

@:wire struct AddResponse {
	public final sum:Int;
}

@:wire struct CountRequest {
	public final steps:Int;
}

interface MathService {
	/** Adds two integers. */
	@:name("math.add") @:readOnly function add(request:AddRequest):Result<AddResponse, CommandError>;

	/** Counts up and emits progress notifications. */
	@:name("math.count") function count(request:CountRequest,
			progress:ProgressReporter):Result<AddResponse, CommandError>;
}

private class MathHandler implements MathService {
	public function new() {}

	public function add(request:AddRequest):Result<AddResponse, CommandError> {
		if (request.a < 0) return Err(CommandError("negative_input", "a must be non-negative", 'got ${request.a}'));
		return Ok(AddResponse(request.a + request.b));
	}

	public function count(request:CountRequest, progress:ProgressReporter):Result<AddResponse, CommandError> {
		for (i in 0...request.steps) progress.report(i + 1, request.steps, 'step ${i + 1}');
		return Ok(AddResponse(request.steps));
	}
}

function makeServer():McpProtocol {
	final registry = new CommandRegistry();
	registry.register(ServiceDispatch.of<MathService>(new MathHandler()));
	return new McpProtocol(registry, "1.2.3", "demo-server");
}

function ask(server:McpProtocol, message:String):JsonValue {
	final raw = server.handle(message);
	if (raw == null) throw new Exception('No response to $message');
	return Json.parse(raw).unwrap();
}

@:test function commandErrorFormatsWithAndWithoutDetails():Void {
	Expect.equal(CommandError("not_found", "Missing item").toString(), "not_found: Missing item");
	Expect.equal(CommandError("not_found", "Missing item", "id=42").toString(), "not_found: Missing item (id=42)");
}

@:test function commandRegistryRejectsDuplicatesAndDispatchesByName():Void {
	final registry = new CommandRegistry();
	final methods = ServiceDispatch.of<MathService>(new MathHandler());
	registry.register(methods);
	Expect.equal(registry.list().length, 2);
	Expect.equal(registry.list()[0].name, "math.add");
	Expect.that(registry.find("math.add") != null && registry.find("add") == null);

	var duplicate = false;
	try registry.register(methods) catch (_:Exception) duplicate = true;
	Expect.that(duplicate && registry.list().length == 2);

	final missing = registry.dispatchJson("math.nope", Object(JsonObject.of([])));
	Expect.that(missing.match(Err(InvalidArgs('Unknown command "math.nope"'))));

	final ok = registry.dispatchJson("math.add", Object(JsonObject.of([
		JsonField("a", Integer(3)),
		JsonField("b", Integer(4))
	])));
	Expect.that(ok.unwrap().field("sum")?.asInteger() == 7);
}

@:test function mcpProtocolHandlesLifecycleToolsErrorsAndProgress():Void {
	final mcp = makeServer();

	final init = ask(mcp,
		'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}');
	Expect.equal(init.toString(),
		'{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"demo-server","version":"1.2.3"}}}');

	final fallback = ask(mcp,
		'{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}');
	Expect.equal(fallback.field("result")?.field("protocolVersion")?.asText() ?? "", "2025-11-25");

	Expect.that(mcp.handle('{"jsonrpc":"2.0","method":"notifications/initialized"}') == null);
	Expect.equal(ask(mcp, '{"jsonrpc":"2.0","id":"p","method":"ping"}').toString(),
		'{"jsonrpc":"2.0","id":"p","result":{}}');

	final listed = ask(mcp, '{"jsonrpc":"2.0","id":3,"method":"tools/list"}');
	Expect.equal(listed.field("result")?.field("tools")?.at(0)?.field("name")?.asText() ?? "", "math.add");
	Expect.that(listed.field("result")?.field("tools")?.at(0)?.field("annotations")?.field("readOnlyHint")?.asBool()
		== true);

	// Successful tool call
	final added = ask(mcp,
		'{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"math.add","arguments":{"a":10,"b":5}}}');
	Expect.that(added.field("result")?.field("isError")?.asBool() == false);
	Expect.equal(added.field("result")?.field("content")?.at(0)?.field("text")?.asText() ?? "", '{"sum":15}');

	// Domain error becomes isError=true with structuredContent.error
	final refused = ask(mcp,
		'{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"math.add","arguments":{"a":-1,"b":5}}}');
	Expect.that(refused.field("result")?.field("isError")?.asBool() == true);
	Expect.equal(refused.field("result")?.field("structuredContent")?.field("error")?.field("code")?.asText() ?? "",
		"negative_input");

	// Progress notifications emitted before final answer
	final notices:Array<String> = [];
	final rawCount =
		mcp.handle('{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"math.count","arguments":{"steps":2},"_meta":{"progressToken":"tok-1"}}}',
		msg -> notices.push(msg));
	Expect.that(rawCount != null);
	Expect.equal(notices.length, 2);
	Expect.that(notices[0].contains('"notifications/progress"') && notices[0].contains('"tok-1"'));

	// Protocol error codes
	Expect.that(ask(mcp, '{"jsonrpc":').field("error")?.field("code")?.asInteger() == -32700);
	Expect.that(ask(mcp, '[]').field("error")?.field("code")?.asInteger() == -32600);
	Expect.that(ask(mcp,
		'{"jsonrpc":"2.0","id":7,"method":"unknown"}').field("error")?.field("code")?.asInteger() == -32601);
	Expect.that(ask(mcp, '{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"nope"}}')
		.field("error")?.field("code")?.asInteger() == -32602);
}
