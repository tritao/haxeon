import haxeon.http.HttpClient;
import haxeon.http.HttpExchange;
import haxeon.http.HttpRequest;
import haxeon.http.HttpServer;
import haxeon.http.HttpServerOptions;
import haxeon.platform.app.Runtime;
import haxeon.platform.event.EventPump;
import nativekit.ffi.NativeKitConstants;
import nativekit.ffi.NativeKitNetTypes.HttpMethod;
import nativekit.ffi.NativeKitTypes.InitOptions;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.fs.Files;
import std.fs.Path;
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

/**
 * End-to-end smoke test for NativeKit's nk_http_server (ADR 0020): start server, serve GET,
 * pull-stream a POST upload, serve a Range file via uv_fs_sendfile, stream SSE, and shut down.
 */
@:test function httpServerSmoke():Void {
	var initOptions = new InitOptions();
	initOptions.set_api_version(NativeKitConstants.NK_API_VERSION);
	initOptions.set_event_queue_capacity(256);
	scoped var runtime = Runtime.startNative(initOptions);
	Expect.that(HttpServerSmoke.run(runtime.events), "HTTP server smoke test failed");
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
			fixturePort = Int.parse(port.getString(0, read).trim()).unwrapOr(0);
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
			if (!result) {
				trace('HttpClient smoke incomplete: headers $headersOk, complete $completeOk, stream $streamOk '
					+ 'body "${body.toString()}"');
			}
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

private class HttpServerSmoke {
	public static function run(events:EventPump):Bool {
		var options = new HttpServerOptions("127.0.0.1", 0);
		options.bodyBufferBytes = 8192;
		var server = switch HttpServer.start(events, options) {
			case Ok(created): created;
			case Err(Unsupported(_)): return true;
			case Err(error):
				trace("HttpServer.start failed: " + error.describe());
				return false;
		};
		var client = switch HttpClient.create(events, true) {
			case Ok(created): created;
			case Err(Unsupported(_)):
				server.dispose();
				return true;
			case Err(error):
				server.dispose();
				trace("HttpClient.create failed: " + error.describe());
				return false;
		};

		var tempFile = 'haxeon_http_server_smoke_${server.port}.bin';
		var filePayload = Bytes.alloc(8192);
		for (i in 0...filePayload.length)
			filePayload.set(i, (i * 19 + 7) & 0xff);
		var tempPath = Path.of(tempFile);
		if (Files.write(tempPath, filePayload) is Err(err)) {
			client.dispose();
			server.dispose();
			trace("Failed to write temp file: " + err);
			return false;
		}

		server.onRequest(req -> {
			if (req.path == "/ping") {
				var header = req.headerValue("X-Probe") ?? "";
				_ = req.respondText(200, 'pong:${req.query}:$header');
			} else if (req.path == "/upload") {
				var acc = new BytesBuffer();
				req.onBodyData((chunk, eof) -> {
					if (chunk.length > 0)
						acc.addBytes(chunk, 0, chunk.length);
					if (eof) {
						var bytes = acc.getBytes();
						var sum = 0;
						for (i in 0...bytes.length)
							sum = (sum + bytes.get(i)) & 0x7fffffff;
						_ = req.respondText(200, '${bytes.length}:$sum');
					}
				});
			} else if (req.path == "/file") {
				_ = req.respondFile(tempFile, true, "application/octet-stream");
			} else if (req.path == "/sse") {
				_ = req.beginStream(200, true);
				_ = req.sendSse("hello-haxeon", "notice", "1");
				_ = req.endStream();
			} else {
				_ = req.respondText(404, "not-found");
			}
		});

		var ok = false;
		try {
			var baseUrl = 'http://127.0.0.1:${server.port}';

			// 1) Basic GET + query + header
			var getReq = new HttpRequest(HttpMethod.Get, '$baseUrl/ping?v=42').header("X-Probe", "ok");
			getReq.timeoutSeconds = 5;
			var getEx = client.send(getReq);
			var getOk = false;
			getEx.complete.onComplete(outcome -> switch outcome {
				case Success(Ok(resp)): getOk = resp.statusCode == 200 && resp.body.toString() == "pong:v=42:ok";
				case other: trace("GET failed: " + other);
			});
			await(events, getEx);

			// 2) Streamed 64 KiB upload with pull-stream backpressure
			var uploadBytes = Bytes.alloc(65536);
			var expectedSum = 0;
			for (i in 0...uploadBytes.length) {
				var b = (i * 31 + 3) & 0xff;
				uploadBytes.set(i, b);
				expectedSum = (expectedSum + b) & 0x7fffffff;
			}
			var postReq = new HttpRequest(HttpMethod.Post, '$baseUrl/upload');
			postReq.body = uploadBytes;
			postReq.timeoutSeconds = 5;
			var postEx = client.send(postReq);
			var uploadOk = false;
			postEx.complete.onComplete(outcome -> switch outcome {
				case Success(Ok(resp)):
					uploadOk = resp.statusCode == 200 && resp.body.toString() == '65536:$expectedSum';
				case other: trace("POST upload failed: " + other);
			});
			await(events, postEx);

			// 3) Zero-copy Range file response (206 Partial Content)
			var rangeReq = new HttpRequest(HttpMethod.Get, '$baseUrl/file').header("Range", "bytes=1024-3071");
			rangeReq.timeoutSeconds = 5;
			var rangeEx = client.send(rangeReq);
			var rangeOk = false;
			rangeEx.complete.onComplete(outcome -> switch outcome {
				case Success(Ok(resp)):
					var matches = resp.statusCode == 206 && resp.body.length == 2048;
					if (matches) {
						for (i in 0...2048) {
							if (resp.body.get(i) != filePayload.get(1024 + i)) {
								matches = false;
								break;
							}
						}
					}
					rangeOk = matches;
				case other: trace("Range GET failed: " + other);
			});
			await(events, rangeEx);

			// 4) SSE streamed response
			var sseReq = new HttpRequest(HttpMethod.Get, '$baseUrl/sse');
			sseReq.timeoutSeconds = 5;
			var sseEx = client.send(sseReq);
			var sseOk = false;
			sseEx.complete.onComplete(outcome -> switch outcome {
				case Success(Ok(resp)):
					var text = resp.body.toString();
					sseOk = resp.statusCode == 200 && text.indexOf("event: notice\nid: 1\ndata: hello-haxeon\n\n") >= 0;
				case other: trace("SSE GET failed: " + other);
			});
			await(events, sseEx);

			ok = getOk && uploadOk && rangeOk && sseOk;
			if (!ok)
				trace('HttpServerSmoke failed: get=$getOk upload=$uploadOk range=$rangeOk sse=$sseOk');
		} catch (error:Exception) {
			trace("HttpServerSmoke threw: " + error);
			ok = false;
		}

		client.dispose();
		server.dispose();
		_ = Files.delete(tempPath);
		return ok;
	}

	static function await(events:EventPump, exchange:HttpExchange):Void
		for (_ in 0...500) {
			events.wait(0.01);
			while (events.poll()) {}
			if (exchange.isComplete())
				return;
		}
}
