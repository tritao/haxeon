import haxeon.rpc.MemoryTransport;
import haxeon.rpc.RpcConnection;
import haxeon.rpc.RpcMethod;
import std.time.MonotonicTime;
import std.wire.JsonWire;
import std.wire.MessagePack;

@:wire typedef Greeting = {
	@:id(1) var text:String;
}

function main():Void {
	final greeting:Greeting = {text: "hello"};
	final packed = MessagePack.encode(greeting);
	switch MessagePack.decode<Greeting>(packed) {
		case Ok(value): Sys.println(value.text);
		case Err(error): Sys.println('Not a greeting: $error');
	}

	final json = JsonWire.encode(greeting);
	Sys.println(json);
	final restored = JsonWire.decode<Greeting>(json);

	final pair = MemoryTransport.pair();
	final time = MonotonicTime.shared;
	final client = new RpcConnection(pair.client, time);
	final server = new RpcConnection(pair.server, time);
	final echo = RpcMethod.wire<Greeting, Greeting>(100);
	server.register(echo, (request, context) -> {
		context.respond({text: request.text.toUpperCase()});
	});
	client.call(echo, restored.unwrap(), 1000).onComplete(outcome -> switch outcome {
		case Success(Ok(answer)): Sys.println(answer.text);
		case Success(Err(error)): Sys.println('Call failed: ${error.code()}');
		case Cancelled | Stopped:
	});
	server.poll();
	client.poll();
}
