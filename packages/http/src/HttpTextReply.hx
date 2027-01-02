package haxeon.http;

import nativekit.ffi.NativeKitNet;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestHandle;
import nativekit.ffi.NativeKitNetTypes.HttpServerResponse;
import nativekit.ffi.NativeKitNetTypes.NativeHttpHeaderBuffer;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.bytes.Bytes;
import std.thread.ThreadLocal;

/**
 * The native record of a whole text response, kept by each thread between its responses: NativeKit copies a response
 * before `nk_http_server_respond` returns, so only its status and body are new each time. A thread has its own because a
 * response may be sent from any.
 */
internal class HttpTextReply {
	static final perThread = ThreadLocal<HttpTextReply>();
	static final EMPTY = Bytes.alloc(0);
	static final CONTENT_TYPE = Bytes.ofString("Content-Type");

	final response = HttpServerResponse();
	final header = NativeHttpHeaderBuffer(1);

	/** The content type `response` has a header for. */
	var contentType:Null<String> = null;

	function new() {}

	public static function send(request:HttpServerRequestHandle, statusCode:Int, text:String,
			contentType:String):NativeResult {
		var reply = perThread.value;
		if (reply == null) {
			reply = HttpTextReply();
			perThread.value = reply;
		}
		return reply.respond(request, statusCode, text, contentType);
	}

	function respond(request:HttpServerRequestHandle, statusCode:Int, text:String, type:String):NativeResult {
		if (contentType != type) {
			header.set_name_bytes(0, CONTENT_TYPE);
			header.set_value_bytes(0, Bytes.ofString(type));
			response.set_headers_packed(header);
			contentType = type;
		}
		response.set_status_code(statusCode);
		// The text's own bytes, not a copy of them: NativeKit has copied them when `respond` returns.
		response.set_body_bytes(Bytes.overString(text));
		var status = NativeKitNet.nk_http_server_respond(request, response);
		// The record outlives the response, and a body may be large.
		response.set_body_bytes(EMPTY);
		return status;
	}
}
