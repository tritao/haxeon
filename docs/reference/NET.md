# Networking

`std.net` opens TCP connections, listens for them, and sends and receives UDP datagrams, over IPv4 and IPv6, on
HashLink and the C backend. It is not available on Wasm, which has no sockets until its host offers them.

```haxe
import std.net.TcpStream;

/** The first line a server sends when one connects. */
function banner(host:String, port:Int):Result<String, String> {
	scoped var stream = switch TcpStream.connectTo(host, port, 5) {
		case Ok(connected): connected;
		case Err(error): return Err('cannot connect: ${error.describe()}');
	};
	return switch new std.io.BufferedReader(stream).readLine() {
		case Ok(line): Ok(line ?? "");
		case Err(error): Err('cannot read: ${error.describe()}');
	};
}
```

## Errors

Opening fails with a `NetError`, where the cases matter: `NotFound` (a name with no address), `ConnectionRefused`,
`Unreachable`, `AddressInUse`, `AddressNotAvailable`, `PermissionDenied`, `TimedOut`, `Unsupported`, and
`Io(code, message)`. Once open, a socket fails as every stream does, with a `std.io.IoError` ([Streams](IO.md)):
`Closed` when the peer reset the connection, `TimedOut` past a timeout.

## Addresses

- `IpAddress.parse(text)` reads dotted IPv4 (`"127.0.0.1"`) or IPv6 (`"::1"`), or answers null; `toString` writes
  RFC 5952's shortest form. `IpAddress.loopback(v6)` and `IpAddress.any(v6)` are the loopback and every-interface
  addresses. `isV6`, `isLoopback` and `equals` answer for an address.
- `new SocketAddress(ip, port)` is an address and a port, written `127.0.0.1:80` or `[::1]:80`.
- `Dns.resolve(name)` answers every address a name has, in the order the system prefers; an address written as text is
  itself. `Dns.reverse(ip)` answers the name an address resolves back to, and `Dns.hostName()` the machine's own.

## TCP

- `TcpStream.connect(address, timeoutSeconds)` connects to an address; `TcpStream.connectTo(name, port, timeoutSeconds)`
  tries each address the name resolves to in turn. A timeout of -1 waits as long as the system does.
- A `TcpStream` is a `Reader` and a `Writer`: `read`, `readAll`, `readText`, `write`, `writeText`. A read answers 0 once
  the peer has shut its side down. `setReadTimeout(seconds)` and `setWriteTimeout(seconds)` make a read or a write that
  waits longer fail with `TimedOut` (0 waits as long as it takes). `shutdown(Read | Write | Both)` ends a direction;
  `localAddress()` and `peerAddress()` answer the two ends.
- `TcpListener.bind(address, backlog)` listens; `accept()` answers the next connection, waiting for one. Binding port 0
  picks a free port, which `localAddress()` reports.

## UDP

- `UdpSocket.bind(address)` opens a socket; `sendTo(buffer, to)` sends one datagram, and `receiveFrom(buffer)` answers
  the next one's length and sender. A datagram longer than the buffer is cut to it; datagrams arrive whole or not at all,
  in any order.
- `connect(peer)` fixes the socket's peer: `send(buffer)` goes to it, and `receive(buffer)` takes only its datagrams.

Every socket closes with `close()`, a `scoped` binding or the collector; using a closed one throws.

Haxe's `sys.net.Socket` and `sys.net.Host` are adapters over `std.net`, with Haxe's behaviour: an IPv4 TCP socket, and
the first IPv4 address of a name (stdlib/UPSTREAM.md).

## Without blocking: `haxeon-net`

The sockets above block the thread that uses them. The `haxeon-net` package (`packages/net`) has ones that do not: NativeKit
moves the bytes on a thread of its own, and tells the program in `EventPump.poll`, with its window and HTTP events. One
thread serves any number of connections.

```haxe ignore
import haxeon.net.TcpServer;
import haxeon.platform.event.EventPump;
import std.bytes.Bytes;

/** Sends back what each client sends. */
function echo(events:EventPump):Void {
	var server = TcpServer.listen(events).unwrap();
	println('listening on ${server.address}');
	server.onConnection(socket -> {
		var held:Null<Bytes> = null;
		function send(bytes:Bytes):Void {
			// A client that sends without reading has to wait, rather than fill memory.
			if (socket.write(bytes).match(Err(Busy))) {
				held = bytes;
				socket.pause();
			}
		}
		socket.onWriteDrain(() -> {
			var waiting = held;
			held = null;
			if (waiting != null)
				send(waiting);
			if (held == null)
				socket.resume();
		});
		socket.onData(send);
		socket.onEnd(() -> _ = socket.shutdown());
	});
}
```

- `TcpServer.listen` and `IpcServer.listen` listen, and give each connection to `onConnection`. `TcpSocket.connect` and
  `IpcPipe.connect` answer a `Future` of one. An `IpcPipe` is a Unix domain socket, or a named pipe on Windows.
- A connection gives what arrives to `onData`. `onEnd` is the end of what the peer sends, and `onClose` of the connection,
  with what broke it or null.
- What is not read stays with NativeKit up to `readHighWaterBytes`; then its peer has to wait. `write` takes all bytes or
  none: `Err(Busy)` says that `writeHighWaterBytes` wait already, and `onWriteDrain` when to go on.
- `UdpSocket.open`, `send` and `onMessage` exchange datagrams; `joinGroup` and `setBroadcast` reach many at once.
- `Dns.resolve` answers a `Future` of a name's addresses.
- What answers a `Future` without being given a pump uses the thread's own, `EventPump.current()`.

Failures are `NativeKitError`s. Everything open closes with the runtime.

### With `await`

`AsyncRuntime.run` (`haxeon-platform-core`) polls the pump until asynchronous work ends, so a program needs neither handlers
nor a polling loop:

```haxe ignore
import haxeon.net.TcpServer;
import haxeon.net.TcpSocket;
import haxeon.platform.async.AsyncRuntime;
import haxeon.platform.core.Runtime;
import std.async.Future;
import std.bytes.Bytes;

/** Sends back what one client sends. */
async function echo(peer:TcpSocket):Future<Void> {
	scoped var socket = peer;
	while (true) {
		final bytes = (await socket.read()).unwrap();
		if (bytes.length == 0)
			break;
		(await socket.writeAll(bytes)).unwrap();
	}
	socket.shutdown().unwrap();
}

function main():Void {
	final runtime = Runtime.startHeadless();
	defer runtime.dispose();
	AsyncRuntime.run(runtime.events, async () -> {
		scoped var server = TcpServer.listen(runtime.events).unwrap();
		final accepting = server.accept();
		scoped var client = (await TcpSocket.connect("127.0.0.1", server.address.port)).unwrap();
		final echoing = echo((await accepting).unwrap());
		(await client.writeAll(Bytes.ofString("hello"))).unwrap();
		println((await client.read()).unwrap().toString());
		client.shutdown().unwrap();
		await echoing;
	});
}
```

- `TcpServer.accept` answers the next connection, in place of `onConnection`, and `read` the next bytes, in place of
  `onData`: none at the end of what the peer sends. One call at a time.
- `writeAll` waits for room where `write` answers `Err(Busy)`. Calls in progress send in order.
- A connection read with `read` is released with `dispose`, or `scoped`.
- `HttpClient.send` (`haxeon-http`) answers the whole response to a request. `HttpClient.exchange` answers the request in
  flight, an `HttpExchange`: its `response` settles with the headers, and `onData` gets the pieces of a streaming body.
- `AsyncRuntime.run` answers the value of work that has one.
- The work can name `runtime` because it is no `scoped` binding, which no closure may capture.

### An HTTP server with `await`

`HttpServer.onRequestAsync` (`haxeon-http`) takes a handler that can `await` before it answers, and `onWebSocket` one
for the WebSockets of a path. The server goes on with other requests meanwhile, all on the thread that polls:

```haxe ignore
import haxeon.http.HttpServer;
import haxeon.http.HttpServerOptions;
import haxeon.http.HttpWebSocket;
import haxeon.platform.async.AsyncRuntime;
import haxeon.platform.core.Runtime;
import std.async.Future;
import std.async.Promise;
import std.async.Timers;

/** Answers each message of a client, until it closes the connection. */
async function chat(socket:HttpWebSocket):Future<Void> {
	while (true) {
		switch (await socket.receive()).unwrap() {
			case null: return;
			case Text(text): (await socket.sendText('you said $text')).unwrap();
			case Binary(bytes): (await socket.sendBinary(bytes)).unwrap();
		}
	}
}

function main():Void {
	final runtime = Runtime.startHeadless();
	defer runtime.dispose();
	AsyncRuntime.run(runtime.events, async () -> {
		final server = HttpServer.start(runtime.events, new HttpServerOptions("127.0.0.1", 8080)).unwrap();
		final stopped = new Promise<Void>();
		server.onWebSocket("/chat", chat);
		server.onRequestAsync(async request -> {
			await Timers.delay(100);
			_ = request.respondText(200, 'Hello from ${request.path}');
			if (request.path == "/stop")
				stopped.complete();
		});
		await stopped.future;
	});
}
```

- A handler that throws, before or after it waited, or whose future is cancelled, ends its own request only: with a `500` if it had not answered, by
  cutting off a stream it had begun, or by closing its WebSocket with `1011`. `onError` gets the exception, which is logged
  without it.
- A client can leave while a handler waits. Answering it is then `Err(Network(Closed))`, and `HttpServerRequest.onClose`
  tells of it at once. The handler is not cancelled.
- `receive` answers messages in order, those that came while the handler was busy too, and null once the connection was
  closed in order. A client that sends faster than they are received has to wait, from
  `HttpWebSocketOptions.receiveHighWaterBytes` on. `sendText` and `sendBinary` send at once while there is room, and else
  wait for the client to read: a future that is not complete can be cancelled to drop its message. The connection is closed
  when the handler ends.
- `HttpWebSocket.request` has the request's headers and query. A server that trusts cookies has to check `Origin` before it
  accepts: call `request.upgradeWebSocket` in `onRequestAsync` instead.

## Programs without windows

NativeKit links the system's desktop libraries: GTK, WebKit and what they need, on Linux. A program that uses only
`haxeon-net` and `haxeon-http` does without them, and says nothing for it:

```toml
[dependencies]
haxeon-http = { path = "../haxeon/packages/http" }
```

```haxe
import haxeon.http.HttpServer;
import haxeon.platform.core.Runtime;

function main():Void {
	scoped var runtime = Runtime.startHeadless();
	final server = HttpServer.start(runtime.events).unwrap();
	server.onRequest(request -> _ = request.respondText(200, "Hello"));
	while (true) {
		runtime.events.wait(Math.POSITIVE_INFINITY);
		while (runtime.events.poll()) {}
	}
}
```

Both build on `haxeon-platform-core`: the runtime without windows, the event pump, tasks, resources, file watching and
NativeKit's errors. `Window`, `WebView`, `App` and `Notification` are `haxeon-platform`'s, so a program that does not depend
on it cannot name them. The generated bindings are split the same way: `nativekit.ffi.NativeKit` has the core's functions,
and those of windows, dialogs, the clipboard and the rest of the desktop are in `nativekit.ffi.NativeKitWindow`, which
comes with `haxeon-platform`. File watching, transports and pseudo-terminals are in the core's bindings but not in the
library without windows, where calling one throws.

Each package says what it uses of NativeKit in its `nativeFeatures`, and a program gets the smallest NativeKit that has
what all of its packages use ([MANIFEST.md](MANIFEST.md)). With `"io"` alone that is one without windows, still called
`libnativekit`. `haxeon-audio` adds the core the audio module needs, still without the GPU module or, on Linux, windows. A
dependency on `haxeon-platform`, `haxeon-gpu`, `haxeon-canvas`, `haxeon-credentials` or
`haxeon-ui` brings the whole one back, as does `nativeFeatures = { haxeon-nativekit = ["ui"] }` in the program's manifest.
`nativeVariants = { haxeon-nativekit = "headless" }` still picks the small one whatever the packages say; those that build
on the rest of NativeKit then refuse to build.

`haxeon build --build-mode release` links it into the executable, so `build/<platform>/bin/` holds one file to ship. It has
only what the program uses: the server above is about 1.2 MB on Linux x86-64.

- **Linux:** it needs only the C library. The HTTP client is the exception: it loads the system's `libcurl` when a program
  first uses it.
- **Windows:** there is no `nativekit.dll`. The executable needs the Visual C++ runtime (`vcruntime140.dll`, and
  `msvcp140.dll` for NativeKit), which the DLL needed before. The build writes `<name>.pdb` beside it, which stack traces take
  files and lines from; the program runs without it.
