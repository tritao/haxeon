import haxeon.http.HttpClient;
import haxeon.http.HttpExchange;
import haxeon.http.HttpHeader;
import haxeon.http.HttpRequest;
import haxeon.http.HttpServer;
import haxeon.http.HttpServerOptions;
import haxeon.http.HttpServerRequest;
import haxeon.http.HttpWebSocket;
import haxeon.http.HttpWebSocketMessage;
import haxeon.http.HttpWebSocketOptions;
import haxeon.net.TcpServer;
import haxeon.net.TcpSocket;
import haxeon.platform.NativeKitError;
import haxeon.platform.async.AsyncRuntime;
import haxeon.platform.core.Runtime;
import haxeon.platform.event.EventPump;
import nativekit.ffi.NativeKitConstants;
import nativekit.ffi.NativeKitNetTypes.HttpMethod;
import nativekit.ffi.NativeKitTypes.InitOptions;
import std.async.Future;
import std.async.Promise;
import std.async.Timers;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.fs.Files;
import std.fs.Path;
import std.net.TcpStream;
import std.process.Command;
import std.process.Redirect;
import std.test.Expect;
import std.text.Format;
import std.text.StringBuilder;
import std.thread.Thread;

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

/** A request's head outlives its event: headers and address are read here after the handler returned and other events came. */
@:test function httpServerReadsHeadersLater():Void
	withServer((events, server) -> {
		var kept:Array<HttpServerRequest> = [];
		server.onRequest(request -> {
			kept.push(request);
			_ = request.respondText(200, "kept");
		});
		for (number in 0...3) {
			var answer = exchangeRaw(events, server, Bytes.ofString('GET /a/$number?x=1?y HTTP/1.1\r\nHost: h\r\n'
				+ 'X-Number: $number\r\nX-Empty:\r\nx-twice: one\r\nX-Twice: two\r\nConnection: close\r\n\r\n'));
			Expect.that(answer.endsWith("kept"), answer);
		}
		Expect.equal(kept.length, 3);
		for (number => request in kept) {
			Expect.equal(request.path, '/a/$number');
			Expect.equal(request.query, "x=1?y");
			Expect.equal(request.headerValue("x-number") ?? "absent", '$number');
			Expect.equal(request.headerValue("X-EMPTY") ?? "absent", "");
			Expect.equal(request.headerValue("X-Twice") ?? "absent", "one");
			Expect.that(request.headerValue("absent") == null);
			Expect.equal(request.headers.length, 6);
			Expect.equal(request.headers[4].value, "two");
			// The same answers from the decoded headers.
			Expect.equal(request.headerValue("x-number") ?? "absent", '$number');
			Expect.that(request.headerValue("absent") == null);
			Expect.equal(request.remoteAddress, "127.0.0.1");
		}
	});

/** What the head says of a request is read from its own copy, after the handler returned and other requests came. */
@:test function httpServerReadsTheHeadLater():Void
	withServer((events, server) -> {
		var kept:Array<HttpServerRequest> = [];
		server.onRequest(request -> {
			kept.push(request);
			_ = request.respondText(200, "");
		});
		for (line in ["PUT /first?q=1 HTTP/1.1", "GET /second HTTP/1.1"])
			_ = exchangeRaw(events, server,
				Bytes.ofString('$line\r\nHost: h\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi'));
		Expect.equal(kept.length, 2);
		Expect.equal(kept[0].path, "/first");
		Expect.equal(kept[0].target, "/first?q=1");
		Expect.equal(kept[1].path, "/second");
		Expect.equal(kept[1].query, "");
		Expect.equal(kept[0].method, HttpMethod.Put);
		Expect.equal(kept[1].method, HttpMethod.Get);
		for (request in kept) {
			Expect.that(request.hasBody && !request.keepAlive && !request.isWebSocketUpgrade);
			Expect.that(request.contentLength == 2 && request.remotePort > 0);
		}
	});

/** Header bytes that are not UTF-8 reach the program as Latin-1 text, and do not fail its event loop. */
@:test function httpServerTakesAnyHeaderBytes():Void
	withServer((events, server) -> {
		server.onRequest(request -> _ = request.respondText(200, request.headerValue("X-Name") ?? "none",
			"text/x-name"));
		var head = Bytes.ofString("GET / HTTP/1.1\r\nHost: h\r\nX-Name: caf#\r\nConnection: close\r\n\r\n");
		for (index in 0...head.length) {
			if (head.get(index) == "#".code) head.set(index, 0xe9);
		}
		var answer = exchangeRaw(events, server, head);
		Expect.that(answer.endsWith("café") && answer.contains("Content-Type: text/x-name\r\n"), answer);
	});

/** Requests sent with `await`, one after another and at once, to a server that awaits before it answers. */
@:test function httpAsync():Void
	withServer((events, server) -> {
		async function answer(request:HttpServerRequest):Future<Void> {
			await Timers.delay(1);
			_ = request.respondText(request.path == "/lost" ? 404 : 200, 'for ${request.path}');
		}
		server.onRequest(request -> _ = answer(request));
		var client = HttpClient.create(events, true).unwrap();
		defer client.dispose();
		var get = (path:String) -> client.send(new HttpRequest(HttpMethod.Get,
			'http://127.0.0.1:${server.port}$path'));
		AsyncRuntime.run(events, async () -> {
			var first = (await get("/first")).unwrap();
			Expect.equal('${first.statusCode} ${first.body.toString()}', "200 for /first");
			Expect.equal((await get("/lost")).unwrap().statusCode, 404);
			var many = await Future.all([for (index in 0...10) get('/$index')]);
			for (index => response in many)
				Expect.equal(response.unwrap().body.toString(), 'for /$index');
		});
		var port = server.port;
		server.dispose();
		var refused = AsyncRuntime.run(events, () -> client.send(new HttpRequest(HttpMethod.Get,
			'http://127.0.0.1:$port/')));
		Expect.that(refused.match(Err(Network(ConnectionFailed(_)))), "nobody listens");
	});

/** Two servers share a port when both ask for it, and only then. */
@:test function httpServersShareAPort():Void
	withServer((events, alone) -> {
		var options = new HttpServerOptions("127.0.0.1", alone.port);
		Expect.that(HttpServer.start(events, options).isErr(), "a port in use was given to a second server");
		options.reusePort = true;
		Expect.that(HttpServer.start(events, options).isErr(), "a server that did not share its port lost it");

		options.port = 0;
		var first = HttpServer.start(events, options).unwrap();
		defer first.dispose();
		options.port = first.port;
		switch HttpServer.start(events, options) {
			case Ok(second):
				defer second.dispose();
				Expect.equal(second.port, first.port);
				var served = [0, 0];
				for (index => server in [first, second]) {
					server.onRequest(request -> {
						served[index]++;
						_ = request.respondText(200, "shared");
					});
				}
				for (_ in 0...40) {
					var answer = exchangeRaw(events, first,
						Bytes.ofString("GET / HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"));
					Expect.that(answer.endsWith("shared"), answer);
				}
				Expect.equal(served[0] + served[1], 40);
				Expect.that(served[0] > 0 && served[1] > 0, 'one server took every connection: $served');
			// Where the kernel does not spread connections, the first server has the port to itself.
			case Err(_):
		}
	});

/** A query's values are found by their whole decoded name, and decoded as a form's. */
@:test function httpServerReadsQueryValues():Void
	withServer((events, server) -> {
		var seen:Array<HttpServerRequest> = [];
		server.onRequest(request -> {
			seen.push(request);
			_ = request.respondText(200, "ok");
		});
		_ = exchangeRaw(events, server,
			Bytes.ofString("GET /q?nam=x&names=y&name=a+b%20c%C3%A9&name=second&flag&empty=&e%2Bq=1=2"
			+ "&bad=%zz+&&last=end HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"));
		_ = exchangeRaw(events, server, Bytes.ofString("GET /q HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"));
		_ = exchangeRaw(events, server, Bytes.ofString("GET /q? HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"));
		_ = exchangeRaw(events, server,
			Bytes.ofString("GET /a%3Fb?next=/c?d HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"));
		Expect.equal(seen.length, 4);
		Expect.equal(seen[1].path, "/q");
		Expect.equal(seen[2].path, "/q");
		Expect.equal(seen[2].query, "");
		Expect.equal(seen[3].path, "/a%3Fb");
		Expect.equal(seen[3].queryValue("next") ?? "absent", "/c?d");
		var request = seen[0];
		Expect.equal(request.queryValue("name") ?? "absent", "a b cé");
		Expect.equal(request.queryValue("flag") ?? "absent", "");
		Expect.equal(request.queryValue("empty") ?? "absent", "");
		Expect.equal(request.queryValue("e+q") ?? "absent", "1=2");
		Expect.equal(request.queryValue("bad") ?? "absent", "%zz+");
		Expect.equal(request.queryValue("last") ?? "absent", "end");
		Expect.that(request.queryValue("na") == null);
		Expect.that(request.queryValue("Name") == null);
		Expect.that(seen[1].queryValue("name") == null);
	});

/** A body's end is told once, whether it is read before or after NativeKit's event for it, and so is the request's close. */
@:test function httpServerEndsBodyOnce():Void
	withServer((events, server) -> {
		var ends = 0, closes = 0;
		server.onRequest(request -> {
			var size = 0;
			request.onClose(_ -> closes++);
			request.onBodyData((chunk, eof) -> {
				size += chunk.length;
				if (!eof) return;
				ends++;
				_ = request.respondText(200, 'size=$size');
			});
		});
		var rounds = 40;
		for (round in 0...rounds) {
			// Sizes around the buffer a read takes, and one read in many.
			var size = [1, 100, 16383, 16384, 16385, 100000][round % 6];
			var body = "x".repeat(size);
			var head = "POST / HTTP/1.1\r\nHost: h\r\nConnection: close\r\n";
			var answer = exchangeRaw(events, server, Bytes.ofString(round % 2 == 0
				? '${head}Content-Length: $size\r\n\r\n$body'
				: '${head}Transfer-Encoding: chunked\r\n\r\n${Format.hex(size)}\r\n$body\r\n0\r\n\r\n'));
			Expect.that(answer.endsWith('size=$size'), answer);
		}
		while (events.poll()) {}
		Expect.equal(ends, rounds);
		Expect.equal(closes, rounds);
	});

/** `onBodyView` lends every byte of a body once, in order, and tells its end once; a handler may poll while it has a view. */
@:test function httpServerLendsBodyViews():Void
	withServer((events, server) -> {
		var ends = 0, depth = 0;
		server.onRequest(request -> {
			var received = new BytesBuffer();
			request.onBodyView((chunk, eof) -> {
				Expect.equal(++depth, 1);
				var first = chunk.isEmpty() ? 0 : chunk.get(0);
				_ = events.poll();
				// The view still has its own bytes.
				if (!chunk.isEmpty())
					Expect.equal(chunk.get(0), first);
				var copy = chunk.toBytes();
				received.addBytes(copy, 0, copy.length);
				depth--;
				if (!eof)
					return;
				ends++;
				_ = request.respondText(200, received.getBytes().toString());
			});
		});
		var rounds = 24;
		for (round in 0...rounds) {
			var size = [1, 16385, 65535, 65536, 65537, 300000][round % 6];
			// A period that no read is a multiple of, so that a chunk out of place shows.
			var body = "0123456789abcdefghijklmnopqrstuvwxyz".repeat((size / 36).toInt() + 1).utf8Bytes();
			var text = body.text.slice(body.textIndex(0), body.textIndex(size));
			var head = "POST / HTTP/1.1\r\nHost: h\r\nConnection: close\r\n";
			var answer = exchangeRaw(events, server, Bytes.ofString(round % 2 == 0
				? '${head}Content-Length: $size\r\n\r\n$text'
				: '${head}Transfer-Encoding: chunked\r\n\r\n${Format.hex(size)}\r\n$text\r\n0\r\n\r\n'));
			Expect.that(answer.endsWith('\r\n\r\n$text'), 'round $round of $size bytes');
		}
		while (events.poll()) {}
		Expect.equal(ends, rounds);
	});

/** Threads answer with records of their own. */
@:test function httpServerAnswersFromThreads():Void
	withServer((events, server) -> {
		server.onRequest(request -> {
			if (request.path == "/here")
				_ = request.respondText(200, "here", "text/x-here");
			else
				_ = Thread.spawn("http-answer", () -> _ = request.respondText(201, "there", "text/x-there"));
		});
		for (_ in 0...10) {
			var here = exchangeRaw(events, server,
				Bytes.ofString("GET /here HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"));
			Expect.that(here.contains(" 200 ") && here.contains("text/x-here") && here.endsWith("here"), here);
			var there = exchangeRaw(events, server,
				Bytes.ofString("GET /there HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"));
			Expect.that(there.contains(" 201 ") && there.contains("text/x-there") && there.endsWith("there"), there);
		}
	});

/** A WebSocket: the handshake with its options, text and binary echoes, fragments around a Ping, and the client's Close. */
@:test function httpServerUpgradesToWebSocket():Void
	withServer((events, server) -> {
		var log:Array<String> = [];
		var requestClosed = false;
		server.onRequest(request -> {
			request.onClose(_ -> requestClosed = true);
			Expect.that(request.isWebSocketUpgrade);
			Expect.that(request.upgradeWebSocket(new HttpWebSocketOptions("unknown")).isErr());
			var options = new HttpWebSocketOptions("chat");
			options.headers = [new HttpHeader("X-Room", "7")];
			var socket = request.upgradeWebSocket(options).unwrap();
			socket.onMessage((bytes, isText) -> {
				log.push('${isText ? "text" : "binary"} ${bytes.length}');
				_ = isText ? socket.sendText(bytes.toString() + "!") : socket.sendBinary(bytes);
			});
			socket.onClose((code, reason) -> {
				log.push('closed $code $reason ${socket.closed}');
				Expect.that(taken(socket.sendText("late")).match(Err(Network(Closed))));
			});
			_ = socket.sendText("welcome");
		});
		var seen = withWebSocket(events, server, "Sec-WebSocket-Protocol: other, chat\r\n", client -> {
			client.expect(0x81, "welcome");
			client.send(0x81, Bytes.ofString("olá"));
			client.expect(0x81, "olá!");
			var large = Bytes.alloc(70000);
			for (index in 0...large.length)
				large.set(index, index * 7 & 0xff);
			client.send(0x82, large);
			Expect.equal(client.receive(0x82).compare(large), 0);
			client.send(0x01, Bytes.ofString("one "));
			client.send(0x89, Bytes.ofString("beat"));
			client.expect(0x8a, "beat");
			client.send(0x00, Bytes.ofString("two "));
			client.send(0x80, Bytes.ofString("three"));
			client.expect(0x81, "one two three!");
			client.send(0x88, closeBody(1000, "done"));
			Expect.equal(client.receive(0x88).compare(closeBody(1000, "")), 0);
			Expect.that(client.ended());
		});
		Expect.that(seen.startsWith("HTTP/1.1 101 Switching Protocols\r\n"), seen);
		Expect.that(seen.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"), seen);
		Expect.that(seen.contains("Sec-WebSocket-Protocol: chat\r\n") && seen.contains("X-Room: 7\r\n"), seen);
		Expect.equal(log.join(", "), "text 4, binary 70000, text 13, closed 1000 done true");
		Expect.that(requestClosed);
	});

/** The program closes a WebSocket, after what it sent before. */
@:test function httpServerClosesWebSocket():Void
	withServer((events, server) -> {
		var closed = "";
		server.onRequest(request -> {
			var socket = request.upgradeWebSocket().unwrap();
			socket.onClose((code, reason) -> closed = '$code $reason');
			_ = socket.sendBinary(Bytes.ofString("last"));
			_ = socket.ping(Bytes.ofString("p"));
			// Mistakes of the program: a status no endpoint may send, and too long a reason.
			_ = Expect.throws(() -> _ = socket.close(1005));
			_ = Expect.throws(() -> _ = socket.close(4000, "é".repeat(62)));
			Expect.that(socket.close(4000, "bye").isOk());
			Expect.that(taken(socket.sendText("late")).isErr());
		});
		_ = withWebSocket(events, server, "", client -> {
			client.expect(0x82, "last");
			client.expect(0x89, "p");
			Expect.equal(client.receive(0x88).compare(closeBody(4000, "bye")), 0);
			client.send(0x88, closeBody(4000, "seen"));
			Expect.that(client.ended());
		});
		Expect.equal(closed, "4000 seen");
	});

/** What NativeKit refuses of a client reaches the program as the close code, and a lost connection as 1006. */
@:test function httpServerFailsWebSocket():Void
	withServer((events, server) -> {
		var codes:Array<Int> = [];
		server.onRequest(request -> {
			var options = new HttpWebSocketOptions();
			options.maxMessageBytes = 100;
			var socket = request.upgradeWebSocket(options).unwrap();
			socket.onMessage((_, _) -> Expect.that(false, "a refused message was delivered"));
			socket.onClose((code, _) -> codes.push(code));
		});
		var invalid = Bytes.alloc(1);
		invalid.set(0, 0xff);
		_ = withWebSocket(events, server, "", client -> {
			client.send(0x82, Bytes.alloc(101));
			Expect.equal(client.receive(0x88).compare(closeBody(1009, "")), 0);
		});
		_ = withWebSocket(events, server, "", client -> {
			client.send(0x81, invalid);
			Expect.equal(client.receive(0x88).compare(closeBody(1007, "")), 0);
		});
		_ = withWebSocket(events, server, "", client -> {
			client.send(0x83, invalid);
			Expect.equal(client.receive(0x88).compare(closeBody(1002, "")), 0);
		});
		_ = withWebSocket(events, server, "", _ -> {});
		Expect.equal(codes.join(" "), "1009 1007 1002 1006");
	});

/** A program that awaits each message it sends goes no faster than its client reads, after `onRequest` too. */
@:test function httpServerWebSocketDrains():Void
	withServer((events, server) -> {
		var block = Bytes.alloc(65536);
		var total = 400, sent = 0, waits = 0;
		async function push(socket:HttpWebSocket):Future<Void> {
			while (sent < total) {
				var sending = socket.sendBinary(block);
				if (!sending.isComplete())
					waits++;
				(await sending).unwrap();
				sent++;
			}
			socket.close().unwrap();
		}
		server.onRequest(request -> {
			var options = new HttpWebSocketOptions();
			options.writeHighWaterBytes = 100000;
			_ = push(request.upgradeWebSocket(options).unwrap());
		});
		_ = withWebSocket(events, server, "", client -> {
			for (_ in 0...total)
				Expect.equal(client.receive(0x82).length, block.length);
			_ = client.receive(0x88);
		});
		Expect.equal(sent, total);
		Expect.that(waits > 0, "nothing had to wait");
	});

/** A request that is no WebSocket handshake can't be upgraded, and is answered as any other. */
@:test function httpServerRefusesInvalidUpgrades():Void
	withServer((events, server) -> {
		server.onRequest(request -> {
			Expect.that(!request.isWebSocketUpgrade && request.upgradeWebSocket().isErr());
			_ = request.respond(426, Bytes.ofString("refused"), [new HttpHeader("Sec-WebSocket-Version", "13")]);
		});
		for (head in [
			"",
			"Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\n",
			"Upgrade: websocket\r\nSec-WebSocket-Version: 8\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
		]) {
			var answer = exchangeRaw(events, server,
				Bytes.ofString('GET / HTTP/1.1\r\nHost: h\r\nConnection: Upgrade, close\r\n$head\r\n'));
			Expect.that(answer.startsWith("HTTP/1.1 426 ") && answer.endsWith("refused"), answer);
		}
	});

/** Handlers that wait for a timer, a socket and another server's answer are all in progress at once. */
@:test function httpServerAsyncHandlersOverlap():Void
	withServer((events, server) -> {
		var echo = TcpServer.listen(events).unwrap();
		defer echo.dispose();
		echo.onConnection(socket -> socket.onData(bytes -> {
			_ = socket.write(bytes);
			_ = socket.shutdown();
		}));
		var client = HttpClient.create(events, true).unwrap();
		defer client.dispose();
		var get = (path:String) -> client.send(new HttpRequest(HttpMethod.Get,
			'http://127.0.0.1:${server.port}$path'));
		var count = 5, started = 0, answered = 0;
		// Opened by the last of the requests: were they served one after another, none would get past it.
		var gate = new Promise<Void>();
		server.onRequestAsync(async request -> {
			if (request.path == "/leaf") {
				_ = request.respondText(200, 'leaf ${request.query}');
				return;
			}
			started++;
			if (started == count)
				gate.complete();
			await gate.future;
			Expect.equal(answered, 0);
			await Timers.delay(5);
			scoped var socket = (await TcpSocket.connect("127.0.0.1", echo.address.port)).unwrap();
			(await socket.writeAll(Bytes.ofString(request.path))).unwrap();
			var echoed = (await socket.read()).unwrap().toString();
			var leaf = (await get('/leaf?${request.query}')).unwrap().body.toString();
			answered++;
			request.respondText(200, '$echoed $leaf').unwrap();
		});
		AsyncRuntime.run(events, async () -> {
			var answers = await Future.all([for (index in 0...count) get('/$index?$index')]);
			for (index => answer in answers)
				Expect.equal(answer.unwrap().body.toString(), '/$index leaf $index');
		});
		Expect.equal(answered, count);
	});

/** A handler that fails ends its own request, whenever it does, and the server goes on. */
@:test function httpServerAnswersForFailedHandlers():Void
	withServer((events, server) -> {
		async function helper():Future<Void> {
			await Timers.delay(1);
			throw new Exception("helper");
		}
		server.onRequestAsync(async request -> {
			switch request.path {
				case "/now": throw new Exception("now");
				case "/later":
					await Timers.delay(1);
					throw new Exception("later");
				case "/helper": await helper();
				case "/cancelled": await Future.cancelled<Void>();
				case "/answered":
					_ = request.respondText(200, "answered");
					throw new Exception("answered");
				case "/stream":
					request.beginStream().unwrap();
					request.writeStream(Bytes.ofString("begun")).unwrap();
					await Timers.delay(1);
					throw new Exception("stream");
				case _: _ = request.respondText(200, "well");
			}
		});
		var get = (path:String) -> exchangeRaw(events, server,
			Bytes.ofString('GET $path HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n'));
		// Without a handler, a failure is logged.
		var logged = get("/now");
		Expect.that(logged.startsWith("HTTP/1.1 500 "), logged);

		var failures:Array<String> = [];
		server.onError((request, error) -> failures.push('${request.path} ${error.message}'));
		for (path in ["/now", "/later", "/helper", "/cancelled"]) {
			var answer = get(path);
			Expect.that(answer.startsWith("HTTP/1.1 500 ") && answer.endsWith("Internal Server Error"), answer);
		}
		Expect.that(get("/answered").endsWith("answered"));
		var cut = get("/stream");
		Expect.that(cut.contains("begun") && !cut.endsWith("0\r\n\r\n"), cut);
		Expect.that(get("/well").endsWith("well"));
		Expect.equal(failures.join(", "), "/now now, /later later, /helper helper, /answered answered, /stream stream");
	});

/** Answering a client that left while the handler waited is a failure to handle, not a mistake. */
@:test function httpServerAnswersGoneClients():Void
	withServer((events, server) -> {
		var gone = new Promise<Void>(), late = new Promise<Void>();
		var answer = "";
		server.onRequestAsync(async request -> {
			request.onClose(_ -> gone.complete());
			await gone.future;
			Expect.equal(request.headerValue("X-Kept") ?? "absent", "kept");
			answer = switch request.respondText(200, "late") {
				case Err(Network(Closed)): "closed";
				case other: '$other';
			};
			late.complete();
		});
		AsyncRuntime.run(events, async () -> {
			var client = (await TcpSocket.connect("127.0.0.1", server.port)).unwrap();
			(await client.writeAll(Bytes.ofString("GET / HTTP/1.1\r\nHost: h\r\nX-Kept: kept\r\n\r\n"))).unwrap();
			await Timers.delay(20);
			client.dispose();
			await late.future;
		});
		Expect.equal(answer, "closed");
	});

/** Messages received and sent with `await`, those that came before the handler asked for them first, up to the Close. */
@:test function httpServerWebSocketAsync():Void
	withServer((events, server) -> {
		var log:Array<String> = [];
		server.onWebSocket("/socket", async socket -> {
			log.push(socket.request.headerValue("X-Name") ?? "absent");
			// The client sends its first messages meanwhile.
			await Timers.delay(30);
			while (true) {
				switch (await socket.receive()).unwrap() {
					case null: break;
					case Text("last"): log.push("last");
					case Text(text): (await socket.sendText('$text!')).unwrap();
					case Binary(bytes): (await socket.sendBinary(bytes)).unwrap();
				}
			}
			log.push('${socket.closeCode} ${socket.closeReason}');
			Expect.that((await socket.receive()).unwrap() == null);
			Expect.that((await socket.sendText("late")).match(Err(Network(Closed))));
		});
		AsyncRuntime.run(events, async () -> {
			var head = await onWebSocket(server, "X-Name: ana\r\n", client -> {
				client.send(0x81, Bytes.ofString("one"));
				client.send(0x81, Bytes.ofString("olá"));
				client.send(0x82, Bytes.ofString("three"));
				client.expect(0x81, "one!");
				client.expect(0x81, "olá!");
				client.expect(0x82, "three");
				for (index in 0...20) {
					client.send(0x81, Bytes.ofString('$index'));
					client.expect(0x81, '$index!');
				}
				// The Close may come with the last message, and is told after it.
				client.send(0x81, Bytes.ofString("last"));
				client.send(0x88, closeBody(1000, "done"));
				Expect.equal(client.receive(0x88).compare(closeBody(1000, "")), 0);
			});
			Expect.that(head.startsWith("HTTP/1.1 101 "), head);
		});
		while (server.activeConnections() > 0) {
			events.wait(0.002);
			while (events.poll()) {}
		}
		while (events.poll()) {}
		Expect.equal(log.join(", "), "ana, last, 1000 done");
		// Any other request for the path, and any other path, has no handler here.
		var plain = exchangeRaw(events, server,
			Bytes.ofString("GET /socket HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"));
		Expect.that(plain.startsWith("HTTP/1.1 404 "), plain);
	});

/** What ends an async WebSocket: its handler's return or failure, a lost connection, and a protocol error. */
@:test function httpServerEndsWebSocketAsync():Void
	withServer((events, server) -> {
		var ends:Array<String> = [], failures = 0;
		server.onError((_, _) -> failures++);
		server.onWebSocket("/socket", async socket -> {
			while (true) {
				switch await socket.receive() {
					case Ok(Text("return")): return;
					case Ok(Text("throw")): throw new Exception("asked to");
					case Ok(null):
						ends.push("closed");
						return;
					case Ok(_):
					case Err(_):
						ends.push('failed ${socket.closeCode}');
						return;
				}
			}
		});
		for (text => code in ["return" => 1000, "throw" => 1011]) {
			_ = withWebSocket(events, server, "", client -> {
				client.send(0x81, Bytes.ofString(text));
				Expect.equal(client.receive(0x88).compare(closeBody(code, "")), 0);
				client.send(0x88, closeBody(code, ""));
				Expect.that(client.ended());
			});
		}
		Expect.equal(failures, 1);
		_ = withWebSocket(events, server, "", _ -> {});
		_ = withWebSocket(events, server, "", client -> {
			client.send(0x83, Bytes.alloc(1));
			Expect.equal(client.receive(0x88).compare(closeBody(1002, "")), 0);
		});
		Expect.equal(ends.join(", "), "failed 1006, failed 1002");
		// A subprotocol that the client does not offer.
		server.onWebSocket("/socket", _ -> Future.resolvedVoid(), new HttpWebSocketOptions("chat"));
		var refused = exchangeRaw(events, server,
			Bytes.ofString("GET /socket HTTP/1.1\r\nHost: h\r\nUpgrade: websocket\r\n"
			+ "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"));
		Expect.that(refused.startsWith("HTTP/1.1 400 "), refused);
	});

/** A client that sends more than the program receives has to wait, and none of it is lost; nor is what goes to `onMessage`. */
@:test function httpServerWebSocketAsyncHoldsBack():Void
	withServer((events, server) -> {
		var total = 400, size = 65536, sent = 0, received = 0, handled = 0;
		var most = 0;
		var options = new HttpWebSocketOptions();
		options.receiveHighWaterBytes = 100000;
		var ended = new Promise<Void>();
		server.onWebSocket("/socket", async socket -> {
			await Timers.delay(100);
			most = sent;
			for (index in 0...total >> 1) {
				switch (await socket.receive()).unwrap() {
					case Binary(bytes) if (bytes.length == size && bytes.get(0) == index & 0xff): received++;
					case other: Expect.that(false, 'message $index: $other');
				}
			}
			// The rest, of which some wait already, to a handler.
			socket.onMessage((bytes, isText) -> {
				Expect.that(!isText && bytes.get(0) == received + handled & 0xff);
				handled++;
			});
			socket.onClose((_, _) -> ended.complete());
			await ended.future;
		}, options);
		_ = withWebSocket(events, server, "", client -> {
			var block = Bytes.alloc(size);
			for (index in 0...total) {
				block.set(0, index & 0xff);
				client.send(0x82, block);
				sent++;
			}
			client.send(0x88, closeBody(1000, ""));
			_ = client.receive(0x88);
		});
		Expect.equal(received, total >> 1);
		Expect.equal(handled, total >> 1);
		Expect.that(most < total, "the client did not have to wait");
	});

/** `sendBinary` waits for a client that reads slowly, and keeps the order of calls that were not awaited. */
@:test function httpServerWebSocketAsyncDrains():Void
	withServer((events, server) -> {
		var total = 300, waits = 0, cancelled = false;
		var options = new HttpWebSocketOptions();
		options.writeHighWaterBytes = 100000;
		server.onRequestAsync(async request -> {
			var socket = request.upgradeWebSocket(options).unwrap();
			var sending:Array<Future<Result<Void, NativeKitError>>> = [];
			for (index in 0...total) {
				var block = Bytes.alloc(65536);
				block.set(0, index & 0xff);
				var one = socket.sendBinary(block);
				if (!one.isComplete())
					waits++;
				sending.push(one);
			}
			var dropped = socket.sendText("never sent");
			cancelled = dropped.cancel();
			for (one in await Future.all(sending))
				one.unwrap();
			socket.close().unwrap();
		});
		_ = withWebSocket(events, server, "", client -> {
			for (index in 0...total)
				Expect.equal(client.receive(0x82).get(0), index & 0xff);
			_ = client.receive(0x88);
		});
		Expect.that(waits > 0 && cancelled, 'waits=$waits cancelled=$cancelled');
	});

/** What a send that had not to wait answered. */
function taken(sending:Future<Result<Void, NativeKitError>>):Result<Void, NativeKitError>
	return switch sending.outcome {
		case Success(result): result;
		case other: throw new Exception('the send is not over: $other');
	};

function closeBody(code:Int, reason:String):Bytes {
	var text = Bytes.ofString(reason), body = Bytes.alloc(2 + text.length);
	body.set(0, code >> 8);
	body.set(1, code & 0xff);
	body.blit(2, text, 0, text.length);
	return body;
}

/**
 * Upgrades a connection with `extra` headers and runs `script` against it on a thread, polling `events` until that is done
 * and the server let the connection go. Answers the response's head.
 */
function withWebSocket(events:EventPump, server:HttpServer, extra:String, script:(WebSocketClient) -> Void):String {
	final port = server.port;
	final steps:(WebSocketClient) -> Void = script;
	var client = Thread.spawn("websocket-client", () -> {
		scoped var stream = TcpStream.connectTo("127.0.0.1", port, 5).unwrap();
		_ = stream.setReadTimeout(5);
		var socket = new WebSocketClient(stream);
		var head = socket.upgrade(extra);
		steps(socket);
		return head;
	});
	while (!client.isFinished() || server.activeConnections() > 0) {
		events.wait(0.002);
		while (events.poll()) {}
	}
	while (events.poll()) {}
	return client.join();
}

/** Upgrades a connection with `extra` headers, runs `script` against it on a thread, and answers the response's head. */
async function onWebSocket(server:HttpServer, extra:String, escaping script:(WebSocketClient) -> Void):Future<String> {
	final port = server.port;
	return (await Future.offThread(_ -> {
		scoped var stream = TcpStream.connectTo("127.0.0.1", port, 5).unwrap();
		_ = stream.setReadTimeout(5);
		var client = new WebSocketClient(stream);
		var head = client.upgrade(extra);
		script(client);
		return head;
	})).unwrap();
}

/** The client's side of RFC 6455, a frame at a time. */
private class WebSocketClient {
	public function new(final stream:TcpStream) {}

	public function upgrade(extra:String):String {
		stream.write(Bytes.ofString("GET /socket HTTP/1.1\r\nHost: h\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
			+ 'Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n$extra\r\n')).unwrap();
		var head = new StringBuilder();
		while (!head.toString().endsWith("\r\n\r\n"))
			head.append(read(1).toString());
		return head.toString();
	}

	/** Sends `payload` as a masked frame whose first byte is `first`. */
	public function send(first:Int, payload:Bytes):Void {
		var frame = new BytesBuffer();
		frame.addByte(first);
		if (payload.length < 126)
			frame.addByte(0x80 | payload.length);
		else {
			frame.addByte(0x80 | 127);
			for (index in 0...8)
				frame.addByte(index < 4 ? 0 : payload.length >> (56 - index * 8) & 0xff);
		}
		var mask = [0x12, 0x34, 0x56, 0x78];
		for (byte in mask)
			frame.addByte(byte);
		for (index in 0...payload.length)
			frame.addByte(payload.get(index) ^ mask[index & 3]);
		stream.write(frame.getBytes()).unwrap();
	}

	/** The payload of the next frame, whose first byte must be `first`. */
	public function receive(first:Int):Bytes {
		var head = read(2);
		Expect.equal(head.get(0), first);
		var size = head.get(1), more = size == 126 ? read(2) : size == 127 ? read(8) : Bytes.alloc(0);
		if (more.length > 0) {
			size = 0;
			for (index in 0...more.length)
				size = size << 8 | more.get(index);
		}
		return read(size);
	}

	public function expect(first:Int, text:String):Void
		Expect.equal(receive(first).toString(), text);

	/** Whether the server closed the connection, with nothing before that. */
	public function ended():Bool
		return stream.read(Bytes.alloc(1)).unwrapOr(0) == 0;

	function read(size:Int):Bytes {
		var bytes = Bytes.alloc(size), got = 0;
		while (got < size) {
			var piece = Bytes.alloc(size - got), count = stream.read(piece).unwrap();
			Expect.that(count > 0, "the server closed the connection");
			bytes.blit(got, piece, 0, count);
			got += count;
		}
		return bytes;
	}
}

function withServer(run:(EventPump, HttpServer) -> Void):Void {
	scoped var runtime = Runtime.startNative(new InitOptions {
		api_version = NativeKitConstants.NK_API_VERSION,
		event_queue_capacity = 256
	});
	switch HttpServer.start(runtime.events) {
		case Ok(server):
			defer server.dispose();
			run(runtime.events, server);
		case Err(Unsupported(_)):
		case Err(error):
			Expect.that(false, error.describe());
	}
}

/** Sends `request` as it is from a thread, polls `events` until the server closed the connection, and answers what came back. */
function exchangeRaw(events:EventPump, server:HttpServer, request:Bytes):String {
	final port = server.port;
	var client = Thread.spawn("http-raw-client", () -> {
		scoped var stream = TcpStream.connectTo("127.0.0.1", port, 5).unwrap();
		_ = stream.setReadTimeout(5);
		stream.write(request).unwrap();
		var received = new BytesBuffer(), piece = Bytes.alloc(4096);
		while (true) {
			var count = stream.read(piece).unwrapOr(0);
			if (count == 0)
				return received.getBytes().toString();
			received.addBytes(piece, 0, count);
		}
	});
	while (!client.isFinished()) {
		events.wait(0.002);
		while (events.poll()) {}
	}
	return client.join();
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
			var buffered = client.exchange(request);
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
			// Its body would be lost: only an exchange gives it.
			_ = Expect.throws(() -> _ = client.send(request));
			var streamed = client.exchange(request);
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
			var getEx = client.exchange(getReq);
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
			var postEx = client.exchange(postReq);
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
			var rangeEx = client.exchange(rangeReq);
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
			var sseEx = client.exchange(sseReq);
			var sseOk = false;
			sseEx.complete.onComplete(outcome -> switch outcome {
				case Success(Ok(resp)):
					var text = resp.body.toString();
					sseOk = resp.statusCode == 200 && text.contains("event: notice\nid: 1\ndata: hello-haxeon\n\n");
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
