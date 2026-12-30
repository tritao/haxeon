# Wire formats and typed RPC

Use `Json.encode` for plain external JSON, `JsonWire` for versioned schema JSON, and `MessagePack` for compact binary
bytes between peers. `@:wire` and `@:id` are optional when member names are enough; pin positive numeric `@:id` values
when a field must keep its identity across renames:

```haxe
import std.rpc.MemoryTransport;
import std.rpc.RpcConnection;
import std.time.ManualTime;
import std.wire.JsonWire;
import std.wire.MessagePack;
import std.wire.WireError;

@:wire typedef Greeting = {
	@:id(1) var text:String;
}
```

Encode with `MessagePack.encode` or `JsonWire.encode`, and decode with `decode<T>`, which returns `Result<T, WireError>`.
Use postfix `?` inside a `Result`-returning function to propagate decode failures cleanly:

```haxe
function roundTrip(greeting:Greeting):Result<Greeting, WireError> {
	final packed = MessagePack.encode(greeting);
	final fromPack = MessagePack.decode<Greeting>(packed)?;
	final json = JsonWire.encode(fromPack);
	println(json);
	return JsonWire.decode<Greeting>(json);
}
```

Declare an RPC service as an `interface`. `server.serve<Greeter>(...)` registers its dispatch handlers and
`client.of<Greeter>()` builds a typed stub. Here both ends share an in-memory transport pair:

```haxe
interface Greeter {
	function greet(request:Greeting):Greeting;
}

class Hello implements Greeter {
	public function new() {}

	public function greet(request:Greeting):Greeting {
		return {text: request.text.toUpperCase()};
	}
}
```

```haxe
function main():Void {
	final restored = switch roundTrip({text: "hello"}) {
		case Ok(value): value;
		case Err(error):
			println('Wire error: $error');
			return;
	};
	println(restored.text);

	final pair = MemoryTransport.pair();
	final time = ManualTime();
	final server = RpcConnection(pair.server, time);
	final client = RpcConnection(pair.client, time);
	server.serve<Greeter>(Hello());
	client.of<Greeter>().greet(restored).onComplete(outcome -> switch outcome {
		case Success(Ok(answer)): println(answer.text);
		case Success(Err(error)): println('Call failed: ${error.code()}');
		case Failed(_) | Cancelled | Stopped:
	});
	server.poll();
	client.poll();
}
```

```text title="Output"
{"version":1,"value":[["1:text","hello"]]}
hello
HELLO
```

Polling `server` handles the request and polling `client` delivers the response. For numeric method IDs, framing,
handshakes, and cancellation, see [typed RPC](../reference/RPC.md).

[Example project](examples/wire-and-rpc/) · [MessagePack](../reference/MESSAGEPACK.md) · [JsonWire](../reference/JSON_WIRE.md) · [RPC](../reference/RPC.md)
