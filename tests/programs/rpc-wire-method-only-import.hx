import std.rpc.RpcMethod;

// `RpcMethod.wire` generates MessagePack codecs in a program that imports only `std.rpc.RpcMethod`: this one must not
// import `std.wire.MessagePack` or a module that does. The exit code is the first check that failed.

typedef Query = {
	var tags:Map<String, Int>;
}

function main():Int {
	final method = RpcMethod.wire<Query, Int>(1);
	final tags:Map<String, Int> = ["b" => 2, "a" => 1];
	final bytes = method.encodeRequest({tags: tags});
	return switch method.decodeRequest(bytes) {
		case Ok(query): query.tags["a"] == 1 && query.tags["b"] == 2 ? 42 : 1;
		case Err(_): 2;
	}
}
