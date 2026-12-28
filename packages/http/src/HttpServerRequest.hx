package haxeon.http;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitNet;
import nativekit.ffi.NativeKitNetTypes.HttpMethod;
import nativekit.ffi.NativeKitNetTypes.HttpServerFileFlags;
import nativekit.ffi.NativeKitNetTypes.HttpServerFileOptions;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestHandle;
import nativekit.ffi.NativeKitNetTypes.HttpServerResponse;
import nativekit.ffi.NativeKitNetTypes.HttpServerStreamFlags;
import nativekit.ffi.NativeKitNetTypes.HttpServerStreamOptions;
import nativekit.ffi.NativeKitNetTypes.NativeHttpHeader;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.bytes.Bytes;

/**
 * One incoming HTTP/1.1 request received by `HttpServer`. Inspect metadata, pull request body chunks with backpressure,
 * and answer with a whole response, a streamed/SSE response, or a zero-copy ranged file response.
 */
class HttpServerRequest {
	static inline final ReadChunk = 16384;

	/** The HTTP method. */
	public final method:HttpMethod;

	/** The raw request target (path and optional query). */
	public final target:String;

	/** The path component of `target`. */
	public final path:String;

	/** The query component of `target`, or empty string when absent. */
	public final query:String;

	/** Copied request headers. */
	public final headers:Array<HttpHeader>;

	/** Client IP address literal. */
	public final remoteAddress:String;

	/** Client TCP port. */
	public final remotePort:Int;

	/** Whether the client asked for HTTP/1.1 keep-alive. */
	public final keepAlive:Bool;

	/** Whether this request carries a body. */
	public final hasBody:Bool;

	/** Declared Content-Length, or `-1` when unknown (chunked). */
	public final contentLength:Int64;

	var scratch:Null<Bytes> = null;
	var bodyHandler:Null<(Bytes, Bool) -> Void> = null;
	var drainHandler:Null<() -> Void> = null;
	var closeHandler:Null<(NativeResult) -> Void> = null;
	var closed = false;

	@:allow(haxeon.http.HttpServer)
	private function new(final handle:HttpServerRequestHandle, method:HttpMethod, target:String,
			path:String, query:String, headers:Array<HttpHeader>, remoteAddress:String, remotePort:Int,
			keepAlive:Bool, hasBody:Bool, contentLength:Int64) {
		this.method = method;
		this.target = target;
		this.path = path;
		this.query = query;
		this.headers = headers;
		this.remoteAddress = remoteAddress;
		this.remotePort = remotePort;
		this.keepAlive = keepAlive;
		this.hasBody = hasBody;
		this.contentLength = contentLength;
	}

	/** Returns the first header value matching `name` (case-insensitive), or null if absent. */
	public function headerValue(name:String):Null<String> {
		var lower = name.toLowerCase();
		for (header in headers) {
			if (header.name.toLowerCase() == lower)
				return header.value;
		}
		return null;
	}

	/** Registers `handler(chunk, eof)` to pull request body chunks as they arrive and immediately drains any buffered bytes. */
	public function onBodyData(escaping handler:(Bytes, Bool) -> Void):Void {
		bodyHandler = handler;
		drainBody();
	}

	/** Registers `handler` to fire when a backpressured streamed response becomes writable again. */
	public function onWriteDrain(escaping handler:() -> Void):Void
		drainHandler = handler;

	/** Registers `handler` to fire when the request completes, aborts, or disconnects. */
	public function onClose(escaping handler:(NativeResult) -> Void):Void
		closeHandler = handler;

	/** Reads up to `maxBytes` currently buffered request body bytes without blocking (`null` means would-block; 0-length bytes means EOF). */
	public function readBodyChunk(maxBytes:Int = ReadChunk):Result<Null<Bytes>, NativeKitError> {
		var buffer = maxBytes == ReadChunk ? (scratch ?? (scratch = Bytes.alloc(ReadChunk))) : Bytes.alloc(maxBytes);
		var read = NativeKitNet.nk_http_server_body_read(handle, buffer, buffer.length);
		if (read.status == NativeResult.HttpWouldBlock)
			return Ok(null);
		if (read.status != NativeResult.Ok)
			return Err(NativeKitStatus.reported(read.status, NativeKit.nk_last_error()));
		var count = read.out_read.toInt();
		return Ok(count <= 0 ? Bytes.alloc(0) : buffer.sub(0, count));
	}

	/** Sends a complete HTTP response with optional `body` and `headers`. */
	public function respond(statusCode:Int, ?body:Bytes,
			?responseHeaders:Array<HttpHeader>):Result<Void, NativeKitError> {
		var response = HttpServerResponse();
		response.set_status_code(statusCode);
		if (responseHeaders != null && responseHeaders.length > 0)
			response.set_headers(encodeHeaders(responseHeaders));
		if (body != null && body.length > 0)
			response.set_body_bytes(body);
		var status = NativeKitNet.nk_http_server_respond(handle, response);
		return NativeKitStatus.result(status, "HttpServerRequest.respond", NativeKit.nk_last_error());
	}

	/** Sends a UTF-8 text response. */
	public function respondText(statusCode:Int, text:String,
			contentType:String = "text/plain; charset=utf-8"):Result<Void, NativeKitError>
		return respond(statusCode, Bytes.ofString(text), [HttpHeader("Content-Type", contentType)]);

	/** Serves a local file on the I/O thread (`uv_fs_sendfile`), optionally honoring HTTP `Range`. */
	public function respondFile(filePath:String, honorRange:Bool = true,
			?contentType:String, ?responseHeaders:Array<HttpHeader>):Result<Void, NativeKitError> {
		var options = HttpServerFileOptions();
		if (honorRange)
			options.set_flags(HttpServerFileFlags.HonorRange);
		options.set_file_path(filePath);
		if (contentType != null)
			options.set_content_type(contentType);
		if (responseHeaders != null && responseHeaders.length > 0)
			options.set_headers(encodeHeaders(responseHeaders));
		options.set_length(Int64.fromHalves(-1, -1));
		var status = NativeKitNet.nk_http_server_respond_file(handle, options);
		return NativeKitStatus.result(status, "HttpServerRequest.respondFile", NativeKit.nk_last_error());
	}

	/** Starts a streamed response (chunked transfer encoding, or Server-Sent Events when `sse` is true). */
	public function beginStream(statusCode:Int = 200, sse:Bool = false,
			?responseHeaders:Array<HttpHeader>):Result<Void, NativeKitError> {
		var options = HttpServerStreamOptions();
		options.set_status_code(statusCode);
		options.set_flags(sse ? HttpServerStreamFlags.Sse : HttpServerStreamFlags.Chunked);
		options.set_content_length(Int64.fromHalves(-1, -1));
		if (responseHeaders != null && responseHeaders.length > 0)
			options.set_headers(encodeHeaders(responseHeaders));
		var status = NativeKitNet.nk_http_server_stream_begin(handle, options);
		return NativeKitStatus.result(status, "HttpServerRequest.beginStream", NativeKit.nk_last_error());
	}

	/** Writes `chunk` to an active response stream; returns `Err(Busy)` when backpressured. */
	public function writeStream(chunk:Bytes):Result<Void, NativeKitError> {
		var status = NativeKitNet.nk_http_server_stream_write(handle, chunk);
		return NativeKitStatus.result(status, "HttpServerRequest.writeStream", NativeKit.nk_last_error());
	}

	/** Sends one formatted Server-Sent Event frame on an active SSE stream. */
	public function sendSse(data:String, ?eventName:String, ?eventId:String):Result<Void, NativeKitError> {
		var status = NativeKitNet.nk_http_server_sse_send(handle, eventName, eventId, data);
		return NativeKitStatus.result(status, "HttpServerRequest.sendSse", NativeKit.nk_last_error());
	}

	/** Finishes an active response stream. */
	public function endStream():Result<Void, NativeKitError> {
		var status = NativeKitNet.nk_http_server_stream_end(handle);
		return NativeKitStatus.result(status, "HttpServerRequest.endStream", NativeKit.nk_last_error());
	}

	/** Aborts the request and closes its client connection. */
	public function abort():Void {
		if (!closed) {
			closed = true;
			NativeKitNet.nk_http_server_request_abort(handle);
		}
	}

	internal function drainBody():Void {
		if (closed || bodyHandler == null)
			return;
		var handler = bodyHandler;
		while (!closed) {
			switch readBodyChunk() {
				case Ok(null): return;
				case Ok(chunk):
					if (chunk == null)
						return;
					if (chunk.length == 0) {
						handler(chunk, true);
						return;
					}
					handler(chunk, false);
				case Err(_):
					return;
			}
		}
	}

	internal function notifyDrain():Void {
		if (!closed && drainHandler != null)
			drainHandler();
	}

	internal function notifyClosed(result:NativeResult):Void {
		if (closed)
			return;
		closed = true;
		if (closeHandler != null)
			closeHandler(result);
	}

	static function encodeHeaders(list:Array<HttpHeader>):Array<NativeHttpHeader>
		return [for (field in list) {
			var header = NativeHttpHeader();
			header.set_name_bytes(Bytes.ofString(field.name));
			header.set_value_bytes(Bytes.ofString(field.value));
			header;
		}];
}
