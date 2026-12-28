import haxeon.agent.*;
import haxeon.agent.nativekit.NativeKitHttpTransport;
import haxeon.http.HttpServer;
import haxeon.http.HttpServerRequest;
import haxeon.platform.core.Runtime;
import haxeon.platform.event.EventPump;
import nativekit.ffi.NativeKitConstants;
import nativekit.ffi.NativeKitNetTypes.HttpMethod;
import nativekit.ffi.NativeKitTypes.InitOptions;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.test.Expect;
import std.time.Instant;

/**
 * The transport against an HTTP server of this process on the loopback interface, both answered through one event pump. No test
 * reaches another host.
 */
/** Two model turns with a tool call between them: what the transport posts, and what the agent makes of the streamed replies. */
@:test function agentRunsAToolOverHttp():Void
	withModel((events, model) -> {
		var transport = NativeKitHttpTransport(events, true);
		defer transport.dispose();
		var tool = new EchoTool(), log:Array<String> = [];
		var agent = new Agent(new AgentOptions(new AnthropicProvider(transport, "sk-test", model.url), "test-model",
			"be brief", [tool], new FullAccessPolicy()));
		agent.onEvent = event -> switch event {
			case TextDelta(text): log.push('text:$text');
			case ToolStarted(call): log.push('tool:${call.id}');
			case ToolCompleted(_, result): log.push('result:${result.content}');
			case RunEnded(reason): log.push('end:${describe(reason)}');
			case _:
		};
		model.answer = (call, request) -> {
			request.beginStream(200, true).unwrap();
			if (call == 1) {
				sse(request, "content_block_start",
					'{"content_block":{"type":"tool_use","id":"toolu_1","name":"echo","input":{}}}');
				sse(request, "content_block_delta",
					'{"delta":{"type":"input_json_delta","partial_json":"{\\"text\\":"}}');
				sse(request, "content_block_delta",
					'{"delta":{"type":"input_json_delta","partial_json":"\\"olá\\"}"}}');
				sse(request, "content_block_stop", "{}");
				sse(request, "message_delta", '{"delta":{"stop_reason":"tool_use"}}');
			} else {
				text(request, "It said ");
				text(request, "olá");
				sse(request, "message_delta", '{"delta":{"stop_reason":"end_turn"}}');
			}
			sse(request, "message_stop", "{}");
			request.endStream().unwrap();
		};
		Expect.that(agent.send("say olá"));
		pump(events, () -> agent.state == Idle);

		Expect.equal(log.join(" | "), "tool:toolu_1 | result:echo:olá | text:It said  | text:olá | end:end_turn");
		Expect.equal(tool.runs, 1);
		Expect.equal(model.calls.length, 2);
		for (call in model.calls) {
			Expect.that(call.method == HttpMethod.Post, "a model request is a POST");
			Expect.equal(call.path, "/v1/messages");
			Expect.equal(call.key ?? "absent", "sk-test");
			Expect.equal(call.contentType ?? "absent", "application/json");
		}
		Expect.that(model.calls[0].body.contains("say olá") && !model.calls[0].body.contains("tool_result"),
			model.calls[0].body);
		// The second turn carries the call and its result back to the model.
		Expect.that(model.calls[1].body.contains('"tool_use_id":"toolu_1"')
			&& model.calls[1].body.contains('"content":"echo:olá"'),
			model.calls[1].body);
	});

/** The sink has a piece while the server still holds the response open, so the body is streamed and not collected. */
@:test function piecesArriveBeforeTheEnd():Void
	withModel((events, model) -> {
		var transport = NativeKitHttpTransport(events, true);
		defer transport.dispose();
		var sink = new RecordingSink(), open:Null<HttpServerRequest> = null;
		model.answer = (_, request) -> {
			request.beginStream().unwrap();
			request.writeStream(Bytes.ofString("first,")).unwrap();
			open = request;
		};
		_ = transport.postStream(post(model.url), sink);
		Expect.equal(sink.log(), "");
		pump(events, () -> sink.body == "first,");
		Expect.equal(sink.log(), "200 first,");
		var request = open ?? throw new Exception("the server had no request");
		request.writeStream(Bytes.ofString("second")).unwrap();
		request.endStream().unwrap();
		pump(events, () -> sink.ended());
		Expect.equal(sink.log(), "200 first,second complete");
	});

/** An error status is a response: its body reaches the provider, which reports the API's message. */
@:test function errorStatusReachesTheProvider():Void
	withModel((events, model) -> {
		var transport = NativeKitHttpTransport(events, true);
		defer transport.dispose();
		model.answer = (_, request) -> _ = request.respondText(401, '{"error":{"message":"invalid x-api-key"}}',
			"application/json");
		var agent = new Agent(new AgentOptions(new AnthropicProvider(transport, "bad", model.url), "test-model", "",
			[], new FullAccessPolicy()));
		var ended = "";
		agent.onEvent = event -> if (event is RunEnded(reason)) ended = describe(reason);
		Expect.that(agent.send("hi"));
		pump(events, () -> agent.state == Idle);
		Expect.equal(ended, "failed: Model request failed (HTTP 401): invalid x-api-key");
	});

/** Cancelling closes the connection, which the server sees, and the sink hears nothing more. */
@:test function cancelClosesTheRequest():Void
	withModel((events, model) -> {
		var transport = NativeKitHttpTransport(events, true);
		defer transport.dispose();
		var sink = new RecordingSink(), closed = false;
		model.answer = (_, request) -> {
			request.onClose(_ -> closed = true);
			request.beginStream().unwrap();
			request.writeStream(Bytes.ofString("begun")).unwrap();
		};
		var running = transport.postStream(post(model.url), sink);
		pump(events, () -> sink.body == "begun");
		running.cancel();
		running.cancel();
		pump(events, () -> closed);
		Expect.equal(sink.log(), "200 begun");
	});

/** A request that cannot be made fails through its sink once, at a later poll and not from `postStream`. */
@:test function requestsThatCannotStartFailLater():Void
	withModel((events, model) -> {
		function failure(transport:NativeKitHttpTransport, url:String):String {
			var sink = new RecordingSink();
			_ = transport.postStream(post(url), sink);
			Expect.equal(sink.log(), "");
			pump(events, () -> sink.ended());
			return sink.log();
		}
		var secure = NativeKitHttpTransport(events);
		defer secure.dispose();
		var refused = failure(secure, model.url);
		Expect.that(refused.startsWith("failed: "), 'plain HTTP without allowHttp: $refused');

		var transport = NativeKitHttpTransport(events, true);
		// Nobody listens on the port of a server that has closed.
		var gone = HttpServer.start(events).unwrap(), port = gone.port;
		gone.dispose();
		var unanswered = failure(transport, 'http://127.0.0.1:$port/');
		Expect.that(unanswered.startsWith("failed: Network error: "), unanswered);

		transport.dispose();
		Expect.equal(failure(transport, model.url), "failed: The HTTP transport is closed");
		// Cancelled before that poll, it says nothing.
		var sink = new RecordingSink(), polled = false;
		transport.postStream(post(model.url), sink).cancel();
		events.post(() -> polled = true);
		pump(events, () -> polled);
		Expect.equal(sink.log(), "");
		Expect.equal(model.calls.length, 0);
	});

private typedef ModelCall = {
	final method:HttpMethod;
	final path:String;
	final key:Null<String>;
	final contentType:Null<String>;
	final body:String;
}

/** The model's side: a server that notes each request with its whole body, then has `answer` respond to it. */
private class ModelServer {
	public final url:String;
	public final calls:Array<ModelCall> = [];

	/** Answers the request numbered `call`, from 1. */
	public var answer:(call:Int, request:HttpServerRequest) -> Void = (_, request) -> _ = request.respondText(500,
		"no answer");

	public function new(server:HttpServer) {
		url = 'http://127.0.0.1:${server.port}';
		server.onRequest(request -> {
			var body = new BytesBuffer();
			request.onBodyData((piece, eof) -> {
				body.addBytes(piece, 0, piece.length);
				if (!eof)
					return;
				calls.push({
					method: request.method,
					path: request.path,
					key: request.headerValue("x-api-key"),
					contentType: request.headerValue("content-type"),
					body: body.getBytes().toString()
				});
				answer(calls.length, request);
			});
		});
	}
}

private class EchoTool extends AgentTool {
	public var runs = 0;

	public function new()
		super("echo", "Echo the text back", new ToolSchema().string("text", "Text to echo"), ReadOnly);

	override function execute(input:JsonObject, context:ToolContext, done:(ToolResult) -> Void):Void {
		runs++;
		done(ToolResult.ok("echo:" + input.string("text")));
	}
}

/** What a sink was told, in order; body pieces, whose sizes are the network's, are joined. */
private class RecordingSink implements HttpStreamSink {
	public var body = "";

	var status = "";
	var ends = "";

	public function new() {}

	public function headers(status:Int):Void
		this.status += '$status ';

	public function chunk(bytes:Bytes):Void
		body += ended() ? "(after the end)" : bytes.toString();

	public function complete():Void
		ends += " complete";

	public function fail(message:String):Void
		ends += 'failed: $message';

	public function ended():Bool
		return ends != "";

	public function log():String
		return status + body + ends;
}

function post(url:String):HttpStreamRequest
	return new HttpStreamRequest(url, [new HttpHeaderField("content-type", "text/plain")], "ping");

function sse(request:HttpServerRequest, name:String, data:String):Void
	request.sendSse(data, name).unwrap();

function text(request:HttpServerRequest, piece:String):Void
	sse(request, "content_block_delta", '{"delta":{"type":"text_delta","text":"$piece"}}');

function describe(reason:StopReason):String
	return switch reason {
		case EndTurn: "end_turn";
		case ToolCalls: "tools";
		case MaxTokens: "max_tokens";
		case Aborted: "aborted";
		case Failed(message): 'failed: $message';
	};

/** Polls `events` until `done`, or fails after ten seconds. */
function pump(events:EventPump, done:() -> Bool):Void {
	var start = Instant.now();
	while (!done()) {
		Expect.that(start.elapsed() < 10, "the transport did not get there in ten seconds");
		events.wait(0.01);
		while (events.poll()) {}
	}
}

/** Runs `run` with a runtime of its own and a model server on the loopback interface. */
function withModel(run:(EventPump, ModelServer) -> Void):Void {
	scoped var runtime = Runtime.startNative(new InitOptions {
		api_version = NativeKitConstants.NK_API_VERSION,
		event_queue_capacity = 256
	});
	var server = HttpServer.start(runtime.events).unwrap();
	defer server.dispose();
	run(runtime.events, new ModelServer(server));
}
