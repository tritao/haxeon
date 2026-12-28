package haxeon.http;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitNet;
import nativekit.ffi.NativeKitNetTypes.HttpMethod;
import nativekit.ffi.NativeKitNetTypes.HttpServerFileFlags;
import nativekit.ffi.NativeKitNetTypes.HttpServerFileOptions;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestFlags;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestHandle;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestInfo;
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

	/** Copied request headers. They are decoded at the first use, which may be after the request's handler returned. */
	public var headers:Array<HttpHeader> {
		get return decodedHeaders ?? (decodedHeaders = decodeHeaders());
	}

	/** Client IP address literal. */
	public var remoteAddress:String {
		get return decodedRemoteAddress ?? (decodedRemoteAddress = HttpText.decode(remoteAddressBytes));
	}

	/** Client TCP port. */
	public final remotePort:Int;

	/** Whether the client asked for HTTP/1.1 keep-alive. */
	public final keepAlive:Bool;

	/** Whether this request carries a body. */
	public final hasBody:Bool;

	/** Declared Content-Length, or `-1` when unknown (chunked). */
	public final contentLength:Int64;

	final remoteAddressBytes:Bytes;
	var decodedRemoteAddress:Null<String> = null;

	/** NativeKit's header table, copied from the event, which is gone once the handler runs. Only NativeKit reads it. */
	final headerTable:Bytes;
	final headerCount:Int;
	/**
	 * What NativeKit said of the request, kept to ask it about headers with. The event it pointed into is gone, so nothing
	 * reads it but `viewHeaders`, which first points it at `headerTable`.
	 */
	final info:HttpServerRequestInfo;
	var infoHasTable = false;
	var decodedHeaders:Null<Array<HttpHeader>> = null;

	final handle:HttpServerRequestHandle;
	var scratch:Null<Bytes> = null;
	var bodyEnded = false;
	var bodyHandler:Null<(Bytes, Bool) -> Void> = null;
	var drainHandler:Null<() -> Void> = null;
	var closeHandler:Null<(NativeResult) -> Void> = null;
	var closed = false;

	/** Copies what `view`, which points into the event, says of the request, and keeps it. */
	@:allow(haxeon.http.HttpServer)
	private function new(view:HttpServerRequestInfo) {
		info = view;
		handle = view.get_request();
		method = view.get_method();
		target = HttpText.decode(view.get_target_bytes());
		var parts = target.splitOnce("?");
		path = parts?.before ?? target;
		query = parts?.after ?? "";
		remoteAddressBytes = view.get_remote_address_bytes();
		remotePort = view.get_remote_port();
		headerTable = view.get_headers_bytes();
		headerCount = view.get_header_count();
		var flags = view.get_flags();
		keepAlive = flags.contains(HttpServerRequestFlags.KeepAlive);
		hasBody = flags.contains(HttpServerRequestFlags.HasBody);
		contentLength = view.get_content_length();
	}

	/** Returns the first header value matching `name` (case-insensitive), or null if absent. */
	public function headerValue(name:String):Null<String> {
		var decoded = decodedHeaders;
		if (decoded != null) {
			var lower = name.toLowerCase();
			return decoded.find(header -> header.name.toLowerCase() == lower)?.value;
		}
		if (headerCount == 0)
			return null;
		var found = NativeKitNet.nk_http_server_request_find_header(viewHeaders(), name);
		return found.status == NativeResult.Ok ? HttpText.decode(found.out_header.get_value_bytes()) : null;
	}

	function decodeHeaders():Array<HttpHeader> {
		var headers:Array<HttpHeader> = [];
		for (index in 0...headerCount) {
			var found = NativeKitNet.nk_http_server_request_header(viewHeaders(), index);
			if (found.status != NativeResult.Ok)
				continue;
			var header:NativeHttpHeader = found.out_header;
			headers.push(HttpHeader(HttpText.decode(header.get_name_bytes()),
				HttpText.decode(header.get_value_bytes())));
		}
		return headers;
	}

	function viewHeaders():HttpServerRequestInfo {
		if (!infoHasTable) {
			info.set_headers_bytes(headerTable);
			infoHasTable = true;
		}
		return info;
	}

	/** Registers `handler(chunk, eof)` to pull request body chunks as they arrive and immediately drains any buffered bytes. */
	public function onBodyData(escaping handler:(Bytes, Bool) -> Void):Void {
		bodyHandler = handler;
		bodyEnded = false;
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
		var buffer = maxBytes == ReadChunk ? (scratch ?? (scratch = Bytes.alloc(readSize()))) : Bytes.alloc(maxBytes);
		var read = NativeKitNet.nk_http_server_body_read(handle, buffer, buffer.length);
		if (read.status == NativeResult.HttpWouldBlock)
			return Ok(null);
		if (read.status != NativeResult.Ok)
			return Err(NativeKitStatus.reported(read.status, NativeKit.nk_last_error()));
		var count = read.out_read.toInt();
		return Ok(count <= 0 ? Bytes.alloc(0) : buffer.sub(0, count));
	}

	/** The bytes to read at a time: no more than the body has, where that is known. At least one, as zero reads nothing. */
	function readSize():Int
		return contentLength >= 0 && contentLength < ReadChunk ? contentLength.toInt().max(1) : ReadChunk;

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
		return answer(status, "HttpServerRequest.respond");
	}

	/** Sends a UTF-8 text response. */
	public function respondText(statusCode:Int, text:String,
			contentType:String = "text/plain; charset=utf-8"):Result<Void, NativeKitError>
		return answer(HttpTextReply.send(handle, statusCode, text, contentType), "HttpServerRequest.respondText");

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
		return answer(status, "HttpServerRequest.respondFile");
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
		return answer(status, "HttpServerRequest.beginStream");
	}

	/** Writes `chunk` to an active response stream; returns `Err(Busy)` when backpressured. */
	public function writeStream(chunk:Bytes):Result<Void, NativeKitError> {
		var status = NativeKitNet.nk_http_server_stream_write(handle, chunk);
		return answer(status, "HttpServerRequest.writeStream");
	}

	/** Sends one formatted Server-Sent Event frame on an active SSE stream. */
	public function sendSse(data:String, ?eventName:String, ?eventId:String):Result<Void, NativeKitError> {
		var status = NativeKitNet.nk_http_server_sse_send(handle, eventName, eventId, data);
		return answer(status, "HttpServerRequest.sendSse");
	}

	/** Finishes an active response stream. */
	public function endStream():Result<Void, NativeKitError> {
		var status = NativeKitNet.nk_http_server_stream_end(handle);
		return answer(status, "HttpServerRequest.endStream");
	}

	/** Aborts the request and closes its client connection. */
	public function abort():Void {
		if (!closed) {
			closed = true;
			NativeKitNet.nk_http_server_request_abort(handle);
		}
	}

	/** `Ok()`, or the failure `status` is. NativeKit's message is a string to copy, so only a failure asks for it. */
	static function answer(status:NativeResult, operation:String):Result<Void, NativeKitError>
		return status == NativeResult.Ok
			? Ok() : Err(NativeKitStatus.error(status, operation, NativeKit.nk_last_error()));

	internal function drainBody():Void {
		// The body's end can be read before NativeKit's event for it comes, which then has nothing more to tell.
		if (closed || bodyEnded || bodyHandler == null)
			return;
		var handler = bodyHandler;
		while (!closed) {
			switch readBodyChunk() {
				case Ok(null): return;
				case Ok(chunk):
					if (chunk == null)
						return;
					if (chunk.length == 0) {
						bodyEnded = true;
						handler(chunk, true);
						return;
					}
					handler(chunk, false);
				case Err(_):
					return;
			}
		}
	}

	/** Whether anything waits to hear that the request closed. */
	internal function watchesClose():Bool
		return closeHandler != null;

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
