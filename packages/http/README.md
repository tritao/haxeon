# Haxeon HTTP package

`haxeon-http` is an HTTP client and an HTTP/1.1 server on NativeKit. NativeKit moves the bytes on a thread of its own and
tells the program through its event pump, so nothing blocks the thread that polls, and one thread serves any number of
connections. It needs no windows: a program that uses it with `haxeon-platform-core` alone links no desktop library.

```haxe
import haxeon.http.HttpClient;
import haxeon.http.HttpRequest;
import haxeon.http.HttpServer;
import haxeon.platform.async.AsyncRuntime;
import haxeon.platform.core.Runtime;

function main():Void {
	final runtime = Runtime.startHeadless();
	defer runtime.dispose();
	AsyncRuntime.run(runtime.events, async () -> {
		scoped var server = HttpServer.start(runtime.events).unwrap();
		server.onRequestAsync(async request -> request.respondText(200, 'hello from ${request.path}').unwrap());
		scoped var client = HttpClient.create(runtime.events, true).unwrap();
		final response = (await client.send(HttpRequest(Get, 'http://127.0.0.1:${server.port}/greeting'))).unwrap();
		println('${response.statusCode} ${response.body.toString()}');
	});
}
```

## Client

- `HttpClient.create(events, allowHttp)` makes a client; plain `http://` URLs are refused unless `allowHttp` is true.
- `send` answers a `Future` of the whole response. `exchange` answers the request in flight (`HttpExchange`): its `response`
  settles when the headers arrive, `onData` and `onProgress` follow a body whose request is `streaming`, `complete` settles
  at the end, and `cancel` ends it early.
- `HttpRequest` holds the method, URL, headers, body, `timeoutSeconds` and `maxResponseBytes`.

## Server

- `HttpServer.start(events, options)` listens; port 0, the default, picks a free one, which `port` reports. `HttpServerOptions`
  bounds connections, headers, bodies and buffers, and sets the timeouts.
- `onRequestAsync` handlers can `await`; one that throws answers 500 and tells `onError`. `onRequest` is for handlers that
  answer without waiting. A request is answered with `respond`, `respondText`, `respondFile`, or `beginStream` and `writeStream`
  or `sendSse`.
- A request's body comes through `onBodyData`, as chunks that may be kept, or through `onBodyView`, which lends each chunk
  as a `BytesView` of one reused buffer, good until the handler returns: the one to use to hash, parse or forward a large
  upload without an allocation for each chunk. Neither reads more than the handler has taken in.
- `onWebSocket(path, handler)` serves WebSockets: `receive`, `sendText` and `sendBinary` answer futures, `onMessage` and
  `onClose` are the handlers for programs that do not `await`.

Failures the environment decides are `NativeKitError`s in a `Result`; misuse throws a `BindingError`. Disposing a client or a
server, or ending the runtime, ends what it has in flight. [NET.md](../../docs/reference/NET.md#with-await) has more on `await`
and on programs without windows.

## Tests

```sh
scripts/haxeon test --project packages/http
```
