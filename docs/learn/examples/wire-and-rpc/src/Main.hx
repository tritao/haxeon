import std.rpc.MemoryTransport;
import std.rpc.RpcConnection;
import std.time.ManualTime;
import std.wire.JsonWire;
import std.wire.MessagePack;
import std.wire.WireError;

@:wire typedef Greeting = {
	@:id(1) var text:String;
}

interface Greeter {
	function greet(request:Greeting):Greeting;
}

class Hello implements Greeter {
	public function new() {}

	public function greet(request:Greeting):Greeting {
		return {text: request.text.toUpperCase()};
	}
}

function roundTrip(greeting:Greeting):Result<Greeting, WireError> {
	final packed = MessagePack.encode(greeting);
	final fromPack = MessagePack.decode<Greeting>(packed)?;
	final json = JsonWire.encode(fromPack);
	println(json);
	return JsonWire.decode<Greeting>(json);
}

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
