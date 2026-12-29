// @lint:off unused-imports: codec reader/writer and wire failure types are preloaded for compiler-generated RpcMethod.wire
package std.rpc;

import std.bytes.Bytes;
import std.wire.MessagePackReader;
import std.wire.MessagePackWriter;
import std.wire.WireError;
import std.wire.WireFailure;

internal typedef RpcRoute = {
	final selectors:Array<RpcMethodKey>;
	final handle:(Bytes, RpcRequestState) -> Void;
}

/**
 * An RPC method: its permanent identity, by number, by qualified name or both, and the codecs of its request and response.
 * Both peers declare the same method; nothing is dispatched by reflection.
 */
class RpcMethod<Request, Response> {
	/** The method's number: positive, or 0 for a method routed by name only. */
	public final id:Int;

	/** How a request names the method. */
	public final key:RpcMethodKey;

	/** The method's qualified name, `Service.method`, or null for one with only a number. */
	public final name:Null<String>;

	/** Encodes a request. */
	public final encodeRequest:Request->Bytes;

	/** Decodes a request, or gives why the bytes are not one. */
	public final decodeRequest:Bytes->Result<Request, WireError>;

	/** Encodes a response. */
	public final encodeResponse:Response->Bytes;

	/** Decodes a response, or gives why the bytes are not one. */
	public final decodeResponse:Bytes->Result<Response, WireError>;

	/** A qualified service method uses zero for name routing or a positive ID scoped to its interface. */
	public function new(id:Int, escaping encodeRequest:Request->Bytes,
			escaping decodeRequest:Bytes->Result<Request, WireError>,
			escaping encodeResponse:Response->Bytes, escaping decodeResponse:Bytes->Result<Response, WireError>,
			?name:String) {
		if (name == null) {
			if (id <= 0)
				throw Exception("RPC method id must be positive");
			key = Id(id);
		} else {
			var separator = name.findLast(".");
			if (id < 0 || separator == null || separator == name.startIndex()
				|| name.indexAfter(separator) == name.endIndex())
				throw Exception("Invalid RPC service method");
			key = id == 0 ? Name(name) : ServiceId(name.slice(name.startIndex(), separator), id);
		}
		this.name = name;
		this.id = id;
		this.encodeRequest = encodeRequest;
		this.decodeRequest = decodeRequest;
		this.encodeResponse = encodeResponse;
		this.decodeResponse = decodeResponse;
	}

	internal function route(escaping handler:(Request, RpcContext<Response>) -> Void,
			escaping finish:(RpcRequestState, Bytes, Null<RpcError>) -> Bool):RpcRoute {
		var selectors = [key];
		if (id > 0 && name != null)
			selectors.push(Name(name));
		var handle = (payload:Bytes, state:RpcRequestState) -> {
			var request = switch decodeRequest(payload) {
				case Ok(request): request;
				case Err(_):
					finish(state, Bytes.alloc(0), InvalidRequest);
					return;
			};
			var context = RpcContext(state, encodeResponse,
				(bytes, error) -> finish(state, bytes, error));
			handler(request, context);
		};
		return {selectors: selectors, handle: handle};
	}

	/**
		Creates a method with a positive numeric ID. Haxeon generates MessagePack codecs for the request
		and response types of the expected RpcMethod.
	 */
	public static extern function wire<Req, Res>(id:Int):RpcMethod<Req, Res>;
}
