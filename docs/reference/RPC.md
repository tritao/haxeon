# Typed RPC services

Declare a service as an interface and implement it as a normal Haxe class.
Use `serve` and `of` on established `RpcConnection` instances. When using
`RpcClient` for reconnect, use the connection supplied to its ready hook.

```haxe
import std.rpc.MemoryTransport;
import std.rpc.RpcConnection;
import std.time.ManualTime;

typedef Query = { var name:String; }
typedef Answer = { var text:String; }

interface Greeter {
    function greet(request:Query):Answer;
}

class MyGreeter implements Greeter {
    public function new() {}
    public function greet(request:Query):Answer
        return {text: "Hello " + request.name};
}

function main():Void {
    var pair = MemoryTransport.pair();
    var time = new ManualTime();
    var server = new RpcConnection(pair.server, time);
    var client = new RpcConnection(pair.client, time);
    server.serve<Greeter>(new MyGreeter());
    var greeter = client.of<Greeter>(1000);
    greeter.greet({name: "Ada"}).onComplete(outcome -> switch outcome {
        case Success(Ok(answer)): Sys.println(answer.text);
        case Success(Err(error)): Sys.println('Greeting failed: ${error.code()}');
        case Cancelled | Stopped:
    });
    server.poll();
    client.poll();
}
```

A service is a nonempty, non-generic interface with no bases, fields or static methods.
Each method is non-generic, takes one required, non-rest request parameter and returns
either a non-`Void` response or `Future<Response>`. The request and response values
use the compiler's [MessagePack wire profile](MESSAGEPACK.md). The compiler
generates typed dispatch and a client stub whose methods take the request and
return a [Future](ASYNC.md) of a `Result<Response, RpcError>` in both cases. The stub captures its connection and
timeout, a positive count of milliseconds (default 1000).

Poll both connections to dispatch requests and deliver replies. A synchronous
implementation returns the response during the server poll. An asynchronous
implementation returns a future and settles it on the server's event loop when
the response is ready. For example, a method declared as
`function greet(request:Query):Future<Answer>` can start work and return its
promise's future. The server sends the response when that future succeeds.
A failure the service expects to report belongs in its
response type: `Result<Answer, E>` with an error enum of the service's own, or
an enum with a case for each answer. In the `Result` case the call returns
`Future<Result<Result<Answer, E>, RpcError>>`: the outer `Err` is the call's failure,
the inner one the service's answer. A client cancellation requests cancellation
on the server future when the server processes the cancellation message.

The default wire identity is the qualified interface name followed by the
method name, such as `Greeter.greet` or `example.Greeter.greet`. RPC protocol
version 2 encodes each request's method selector as a tagged MessagePack
value. The three forms are a low-level integer ID, a qualified method name,
and an integer ID scoped to a qualified service name. A request is the
MessagePack map `{4: [requestId, selector, timeoutMs, payload]}`. The
selectors are `{1: [id]}`, `{2: [qualifiedMethodName]}`, and
`{3: [qualifiedServiceName, id]}`, respectively. Carrying names directly
avoids hash collisions. The handshake rejects peers with a
different protocol version. The MessagePack codec version stays at 1.

## Pin service method IDs

Run `haxeon lint --fix --pin-wire Greeter src/Greeter.hx` to write
consecutive `@:id(n)` annotations starting at 1, in declaration order.
Rerunning the command preserves IDs. Every method of an interface must use
the same identity mode, and pinned IDs must be positive and unique within
that interface. A pinned stub sends a scoped ID, and a pinned server
accepts both IDs and current qualified names. Upgrade servers before
switching clients to IDs. Preserve IDs when reordering or renaming methods,
keep retired IDs reserved, and give new methods fresh IDs. The qualified
interface name remains part of the identity in both modes.

## Call a service with JSON

`ServiceDispatch.of<Service>(implementation)` (`std.rpc.ServiceDispatch`) gives an interface's methods as a table for a
protocol that calls by name with JSON, such as MCP. It needs no connection, and code in the same process keeps calling the
implementation with typed values.

```haxe
import std.json.JsonValue;
import std.rpc.ServiceDispatch;

interface Files {
	/**
	 * Counts a file's lines.
	 * @param path The file to read.
	 */
	@:readOnly @:name("files.count")
	function count(path:String, skipEmpty:Bool = false):Result<Int, String>;
}

function call(files:Files, name:String, input:JsonValue):Result<JsonValue, DispatchError> {
	for (method in ServiceDispatch.of<Files>(files))
		if (method.name == name)
			return method.invokeJson(input);
	return Err(InvalidArgs('No method "$name"'));
}
```

Each `ServiceMethodInfo` has the method's `name`, `doc`, `readOnly` (`@:readOnly`; `@:mutating` states the default),
`inputSchema`, `outputSchema`, `errorSchema` and `invokeJson`. The input is always a JSON object: the fields of the one parameter when that
is a record, and otherwise a field per parameter, of which nullable and defaulted ones may be left out. The schema of
a parameter, or of a record's field, gives a literal default as `default`, one of an abstract over a scalar included unless a
`@:from` function converts it. Parameters, fields and results may be `std.collections.ReadonlyArray<T>` as well as `Array<T>`, and
`std.collections.ReadonlyMap<K, V>` as well as `Map<K, V>`. Unlike the methods of
an `RpcConnection`, these take any number of parameters.

The `Err` of `invokeJson` is a `DispatchError`, whose text `describe()` gives; an exception the method throws passes through:

- `InvalidArgs(message)`: an argument is missing, unknown, malformed or outside its limits. The method was not called. A
  name neither the parameters nor a record in them have is unknown (`Unknown argument "size.width_m"`); the keys of a `Map`
  are free.
- `HandlerError(message, data)`: the method returned `Err(error)`. `message` is the error's text and `data` its JSON, which
  `errorSchema` describes. `data` and `errorSchema` are null for an error type `Json.encode` does not take, such as an exception or a class that
  holds a function, or one with a field default that is an expression rather than a literal or a constructor.

### Limits on arguments

Annotations on a parameter, or on a field of a record an argument holds, limit its value. They are in the schemas, those of
`JsonSchema` included ([JSON Schema](JSON.md#json-schema)), and a call with arguments outside them is refused as
`InvalidArgs` before it reaches the method:

```haxe
interface Search {
	function find(@:minLength(1) words:String, @:min(1) @:max(100) limit:Int = 20):Array<String>;
}
```

A `@:pattern` is matched by `std.regex` on every target, anywhere in the text unless it has `^` and `$`. `ServiceDispatch.of`
throws for one that engine does not take, such as one with lookahead.

### Methods that return a Future

`of` answers each call at once, and a method that returns a `Future` is a compile error there. `ServiceDispatch.ofAsync<Service>`
takes such methods beside the others and gives `AsyncServiceMethodInfo`, whose `invokeJson` returns a
`Future<Result<JsonValue, DispatchError>>`. The schemas are those of what the future settles with. The answer to refused
arguments, and that of a method that returns no `Future`, has settled when `invokeJson` returns. Otherwise it settles with
the method's future, as `Cancelled` or `Stopped` too, and `cancel()` cancels that future.

### Progress of a long call

A method that takes a `ProgressReporter`, in any position, can say how far it has come. The dispatcher passes the reporter: it is
not in `inputSchema`, a record beside it is still the whole input, and methods without one need no change. It must be a parameter
of its own, at most one: a reporter inside a record or list is not the call's, and reports to no one.

```haxe
interface Stock {
	@:name("stock.cut")
	function cut(request:CutRequest, progress:ProgressReporter):Result<CutPlan, String>;
}

function cut(request:CutRequest, progress:ProgressReporter):Result<CutPlan, String> {
	progress.report(0, request.panels.length, "nesting");
	for (panel in request.panels) {
		cutPanel(panel);
		progress.step(panel.name); // one more of the same total
	}
	return Ok(plan());
}
```

A `ProgressEvent` has `current`, `total` and `message`, the last two nullable, and `fraction()`, from 0 to 1. Its listener runs
within `report`, on the thread that reports, and an exception it throws passes through to the method. No JSON is involved:

- Code in the same process passes its own reporter: `stock.cut(request, ProgressReporter(event -> show(event)))`, or
  `ProgressReporter()` to ignore the reports. A method may declare `?progress:ProgressReporter` so that callers can leave it out.
- `invokeWithProgress(input, listener)`, in both `ServiceMethodInfo` and `AsyncServiceMethodInfo`, is `invokeJson` with a listener;
  `invokeJson` itself reports to no one. Reports end with the call: once it has returned, thrown or settled, `Cancelled`
  and `Stopped` included, the reporter drops what the method still reports, and `isObserved()` is false.

`ServiceDispatch.progressNotifications(params, send)` is a listener for JSON-RPC and MCP. It passes `send` a
`notifications/progress` message for each event when the request's `params` have a string or integer `_meta.progressToken`,
and nothing without one:

```haxe
method.invokeWithProgress(arguments, ServiceDispatch.progressNotifications(params, message -> write(message.toString())))
	.onComplete(outcome -> answer(id, outcome));
```

MCP wants `progress` to increase with every notification, so an event whose `current` is not above the last one sent is left out
of the wire, as is one that is not finite; typed listeners get them all. `step` always advances.

## Handshake and reconnect

Create immutable `RpcPeerOptions` with an application version string, offered
capabilities, required capabilities and resource limits. Protocol and codec
versions are checked independently; application compatibility is a service policy.
The server intersects capabilities and can apply an authorization callback before
sending Welcome. Transport authentication must already have succeeded at the
adapter boundary. No privileged connection is exposed before negotiation succeeds.

```haxe
var options = new RpcPeerOptions("workspace/1", ["files.read", "events"], ["files.read"]);
var client = new RpcClient(connector, std.time.MonotonicTime.shared, randomUnit, options,
    function(connection, generation, capabilities) {
        // Explicitly attach resources or resume subscriptions using saved cursors.
        // Fence deferred application callbacks with client.isCurrent(generation).
    });
```

A `RpcConnector` completes with `Ok(transport)`, which the client then owns, or
`Err(error)`, usually `ConnectFailed(reason, retryable)`, and returns a
cancellable attempt. Completion may be synchronous. Cancellation after
completion must not close a transferred transport. Late completions are fenced;
a stale newly opened transport is closed. Each new attempt has a fresh generation,
handshake and connection. Disconnect fails accepted calls with ambiguity; no calls
or resource-creating subscriptions are automatically replayed.

Poll from the host event loop, including on transport readiness. `nextWakeAt()`
returns the next deadline, an `Instant`, for connection timeout, handshake,
backoff or pending RPC work, or null when none is scheduled. The host owns timers and cancellation. Polling is
nonblocking and non-reentrant. Retry delay doubles to a configured cap with
injected jitter in the upper half of each delay. A stable connected lifetime
resets backoff. Explicit close cancels attempts and disables retry. Authentication,
protocol/codec, capability and malformed-protocol failures are terminal.

Reconnect capabilities can only shrink within a client lifetime. Regaining
permissions requires an explicit new client/policy decision. Capability negotiation
does not itself enforce method permissions: services must gate their handlers.
The ready hook is the explicit restoration point; cursor storage, replay-gap
handling, snapshots and mutation reconciliation remain application responsibilities.

A rejected server handshake sends Refused and waits for peer close or its original
bounded deadline before abrupt transport cleanup, preserving delivery of the
accepted refusal. Handshake polling processes at most one send and one receive:
each `poll()` attempts to flush any queued outgoing message before reading one
incoming message. On the server side, the `poll()` that receives `Hello` queues
`Welcome` (or `Refused`) rather than sending it in the same call, so the caller
must continue polling — without waiting solely for further incoming data — until
the queued reply is sent and `isFinished()` becomes true.

A server accepting peers on its own transports runs the handshake itself:
`RpcHandshake.server(transport, time, options, ?authorize)` answers a client's
Hello, and `RpcHandshake.client(transport, time, options, offered)` is the
client side for a transport opened without an `RpcClient`. Poll it until
`isFinished()`; then `connection` is the established `RpcConnection`, which owns
the transport, or `failure` says why it did not connect. `capabilities()` names
the agreed capabilities.

## Low-level methods and asynchronous responses

For a hand-built protocol, give each low-level method a permanent positive
integer ID. For wire types,
`RpcMethod.wire<Request, Response>(id)` generates MessagePack codecs for both
types, which the call names or an expected `RpcMethod<Request, Response>` gives. The descriptor preserves both types
through `call` and `register` without reflection or `Dynamic` in the codecs.

```haxe
typedef Query = { var name:String; }
typedef Answer = { var text:String; }

var method = RpcMethod.wire<Query, Answer>(100);

server.register(method, function(request, context) {
    // Retaining context for later asynchronous completion is supported.
    context.respond({text: request.name});
});
client.call(method, {name: "workspace"}, 1000).onComplete(outcome -> switch outcome {
    case Success(Ok(answer)): Sys.println(answer.text);
    case Success(Err(error)): Sys.println('Call failed: ${error.code()}');
    case Cancelled | Stopped:
});
```

Request and response schemas are inferred recursively. Fields and enum constructors
use names by default.

For custom codecs, pass the functions explicitly to
`new RpcMethod<Query, Answer>(100, encodeQuery, decodeQuery, encodeAnswer, decodeAnswer)`,
whose decoders return a `Result<T, WireError>`.

Poll each endpoint from its event loop. Give each endpoint a `std.time.TimeSource`:
`MonotonicTime.shared`, or in a test a `ManualTime` it advances by hand.
`RpcContext.deadline()` is an `Instant` of that source. Polling is
nonblocking and not reentrant. Handlers must also avoid blocking the loop.

A context completes at most once. `respond`/`fail` return false after completion,
cancellation, expiry or disconnect, including when a retained context outlives
its connection. Check `isCancelled()` during asynchronous work. Request ids
increase within a connection and cannot be reused; a duplicate incoming id closes
that connection instead of executing the request again.

## Data that must last: pin IDs

For schemas that must survive member renames, run
`haxeon lint --fix --pin-wire TYPE FILE` for each request, response, or nested
declaration that needs permanent member identities. This changes the payload
encoding. Upgrade readers before sending numbered payloads. Pinned readers can
still read existing name-keyed payloads, as described in the
[MessagePack reference](MESSAGEPACK.md#data-that-must-last-pin-ids).
Method IDs are independent of request and response member IDs.

## Failure semantics

A call settles its future with `Ok(response)` or `Err(error)`, an `RpcError`.
It can return one already settled with `Disconnected(false)`, `Busy` or
`TimedOut(false)` when the connection is closed, busy, or the timeout expires
during encoding. Invalid local arguments or failing local encoders throw before
dispatch.

Timeouts, transport loss and the peer's errors settle with an `RpcError` case
too: `TimedOut`, `Disconnected`, `UnknownMethod`, `InvalidRequest`,
`HandlerFailed`, or `Remote(code, message, mayHaveRun)` for a code of the
peer's own. `mayHaveRun()` says whether the request may have executed, so that
retrying it may run it twice; `code()` names the failure as the wire does. Cancel the future to send a cancellation
message and settle locally as `Cancelled`. Cancellation provides no rollback
guarantee. Call `stopObserving()` to settle locally as `Stopped` and drop late
replies while allowing the server to continue. The runtime never replays
requests. Mutations need application-owned operation IDs and reconciliation when
their replies are lost.

Unknown methods, overload and malformed request payloads fail without invoking
the handler. An exception escaping a handler during dispatch becomes `HandlerFailed`.
A handler future that settles as `Cancelled` or `Stopped` while the request is active sends
`HandlerCancelled` or `HandlerStopped`. There is no failed-future outcome: a later exception
in the producer propagates where it is thrown and does not settle the future.
A low-level handler returns an error of its own with `context.fail(Remote(code,
message, mayHaveRun))`. Malformed envelopes or notifications close the
connection; `closeError` says why (`ProtocolViolation(code)`). Application callback
exceptions remain visible to the polling caller. Closing retires all pending
waiters even when a failure callback throws.

Notifications have a positive permanent id and a concrete payload codec. They
are best effort; unknown notification ids are ignored. Sequencing, replay cursors,
gap detection and durable subscriptions belong to the application.

## Bounds and ownership

Connection limits bound message size, pending client calls, active asynchronous
server contexts, queued messages and queued bytes. A poll bounds both incoming
and outgoing message counts and bytes, including traffic generated by handlers.
Deadline scans are bounded by the configured call limit. If an incoming message
would exceed the remaining byte budget, one bounded message is retained for the
next poll. Output queue overflow closes the connection, preserving uncertainty
rather than dropping responses silently. The transport must independently bound
its receive queues and native/socket buffers.

`MessageTransport.send` transfers immutable buffer ownership on success; rejection
leaves ownership with the caller. `receive` transfers it to its caller.
`MemoryTransport` retains buffers without copying and can simulate accepted loss.
For streams, `MessagePackFrameReader.feed` returns `Result<Int, WireError>`.
On `Ok(consumed)`, retain and retry the unconsumed input after draining `take()`;
on `Err`, start a fresh stream and reader. The reader validates length before
allocating a payload, and `take` transfers the assembled buffer without another
framing copy. WebSocket adapters already provide message boundaries.

Serialization and networking are not zero copy. The current typed envelope codec
copies nested payload bytes, generated decoding can allocate typed values, and
framing assembly copies incoming chunks into its owned payload.
