import haxeon.http.HttpClient;
import haxeon.http.HttpExchange;
import haxeon.http.HttpRequest;
import haxeon.platform.app.Runtime;
import haxeon.platform.event.EventPump;
import nativekit.ffi.NativeKitConstants;
import nativekit.ffi.NativeKitNetTypes.HttpMethod;
import nativekit.ffi.NativeKitTypes.InitOptions;
import std.bytes.Bytes;
import std.process.Command;
import std.process.Redirect;
import std.test.Expect;
import std.text.StringBuilder;

/**
 * Loopback contract test for HttpClient: a buffered request's response and its copied headers, and a streaming one's
 * body through onData, each answered through the event pump.
 */
@:test function httpLoopback():Void {
	var initOptions = new InitOptions();
	initOptions.set_api_version(NativeKitConstants.NK_API_VERSION);
	initOptions.set_event_queue_capacity(32);
	scoped var runtime = Runtime.startNative(initOptions);
	Expect.that(HttpLoopback.run(runtime.events), "HTTP loopback contract failed");
}

private class HttpLoopback {
	public static function run(events:EventPump):Bool {
		// The loopback server is a Node script; without Node there is nothing to answer, and the test has nothing to check.
		var fixture = switch new Command("node").arg("http-fixture.mjs").stdout(Redirect.Pipe).spawn() {
			case Ok(child): child;
			case Err(_): return true;
		};
		var stdout = fixture.stdout;
		if (stdout == null) {
			fixture.kill();
			trace("the HTTP fixture has no stdout pipe");
			return false;
		}
		var port = Bytes.alloc(16),
			read = stdout.readWithin(10.0, port).unwrapOr(0),
			fixturePort = Int.parse(StringTools.trim(port.getString(0, read))).unwrapOr(0);
		if (fixturePort <= 0) {
			fixture.kill();
			trace("the HTTP fixture did not say its port");
			return false;
		}
		var passed = exchange(events, fixturePort);
		fixture.kill();
		fixture.close();
		return passed;
	}

	static function exchange(events:EventPump, fixturePort:Int):Bool {
		var client = switch HttpClient.create(events, true) {
			case Ok(created): created;
			case Err(Unsupported(_)): return true;
			case Err(error):
				trace("HTTP client creation failed: " + error.describe());
				return false;
		};
		var result = false;
		try {
			var request = new HttpRequest(HttpMethod.Post, 'http://127.0.0.1:$fixturePort/relay/ticket')
				.header("Content-Type", "application/json");
			request.body = Bytes.ofString('{"ticket":true}');
			request.timeoutSeconds = 3;
			request.maxResponseBytes = 4096;
			var buffered = client.send(request);
			var headersOk = false, completeOk = false;
			buffered.response.onComplete(outcome -> switch outcome {
				case Success(Ok(response)): headersOk = response.statusCode == 201 && response.body.length == 0;
				case _:
			});
			buffered.complete.onComplete(outcome -> switch outcome {
				case Success(Ok(response)):
					var token = "", state = "";
					for (header in response.headers) {
						if (header.name.toLowerCase() == "x-relay-token") token = header.value;
						if (header.name.toLowerCase() == "x-relay-state") state = header.value;
					}
					completeOk = response.statusCode == 201 && token == "alpha" && state == "beta"
						&& response.body.toString() == "ticket-ok";
				case other:
					trace("buffered HTTP request ended " + other);
			});
			await(events, buffered);

			request.streaming = true;
			var streamed = client.send(request);
			var body = new StringBuilder();
			streamed.onData(piece -> body.append(piece.toString()));
			var streamOk = false;
			streamed.complete.onComplete(outcome -> switch outcome {
				case Success(Ok(response)): streamOk = response.statusCode == 201 && body.toString() == "ticket-ok";
				case other:
					trace("streaming HTTP request ended " + other);
			});
			await(events, streamed);
			result = headersOk && completeOk && streamOk;
			if (!result)
				trace('HttpClient smoke incomplete: headers $headersOk, complete $completeOk, stream $streamOk '
					+ 'body "${body.toString()}"');
		} catch (error:Exception) {
			trace("HttpClient smoke failed: " + error);
			result = false;
		}
		client.dispose();
		return result;
	}

	static function await(events:EventPump, exchange:HttpExchange):Void
		for (_ in 0...400) {
			events.wait(0.01);
			while (events.poll()) {}
			if (exchange.isComplete())
				return;
		}
}
